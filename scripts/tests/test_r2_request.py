"""A failed R2 request names the cause from the response body and never shows the credentials."""

from __future__ import annotations

from pathlib import Path
import os
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "r2_request.py"
ACCESS_KEY = "a" * 32

# Replaces the TLS connection with a socket that records the request and answers with one HTTP response.
HARNESS = r'''
import http.client, io, os, runpy, sys
response = open(os.environ["FAKE_RESPONSE"], "rb").read()
class Socket:
    def sendall(self, data): pass
    def makefile(self, *arguments, **options): return io.BytesIO(response)
    def close(self): pass
def connect(self): self.sock = Socket()
http.client.HTTPSConnection.connect = connect
script = sys.argv[1]
sys.argv = sys.argv[1:]
runpy.run_path(script, run_name="__main__")
'''


class R2RequestTests(unittest.TestCase):
    def test_a_rejected_put_prints_the_start_of_the_body_without_credentials(self) -> None:
        body = (
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?><Error><Code>InvalidArgument</Code>"
            f"<Message>Credential {ACCESS_KEY} is not valid</Message></Error>"
        ).ljust(600, " ") + "TAIL-AFTER-400-BYTES"
        with tempfile.TemporaryDirectory() as directory:
            temp = Path(directory)
            (temp / "object.json").write_text("{}", encoding="utf-8")
            (temp / "response").write_bytes(
                b"HTTP/1.1 400 Bad Request\r\nContent-Type: application/xml\r\n"
                + f"Content-Length: {len(body)}\r\n\r\n".encode()
                + body.encode()
            )
            environment = {
                "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                "FAKE_RESPONSE": str(temp / "response"),
                "R2_ENDPOINT": "https://account.r2.example.invalid",
                "R2_ACCESS_KEY_ID": ACCESS_KEY,
                "R2_SECRET_ACCESS_KEY": "b" * 64,
            }
            result = subprocess.run(
                [sys.executable, "-I", "-c", HARNESS, str(SCRIPT), "PUT", "models-bucket", "catalog-history/x/catalog-v1.json", str(temp / "object.json"), "1", "0"],
                env=environment,
                capture_output=True,
                text=True,
                check=False,
            )
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("R2 PUT catalog-history/x/catalog-v1.json returned HTTP 400", result.stderr)
        self.assertIn("<Code>InvalidArgument</Code>", result.stderr)
        self.assertNotIn("TAIL-AFTER-400-BYTES", result.stderr)
        for secret in (ACCESS_KEY, "b" * 64, "Signature=", "Credential="):
            self.assertNotIn(secret, result.stderr)


if __name__ == "__main__":
    unittest.main()
