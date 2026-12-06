"""Fixture generator for scripts/gen-fixtures.sh. Deterministic output (fixed seed)."""
import os
import random
import sys

GB = 1 << 30
MB = 1 << 20


def log_fixture(path, size):
    rnd = random.Random(1)
    levels = ["INFO", "INFO", "INFO", "DEBUG", "WARN", "ERROR"]
    paths = ["/api/v1/items", "/api/v1/users/42", "/health", "/static/app.js", "/api/v2/search?q=caf%C3%A9"]
    # Build a block of varied lines (some long, some non-ASCII), then repeat it with a changing counter.
    block = []
    for i in range(4096):
        msg = "request ok"
        r = rnd.random()
        if r < 0.02:
            msg = "payload " + "x" * rnd.randint(300, 3000)
        elif r < 0.05:
            msg = "user=José 名前=山田 emoji=😀 note=naïve"
        elif r < 0.06:
            msg = "\tindented\tcolumns\there"
        block.append("{lvl} worker-{w} path={p} status={s} ms={ms} {msg}".format(
            lvl=rnd.choice(levels), w=rnd.randint(1, 16), p=rnd.choice(paths),
            s=rnd.choice([200, 200, 200, 404, 500]), ms=rnd.randint(1, 900), msg=msg))
    written = 0
    n = 0
    with open(path, "wb", buffering=8 * MB) as f:
        while written < size:
            chunk = []
            for line in block:
                n += 1
                chunk.append("2026-12-06T{h:02d}:{m:02d}:{s:02d}.{ms:03d}Z #{n:09d} {line}\n".format(
                    h=(n // 3600000) % 24, m=(n // 60000) % 60, s=(n // 1000) % 60, ms=n % 1000, n=n, line=line))
            data = "".join(chunk).encode("utf-8")
            data = data[: size - written]
            f.write(data)
            written += len(data)


def json_fixture(path, size):
    rnd = random.Random(2)
    items = []
    for i in range(2048):
        items.append('{"id":%d,"name":"item-%d","tags":["a","b","c"],"price":%d.%02d,"ok":%s,"note":"%s"}' % (
            i, i, rnd.randint(1, 999), rnd.randint(0, 99), rnd.choice(["true", "false"]),
            rnd.choice(["plain", "café", "日本語", "😀 emoji", "x" * 40])))
    body = ",".join(items).encode("utf-8")
    with open(path, "wb", buffering=8 * MB) as f:
        f.write(b'{"data":[')
        written = 9
        while written + len(body) + 1 < size - 2:
            f.write(body + b",")
            written += len(body) + 1
        # Pad with one last item so the file is exactly `size` bytes, no newline anywhere.
        tail = b'{"pad":"' + b"p" * max(0, size - written - 2 - 10) + b'"}'
        f.write(tail + b"]}")


def main():
    out = sys.argv[1]
    force = "--force" in sys.argv
    specs = [("log-1g.log", GB, log_fixture), ("single-line-500m.json", 500 * MB, json_fixture)]
    for name, size, fn in specs:
        path = os.path.join(out, name)
        if not force and os.path.exists(path) and os.path.getsize(path) == size:
            print("ok   %s" % path)
            continue
        print("gen  %s (%d MB)..." % (path, size // MB), flush=True)
        fn(path, size)
        print("done %s %d bytes" % (path, os.path.getsize(path)))


main()
