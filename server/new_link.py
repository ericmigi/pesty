#!/usr/bin/env python3
"""Creates a sync key. Usage: new_link.py https://<host> <file for the pairing link>

Prints the token hash the server needs (PESTY_TOKEN_SHA256). The pairing link
holds the key that decrypts everything, so it goes to a private file."""
import base64, hashlib, hmac, os, secrets, sys
from urllib.parse import urlencode

url, path = sys.argv[1:]
key = secrets.token_bytes(32)
token = hmac.new(key, b"pesty-sync-auth", hashlib.sha256).hexdigest()
link = "pesty://pair?" + urlencode({"url": url, "key": base64.urlsafe_b64encode(key).decode().rstrip("=")})
with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f:
    f.write(link)
print(hashlib.sha256(token.encode()).hexdigest())
