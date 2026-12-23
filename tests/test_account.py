from datetime import datetime, timezone

from claude_usage_tracker import account as acc


def _b(ts, uuid, email="", name=""):
    return acc.Boundary(datetime(*ts, tzinfo=timezone.utc), uuid, email, name)


def _write(tmp_path, lines):
    p = tmp_path / "account-timeline.jsonl"
    p.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return str(p)


def test_load_timeline_missing_returns_empty(tmp_path):
    assert acc.load_timeline(str(tmp_path / "nope.jsonl")) == []


def test_load_timeline_sorts_and_skips_bad_lines(tmp_path):
    path = _write(tmp_path, [
        '{"ts":"2026-07-02T09:00:00Z","uuid":"u2","email":"b@x.com"}',
        'not-json',
        '{"ts":"2026-07-02T01:00:00Z","uuid":"u1","email":"a@x.com"}',
    ])
    tl = acc.load_timeline(path)
    assert [b.uuid for b in tl] == ["u1", "u2"]
    assert tl[0].ts == datetime(2026, 7, 2, 1, 0, tzinfo=timezone.utc)


def test_resolve_account_by_uuid_email_and_substring():
    tl = [_b((2026, 7, 2, 1, 0), "uuid-aaa", "alice@x.com", "Alice"),
          _b((2026, 7, 2, 9, 0), "uuid-bbb", "bob@x.com", "Bob")]
    assert acc.resolve_account(tl, "uuid-bbb") == "uuid-bbb"
    assert acc.resolve_account(tl, "ALICE@x.com") == "uuid-aaa"
    assert acc.resolve_account(tl, "bob") == "uuid-bbb"


def test_resolve_account_ambiguous_and_missing_raise():
    tl = [_b((2026, 7, 2, 1, 0), "u1", "alice@x.com", "Alice"),
          _b((2026, 7, 2, 9, 0), "u2", "alan@x.com", "Alan")]
    import pytest
    with pytest.raises(acc.AccountSelectionError):
        acc.resolve_account(tl, "al")        # 子字串對到兩個
    with pytest.raises(acc.AccountSelectionError):
        acc.resolve_account(tl, "zzz")       # 對不到
    with pytest.raises(acc.AccountSelectionError):
        acc.resolve_account([], "anything")  # 空時間軸
