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


if __name__ == "__main__":
  unittest.main()
