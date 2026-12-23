<#
.SYNOPSIS
    Hourly, lightweight Claude weekly-usage logger (replaces the claumon daemon).

.DESCRIPTION
    Run by the ClaudeUsageLogger scheduled task. Each run:
      1. Locates the tracked account's credential file (see -SwapProfile).
      2. If its OAuth token expires within two minutes, has it refreshed in
         place (token-refresh.ps1, same directory).
      3. With that token, calls the usage API and appends one JSON line
         {ts, uuid, email, display_name, source, raw} to the usage log. `raw`
         is the usage API response verbatim, so a field rename upstream can be
         re-parsed later without data loss.
      The profile API is asked who the account is on the first run of a day
      and whenever the credential belongs to another account than the last
      line; every other run copies the identity from that line.

    It never scans ~/.claude: it reads exactly one credential file and the
    claude-swap owner marker. Every failure (including HTTP 429) is logged and
    the run ends; the next hourly run is the retry.

.PARAMETER SwapProfile
    claude-account-swap profile name of the account to track (e.g. "louis").
    The credential is ~/.claude/.credentials.json while that profile is checked
    in (~/.claude/.credential-owner equals the name), otherwise
    ~/.claude-<name>/.credentials.json. Empty = always ~/.claude.

.PARAMETER LogPath
    JSONL output. Default ~/.claude-usage/usage-log.jsonl.

.PARAMETER ApiBase
    Where the two APIs live. Only the tests change it.
#>
[CmdletBinding()]
param(
    [string]$SwapProfile = '',
    [string]$LogPath = "$env:USERPROFILE\.claude-usage\usage-log.jsonl",
    [string]$ApiBase = 'https://api.anthropic.com'
)

$ErrorActionPreference = 'Stop'

$UsageUrl   = "$ApiBase/api/oauth/usage"
$ProfileUrl = "$ApiBase/api/oauth/profile"
$DiagLog    = "$PSScriptRoot\usage-logger.log"

function Write-Diag($msg) {
    $line = '[{0:yyyy-MM-ddTHH:mm:ssZ}] {1}' -f (Get-Date).ToUniversalTime(), $msg
    try {
        # Keep the diagnostic log bounded.
        if ((Test-Path $DiagLog) -and ((Get-Item $DiagLog).Length -gt 256KB)) {
            $tail = Get-Content $DiagLog -Tail 200
            Set-Content -Path $DiagLog -Value $tail -Encoding UTF8
        }
        Add-Content -Path $DiagLog -Value $line -Encoding UTF8
    } catch {}
}

# GET a URL and return the body as UTF-8. Invoke-WebRequest in Windows PowerShell
# 5.1 decodes JSON without a charset as ISO-8859-1, which garbles non-ASCII names.
function Get-Utf8Body($url, $token) {
    $q = [System.Net.HttpWebRequest]::Create($url)
    $q.Timeout = $q.ReadWriteTimeout = 30000
    $q.Headers.Add('Authorization', "Bearer $token")
    $q.Headers.Add('anthropic-beta', 'oauth-2025-04-20')
    $r = $q.GetResponse()
    try {
        return (New-Object System.IO.StreamReader($r.GetResponseStream(), [System.Text.Encoding]::UTF8)).ReadToEnd()
    } finally { $r.Dispose() }
}

# 1. Resolve the credential file of the tracked account.
$credPath = "$env:USERPROFILE\.claude\.credentials.json"
if ($SwapProfile) {
    $owner  = 'default'
    $marker = "$env:USERPROFILE\.claude\.credential-owner"
    if ([System.IO.File]::Exists($marker)) { $owner = [System.IO.File]::ReadAllText($marker).Trim() }
    if ($owner -ne $SwapProfile) { $credPath = "$env:USERPROFILE\.claude-$SwapProfile\.credentials.json" }
}
if (-not [System.IO.File]::Exists($credPath)) {
    Write-Diag "no credential at $credPath - skip"
    return
}

# 2. Read the credential once: the token and the account id it carries always
#    belong together. Read it again after a refresh, which is best-effort.
function Read-Login { ([System.IO.File]::ReadAllText($credPath) | ConvertFrom-Json).claudeAiOauth }
try {
    $oauth = Read-Login
    if ($oauth.refreshToken -and [long]$oauth.expiresAt -lt [DateTimeOffset]::UtcNow.AddMinutes(2).ToUnixTimeMilliseconds()) {
        try { & "$PSScriptRoot\token-refresh.ps1" -CredentialsPath $credPath -TokenUrl "$ApiBase/v1/oauth/token" } catch {}
        $oauth = Read-Login
    }
} catch {
    Write-Diag "credential unreadable: $($_.Exception.Message) - skip"
    return
}
if (-not $oauth -or -not $oauth.accessToken) {
    Write-Diag 'no claudeAiOauth.accessToken (logged out, or API-key mode) - skip'
    return
}

# 3. Ask the API.
$now  = '{0:yyyy-MM-ddTHH:mm:ssZ}' -f (Get-Date).ToUniversalTime()
$acct = $null
if ($oauth.accountUuid -and [System.IO.File]::Exists($LogPath)) {
    try {
        $last = [System.Linq.Enumerable]::Last([System.IO.File]::ReadLines($LogPath)) | ConvertFrom-Json
        if ($last.uuid -eq $oauth.accountUuid -and "$($last.ts)".StartsWith($now.Substring(0, 10))) { $acct = $last }
    } catch {}
}

try {
    $usageText = Get-Utf8Body $UsageUrl $oauth.accessToken
    if (-not $acct) { $acct = (Get-Utf8Body $ProfileUrl $oauth.accessToken | ConvertFrom-Json).account }
    $null = $usageText | ConvertFrom-Json   # validate it is JSON before splicing it in
} catch {
    $e = $_.Exception.GetBaseException()
    Write-Diag "API call failed: $($e.Message) - skip until next run"
    return
}
if (-not $acct -or -not $acct.uuid) {
    Write-Diag 'profile response missing account.uuid - skip'
    return
}

# 4. Append one line. `raw` is spliced in verbatim (not re-serialised) so no
#    PowerShell version can reinterpret its values (PS7 turns ISO strings into
#    DateTime). Newlines between JSON tokens are insignificant; strip them so
#    the record stays on one line.
$head = [ordered]@{
    ts           = $now
    uuid         = [string]$acct.uuid
    email        = [string]$acct.email
    display_name = [string]$acct.display_name
    source       = 'api'
} | ConvertTo-Json -Compress
$raw  = ($usageText -replace "[`r`n]", '').Trim()
$line = $head.Substring(0, $head.Length - 1) + ',"raw":' + $raw + '}'

try {
    $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($LogPath))
    # No-BOM UTF-8: PS 5.1's Add-Content -Encoding UTF8 writes a BOM that breaks json.loads.
    [System.IO.File]::AppendAllText($LogPath, "$line`n", (New-Object System.Text.UTF8Encoding($false)))
} catch {
    Write-Diag "log append failed: $($_.Exception.Message)"
}
