import hashlib, http.client, json, os, ssl, subprocess, tempfile, threading, time, unittest, urllib.error, urllib.request
from pesty_sync import make_lan_server, make_server

A, B = "A" * 8 + "-AAAA-AAAA-AAAA-" + "A" * 12, "B" * 8 + "-BBBB-BBBB-BBBB-" + "B" * 12


class SyncTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.server = make_server(os.path.join(self.dir.name, "db"), hashlib.sha256(b"secret").hexdigest(), 0)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.dir.cleanup()

    def call(self, method, path, body=None, token="secret"):
        url = f"http://127.0.0.1:{self.server.server_port}{path}"
        request = urllib.request.Request(url, body, {"Authorization": f"Bearer {token}"}, method=method)
        try:
            with urllib.request.urlopen(request, timeout=10) as response:
                data = response.read()
                return json.loads(data) if "json" in response.headers["Content-Type"] else data
        except urllib.error.HTTPError as error:
            return error.code

    def test_round_trip_and_tombstone(self):
        self.call("PUT", f"/r/{A}", b"one")
        big = b"x" * 100_000
        self.call("PUT", f"/r/{B}", big)
        page = self.call("GET", "/changes?since=0")
        self.assertEqual([(i["id"], i["seq"], i["blob"]) for i in page["items"]], [(A, 1, "b25l"), (B, 2, None)])
        self.assertEqual(self.call("GET", f"/r/{B}"), big)
        self.call("DELETE", f"/r/{A}")
        page = self.call("GET", "/changes?since=2")
        self.assertEqual([(i["id"], i["size"]) for i in page["items"]], [(A, None)])
        self.assertEqual(self.call("GET", f"/r/{A}"), 404)

    def test_waiting_client_is_woken(self):
        threading.Timer(0.3, self.call, ("PUT", f"/r/{A}", b"new")).start()
        start = time.monotonic()
        self.assertEqual(len(self.call("GET", "/changes?since=0&wait=8")["items"]), 1)
        self.assertLess(time.monotonic() - start, 4)

    def test_refusals(self):
        self.assertEqual(self.call("GET", "/changes?since=0", token="wrong"), 401)
        self.assertEqual(self.call("PUT", "/r/../../etc", b"x"), 404)
        self.assertEqual(self.call("PUT", f"/r/{A}", b""), 413)
        self.assertEqual(self.call("GET", "/changes?since=x"), 400)
        self.assertEqual(self.call("GET", f"/changes?since={1 << 63}"), 400)

    def test_lan_server_shows_its_certificate(self):
        cert, key = os.path.join(self.dir.name, "cert"), os.path.join(self.dir.name, "key")
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=sync.example", "-addext",
                        "subjectAltName=DNS:sync.example", "-keyout", key, "-out", cert], check=True, capture_output=True)
        lan = make_lan_server(self.server, cert, key, ("127.0.0.1", 0))
        threading.Thread(target=lan.serve_forever, daemon=True).start()
        self.addCleanup(lan.server_close)
        self.addCleanup(lan.shutdown)
        self.call("PUT", f"/r/{A}", b"one")
        trusted = ssl.create_default_context(cafile=cert)

        def status(name, token):
            connection = http.client.HTTPSConnection("127.0.0.1", lan.server_port, timeout=5)
            raw = connection._create_connection(("127.0.0.1", lan.server_port), 5)
            with trusted.wrap_socket(raw, server_hostname=name) as connection.sock:
                connection.request("GET", f"/r/{A}", headers={"Authorization": f"Bearer {token}"})
                return connection.getresponse().status

        self.assertEqual(status("sync.example", "secret"), 200)
        self.assertEqual(status("sync.example", "wrong"), 401)
        with self.assertRaises(ssl.SSLCertVerificationError):
            status("other.example", "secret")


if __name__ == "__main__":
    unittest.main()
