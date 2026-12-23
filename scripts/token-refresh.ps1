<#
.SYNOPSIS
    讓 Claude Code 的 OAuth access token 保持有效，使每小時的用量記錄不會因 token 過期而中斷。

.DESCRIPTION
    usage-logger.ps1 讀憑證檔去打訂閱用量 API，本身不會續期，
    完全依賴 Claude Code 幫忙更新 token。當 Claude Code 沒在跑（例如整晚閒置），約 8 小時
    的 access token 過期後，記錄就會失敗，直到你下次手動 `claude` 登入。

    本腳本用 Claude Code 標準的 OAuth refresh grant 續期，但「只在 token 快過期或已過期時」
    才動作（緩衝 $BufferSeconds 秒）。Claude Code 自己會在過期前約 4 分鐘續期，所以平常輪不到本腳本。

    refresh token（用來換新 access token 的憑證）是一次性的：兩個程式拿同一個去換，晚到的會被伺服器拒絕，整組登入跟著失效，
    只能重新 /login。所以續期前先取得 Claude Code 續期時用的同一組鎖（憑證資料夾裡的
    .oauth_refresh.lock，以及資料夾旁邊的 <資料夾>.lock），拿到之後再重讀一次憑證。
    持有鎖的期間 Claude Code 會等，放開後直接用新的 token（2.1.357 實測）。

    設計要點：
      * 取得鎖之後才讀 refresh token，永不快取，確保拿到的是最新（可能剛被輪替過）的那一個。
      * 等不到鎖就放棄這次續期：代表別人正在換，換好的 token 會直接在檔案裡。
      * 寫回前再讀一次檔：若 HTTP 期間有人重新 /login，就保留新的、不覆蓋。
      * 原子寫入（先寫暫存檔再 Move），中途失敗也不會弄壞 .credentials.json。
      * 全程盡力而為（best-effort）：任何錯誤只記 log、不丟例外，不影響記錄腳本其餘工作。

.PARAMETER BufferSeconds
    距離過期還剩多少秒（含已過期）時才續期。預設 120，小於 Claude Code 自己的續期緩衝
    （實測約 240 秒），平常就由它續期。

.PARAMETER CredentialsPath
    憑證檔路徑。預設 ~/.claude/.credentials.json。

.PARAMETER TokenUrl
    續期端點。只有測試會改。
#>
[CmdletBinding()]
param(
    [int]$BufferSeconds = 120,
    [string]$CredentialsPath = (Join-Path $env:USERPROFILE '.claude\.credentials.json'),
    [string]$TokenUrl = 'https://api.anthropic.com/v1/oauth/token'
)

$ErrorActionPreference = 'Stop'

# Claude Code 公開的 OAuth client。
$ClientId = '9d1c250a-e61b-44d9-88ed-5944d1962f5e'
$LogFile  = Join-Path $PSScriptRoot 'token-refresh.log'

function Write-Log($msg) {
    $line = '[{0:yyyy-MM-ddTHH:mm:ssZ}] {1}' -f (Get-Date).ToUniversalTime(), $msg
    try { Add-Content -Path $LogFile -Value $line -Encoding UTF8 } catch {}
}

# log 只留最近 200 行，避免無限成長
try {
    if ((Test-Path $LogFile) -and ((Get-Item $LogFile).Length -gt 256KB)) {
        $tail = Get-Content $LogFile -Tail 200
        Set-Content -Path $LogFile -Value $tail -Encoding UTF8
    }
} catch {}

if (-not (Test-Path $CredentialsPath)) {
    Write-Log "no credentials file at $CredentialsPath (never logged in?) - skip"
    return
}

# 讀憑證；不需要（或沒辦法）續期就回 $null
function Read-ExpiringLogin {
    try {
        $json = Get-Content -Path $CredentialsPath -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        Write-Log "credentials unreadable/parse failed: $($_.Exception.Message) - skip"
        return
    }
    if (-not $json.claudeAiOauth -or -not $json.claudeAiOauth.refreshToken) {
        Write-Log 'no claudeAiOauth.refreshToken (logged out, or API-key mode) - skip'
        return
    }
    # expiresAt 是 epoch 毫秒
    $left = [long]$json.claudeAiOauth.expiresAt - [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    if ($left -le $BufferSeconds * 1000) { $json }
}

# 續期並寫回。呼叫端要先持有鎖。
function Update-Login {
    # 等鎖的期間別人可能已經換好了
    $json = Read-ExpiringLogin
    if (-not $json) { return }
    $oauth    = $json.claudeAiOauth
    $nowMs    = [long][DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $expMs    = [long]$oauth.expiresAt
    $secsLeft = [math]::Round(($expMs - $nowMs) / 1000)

    Write-Log "token expires in ${secsLeft}s (<= ${BufferSeconds}s) - refreshing"

    $body = @{
        grant_type    = 'refresh_token'
        refresh_token = $oauth.refreshToken
        client_id     = $ClientId
    } | ConvertTo-Json -Compress

    try {
        $resp = Invoke-RestMethod -Method Post -Uri $TokenUrl -ContentType 'application/json' -Body $body -TimeoutSec 30
    } catch {
        Write-Log "refresh HTTP call failed: $($_.Exception.Message)"
        return
    }

    if (-not $resp.access_token) {
        Write-Log 'refresh response missing access_token - abort (file untouched)'
        return
    }

    # 寫回前再讀一次：若 HTTP 期間有人重新 /login（expiresAt 往後跳），保留新的、不覆蓋。
    try {
        $curJson = (Get-Content -Path $CredentialsPath -Raw -Encoding UTF8) | ConvertFrom-Json
        if (([long]$curJson.claudeAiOauth.expiresAt) -gt ($expMs + 1000)) {
            Write-Log 'another refresher updated the token meanwhile - keeping theirs'
            return
        }
    } catch {}

    $expiresIn = if ($resp.expires_in) { [long]$resp.expires_in } else { 28800 }  # 缺欄位就當 8 小時
    $newExpMs  = $nowMs + ($expiresIn * 1000)

    $oauth.accessToken = $resp.access_token
    if ($resp.refresh_token) { $oauth.refreshToken = $resp.refresh_token }  # 輪替後的新 refresh token
    $oauth.expiresAt   = $newExpMs
    $json.claudeAiOauth = $oauth

    # 原子寫入：先寫暫存檔再 Move，且不含 BOM（比照 Claude Code 的格式）
    $out = $json | ConvertTo-Json -Depth 20 -Compress
    $tmp = "$CredentialsPath.tmp"
    try {
        [System.IO.File]::WriteAllText($tmp, $out, (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -Force $tmp $CredentialsPath
        $mins = [math]::Round(($newExpMs - $nowMs) / 60000)
        Write-Log "refresh OK - new token valid ~${mins} min"
    } catch {
        Write-Log "write-back failed: $($_.Exception.Message)"
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
}

# 正常路徑：還有充裕效期，什麼都不用做
if (-not (Read-ExpiringLogin)) { return }

# 鎖是資料夾。改名到已存在的資料夾會失敗，所以只有一方拿得到；超過一分鐘沒動的是當掉後留下的。
$claudeDir = Split-Path -Parent $CredentialsPath
$held      = @()
$deadline  = (Get-Date).AddSeconds(20)
try {
    foreach ($lock in (Join-Path $claudeDir '.oauth_refresh.lock'), "$claudeDir.lock") {
        $mine = "$lock.$PID"
        while ($held -notcontains $lock) {
            $null = [System.IO.Directory]::CreateDirectory($mine)
            try { [System.IO.Directory]::Move($mine, $lock); $held += $lock; continue } catch {}
            [System.IO.Directory]::Delete($mine)
            $taken = Get-Item -LiteralPath $lock -Force -ErrorAction SilentlyContinue
            if ($taken -and $taken.LastWriteTime -lt (Get-Date).AddMinutes(-1)) {
                Remove-Item -LiteralPath $lock -Recurse -Force -ErrorAction SilentlyContinue
            } elseif ((Get-Date) -gt $deadline) {
                Write-Log "another program holds $lock - leaving the refresh to it"
                return
            }
            Start-Sleep -Milliseconds 200
        }
    }
    Update-Login
} finally {
    foreach ($lock in $held) { Remove-Item -LiteralPath $lock -Recurse -Force -ErrorAction SilentlyContinue }
}
