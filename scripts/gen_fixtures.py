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


def concat_fixture(path, size, source):
    """2 GB text (PLAN 7): the 1 GB log twice."""
    with open(path, "wb") as f:
        while f.tell() < size:
            with open(source, "rb") as src:
                while True:
                    b = src.read(64 * MB)
                    if not b:
                        break
                    f.write(b[: size - f.tell()])
                    if f.tell() >= size:
                        break


def minified_js_fixture(path, size):
    """100 MB minified JS (PLAN 7): long lines (~256 KB each) of dense tokens, no indentation."""
    rnd = random.Random(3)
    names = ["a", "b", "c", "e", "n", "t", "r", "i", "o", "s", "u", "l"]
    parts = []
    for i in range(20000):
        v = rnd.choice(names) + rnd.choice(names)
        parts.append(rnd.choice([
            "function %s(%s,%s){return %s+%s*%d}" % (v, names[i % 12], names[(i + 1) % 12], names[i % 12], names[(i + 1) % 12], i),
            "var %s=%d,%s=\"%s\";" % (v, i, v + "x", "str" * (i % 5)),
            "if(%s&&%s.length>%d){%s.push(%d)}" % (v, v, i % 97, v, i),
            "for(var %s=0;%s<%d;%s++)%s[%s]=%s;" % (v, v, i % 512, v, v, v, v),
            "%s.prototype.%s=function(){this.%s=!0};" % (v, v + "m", v),
        ]))
    block = "".join(parts).encode()
    line = 256 * 1024
    with open(path, "wb", buffering=8 * MB) as f:
        written = 0
        while written < size:
            for k in range(0, len(block) - line, line):
                chunk = block[k:k + line - 1] + b"\n"
                chunk = chunk[: size - written]
                f.write(chunk)
                written += len(chunk)
                if written >= size:
                    break


def utf16_fixture(path, size, source):
    """A large UTF-16 LE file with BOM for background transcoding (PLAN 3.9): the start of the log, re-encoded."""
    with open(source, "rb") as src, open(path, "wb") as f:
        f.write(b"\xff\xfe")
        while f.tell() < size:
            b = src.read(8 * MB)
            text = b.decode("utf-8", errors="ignore")
            f.write(text.encode("utf-16-le")[: max(0, size - f.tell())])
    # Keep whole code units: an odd length would not be valid UTF-16.
    if os.path.getsize(path) % 2:
        with open(path, "r+b") as f:
            f.truncate(os.path.getsize(path) - 1)


def encoding_corpus(out):
    """Small mixed-encoding samples (PLAN 7) for the Phase 1 round-trip test (EditorCore EncodingTests also
    round-trips everything in Fixtures/encodings/). Always rewritten; a few KB in total."""
    d = os.path.join(out, "encodings")
    os.makedirs(d, exist_ok=True)
    text = "Plain ASCII line\nCaf\u00e9 na\u00efve \u2014 \u201cquotes\u201d \u20ac5\n\u65e5\u672c\u8a9e \U0001F600\nlast line"
    latin = "Caf\u00e9 na\u00efve r\u00e9sum\u00e9 \u00a9 \u00bd\n\u00c5ngstr\u00f6m\n"
    big = ("2026-12-06 INFO caf\u00e9 \u65e5\u672c \U0001F600 line\r\n" * 300000)
    samples = {
        "utf8.txt": text.encode("utf-8"),
        "utf8-bom.txt": b"\xef\xbb\xbf" + text.encode("utf-8"),
        "utf16le-bom.txt": b"\xff\xfe" + text.encode("utf-16-le"),
        "utf16be-bom.txt": b"\xfe\xff" + text.encode("utf-16-be"),
        "utf16le-nobom.txt": "Hello UTF-16 without a BOM\r\nsecond line\r\n".encode("utf-16-le"),
        "latin1.txt": latin.encode("latin-1"),
        "cp1252.txt": latin.encode("latin-1") + b"\x93q\x94 \x805 \x96 \x81\x8d\x8f\x90\x9d\n",
        "crlf.txt": b"first\r\nsecond\r\nthird\r\n",
        "cr-only.txt": b"classic\rmac\rline endings\r",
        "mixed-endings.txt": b"lf\ncrlf\r\ncr\rlf again\n\r\n\n\rend",
        "invalid-utf8.txt": "valid \u00e9 \u65e5\u672c then invalid: ".encode("utf-8")
            + b"\xff\xfe\xc0\xaf\xed\xa0\x80\xf8\x80 \xe2\x82\n" + "more \u00fc\n".encode("utf-8") + b"\x80",
        "empty.txt": b"",
        "large-utf8-crlf.txt": big.encode("utf-8") + b"\xff\n",
        "large-utf16le-bom.txt": b"\xff\xfe" + big.encode("utf-16-le"),
    }
    for name, data in samples.items():
        with open(os.path.join(d, name), "wb") as f:
            f.write(data)
    print("done %s (%d files)" % (d, len(samples)))


def main():
    out = sys.argv[1]
    force = "--force" in sys.argv
    encoding_corpus(out)
    log = os.path.join(out, "log-1g.log")
    specs = [("log-1g.log", GB, log_fixture), ("single-line-500m.json", 500 * MB, json_fixture),
             ("text-2g.txt", 2 * GB, lambda p, n: concat_fixture(p, n, log)),
             ("minified-100m.js", 100 * MB, minified_js_fixture),
             ("utf16le-256m.txt", 256 * MB, lambda p, n: utf16_fixture(p, n, log))]
    for name, size, fn in specs:
        path = os.path.join(out, name)
        # Within 1 byte: the UTF-16 fixture is cut to an even length.
        if not force and os.path.exists(path) and abs(os.path.getsize(path) - size) <= 1:
            print("ok   %s" % path)
            continue
        print("gen  %s (%d MB)..." % (path, size // MB), flush=True)
        fn(path, size)
        print("done %s %d bytes" % (path, os.path.getsize(path)))


main()
