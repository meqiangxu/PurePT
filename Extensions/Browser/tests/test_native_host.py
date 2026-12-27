import base64
import hashlib
import http.server
import io
import json
import os
import stat
import struct
import sys
import tempfile
import threading
import unittest
from pathlib import Path

NATIVE_HOST_DIR = Path(__file__).resolve().parent.parent / "native-host"
sys.path.insert(0, str(NATIVE_HOST_DIR))

import purept_native_host as host  # noqa: E402


def encode_bencode_bytes(text: str) -> bytes:
  raw = text.encode("utf-8")
  return f"{len(raw)}:".encode("ascii") + raw


def make_torrent_bytes() -> tuple[bytes, str]:
  info = (
    b"d"
    + encode_bencode_bytes("length")
    + b"i1024e"
    + encode_bencode_bytes("name")
    + encode_bencode_bytes("demo.iso")
    + encode_bencode_bytes("piece length")
    + b"i16384e"
    + encode_bencode_bytes("pieces")
    + encode_bencode_bytes("01234567890123456789")
    + b"e"
  )
  root = b"d" + encode_bencode_bytes("info") + info + b"e"
  return root, hashlib.sha1(info).hexdigest()


class NativeHostTests(unittest.TestCase):
  def test_framed_io_roundtrip_and_oversized_rejection(self) -> None:
    buf = io.BytesIO()
    host.write_message(buf, {"action": "ping"})
    buf.seek(0)
    self.assertEqual(host.read_message(buf), {"action": "ping"})

    bad = io.BytesIO(struct.pack("<I", host.MAX_MESSAGE_BYTES + 1))
    with self.assertRaises(ValueError):
      host.read_message(bad)

  def test_ping_and_open_purept_url_validation(self) -> None:
    ping_res = host.handle_request({"action": "ping"})
    self.assertTrue(ping_res["ok"])
    self.assertEqual(ping_res["protocolVersion"], 1)

    invoked = []
    res = host.handle_request(
      {"action": "open_purept_url", "url": "purept://add?url=magnet%3A%3Fxt%3Durn%3Abtih%3A0123"},
      open_runner=lambda args: invoked.append(args) or 0,
    )
    self.assertTrue(res["ok"])
    self.assertEqual(invoked[0][0], "/usr/bin/open")

    with self.assertRaises(ValueError):
      host.handle_request({"action": "open_purept_url", "url": "purept://add?url=file:///etc/passwd"})

  def test_handoff_torrent_creates_private_file_and_rejects_html(self) -> None:
    torrent_bytes, expected_hash = make_torrent_bytes()
    b64 = base64.b64encode(torrent_bytes).decode("ascii")
    invoked = []
    with tempfile.TemporaryDirectory() as tmp:
      res = host.handle_request(
        {
          "action": "handoff_torrent",
          "metainfoBase64": b64,
          "filename": "../../evil/test.torrent",
        },
        open_runner=lambda args: invoked.append(args) or 0,
        base_tmp=tmp,
      )
      self.assertTrue(res["ok"])
      self.assertEqual(res["infoHash"], expected_hash)
      self.assertEqual(invoked[0][:3], ["/usr/bin/open", "-b", "com.purept.app"])
      staged_file = Path(invoked[0][3])
      self.assertTrue(staged_file.exists())
      self.assertEqual(stat.S_IMODE(staged_file.parent.stat().st_mode), 0o700)
      self.assertEqual(stat.S_IMODE(staged_file.stat().st_mode), 0o600)

    html_b64 = base64.b64encode(b"<!DOCTYPE html><html>Login</html>").decode("ascii")
    with self.assertRaises(ValueError):
      host.handle_request({"action": "handoff_torrent", "metainfoBase64": html_b64})

  def test_check_duplicates_409_handshake_and_loopback_enforcement(self) -> None:
    target_hash = "0123456789abcdef0123456789abcdef01234567"

    class MockRpcHandler(http.server.BaseHTTPRequestHandler):
      call_count = 0
      seen_bodies: list[dict[str, object]] = []

      def log_message(self, format: str, *args: object) -> None:
        return

      def do_POST(self) -> None:
        MockRpcHandler.call_count += 1
        length = int(self.headers.get("Content-Length", "0"))
        raw_req = self.rfile.read(length) if length > 0 else b"{}"
        MockRpcHandler.seen_bodies.append(json.loads(raw_req.decode("utf-8")))
        if self.headers.get("X-Transmission-Session-Id") != "sid-1":
          self.send_response(409)
          self.send_header("X-Transmission-Session-Id", "sid-1")
          self.send_header("Content-Length", "0")
          self.end_headers()
          return
        body = json.dumps(
          {
            "result": "success",
            "arguments": {"torrents": [{"hashString": target_hash, "status": 6, "percentDone": 1.0}]},
          }
        ).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    server = http.server.HTTPServer(("127.0.0.1", 0), MockRpcHandler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
      host.clear_session_id_cache()
      with tempfile.TemporaryDirectory() as tmp:
        cfg_path = Path(tmp) / "companion-host.json"
        cfg_path.write_text(
          json.dumps({"rpcUrl": f"http://127.0.0.1:{server.server_port}/transmission/rpc"}),
          encoding="utf-8",
        )
        res = host.handle_request(
          {"action": "check_duplicates", "hashes": [target_hash]},
          rpc_config_path=cfg_path,
        )
        self.assertTrue(res["ok"])
        self.assertIn(target_hash, res["matches"])
        self.assertEqual(MockRpcHandler.seen_bodies[0]["arguments"]["ids"], [target_hash])

        # Second call reuses cached session ID without hitting 409
        res2 = host.handle_request(
          {"action": "check_duplicates", "hashes": [target_hash]},
          rpc_config_path=cfg_path,
        )
        self.assertTrue(res2["ok"])
        self.assertEqual(MockRpcHandler.call_count, 3)

        cfg_path.write_text(
          json.dumps({"rpcUrl": "https://remote.example.com:9091/transmission/rpc"}),
          encoding="utf-8",
        )
        bad_res = host.handle_request(
          {"action": "check_duplicates", "hashes": [target_hash]},
          rpc_config_path=cfg_path,
        )
        self.assertFalse(bad_res["ok"])
        self.assertEqual(bad_res["errorCode"], "invalid_config")
    finally:
      server.shutdown()
      server.server_close()

  def test_validate_purept_url_case_insensitive_and_percent_decoded_controls(self) -> None:
    valid_upper = (
      "purept://add?URL=https%3A%2F%2Ftracker.example.org%2F1.torrent&DIR=%2FVolumes%2FMedia"
    )
    self.assertEqual(host.validate_purept_url(valid_upper), valid_upper)

    with self.assertRaises(ValueError):
      host.validate_purept_url("purept://add?url=https%3A%2F%2F")

    with self.assertRaises(ValueError):
      host.validate_purept_url("purept://add?URL=https%3A%2F%2Fa.test%2F1.torrent&DIR=..%2Fetc")

    with self.assertRaises(ValueError):
      host.validate_purept_url("purept://add?url=https%3A%2F%2Fa.test%2F1.torrent&labels=bad%0a")

    with self.assertRaises(ValueError):
      host.validate_purept_url("purept://add?url=https%3A%2F%2Fa.test%2F1.torrent%00")

  def test_validate_purept_url_does_not_leak_userinfo(self) -> None:
    with self.assertRaises(ValueError) as ctx:
      host.validate_purept_url("purept://user:topsecret@evil.example/foo")
    self.assertNotIn("topsecret", str(ctx.exception))
    self.assertNotIn("user:", str(ctx.exception))
    self.assertNotIn("evil.example", str(ctx.exception))

    with self.assertRaises(ValueError) as ctx:
      host.validate_purept_url(
        "purept://user:topsecret@add?url=https%3A%2F%2Fa.test%2F1.torrent"
      )
    self.assertNotIn("topsecret", str(ctx.exception))
    self.assertNotIn("user:", str(ctx.exception))

  def test_validate_purept_url_empty_host_path_actions_and_controls(self) -> None:
    valid_path_add = (
      "purept:///add?url=https%3A%2F%2Ftracker.example.org%2F1.torrent&dir=%2FVolumes%2FMedia"
    )
    self.assertEqual(host.validate_purept_url(valid_path_add), valid_path_add)
    self.assertEqual(host.validate_purept_url("purept:///open"), "purept:///open")
    self.assertEqual(host.validate_purept_url("purept:/open"), "purept:/open")

    rejected = [
      "purept:///add?url=file:///etc/passwd&dir=../../etc",
      "purept:/add?url=javascript:alert(1)",
      "purept:add?url=file:///etc/passwd",
      "purept:///add/extra?url=file:///etc/passwd",
      "purept:///delete",
      "purept:/delete",
      "purept:///open;x",
      "purept:///add;x?url=https%3A%2F%2Fa.test%2F1.torrent",
      "purept://open?x=%0a",
      "purept:///%00add",
      "purept://open?x=%C2%85",
      "purept://open?x=%0A%FF",
    ]
    for bad in rejected:
      with self.subTest(url=bad):
        with self.assertRaises(ValueError):
          host.validate_purept_url(bad)

    invoked = []
    with self.assertRaises(ValueError):
      host.handle_request(
        {"action": "open_purept_url", "url": "purept:///add?url=file:///etc/passwd&dir=../../etc"},
        open_runner=lambda args: invoked.append(args) or 0,
      )
    self.assertEqual(invoked, [])

  def test_redactor_parity_vectors(self) -> None:
    import time
    import urllib.parse

    # 1. Malformed URLs do not raise or leak
    malformed = [
      ("https://tracker.org:99999/announce?passkey=secret123", ["secret123"]),
      ("http://[::1/announce?torrent_pass=ipv6secret", ["ipv6secret"]),
      (
        "https://user:pw@tracker.org:badport/0123456789abcdef/announce?torrent_pass=tp1",
        [":pw@", "0123456789abcdef", "tp1"],
      ),
      (
        "purept://:99999/add?url=https%3A%2F%2Ftracker.org%2Fannounce%3Fpasskey%3Dsec1",
        ["sec1"],
      ),
    ]
    for sample, secrets in malformed:
      as_url = host.redact_url(sample)
      as_text = host.redact_text(f"Error: {sample}")
      for secret in secrets:
        self.assertNotIn(secret, as_url)
        self.assertNotIn(secret, as_text)
      self.assertEqual(host.redact_text(as_text), as_text)

    # 2. Deeply nested purept:// and magnet: URLs stay bounded and fail closed at depth 8/9
    def wrap_purept(leaf: str, layers: int) -> str:
      cur = leaf
      for _ in range(layers):
        cur = f"purept://add?url={urllib.parse.quote(cur, safe='')}"
      return cur

    def wrap_magnet(leaf: str, layers: int) -> str:
      cur = leaf
      for _ in range(layers):
        cur = f"magnet:?tr={urllib.parse.quote(cur, safe='')}"
      return cur

    nested_vectors = [
      (wrap_purept("https://tracker.example.org/announce?passkey=leafsecret", 20), "leafsecret"),
      (
        wrap_purept("tracker.org/0123456789abcdef0123456789abcdef", 9),
        "0123456789abcdef0123456789abcdef",
      ),
      (wrap_purept("user:topsecret@tracker.org/announce", 9), "topsecret"),
      (
        wrap_purept("https%3A%2F%2Ftracker.org%2Fannounce%3Fpasskey%3Dleafsecret", 8),
        "leafsecret",
      ),
      (
        wrap_magnet("tracker.org/0123456789abcdef0123456789abcdef", 9),
        "0123456789abcdef0123456789abcdef",
      ),
      (wrap_magnet("https://tracker.example.org/announce?passkey=leafsecret", 9), "leafsecret"),
    ]
    for sample, secret in nested_vectors:
      out = host.redact_url(sample)
      self.assertNotIn(secret, out, f"Leaked {secret} in {out}")
      self.assertIn("REDACTED", out)

    nested_urn = host.redact_url(wrap_magnet("urn:sha1:ABC123DEF456", 9))
    for _ in range(10):
      nested_urn = urllib.parse.unquote(nested_urn)
    self.assertIn("urn:sha1:ABC123DEF456", nested_urn)
    self.assertNotIn(
      "urnsec",
      host.redact_url(wrap_magnet("urn:evil:https%3A%2F%2Ftracker.org%3Fpasskey%3Durnsec", 9)),
    )

    # 3. Free-text keys, cookies, colon/space secrets, userinfo, and percent-encoded params
    vectors = [
      (
        "rsskey=abc1234567890 dlkey=dk_1 passhash=ph_1 downhash=dh_1 sid=s_1 session_id=sid_1",
        ["abc1234567890", "dk_1", "ph_1", "dh_1", "s_1", "sid_1"],
      ),
      (
        "user_passkey=up_1 client-api_key=cak_1 pid=p_1 pk=pk_1 sig=sg_1 sign=sn_1",
        ["up_1", "cak_1", "p_1", "pk_1", "sg_1", "sn_1"],
      ),
      ("Cookie:SID=mysecret12345", ["mysecret12345"]),
      ("Set-Cookie:QBT_SID_8080=mysecret12345", ["mysecret12345"]),
      ("Cookie: SID=mysecret12345; theme=dark", ["mysecret12345"]),
      ("Set-Cookie: QBT_SID_8080=mysecret12345; HttpOnly", ["mysecret12345"]),
      ('cookie="SID=mysecret12345; theme=dark"', ["mysecret12345"]),
      ("cookie=SID=mysecret12345; path=/", ["mysecret12345"]),
      ('{"Cookie":"SID=mysecret12345; path=/"}', ["mysecret12345"]),
      ("X-Transmission-Session-Id: tx_hdr_secret", ["tx_hdr_secret"]),
      ("Invalid passkey: 0123456789abcdef0123456789abcdef", ["0123456789abcdef0123456789abcdef"]),
      ("Invalid passkey 0123456789abcdef0123456789abcdef", ["0123456789abcdef0123456789abcdef"]),
      ("purept://user:topsecret@evil.example/foo", ["topsecret"]),
      ("query%3Frsskey%3Denc_rss_secret%26id%3D7", ["enc_rss_secret"]),
    ]
    for raw, secrets in vectors:
      out = host.redact_text(raw)
      for secret in secrets:
        self.assertNotIn(secret, out, f"Leaked {secret} in {out}")
      self.assertIn("REDACTED", out)
      self.assertEqual(host.redact_text(out), out)

    for benign in ["Invalid passkey provided", "Passkey: invalid", "Passkey not found"]:
      self.assertEqual(host.redact_text(benign), benign)

    # 4. Gazelle/MAM path passkeys, explicit labels, trailing whitespace, benign slugs
    self.assertEqual(
      host.redact_url("https://gazelle.example.org/myPassKey12345/announce"),
      "https://gazelle.example.org/REDACTED/announce",
    )
    self.assertEqual(
      host.redact_url("https://gazelle.example.org/abc12345/announce"),
      "https://gazelle.example.org/REDACTED/announce",
    )
    self.assertEqual(
      host.redact_url("https://tracker.example.org/passkey/short99/announce"),
      "https://tracker.example.org/passkey/REDACTED/announce",
    )
    self.assertEqual(
      host.redact_url("https://tracker.example.org/pid/12345/announce"),
      "https://tracker.example.org/pid/REDACTED/announce",
    )
    self.assertEqual(
      host.redact_url("tracker.org/0123456789abcdef0123456789abcdef "),
      "tracker.org/REDACTED",
    )
    benign_slug = "https://tracker.example.org/bittorrent-tracker-announce-v2/"
    self.assertEqual(host.redact_url(benign_slug), benign_slug)

    # 5. Magnet tr.N, xs, ws, as, mt parameters
    encoded_xs = urllib.parse.quote(
      "https://tracker.example.org/torrent.php?id=42&passkey=xs_secret_1", safe=""
    )
    encoded_mt = urllib.parse.quote(
      "https://tracker.example.org/manifest?downhash=dh_secret_1&rsskey=rss_secret_1", safe=""
    )
    magnet = (
      "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      f"&xs={encoded_xs}&mt={encoded_mt}"
      "&ws.0=https://cdn.example.org/passkey/ws_path_sec/file.torrent"
      "&as=https://cdn.example.org/dl?authkey=as_auth_sec"
      "&tr.0=https://gazelle.example.org/abc12345/announce"
      "&xs.2=urn:sha1:ABC123DEF456"
    )
    redacted_magnet = host.redact_url(magnet)
    for secret in ["xs_secret_1", "dh_secret_1", "rss_secret_1", "ws_path_sec", "as_auth_sec", "abc12345"]:
      self.assertNotIn(secret, redacted_magnet)
    self.assertIn("xt=urn:btih:0123456789abcdef0123456789abcdef01234567", redacted_magnet)
    self.assertIn("xs.2=urn:sha1:ABC123DEF456", redacted_magnet)

    # 6. Malformed percent-encoding and ReDoS safety
    bad_pct = "purept://add?url=https%3A%2F%2Ftracker.org%2Fannounce%FF%3Fpasskey%3DSECRET2%2"
    self.assertNotIn("SECRET2", host.redact_url(bad_pct))
    backslashes = "\\" * 40
    start = time.monotonic()
    for sample in [
      f'{{"passkey":"{backslashes}',
      f'passkey: "{backslashes}',
      f'passkey "{backslashes}',
      f'passkey="{backslashes}',
    ]:
      self.assertIsInstance(host.redact_text(sample), str)
    self.assertLess(time.monotonic() - start, 0.25)

  def test_sanitize_filename_and_handoff_utf8_name_max(self) -> None:
    cjk = host.sanitize_filename(f"{'中' * 90}.torrent")
    self.assertEqual(cjk, f"{'中' * 64}.torrent")
    self.assertLessEqual(len(cjk.encode("utf-8")), host.MAX_FILENAME_UTF8_BYTES)
    self.assertLessEqual(len(f"deadbeef-{cjk}".encode("utf-8")), 255)

    cjk_offset = host.sanitize_filename(f"a{'中' * 90}.torrent")
    self.assertEqual(cjk_offset, f"a{'中' * 63}.torrent")
    self.assertEqual(len(cjk_offset.encode("utf-8")), 198)

    emoji_exact = host.sanitize_filename(f"{'😀' * 50}.torrent")
    self.assertEqual(emoji_exact, f"{'😀' * 48}.torrent")
    self.assertEqual(len(emoji_exact.encode("utf-8")), 200)

    emoji_boundary = host.sanitize_filename(f"a{'😀' * 50}.torrent")
    self.assertEqual(emoji_boundary, f"a{'😀' * 47}.torrent")
    self.assertEqual(len(emoji_boundary.encode("utf-8")), 197)

    ascii_long = host.sanitize_filename(f"{'a' * 300}.torrent")
    self.assertEqual(ascii_long, f"{'a' * 192}.torrent")
    self.assertEqual(len(ascii_long.encode("utf-8")), 200)

    self.assertEqual(host.sanitize_filename("ok\ud800bad.torrent"), "okbad.torrent")
    self.assertEqual(host.sanitize_filename("\ud800"), "download.torrent")
    self.assertEqual(host.sanitize_filename(".\x00.\x1f.\x7f"), "download.torrent")
    self.assertEqual(host.sanitize_filename("a...b\n\tc....torrent"), "a.bc.torrent")

    for ch, count, expected_count in [
      ("한", 95, 64),
      ("が", 95, 64),
      ("\u01d8", 96, 79),
      ("\u03b0", 96, 79),
      ("\u1f82", 64, 59),
      ("\U0001d160", 48, 39),
    ]:
      out = host.sanitize_filename(f"{ch * count}.torrent")
      self.assertEqual(out, f"{ch * expected_count}.torrent")
      self.assertLessEqual(len(out.encode("utf-8")), host.MAX_FILENAME_UTF8_BYTES)
      self.assertLessEqual(host._nfd_utf16_len(f"deadbeef-{out}"), 255)

    torrent_bytes, expected_hash = make_torrent_bytes()
    b64 = base64.b64encode(torrent_bytes).decode("ascii")
    with tempfile.TemporaryDirectory() as tmp:
      for raw_name in [
        "中" * 95 + ".torrent",
        "a" + "😀" * 60 + ".torrent",
        "z" * 300 + ".torrent",
        "한" * 95 + ".torrent",
        "が" * 95 + ".torrent",
        "\u01d8" * 96 + ".torrent",
        "\u03b0" * 96 + ".torrent",
        "\u1f82" * 64 + ".torrent",
        "\U0001d160" * 48 + ".torrent",
      ]:
        invoked: list[list[str]] = []
        res = host.handle_request(
          {
            "action": "handoff_torrent",
            "metainfoBase64": b64,
            "filename": raw_name,
          },
          open_runner=lambda args, out=invoked: out.append(args) or 0,
          base_tmp=tmp,
        )
        self.assertTrue(res["ok"])
        self.assertEqual(res["infoHash"], expected_hash)
        staged = Path(invoked[0][3])
        self.assertTrue(staged.exists())
        self.assertTrue(staged.name.endswith(".torrent"))
        self.assertLessEqual(len(staged.name.encode("utf-8")), 255)
        self.assertLessEqual(host._nfd_utf16_len(staged.name), 255)


if __name__ == "__main__":
  unittest.main()
