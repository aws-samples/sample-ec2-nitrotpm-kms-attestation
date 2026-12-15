#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""Client example (Python stdlib): read secret <name> from keyd, print only sha256 + length.
Must run inside an app-<app>.service unit (keyd refuses other callers). Usage: client.py [name] (default $SECRET/$APP)"""
import hashlib, http.client, json, os, socket, sys


class UnixHTTPConnection(http.client.HTTPConnection):
    def __init__(self, path, timeout=60):
        super().__init__("localhost", timeout=timeout)
        self._path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self._path)


def main(argv):
    name = argv[1] if len(argv) > 1 else (os.environ.get("SECRET") or os.environ.get("APP"))
    if not name:
        print("usage: client.py <secret-name> (or set SECRET / APP)", file=sys.stderr)
        return 2
    c = UnixHTTPConnection(os.environ.get("KEYD_SOCKET", "/run/keyd/sock/keyd.sock"))
    c.request("GET", f"/v1/secrets/{name}")
    r = c.getresponse()
    body = r.read()
    c.close()
    if r.status == 200:
        print(json.dumps({"secret": name, "status": 200, "sha256": hashlib.sha256(body).hexdigest(), "len": len(body)}))
        return 0
    try:
        err = json.loads(body)
    except ValueError:
        err = {"reason": "unparsable-error-body", "detail": f"{len(body)} bytes"}
    print(json.dumps({"secret": name, "status": r.status, "error": err}))
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
