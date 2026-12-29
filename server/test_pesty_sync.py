import hashlib, json, os, tempfile, threading, time, unittest, urllib.error, urllib.request
from pesty_sync import make_server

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


if __name__ == "__main__":
    unittest.main()
