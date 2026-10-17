#!/usr/bin/env python3
"""A tiny HTTP object store, for the http:// backend's tests.

The Zig side needs a real server to talk to — std.http.Client has no seam to
intercept, so the only way to cover the request path is over the wire. Running
that server here rather than in src/ keeps an HTTP server implementation out of a
storage library that has no business containing one.

Standard library only, so there is nothing to install. It binds an ephemeral port
— a fixed one would collide with whatever a developer already has running — and
writes it to the path given as the first argument. That file is a handoff to the
Makefile, which owns it and reads the port straight back out; the tests themselves
receive it as ZIGSTORAGE_HTTP_FIXTURE_PORT, so nothing is left in the tree and no
test depends on a working directory.

Behaviour is driven by the request path:

  /store/<key>        a real object: GET, HEAD, PUT, DELETE, Range, Content-Range
  /control/status/<n> answers <n> with an empty body, for the error mapping
  /control/ignore     answers 200 with the whole body however the range was asked
  /control/stall/<ms> waits <ms> milliseconds, then answers 200
  /control/hops/<n>   redirects <n> more times, then answers 200 with a body
  /control/oversize   answers any Range with a 206 longer than the range asked for
  /control/elsewhere  redirects to an address outside http and https
  /control/corrupt    answers 200 claiming gzip, with a body that is not
  /control/gzip       answers 200 with a fixed body, gzip-compressed whenever the
                      request's Accept-Encoding allows it, as a CDN would
  /control/chunked    answers 200 with a fixed body sent chunked, so no length
  /control/log        a JSON array of what the server has been asked, most recent
                      last; this is what lets a test assert on the headers that
                      were *sent* rather than only on what came back
  /control/reset      empties both the store and the log
"""

# Annotations stay unevaluated, so the `X | None` spellings below work on the
# system Python that ships with macOS (3.9) as well as anything newer.
from __future__ import annotations

import gzip
import json
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# Objects the fixture is holding, keyed by the path under /store/.
STORE: dict[str, bytes] = {}

# Content types recorded by the PUT that stored each object.
TYPES: dict[str, str] = {}

# Every request the fixture has served, for the tests to assert against.
LOG: list[dict[str, object]] = []

# Guards STORE, TYPES, and LOG: ThreadingHTTPServer serves each request on its own
# thread, and the client under test may well have several in flight.
LOCK = threading.Lock()

# A fixed instant, so a test asserting on Last-Modified has something to compare
# against. Sun, 06 Nov 1994 08:49:37 GMT — the example RFC 9110 itself uses.
FIXED_LAST_MODIFIED = "Sun, 06 Nov 1994 08:49:37 GMT"
FIXED_ETAG = '"abc123"'


def parse_range(value: str, size: int) -> tuple[int, int] | None:
    """Read a `bytes=start-end` request header into a half-open span.

    Returns None when the header is malformed or starts past the end, which is
    what the caller turns into a 416.
    """
    if not value.startswith("bytes="):
        return None
    span = value[len("bytes=") :]
    first, _, last = span.partition("-")
    try:
        start = int(first)
    except ValueError:
        return None
    if start >= size:
        return None
    stop = size if last == "" else min(int(last) + 1, size)
    return (start, stop)


def parse_content_range(value: str) -> int | None:
    """Read the start offset out of a `bytes <first>-<last>/*` write header.

    Only the start is needed: the body's own length says how far the write
    reaches, and the total is `*` because the client does not claim to know it.
    """
    if not value.startswith("bytes "):
        return None
    span = value[len("bytes ") :].split("/")[0]
    first, _, _last = span.partition("-")
    try:
        return int(first)
    except ValueError:
        return None


class Handler(BaseHTTPRequestHandler):
    """One request. Every verb funnels through the same dispatch below."""

    # HTTP/1.1 so the client may keep the connection alive; the fixture is
    # threaded, so a held connection never blocks another request.
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        """Silence the default stderr access log, which drowns the test output."""

    def record(self):
        """Note what arrived, so a test can assert on what was sent."""
        with LOCK:
            LOG.append(
                {
                    "method": self.command,
                    "path": self.path,
                    "range": self.headers.get("Range", ""),
                    "content_range": self.headers.get("Content-Range", ""),
                    "content_type": self.headers.get("Content-Type", ""),
                    "accept_encoding": self.headers.get("Accept-Encoding", ""),
                }
            )

    def body(self) -> bytes:
        """Read the request body, empty when there is none.

        Read in full even when the handler will ignore it, because leaving bytes
        unread wedges the connection for whatever the client sends next.
        """
        length = int(self.headers.get("Content-Length", "0") or "0")
        return self.rfile.read(length) if length else b""

    def answer(self, status: int, payload: bytes = b"", headers: dict | None = None):
        """Send a complete response, framed so the client can reuse the socket."""
        self.send_response(status)
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        # A HEAD response carries the headers of the GET but never the body.
        if self.command != "HEAD" and payload:
            self.wfile.write(payload)

    def accepts(self, coding: str) -> bool:
        """Whether the request's Accept-Encoding allows `coding`, per RFC 9110.

        A missing header allows anything. A coding named outright is decided by
        its own q-value, `q=0` meaning "never"; one not named falls back to `*`.
        """
        header = self.headers.get("Accept-Encoding")
        if header is None:
            return True
        weights: dict[str, float] = {}
        for part in header.split(","):
            name, _, params = part.strip().partition(";")
            weight = 1.0
            for param in params.split(";"):
                key, _, value = param.strip().partition("=")
                if key.strip().lower() == "q":
                    try:
                        weight = float(value)
                    except ValueError:
                        weight = 0.0
            if name.strip():
                weights[name.strip().lower()] = weight
        if coding in weights:
            return weights[coding] > 0
        return weights.get("*", 0) > 0

    def control(self, rest: str) -> bool:
        """Handle a /control/ path. Returns whether it was one.

        These paths exist so a test can ask for a behaviour a real object cannot
        be made to show on demand — a chosen status, a stalled reply, a server
        that ignores Range — without the fixture needing to know which test is
        running.
        """
        if rest == "log":
            with LOCK:
                payload = json.dumps(LOG).encode()
            self.answer(200, payload, {"Content-Type": "application/json"})
            return True
        if rest == "reset":
            with LOCK:
                STORE.clear()
                TYPES.clear()
                LOG.clear()
            self.answer(204)
            return True
        if rest == "ignore":
            # Deliberately answers 200 with everything even though a Range was
            # asked for, which a server is free to do — the client is what has to
            # honour the caller's range afterwards.
            self.answer(200, b"0123456789")
            return True
        if rest.startswith("status/"):
            self.answer(int(rest[len("status/") :]))
            return True
        if rest.startswith("hops/"):
            # Chains one redirect per hop so a test can sit either side of the
            # client's limit: the client is what decides how many to follow.
            remaining = int(rest[len("hops/") :])
            if remaining <= 0:
                self.answer(200, b"arrived")
            else:
                self.answer(302, b"", {"Location": f"/control/hops/{remaining - 1}"})
            return True
        if rest == "oversize":
            # A misbehaving server: a partial answer carrying more than was asked
            # for, which the client must never hand a caller who sized a buffer
            # by the request.
            payload = b"x" * 1024
            self.answer(206, payload, {"Content-Range": f"bytes 0-{len(payload) - 1}/{len(payload)}"})
            return True
        if rest == "corrupt":
            # Announced as gzip and not gzip at all, so a client can tell a body it
            # cannot decode from a connection that failed.
            self.answer(200, b"definitely not gzip", {"Content-Encoding": "gzip"})
            return True
        if rest == "elsewhere":
            self.answer(302, b"", {"Location": "ftp://example.invalid/asset"})
            return True
        if rest == "gzip":
            payload = b"as stored"
            if self.accepts("gzip"):
                self.answer(200, gzip.compress(payload), {"Content-Encoding": "gzip"})
            else:
                self.answer(200, payload)
            return True
        if rest == "chunked":
            # No Content-Length: the body is framed by its chunks alone, so the
            # client cannot know its size until the last one arrives.
            self.send_response(200)
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            if self.command != "HEAD":
                for piece in (b"in ", b"pieces"):
                    self.wfile.write(b"%x\r\n%s\r\n" % (len(piece), piece))
                self.wfile.write(b"0\r\n\r\n")
            return True
        if rest.startswith("stall/"):
            time.sleep(int(rest[len("stall/") :]) / 1000.0)
            self.answer(200, b"late")
            return True
        return False

    def store_key(self) -> str | None:
        """The key a /store/ path names, or None for any other path."""
        if self.path.startswith("/store/"):
            return self.path[len("/store/") :]
        return None

    def dispatch(self):
        """Route one request, recording it first.

        One entry point for every verb, so the recording cannot be forgotten on
        whichever path a new case happens to take.
        """
        self.record()

        if self.path.startswith("/control/"):
            if self.control(self.path[len("/control/") :]):
                return
            self.answer(404)
            return

        key = self.store_key()
        if key is None:
            self.answer(404)
            return

        if self.command in ("GET", "HEAD"):
            self.serve_read(key)
        elif self.command == "PUT":
            self.serve_write(key)
        elif self.command == "DELETE":
            self.serve_delete(key)
        else:
            self.answer(405)

    def serve_read(self, key: str):
        """GET or HEAD one object, honouring Range when it is asked for.

        Answers a range it cannot satisfy with 416 rather than an empty 200, so
        the client is the thing that decides what "past the end" means to a
        caller — which is the behaviour under test.
        """
        with LOCK:
            payload = STORE.get(key)
            content_type = TYPES.get(key, "application/octet-stream")
        if payload is None:
            self.answer(404)
            return

        headers = {
            "Content-Type": content_type,
            "ETag": FIXED_ETAG,
            "Last-Modified": FIXED_LAST_MODIFIED,
        }
        wanted = self.headers.get("Range")
        if not wanted:
            self.answer(200, payload, headers)
            return

        span = parse_range(wanted, len(payload))
        if span is None:
            headers["Content-Range"] = f"bytes */{len(payload)}"
            self.answer(416, b"", headers)
            return

        start, stop = span
        headers["Content-Range"] = f"bytes {start}-{stop - 1}/{len(payload)}"
        self.answer(206, payload[start:stop], headers)

    def serve_write(self, key: str):
        """PUT one object, whole or at an offset when Content-Range says so.

        Supporting the partial form is what makes the ranged writes testable at
        all: they depend on server support in the field, so a fixture that only
        replaced whole objects would leave that path uncovered.
        """
        payload = self.body()
        partial = self.headers.get("Content-Range")
        with LOCK:
            if partial:
                offset = parse_content_range(partial)
                if offset is None:
                    self.answer(416)
                    return
                existing = STORE.get(key, b"")
                if offset > len(existing):
                    existing = existing + b"\0" * (offset - len(existing))
                STORE[key] = existing[:offset] + payload + existing[offset + len(payload) :]
            else:
                STORE[key] = payload
                TYPES[key] = self.headers.get("Content-Type", "application/octet-stream")
        self.answer(201 if not partial else 204)

    def serve_delete(self, key: str):
        """DELETE one object, reporting a miss rather than succeeding quietly.

        Deleting something absent has to be distinguishable from deleting
        something present, because that distinction is what the client maps onto
        its own not-found error.
        """
        with LOCK:
            if key not in STORE:
                self.answer(404)
                return
            del STORE[key]
            TYPES.pop(key, None)
        self.answer(204)

    # Every verb the tests use funnels through one dispatch.
    do_GET = dispatch
    do_HEAD = dispatch
    do_PUT = dispatch
    do_DELETE = dispatch
    do_POST = dispatch


def main() -> int:
    """Bind an ephemeral port, publish it, and serve until killed.

    Serving until killed rather than for a fixed number of requests keeps the
    fixture indifferent to how many tests run, and leaves its lifetime entirely
    to the Makefile that started it.
    """
    if len(sys.argv) < 2:
        print("usage: http_fixture.py <port-file>", file=sys.stderr)
        return 2

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port = server.server_address[1]

    # Written last and in one step, so a reader either sees no file or sees a
    # complete port — the Zig side polls for this rather than guessing a delay.
    with open(sys.argv[1] + ".tmp", "w") as handle:
        handle.write(str(port))
    os.replace(sys.argv[1] + ".tmp", sys.argv[1])

    server.serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())
