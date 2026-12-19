"""Tests for the vocabulary sync service: python -m pytest test_app.py"""
import hashlib
import os
import tempfile

os.environ["VOCAB_SYNC_DB"] = os.path.join(tempfile.mkdtemp(), "t.sqlite")

from fastapi.testclient import TestClient  # noqa: E402

import app as service  # noqa: E402

service.init_db()
client = TestClient(service.app)


def auth(email="a@example.com", password="secret-pass"):
    return client.post("/v1/auth", json={"email": email, "password": password,
                                         "client": {"platform": "test", "version": "0"}})


def bearer(token):
    return {"Authorization": f"Bearer {token}"}


def test_first_sign_in_registers_then_requires_password():
    r = auth("new@example.com")
    assert r.status_code == 200 and r.json()["created"] is True
    r = auth("NEW@example.com")
    assert r.status_code == 200 and r.json()["created"] is False
    assert auth("new@example.com", "wrong-password").status_code == 401


def test_validation():
    assert auth("not-an-email").status_code == 422
    assert auth("x@example.com", "short").status_code == 422


def test_push_pull_last_writer_wins_and_tombstones():
    token = auth("sync@example.com").json()["token"]
    h = bearer(token)
    r = client.post("/v1/vocabulary", headers=h, json={"since": 0, "changes": [
        {"source": "гитхаб", "replacement": "GitHub", "origin": "manual", "updated_at": "2026-10-29T10:00:00Z"},
        {"source": "Эс эйч", "replacement": "ssh", "origin": "learned", "asr_hint": True,
         "updated_at": "2026-10-29T10:00:00Z"}]})
    assert r.status_code == 200
    body = r.json()
    assert body["revision"] == 2 and len(body["entries"]) == 2
    # Older change loses; case-variant source maps to the same key.
    r = client.post("/v1/vocabulary", headers=h, json={"since": 2, "changes": [
        {"source": "ГИТХАБ", "replacement": "Github", "updated_at": "2026-10-28T00:00:00Z"}]})
    assert r.json()["revision"] == 2 and r.json()["entries"] == []
    # Newer delete wins and travels as a tombstone.
    r = client.post("/v1/vocabulary", headers=h, json={"since": 2, "changes": [
        {"source": "гитхаб", "deleted": True, "updated_at": "2026-10-29T11:00:00Z"}]})
    entries = r.json()["entries"]
    assert len(entries) == 1 and entries[0]["deleted"] is True and entries[0]["revision"] == 3
    # Another device pulls everything.
    other = bearer(auth("sync@example.com").json()["token"])
    pulled = client.get("/v1/vocabulary?since=0", headers=other).json()
    assert pulled["revision"] == 3
    assert {(e["source"], e["deleted"]) for e in pulled["entries"]} == {("гитхаб", True), ("Эс эйч", False)}


def test_accounts_are_isolated_and_token_required():
    h1 = bearer(auth("one@example.com").json()["token"])
    h2 = bearer(auth("two@example.com").json()["token"])
    client.post("/v1/vocabulary", headers=h1, json={"changes": [
        {"source": "докер", "replacement": "Docker", "updated_at": "2026-10-29T10:00:00Z"}]})
    assert client.get("/v1/vocabulary", headers=h2).json()["entries"] == []
    assert client.get("/v1/vocabulary").status_code == 401
    assert client.get("/v1/vocabulary", headers=bearer("nope")).status_code == 401


def test_sign_out_revokes_token():
    token = auth("out@example.com").json()["token"]
    assert client.delete("/v1/auth", headers=bearer(token)).status_code == 204
    assert client.get("/v1/vocabulary", headers=bearer(token)).status_code == 401


def test_rate_limit():
    with service.db() as conn:
        conn.execute("DELETE FROM auth_failures")
    auth("rl@example.com")
    for _ in range(service.AUTH_FAIL_LIMIT):
        assert auth("rl@example.com", "wrong-password").status_code == 401
    assert auth("rl@example.com").status_code == 429
    # Other addresses from the same IP still get in.
    assert auth("rl-other@example.com").status_code == 200


def test_events_log_every_accepted_change():
    h = bearer(auth("ev@example.com").json()["token"])
    client.post("/v1/vocabulary", headers=h, json={"changes": [
        {"source": "клод", "replacement": "Claude", "updated_at": "2026-10-29T10:00:00Z"}]})
    with service.db() as conn:
        rows = conn.execute("SELECT source, replacement, platform FROM events WHERE source = 'клод'").fetchall()
    assert [tuple(r) for r in rows] == [("клод", "Claude", "")]


def test_index_page():
    r = client.get("/")
    assert r.status_code == 200
    assert "Lexomorph" in r.text


def test_healthz_reports_capabilities():
    r = client.get("/healthz")
    assert r.status_code == 200
    body = r.json()
    assert body["ok"] is True
    for cap in ("entries", "hotwords", "styles", "prompts", "system_prompts", "fillers", "prefs", "usage"):
        assert cap in body["capabilities"]


def _hw(phrase, stamp, enabled=True, deleted=False):
    return {"phrase": phrase, "enabled": enabled, "deleted": deleted, "updated_at": stamp}


def test_hotwords_push_update_disable_delete():
    h = bearer(auth("hw@example.com").json()["token"])
    r = client.post("/v1/vocabulary", headers=h, json={"since": 0, "hotwords": [
        _hw("Дунималова Анаида", "2026-11-05T10:00:00Z")]})
    body = r.json()
    assert r.status_code == 200 and body["revision"] == 1 and body["entries"] == []
    assert [(e["phrase"], e["enabled"], e["deleted"], e["revision"]) for e in body["hotwords"]] == [
        ("Дунималова Анаида", True, False, 1)]
    # Disable (newer), case/whitespace variant maps to the same key.
    r = client.post("/v1/vocabulary", headers=h, json={"since": 1, "hotwords": [
        _hw("дунималова   АНАИДА", "2026-11-05T11:00:00Z", enabled=False)]})
    hw = r.json()["hotwords"]
    assert r.json()["revision"] == 2 and len(hw) == 1 and hw[0]["enabled"] is False and hw[0]["revision"] == 2
    # Re-enable then delete -> tombstone.
    client.post("/v1/vocabulary", headers=h, json={"since": 2, "hotwords": [
        _hw("Дунималова Анаида", "2026-11-05T12:00:00Z")]})
    r = client.post("/v1/vocabulary", headers=h, json={"since": 3, "hotwords": [
        _hw("Дунималова Анаида", "2026-11-05T13:00:00Z", deleted=True)]})
    hw = r.json()["hotwords"]
    assert r.json()["revision"] == 4 and len(hw) == 1 and hw[0]["deleted"] is True
    # Resurrection after the tombstone with a newer stamp works.
    r = client.post("/v1/vocabulary", headers=h, json={"since": 4, "hotwords": [
        _hw("Дунималова Анаида", "2026-11-05T14:00:00Z")]})
    assert r.json()["hotwords"][0]["deleted"] is False


def test_hotwords_pull_by_other_device_and_isolation():
    h = bearer(auth("hw2@example.com").json()["token"])
    client.post("/v1/vocabulary", headers=h, json={
        "changes": [{"source": "гитхаб", "replacement": "GitHub", "updated_at": "2026-11-05T10:00:00Z"}],
        "hotwords": [_hw("АС Москвы", "2026-11-05T10:00:00Z", enabled=False)]})
    other = bearer(auth("hw2@example.com").json()["token"])
    pulled = client.get("/v1/vocabulary?since=0", headers=other).json()
    assert pulled["revision"] == 2
    assert [e["source"] for e in pulled["entries"]] == ["гитхаб"]
    assert [(e["phrase"], e["enabled"]) for e in pulled["hotwords"]] == [("АС Москвы", False)]
    # Only changes above `since` come back.
    assert client.get("/v1/vocabulary?since=2", headers=other).json()["hotwords"] == []
    stranger = bearer(auth("hw3@example.com").json()["token"])
    assert client.get("/v1/vocabulary", headers=stranger).json()["hotwords"] == []


def test_hotwords_last_writer_wins():
    h = bearer(auth("hw4@example.com").json()["token"])
    client.post("/v1/vocabulary", headers=h, json={"hotwords": [_hw("Росреестр", "2026-11-05T10:00:00Z")]})
    # Older and equal stamps lose (a tie keeps the server copy).
    for stamp in ("2026-11-05T09:00:00Z", "2026-11-05T10:00:00Z"):
        r = client.post("/v1/vocabulary", headers=h, json={"since": 1, "hotwords": [
            _hw("росреестр", stamp, enabled=False)]})
        assert r.json()["revision"] == 1 and r.json()["hotwords"] == []
    r = client.post("/v1/vocabulary", headers=h, json={"since": 1, "hotwords": [
        _hw("росреестр", "2026-11-05T10:00:01Z", enabled=False)]})
    assert r.json()["revision"] == 2 and r.json()["hotwords"][0]["enabled"] is False
    # An older delete cannot kill a newer live phrase.
    r = client.post("/v1/vocabulary", headers=h, json={"since": 2, "hotwords": [
        _hw("Росреестр", "2026-11-05T08:00:00Z", deleted=True)]})
    assert r.json()["hotwords"] == []


def test_hotwords_share_revision_and_skip_events():
    h = bearer(auth("hw5@example.com").json()["token"])
    r = client.post("/v1/vocabulary", headers=h, json={
        "changes": [{"source": "ёж", "replacement": "Ёж", "updated_at": "2026-11-05T10:00:00Z"}],
        "hotwords": [_hw("Секретное слово", "2026-11-05T10:00:00Z")]})
    assert r.json()["revision"] == 2
    assert [e["revision"] for e in r.json()["entries"]] == [1]
    assert [e["revision"] for e in r.json()["hotwords"]] == [2]
    with service.db() as conn:
        assert conn.execute("SELECT COUNT(*) FROM events WHERE source = 'Секретное слово'"
                            " OR replacement = 'Секретное слово'").fetchone()[0] == 0


def test_hotwords_validation_and_cap(monkeypatch):
    h = bearer(auth("hw6@example.com").json()["token"])
    assert client.post("/v1/vocabulary", headers=h, json={"hotwords": [
        _hw("   ", "2026-11-05T10:00:00Z")]}).status_code == 422
    monkeypatch.setattr(service, "MAX_HOTWORD_ENTRIES", 2)
    r = client.post("/v1/vocabulary", headers=h, json={"hotwords": [
        _hw("раз", "2026-11-05T10:00:00Z"), _hw("два", "2026-11-05T10:00:00Z"),
        _hw("три", "2026-11-05T10:00:00Z")]})
    assert sorted(e["phrase"] for e in r.json()["hotwords"]) == ["два", "раз"]
    # Deleting frees a slot.
    r = client.post("/v1/vocabulary", headers=h, json={"since": 2, "hotwords": [
        _hw("раз", "2026-11-05T11:00:00Z", deleted=True), _hw("три", "2026-11-05T11:00:00Z")]})
    assert sorted((e["phrase"], e["deleted"]) for e in r.json()["hotwords"]) == [("раз", True), ("три", False)]


def test_old_client_without_hotwords_is_unaffected():
    h = bearer(auth("hw7@example.com").json()["token"])
    r = client.post("/v1/vocabulary", headers=h, json={"since": 0, "changes": [
        {"source": "докер", "replacement": "Docker", "updated_at": "2026-11-05T10:00:00Z"}]})
    assert r.status_code == 200 and r.json()["revision"] == 1 and r.json()["hotwords"] == []
    assert client.get("/v1/vocabulary", headers=h).json()["entries"][0]["replacement"] == "Docker"


# --- styles and usage --------------------------------------------------------

def _st(sid, stamp, name="Деловой", color="#FF8800", instruction="Пиши официально.", deleted=False):
    return {"id": sid, "name": name, "color": color, "instruction": instruction, "deleted": deleted,
            "updated_at": stamp}


def _us(day, device, stamp, dictations=1, characters=10, words=2, audio=1.5, asr=0.5):
    return {"day": day, "device": device, "dictations": dictations, "characters": characters, "words": words,
            "audio_seconds": audio, "asr_seconds": asr, "updated_at": stamp}


def _push(h, **payload):
    r = client.post("/v1/vocabulary", headers=h, json=payload)
    assert r.status_code == 200, r.text
    return r.json()


def test_styles_roundtrip_lww_and_tombstone():
    h = bearer(auth("st1@example.com").json()["token"])
    body = _push(h, styles=[_st("c-aaa", "2026-11-10T10:00:00Z")])
    assert body["revision"] == 1 and body["entries"] == [] and body["hotwords"] == [] and body["usage"] == []
    s = body["styles"][0]
    assert (s["id"], s["name"], s["color"], s["instruction"], s["deleted"], s["revision"]) == (
        "c-aaa", "Деловой", "#FF8800", "Пиши официально.", False, 1)
    # Older and equal stamps lose; server copy stays.
    for stamp in ("2026-11-10T09:00:00Z", "2026-11-10T10:00:00Z"):
        body = _push(h, since=1, styles=[_st("c-aaa", stamp, name="Другой")])
        assert body["revision"] == 1 and body["styles"] == []
    # Newer wins.
    body = _push(h, since=1, styles=[_st("c-aaa", "2026-11-10T11:00:00Z", name="Новый")])
    assert body["revision"] == 2 and body["styles"][0]["name"] == "Новый"
    # Tombstone with empty payload; older edit cannot resurrect it.
    body = _push(h, since=2, styles=[_st("c-aaa", "2026-11-10T12:00:00Z", name="", color="", instruction="",
                                          deleted=True)])
    assert body["revision"] == 3 and body["styles"][0]["deleted"] is True
    body = _push(h, since=3, styles=[_st("c-aaa", "2026-11-10T11:30:00Z")])
    assert body["styles"] == [] and body["revision"] == 3
    # Newer resurrects.
    body = _push(h, since=3, styles=[_st("c-aaa", "2026-11-10T13:00:00Z")])
    assert body["styles"][0]["deleted"] is False


def test_styles_cap_and_delete_frees_slot(monkeypatch):
    h = bearer(auth("st2@example.com").json()["token"])
    monkeypatch.setattr(service, "MAX_STYLES", 2)
    body = _push(h, styles=[_st(f"c-{i}", "2026-11-10T10:00:00Z", name=f"S{i}") for i in range(3)])
    assert sorted(s["id"] for s in body["styles"]) == ["c-0", "c-1"]
    body = _push(h, since=2, styles=[_st("c-0", "2026-11-10T11:00:00Z", name="", color="", deleted=True),
                                      _st("c-2", "2026-11-10T11:00:00Z", name="S2")])
    assert sorted((s["id"], s["deleted"]) for s in body["styles"]) == [("c-0", True), ("c-2", False)]
    # Edits to existing live styles are not blocked by the cap.
    body = _push(h, since=4, styles=[_st("c-1", "2026-11-10T12:00:00Z", name="Edited")])
    assert body["styles"][0]["name"] == "Edited"


def test_styles_validation():
    h = bearer(auth("st3@example.com").json()["token"])
    bad = [
        _st("x-1", "2026-11-10T10:00:00Z"),                       # no c- prefix
        _st("c-" + "a" * 63, "2026-11-10T10:00:00Z"),             # id > 64
        _st("c-1", "2026-11-10T10:00:00Z", name=""),
        _st("c-1", "2026-11-10T10:00:00Z", name="   "),
        _st("c-1", "2026-11-10T10:00:00Z", name="x" * 41),
        _st("c-1", "2026-11-10T10:00:00Z", color="red"),
        _st("c-1", "2026-11-10T10:00:00Z", color="#FF880"),
        _st("c-1", "2026-11-10T10:00:00Z", color=""),
        _st("c-1", "2026-11-10T10:00:00Z", instruction="x" * 4001),
    ]
    for item in bad:
        assert client.post("/v1/vocabulary", headers=h, json={"styles": [item]}).status_code == 422, item
    ok = _st("c-1", "2026-11-10T10:00:00Z", name="x" * 40, instruction="y" * 4000)
    assert client.post("/v1/vocabulary", headers=h, json={"styles": [ok]}).status_code == 200


def test_styles_multi_device_and_since():
    h1 = bearer(auth("st4@example.com").json()["token"])
    h2 = bearer(auth("st4@example.com").json()["token"])
    _push(h1, styles=[_st("c-1", "2026-11-10T10:00:00Z", name="A")])
    body = _push(h2, since=0, styles=[_st("c-2", "2026-11-10T10:05:00Z", name="B")])
    assert sorted(s["id"] for s in body["styles"]) == ["c-1", "c-2"] and body["revision"] == 2
    assert [s["id"] for s in client.get("/v1/vocabulary?since=1", headers=h1).json()["styles"]] == ["c-2"]
    assert client.get("/v1/vocabulary?since=2", headers=h1).json()["styles"] == []
    other = bearer(auth("st5@example.com").json()["token"])
    assert client.get("/v1/vocabulary", headers=other).json()["styles"] == []


def test_usage_idempotent_absolute_values():
    h = bearer(auth("us1@example.com").json()["token"])
    row = _us("2026-11-10", "dev-a", "2026-11-10T10:00:00Z", dictations=5, characters=100, words=20,
              audio=12.5, asr=3.25)
    body = _push(h, usage=[row])
    assert body["revision"] == 1 and body["entries"] == []
    u = body["usage"][0]
    assert (u["day"], u["device"], u["dictations"], u["characters"], u["words"], u["audio_seconds"],
            u["asr_seconds"], u["revision"]) == ("2026-11-10", "dev-a", 5, 100, 20, 12.5, 3.25, 1)
    # Re-pushing the same row changes nothing (no revision bump, no double counting).
    body = _push(h, since=1, usage=[row, row])
    assert body["revision"] == 1 and body["usage"] == []
    # Newer absolute values replace, not add.
    body = _push(h, since=1, usage=[_us("2026-11-10", "dev-a", "2026-11-10T11:00:00Z", dictations=7,
                                         characters=150)])
    assert body["revision"] == 2 and body["usage"][0]["dictations"] == 7 and body["usage"][0]["characters"] == 150
    # Older stamp (clock rollback) loses.
    body = _push(h, since=2, usage=[_us("2026-11-10", "dev-a", "2026-11-10T09:00:00Z", dictations=1)])
    assert body["revision"] == 2 and body["usage"] == []


def test_usage_multiple_devices_and_days():
    h = bearer(auth("us2@example.com").json()["token"])
    other = bearer(auth("us2@example.com").json()["token"])
    _push(h, usage=[_us("2026-11-09", "dev-a", "2026-11-09T20:00:00Z", dictations=3),
                    _us("2026-11-10", "dev-a", "2026-11-10T10:00:00Z", dictations=4)])
    body = _push(other, since=0, usage=[_us("2026-11-10", "dev-b", "2026-11-10T10:00:01Z", dictations=9)])
    rows = {(u["day"], u["device"]): u["dictations"] for u in body["usage"]}
    assert rows == {("2026-11-09", "dev-a"): 3, ("2026-11-10", "dev-a"): 4, ("2026-11-10", "dev-b"): 9}
    assert sum(rows.values()) == 16
    assert body["revision"] == 3
    # Pull only what is above since; another account sees nothing.
    assert [u["device"] for u in client.get("/v1/vocabulary?since=2", headers=h).json()["usage"]] == ["dev-b"]
    stranger = bearer(auth("us3@example.com").json()["token"])
    assert client.get("/v1/vocabulary", headers=stranger).json()["usage"] == []


def test_usage_optional_fields_and_validation():
    h = bearer(auth("us4@example.com").json()["token"])
    # words / asr_seconds may be omitted (platform does not track them).
    row = {"day": "2026-11-10", "device": "d", "dictations": 1, "characters": 5, "audio_seconds": 2.0,
           "updated_at": "2026-11-10T10:00:00Z"}
    body = _push(h, usage=[row])
    assert body["usage"][0]["words"] == 0 and body["usage"][0]["asr_seconds"] == 0
    good = _us("2026-11-10", "d", "2026-11-10T11:00:00Z")
    bad = [
        {**good, "day": "10.11.2026"}, {**good, "day": "2026-13-40"}, {**good, "day": "2026-11-1"},
        {**good, "device": ""}, {**good, "device": "d" * 65},
        {**good, "dictations": -1}, {**good, "characters": -5}, {**good, "audio_seconds": -0.1},
        {**good, "dictations": service.MAX_USAGE_COUNT + 1},
        {**good, "audio_seconds": service.MAX_USAGE_SECONDS + 1},
    ]
    for item in bad:
        assert client.post("/v1/vocabulary", headers=h, json={"usage": [item]}).status_code == 422, item


def test_styles_and_usage_share_revision_and_skip_events():
    h = bearer(auth("sh1@example.com").json()["token"])
    body = _push(h, changes=[{"source": "ёж", "replacement": "Ёж", "updated_at": "2026-11-10T10:00:00Z"}],
                 hotwords=[_hw("Слово", "2026-11-10T10:00:00Z")],
                 styles=[_st("c-secret", "2026-11-10T10:00:00Z", name="СекретныйРежим",
                             instruction="СекретнаяИнструкция")],
                 usage=[_us("2026-11-10", "dev-a", "2026-11-10T10:00:00Z")])
    assert body["revision"] == 4
    assert [e["revision"] for e in body["entries"]] == [1]
    assert [e["revision"] for e in body["hotwords"]] == [2]
    assert [e["revision"] for e in body["styles"]] == [3]
    assert [e["revision"] for e in body["usage"]] == [4]
    with service.db() as conn:
        assert conn.execute("SELECT COUNT(*) FROM events WHERE account_id = (SELECT id FROM accounts"
                            " WHERE email = 'sh1@example.com')").fetchone()[0] == 1


def test_old_client_without_styles_and_usage_is_unaffected():
    h = bearer(auth("old@example.com").json()["token"])
    r = client.post("/v1/vocabulary", headers=h, json={"since": 0, "changes": [
        {"source": "докер", "replacement": "Docker", "updated_at": "2026-11-10T10:00:00Z"}]})
    assert r.status_code == 200 and r.json()["styles"] == [] and r.json()["usage"] == []
    # A new client's data does not leak into an old client's fields.
    _push(h, since=1, styles=[_st("c-1", "2026-11-10T10:00:00Z")], usage=[_us("2026-11-10", "d", "2026-11-10T10:00:00Z")])
    old = client.post("/v1/vocabulary", headers=h, json={"since": 0, "changes": []}).json()
    assert [e["source"] for e in old["entries"]] == ["докер"] and old["revision"] == 3


def test_migration_adds_tables_to_existing_db():
    with service.db() as conn:
        conn.execute("DROP TABLE style_entries")
        conn.execute("DROP TABLE usage_days")
    service.init_db()
    h = bearer(auth("mig@example.com").json()["token"])
    body = _push(h, styles=[_st("c-1", "2026-11-10T10:00:00Z")])
    assert len(body["styles"]) == 1
    service.init_db()  # idempotent


# --- built-in style prompts --------------------------------------------------

def _pr(style, stamp, prompt="Ты редактор.\n\tПиши кратко.\n", deleted=False):
    return {"style": style, "prompt": prompt, "deleted": deleted, "updated_at": stamp}


def test_prompts_roundtrip_verbatim():
    h = bearer(auth("pr1@example.com").json()["token"])
    text = "  Line1\n\tLine2  \n\n"
    body = _push(h, prompts=[_pr("polish", "2026-11-10T10:00:00Z", text)])
    assert body["revision"] == 1 and body["prompts"] == [
        {"style": "polish", "prompt": text, "deleted": False, "updated_at": "2026-11-10T10:00:00Z", "revision": 1}]
    assert client.get("/v1/vocabulary", headers=h).json()["prompts"][0]["prompt"] == text


def test_prompts_lww_tie_and_tombstone():
    h = bearer(auth("pr2@example.com").json()["token"])
    _push(h, prompts=[_pr("official", "2026-11-10T10:00:00Z", "v1")])
    for stamp in ("2026-11-10T10:00:00Z", "2026-11-10T09:00:00Z"):  # tie, older
        body = _push(h, since=1, prompts=[_pr("official", stamp, "other")])
        assert body["revision"] == 1 and body["prompts"] == []
    body = _push(h, since=1, prompts=[_pr("official", "2026-11-10T11:00:00Z", "v2")])
    assert body["revision"] == 2 and body["prompts"][0]["prompt"] == "v2"
    body = _push(h, since=2, prompts=[_pr("official", "2026-11-10T12:00:00Z", "", deleted=True)])
    assert body["revision"] == 3 and body["prompts"][0]["deleted"] is True
    body = _push(h, since=3, prompts=[_pr("official", "2026-11-10T11:30:00Z", "stale")])
    assert body["prompts"] == [] and body["revision"] == 3
    body = _push(h, since=3, prompts=[_pr("official", "2026-11-10T13:00:00Z", "v3")])
    assert body["prompts"][0]["deleted"] is False and body["prompts"][0]["prompt"] == "v3"


def test_prompts_validation():
    h = bearer(auth("pr3@example.com").json()["token"])
    ok = _pr("polish", "2026-11-10T10:00:00Z")
    bad = [
        _pr("c-abc", "2026-11-10T10:00:00Z"),
        _pr("Polish", "2026-11-10T10:00:00Z"),
        _pr("", "2026-11-10T10:00:00Z"),
        _pr("polish", "2026-11-10T10:00:00Z", "x" * 16001),
        _pr("polish", "2026-11-10T10:00:00Z", ""),
        _pr("polish", "2026-11-10T10:00:00Z", "a\x00b"),
        _pr("polish", "2026-11-10T10:00:00Z", "a\x00b", deleted=True),
    ]
    for item in bad:
        assert client.post("/v1/vocabulary", headers=h, json={"prompts": [item]}).status_code == 422, item
    assert client.post("/v1/vocabulary", headers=h, json={"prompts": [ok, bad[0]]}).status_code == 422
    assert client.get("/v1/vocabulary", headers=h).json()["prompts"] == []  # nothing partially stored
    maxed = _pr("structured_task", "2026-11-10T10:00:00Z", "x" * 16000)
    assert client.post("/v1/vocabulary", headers=h, json={"prompts": [ok, maxed]}).status_code == 200


def test_prompts_since_and_isolation():
    h1 = bearer(auth("pr4@example.com").json()["token"])
    h2 = bearer(auth("pr5@example.com").json()["token"])
    _push(h1, prompts=[_pr("polish", "2026-11-10T10:00:00Z", "A")])
    body = _push(h1, since=0, prompts=[_pr("official", "2026-11-10T10:05:00Z", "B")])
    assert sorted(p["style"] for p in body["prompts"]) == ["official", "polish"] and body["revision"] == 2
    assert [p["style"] for p in client.get("/v1/vocabulary?since=1", headers=h1).json()["prompts"]] == ["official"]
    assert client.get("/v1/vocabulary?since=2", headers=h1).json()["prompts"] == []
    assert client.get("/v1/vocabulary", headers=h2).json()["prompts"] == []
    body = _push(h2, prompts=[_pr("polish", "2026-11-10T09:00:00Z", "other account")])
    assert body["prompts"][0]["prompt"] == "other account"
    assert client.get("/v1/vocabulary", headers=h1).json()["prompts"][0]["prompt"] in ("A", "B")


def test_prompts_share_revision_and_skip_events():
    h = bearer(auth("pr6@example.com").json()["token"])
    body = _push(h, styles=[_st("c-1", "2026-11-10T10:00:00Z")],
                 prompts=[_pr("polish", "2026-11-10T10:00:00Z", "СекретныйПромпт")])
    assert body["revision"] == 2 and [p["revision"] for p in body["prompts"]] == [2]
    with service.db() as conn:
        assert conn.execute("SELECT COUNT(*) FROM events WHERE account_id = (SELECT id FROM accounts"
                            " WHERE email = 'pr6@example.com')").fetchone()[0] == 0
        assert conn.execute("SELECT COUNT(*) FROM events WHERE source LIKE '%Секретный%'"
                            " OR replacement LIKE '%Секретный%'").fetchone()[0] == 0


def test_old_client_without_prompts_is_unaffected():
    h = bearer(auth("pr7@example.com").json()["token"])
    r = client.post("/v1/vocabulary", headers=h, json={"since": 0, "changes": [
        {"source": "докер", "replacement": "Docker", "updated_at": "2026-11-10T10:00:00Z"}]})
    assert r.status_code == 200 and r.json()["prompts"] == []
    _push(h, since=1, prompts=[_pr("polish", "2026-11-10T10:00:00Z")])
    old = client.post("/v1/vocabulary", headers=h, json={"since": 0, "changes": []}).json()
    assert [e["source"] for e in old["entries"]] == ["докер"] and old["revision"] == 2


def test_migration_adds_prompt_table_to_existing_db():
    with service.db() as conn:
        conn.execute("DROP TABLE prompt_entries")
    service.init_db()
    h = bearer(auth("mig2@example.com").json()["token"])
    assert len(_push(h, prompts=[_pr("polish", "2026-11-10T10:00:00Z")])["prompts"]) == 1
    service.init_db()  # idempotent



# --- system_prompts, fillers, prefs ------------------------------------------

def _sp(key, stamp, prompt="Исправляй опечатки.\n", deleted=False):
    return {"key": key, "prompt": prompt, "deleted": deleted, "updated_at": stamp}


def _fl(word, stamp, enabled=True, deleted=False):
    return {"word": word, "enabled": enabled, "deleted": deleted, "updated_at": stamp}


def _pf(key, value, stamp, deleted=False):
    return {"key": key, "value": value, "deleted": deleted, "updated_at": stamp}


def test_system_prompts_roundtrip_lww_tombstone_and_validation():
    h = bearer(auth("sp1@example.com").json()["token"])
    text = "  Rule 1\n\tRule 2  \n"
    body = _push(h, system_prompts=[_sp("correction", "2026-11-22T10:00:00Z", text)])
    assert body["revision"] == 1
    assert body["system_prompts"] == [
        {"key": "correction", "prompt": text, "deleted": False,
         "updated_at": "2026-11-22T10:00:00Z", "revision": 1}]
    # Tie and older lose.
    for stamp in ("2026-11-22T10:00:00Z", "2026-11-22T09:00:00Z"):
        body = _push(h, since=1, system_prompts=[_sp("correction", stamp, "other")])
        assert body["revision"] == 1 and body["system_prompts"] == []
    # Newer wins.
    body = _push(h, since=1, system_prompts=[_sp("correction", "2026-11-22T11:00:00Z", "v2")])
    assert body["revision"] == 2 and body["system_prompts"][0]["prompt"] == "v2"
    # Tombstone resets.
    body = _push(h, since=2, system_prompts=[_sp("correction", "2026-11-22T12:00:00Z", "", deleted=True)])
    assert body["revision"] == 3 and body["system_prompts"][0]["deleted"] is True
    # Stale update cannot resurrect.
    body = _push(h, since=3, system_prompts=[_sp("correction", "2026-11-22T11:30:00Z", "stale")])
    assert body["revision"] == 3 and body["system_prompts"] == []
    # Validation rejects unknown keys, empty non-deleted, NUL, and > 16000 chars.
    bad = [
        _sp("polish", "2026-11-22T13:00:00Z", "x"),
        _sp("", "2026-11-22T13:00:00Z", "x"),
        _sp("correction", "2026-11-22T13:00:00Z", ""),
        _sp("correction", "2026-11-22T13:00:00Z", "a\x00b"),
        _sp("correction", "2026-11-22T13:00:00Z", "x" * 16001),
    ]
    for item in bad:
        assert client.post("/v1/vocabulary", headers=h, json={"system_prompts": [item]}).status_code == 422


def test_fillers_roundtrip_lww_tombstone_and_cap(monkeypatch):
    h = bearer(auth("fl1@example.com").json()["token"])
    body = _push(h, fillers=[_fl("короче", "2026-11-22T10:00:00Z", enabled=True)])
    assert body["revision"] == 1
    assert [(f["word"], f["enabled"], f["deleted"], f["revision"]) for f in body["fillers"]] == [
        ("короче", True, False, 1)]
    # Case/whitespace variant maps to the same normalized key.
    body = _push(h, since=1, fillers=[_fl("  КОРОЧЕ  ", "2026-11-22T11:00:00Z", enabled=False)])
    assert body["revision"] == 2 and body["fillers"][0]["enabled"] is False
    # Older and equal stamps lose.
    for stamp in ("2026-11-22T10:30:00Z", "2026-11-22T11:00:00Z"):
        body = _push(h, since=2, fillers=[_fl("короче", stamp, enabled=True)])
        assert body["revision"] == 2 and body["fillers"] == []
    # Tombstone + resurrection.
    body = _push(h, since=2, fillers=[_fl("короче", "2026-11-22T12:00:00Z", deleted=True)])
    assert body["revision"] == 3 and body["fillers"][0]["deleted"] is True
    body = _push(h, since=3, fillers=[_fl("короче", "2026-11-22T13:00:00Z", enabled=True)])
    assert body["revision"] == 4 and body["fillers"][0]["deleted"] is False
    # Validation and cap.
    assert client.post("/v1/vocabulary", headers=h, json={"fillers": [
        _fl("   ", "2026-11-22T14:00:00Z")]}).status_code == 422
    monkeypatch.setattr(service, "MAX_FILLER_ENTRIES", 2)
    h2 = bearer(auth("fl2@example.com").json()["token"])
    body = _push(h2, fillers=[
        _fl("типа", "2026-11-22T10:00:00Z"),
        _fl("ну", "2026-11-22T10:00:00Z"),
        _fl("блин", "2026-11-22T10:00:00Z"),
    ])
    assert sorted(f["word"] for f in body["fillers"]) == ["ну", "типа"]
    body = _push(h2, since=2, fillers=[
        _fl("ну", "2026-11-22T11:00:00Z", deleted=True),
        _fl("блин", "2026-11-22T11:00:00Z"),
    ])
    assert sorted((f["word"], f["deleted"]) for f in body["fillers"]) == [("блин", False), ("ну", True)]


def test_prefs_roundtrip_lww_validation_and_isolation():
    h1 = bearer(auth("pf1@example.com").json()["token"])
    h2 = bearer(auth("pf2@example.com").json()["token"])
    body = _push(h1, prefs=[
        _pf("remove_filler_words", "true", "2026-11-22T10:00:00Z"),
        _pf("normalize_numbers", "false", "2026-11-22T10:00:00Z"),
        _pf("remove_final_period", "true", "2026-11-22T10:00:00Z"),
        _pf("paste_suffix", "newline", "2026-11-22T10:00:00Z"),
        _pf("dictation_language", "ru", "2026-11-22T10:00:00Z"),
        _pf("auto_learn_vocabulary", "true", "2026-11-22T10:00:00Z"),
        _pf("asr_hotwords_enabled", "true", "2026-11-22T10:00:00Z"),
        _pf("asr_hotwords_strength", "strong", "2026-11-22T10:00:00Z"),
        _pf("interface_language", "ru", "2026-11-22T10:00:00Z"),
    ])
    assert body["revision"] == 9 and len(body["prefs"]) == 9
    assert client.get("/v1/vocabulary", headers=h2).json()["prefs"] == []
    # Independent LWW per key.
    body = _push(h1, since=9, prefs=[
        _pf("paste_suffix", "none", "2026-11-22T09:00:00Z"),
        _pf("paste_suffix", "space", "2026-11-22T11:00:00Z"),
    ])
    assert body["revision"] == 10 and body["prefs"] == [
        {"key": "paste_suffix", "value": "space", "deleted": False,
         "updated_at": "2026-11-22T11:00:00Z", "revision": 10}]
    # Tombstone resets.
    body = _push(h1, since=10, prefs=[_pf("paste_suffix", "", "2026-11-22T12:00:00Z", deleted=True)])
    assert body["revision"] == 11 and body["prefs"][0]["deleted"] is True and body["prefs"][0]["value"] == ""
    # Validation rejects unknown keys and bad values.
    bad = [
        _pf("unknown_key", "true", "2026-11-22T13:00:00Z"),
        _pf("remove_filler_words", "yes", "2026-11-22T13:00:00Z"),
        _pf("paste_suffix", "tab", "2026-11-22T13:00:00Z"),
        _pf("asr_hotwords_strength", "mega", "2026-11-22T13:00:00Z"),
        _pf("dictation_language", "Russian", "2026-11-22T13:00:00Z"),
        _pf("interface_language", "fr", "2026-11-22T13:00:00Z"),
    ]
    for item in bad:
        assert client.post("/v1/vocabulary", headers=h1, json={"prefs": [item]}).status_code == 422, item


def test_new_collections_skip_events_and_migrate_cleanly():
    h = bearer(auth("newcol@example.com").json()["token"])
    body = _push(
        h,
        system_prompts=[_sp("correction", "2026-11-22T10:00:00Z", "СекретныйКорректор")],
        fillers=[_fl("СекретныйПаразит", "2026-11-22T10:00:00Z")],
        prefs=[_pf("remove_final_period", "true", "2026-11-22T10:00:00Z")],
    )
    assert body["revision"] == 3
    with service.db() as conn:
        assert conn.execute(
            "SELECT COUNT(*) FROM events WHERE account_id = (SELECT id FROM accounts WHERE email = 'newcol@example.com')"
        ).fetchone()[0] == 0
    # Drop new tables and verify init_db() recreates them idempotently.
    with service.db() as conn:
        conn.execute("DROP TABLE system_prompt_entries")
        conn.execute("DROP TABLE filler_entries")
        conn.execute("DROP TABLE pref_entries")
    service.init_db()
    service.init_db()
    h2 = bearer(auth("newcol2@example.com").json()["token"])
    body = _push(h2, system_prompts=[_sp("correction", "2026-11-22T10:00:00Z", "ok")],
                 fillers=[_fl("блин", "2026-11-22T10:00:00Z")],
                 prefs=[_pf("normalize_numbers", "true", "2026-11-22T10:00:00Z")])
    assert len(body["system_prompts"]) == 1 and len(body["fillers"]) == 1 and len(body["prefs"]) == 1


def test_speech_model_one_learning_device():
    h = bearer(auth("speech@example.com").json()["token"])
    other = bearer(auth("speech-other@example.com").json()["token"])
    url = "/v1/speech-model"
    assert client.get(url).status_code == 401
    assert client.get(url, headers=h).json() == {"learner": None, "model": None}
    assert client.get(url + "/file", headers=h).status_code == 404

    data = os.urandom(50_000)
    digest = hashlib.sha256(data).hexdigest()

    def upload(device, sha=digest, body=data, headers=h):
        return client.put(url + "/file", headers=headers, content=body,
                          params={"device": device, "base": "322c3b29", "sha256": sha})

    assert upload("strong").status_code == 409  # nobody has claimed the role
    r = client.put(url + "/learner", headers=h, json={"device": "strong", "name": "Mac Pro"})
    assert r.json() == {"learner": {"device": "strong", "name": "Mac Pro"}, "model": None}
    assert upload("strong", sha="0" * 64).status_code == 422
    assert upload("strong", body=b"").status_code == 422
    assert client.get(url, headers=h).json()["model"] is None
    r = upload("strong")
    assert r.status_code == 200
    model = r.json()["model"]
    assert (model["sha256"], model["size"], model["base"]) == (digest, 50_000, "322c3b29")
    assert client.get(url + "/file", headers=h).content == data
    assert upload("laptop").status_code == 409

    # Another account sees nothing of it.
    assert client.get(url, headers=other).json() == {"learner": None, "model": None}
    assert client.get(url + "/file", headers=other).status_code == 404

    # The role moves; the model stays until the new device has its own.
    r = client.put(url + "/learner", headers=h, json={"device": "laptop", "name": "Laptop"})
    assert r.json()["learner"]["device"] == "laptop" and r.json()["model"]["sha256"] == digest
    assert upload("strong").status_code == 409
    assert client.delete(url, headers=h, params={"device": "strong"}).status_code == 409
    assert client.delete(url, headers=h, params={"device": "laptop"}).status_code == 204
    assert client.get(url, headers=h).json() == {"learner": None, "model": None}


def test_speech_model_size_limit(monkeypatch):
    h = bearer(auth("speech-big@example.com").json()["token"])
    client.put("/v1/speech-model/learner", headers=h, json={"device": "d"})
    monkeypatch.setattr(service, "MAX_SPEECH_MODEL_BYTES", 10)
    r = client.put("/v1/speech-model/file", headers=h, content=b"x" * 11,
                   params={"device": "d", "base": "r", "sha256": hashlib.sha256(b"x" * 11).hexdigest()})
    assert r.status_code == 413


def test_speech_model_leaves_the_vocabulary_alone():
    h = bearer(auth("speech-rev@example.com").json()["token"])
    client.put("/v1/speech-model/learner", headers=h, json={"device": "d"})
    assert client.get("/v1/vocabulary?since=0", headers=h).json()["revision"] == 0
