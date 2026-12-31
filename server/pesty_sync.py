#!/usr/bin/env python3
"""Pesty sync server. Stores encrypted records it cannot read.

A record is an id, a sequence number and an opaque blob; the key never leaves
the devices. Listens on localhost only: put `tailscale serve` in front of it.
With PESTY_TLS_CERT and PESTY_TLS_KEY it also serves HTTPS to the local network
on port 8443 (see setup_lan.sh).

    PUT    /r/<id>                   store a blob
    GET    /r/<id>                   read it
    DELETE /r/<id>                   leave a tombstone
    GET    /changes?since=N[&wait=S] records changed after N, oldest first
"""
import base64, hashlib, hmac, json, os, re, secrets, sqlite3, ssl, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

MAX_BLOB = 32 << 20
INLINE = 64 << 10
PAGE = 200
ID = re.compile(r"^/r/([0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12})$")


class Store:
    def __init__(self, path):
        self.changed = threading.Condition(threading.RLock())
        self.db = sqlite3.connect(path, check_same_thread=False, isolation_level=None)
        self.db.executescript("""
            PRAGMA journal_mode=WAL; PRAGMA secure_delete=ON;
            CREATE TABLE IF NOT EXISTS records(id TEXT PRIMARY KEY, seq INTEGER NOT NULL, blob BLOB);
            CREATE INDEX IF NOT EXISTS by_seq ON records(seq);
            CREATE TABLE IF NOT EXISTS meta(epoch TEXT NOT NULL, seq INTEGER NOT NULL);
        """)
        if not self.db.execute("SELECT 1 FROM meta").fetchone():
            self.db.execute("INSERT INTO meta VALUES(?, 0)", (secrets.token_hex(8),))
        # A new epoch tells clients their sequence numbers mean nothing here.
        self.epoch = self.db.execute("SELECT epoch FROM meta").fetchone()[0]

    def write(self, rid, blob):
        with self.changed:
            self.db.execute("BEGIN IMMEDIATE")
            try:
                self.db.execute("UPDATE meta SET seq = seq + 1")
                seq = self.db.execute("SELECT seq FROM meta").fetchone()[0]
                self.db.execute("REPLACE INTO records VALUES(?,?,?)", (rid, seq, blob))
                self.db.execute("COMMIT")
            except BaseException:
                if self.db.in_transaction:
                    self.db.execute("ROLLBACK")
                raise
            self.changed.notify_all()
            return seq

    def read(self, rid):
        with self.changed:
            row = self.db.execute("SELECT blob FROM records WHERE id=?", (rid,)).fetchone()
            return row and row[0]

    def changes(self, since, wait):
        deadline = time.monotonic() + wait
        with self.changed:
            while True:
                rows = self.db.execute(
                    "SELECT id, seq, length(blob), CASE WHEN length(blob) <= ? THEN blob END"
                    " FROM records WHERE seq > ? ORDER BY seq LIMIT ?", (INLINE, since, PAGE)).fetchall()
                left = deadline - time.monotonic()
                if rows or left <= 0:
                    break
                self.changed.wait(left)
        items = [{"id": i, "seq": s, "size": n, "blob": b and base64.b64encode(b).decode()} for i, s, n, b in rows]
        return {"epoch": self.epoch, "seq": rows[-1][1] if rows else since, "more": len(rows) == PAGE, "items": items}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    timeout = 90
    store = None
    token_hash = ""

    def reply(self, code, body=b"", kind="application/octet-stream"):
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def json(self, value):
        self.reply(200, json.dumps(value).encode(), "application/json")

    def refuse(self, code):
        # The request body may be unread, so the connection cannot be reused.
        self.close_connection = True
        self.reply(code)

    def handle_request(self):
        url = urlsplit(self.path)
        if url.path == "/health":
            return self.reply(200, b"ok", "text/plain")
        token = self.headers.get("Authorization", "").removeprefix("Bearer ")
        if not hmac.compare_digest(hashlib.sha256(token.encode()).hexdigest(), self.token_hash):
            return self.refuse(401)
        try:
            query = {k: int(v[0]) for k, v in parse_qs(url.query).items()}
        except ValueError:
            return self.refuse(400)
        if not 0 <= query.get("since", 0) < 1 << 63:
            return self.refuse(400)
        if url.path == "/changes" and self.command == "GET":
            return self.json(self.store.changes(query.get("since", 0), min(max(query.get("wait", 0), 0), 50)))
        match = ID.match(url.path)
        if not match:
            return self.refuse(404)
        rid = match[1]
        if self.command == "GET":
            blob = self.store.read(rid)
            return self.reply(200, blob) if blob else self.reply(404)
        if self.command == "DELETE":
            return self.json({"seq": self.store.write(rid, None)})
        length = self.headers.get("Content-Length", "")
        if not (length.isascii() and length.isdigit()) or not 0 < int(length) <= MAX_BLOB:
            return self.refuse(413)
        body = self.rfile.read(int(length))
        if len(body) != int(length):
            return self.refuse(400)
        self.json({"seq": self.store.write(rid, body)})

    do_GET = do_PUT = do_DELETE = handle_request

    def log_message(self, *args):
        pass


def make_server(path, token_hash, port):
    handler = type("PestyHandler", (Handler,), {"store": Store(path), "token_hash": token_hash})
    server = ThreadingHTTPServer(("127.0.0.1", port), handler)
    server.daemon_threads = True
    return server


def make_lan_server(server, cert, key, address=("0.0.0.0", 8443)):
    """The same records over HTTPS, for devices on the local network."""
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    lan = ThreadingHTTPServer(address, server.RequestHandlerClass)
    lan.daemon_threads = True
    # The handshake waits for the handler's thread, or a silent client would block all others.
    lan.socket = context.wrap_socket(lan.socket, server_side=True, do_handshake_on_connect=False)
    return lan


if __name__ == "__main__":
    server = make_server(os.environ["PESTY_DB"], os.environ["PESTY_TOKEN_SHA256"], int(os.environ.get("PORT", "8787")))
    if "PESTY_TLS_CERT" in os.environ:
        lan = make_lan_server(server, os.environ["PESTY_TLS_CERT"], os.environ["PESTY_TLS_KEY"])
        threading.Thread(target=lan.serve_forever, daemon=True).start()
    server.serve_forever()
