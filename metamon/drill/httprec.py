#!/usr/bin/env python3
"""Tiny loopback HTTP receiver for the metamon drill (stdlib only).

  httprec.py ntfy PORT OUTFILE   fake ntfy: every POST is appended to OUTFILE as one JSON line
                                 {"ts", "path", "title", "priority", "body"}; answers 200
  httprec.py sink PORT           stand-in for the alertpath sink: answers 200 to every POST, records nothing

It only ever runs inside the drill's throwaway --network none namespace, so it can't reach or be reached from
outside the namespace.
"""

import json
import sys
import time
from http.server import BaseHTTPRequestHandler, HTTPServer


def main():
    mode, port = sys.argv[1], int(sys.argv[2])
    out = sys.argv[3] if mode == "ntfy" else None

    class H(BaseHTTPRequestHandler):
        def do_POST(self):
            n = int(self.headers.get("Content-Length", 0))
            body = self.rfile.read(n).decode("utf-8", "replace")
            if out:
                rec = {
                    "ts": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                    "path": self.path,
                    "title": self.headers.get("Title", ""),
                    "priority": self.headers.get("Priority", ""),
                    "body": body,
                }
                with open(out, "a", encoding="utf-8") as fh:
                    fh.write(json.dumps(rec) + "\n")
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"{}")

        def log_message(self, fmt, *args):
            print(f"{mode} {fmt % args}", flush=True)

    HTTPServer(("127.0.0.1", port), H).serve_forever()


if __name__ == "__main__":
    main()
