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


def folder_fixture(root, files, size, tag):
    """A source-like tree (PLAN 8 Phase 5): `files` indexed files of about `size` bytes in 100-file directories three
    levels deep, plus what the index must skip: a .git directory, a gitignored build/ directory and *.tmp files,
    hidden directories, binary extensions. One line in 97 contains "needle". Written once; the marker records the
    parameters."""
    marker = os.path.join(root, ".fixture-complete")
    want = "%s files=%d size=%d\n" % (tag, files, size)
    if os.path.exists(marker) and open(marker).read() == want:
        print("ok   %s" % root)
        return
    print("gen  %s (%d files)..." % (root, files), flush=True)
    import shutil
    shutil.rmtree(root, ignore_errors=True)
    rnd = random.Random(5)
    words = ["alpha", "beta", "gamma", "delta", "render", "buffer", "index", "folder", "search", "value", "needle"]
    lines = []
    for i in range(4096):
        w = [rnd.choice(words[:-1]) for _ in range(rnd.randint(3, 10))]
        if i % 97 == 0:
            w.insert(rnd.randint(0, len(w)), "needle")
        lines.append("    let %s = %s(%d) // %s\n" % (w[0], w[1], i, " ".join(w[2:])))
    text = "".join(lines).encode()
    exts = ["swift", "md", "txt", "js", "py", "c", "json", "yaml"]
    per_dir = 100
    n = 0
    k = 0
    while n < files:
        d = os.path.join(root, "pkg%02d" % (k // 100), "mod%02d" % (k // 10 % 10), "part%d" % (k % 10))
        os.makedirs(d)
        for j in range(min(per_dir, files - n)):
            off = (n * 131) % (len(text) - size - 1) if len(text) > size + 1 else 0
            body = text[off:off + size] if size < len(text) else (text * (size // len(text) + 1))[:size]
            with open(os.path.join(d, "file%05d_%s.%s" % (n, words[n % 10], exts[n % len(exts)])), "wb") as f:
                f.write(body)
            n += 1
        k += 1
    # Skipped by the index.
    with open(os.path.join(root, ".gitignore"), "w") as f:
        f.write("build/\n*.tmp\n")
    for sub, count in [(".git/objects", 500), ("build/out", 2000), (".cache/x", 200)]:
        os.makedirs(os.path.join(root, sub))
        for j in range(count):
            with open(os.path.join(root, sub, "obj%05d.txt" % j), "wb") as f:
                f.write(b"needle skipped\n")
    for j in range(300):
        with open(os.path.join(root, "pkg00", "scratch%03d.tmp" % j), "wb") as f:
            f.write(b"needle skipped\n")
        with open(os.path.join(root, "pkg00", "image%03d.png" % j), "wb") as f:
            f.write(b"\x89PNG\0needle")
    with open(marker, "w") as f:
        f.write(want)
    print("done %s" % root)


SOURCE_TEMPLATES = {
    # Phase 6 (PLAN 8): ordinary source files of about 10 MB for the highlighting keystroke budget.
    "swift": """/// Document %(i)d: a type with properties, methods and control flow.
final class Item%(i)d: Base, Equatable {
    private(set) var count = %(i)d
    let name: String = "item-%(i)d"
    var values: [Int] = [1, 2, 3]

    init(count: Int) {
        self.count = count
        super.init()
    }

    // Returns the scaled value or nil.
    func scaled(by factor: Double) -> Double? {
        guard factor > 0.5 else { return nil }
        let total = values.reduce(0, +) * count
        if total %% 2 == 0 && name.hasPrefix("item") {
            print("even \\(total)", factor)
        }
        return Double(total) * factor
    }

    static func == (a: Item%(i)d, b: Item%(i)d) -> Bool { a.count == b.count }
}

""",
    "c": """/* Function group %(i)d: structs, loops and calls. */
typedef struct item_%(i)d {
    int count;
    const char *name;
    double values[4];
} item_%(i)d_t;

static double item_%(i)d_scaled(const item_%(i)d_t *item, double factor) {
    // Returns the scaled sum, or -1 for a bad factor.
    if (item == NULL || factor <= 0.5) {
        return -1.0;
    }
    double total = 0;
    for (int k = 0; k < 4; k++) {
        total += item->values[k] * item->count;
    }
    printf("item %%s: %%f\\n", item->name, total);
    return total * factor + 0x%(i)x;
}

""",
    "js": """// Module part %(i)d: a class with methods and closures.
export class Item%(i)d extends Base {
  constructor(count) {
    super();
    this.count = count ?? %(i)d;
    this.name = `item-${count}`;
    this.values = [1, 2, 3];
  }

  async scaled(factor) {
    if (factor <= 0.5 || !this.name.startsWith("item")) {
      return null;
    }
    const total = this.values.reduce((a, b) => a + b, 0) * this.count;
    return await Promise.resolve(total * factor / 1e3);
  }
}

""",
}


def source_fixture(path, size, lang):
    """About `size` bytes of `lang` source made of numbered copies of a template (valid syntax)."""
    template = SOURCE_TEMPLATES[lang]
    with open(path, "wb", buffering=8 * MB) as f:
        written, i = 0, 0
        while written < size:
            chunk = (template % {"i": i}).encode()
            f.write(chunk)
            written += len(chunk)
            i += 1


MARKDOWN_SECTION = """## Section %(i)d

Paragraph %(i)d with *emphasis*, **strong text**, `inline code` and a [link](https://example.com/%(i)d).
It continues on a second line so the paragraph wraps, with ~~strikethrough~~ and an autolink www.example.org.

- bullet one
- bullet two with **bold**
  - nested item
- [x] done task
- [ ] open task

1. first
2. second
3. third

> A block quote for section %(i)d,
> on two lines.

```swift
func section%(i)d() -> Int {
    return %(i)d * 2
}
```

| Column A | Column B | Column C |
|----------|:--------:|---------:|
| a%(i)d | b%(i)d | c%(i)d |
| 1 | 2 | 3 |

![figure %(i)d](img/figure-%(i)d.png)

"""


def markdown_fixture(path, size):
    """About `size` bytes of Markdown: numbered sections with the common block and inline kinds."""
    with open(path, "wb") as f:
        f.write(b"# Markdown fixture\n\n")
        written, i = 0, 0
        while written < size:
            chunk = (MARKDOWN_SECTION % {"i": i}).encode()
            f.write(chunk)
            written += len(chunk)
            i += 1


def main():
    out = sys.argv[1]
    force = "--force" in sys.argv
    encoding_corpus(out)
    log = os.path.join(out, "log-1g.log")
    specs = [("log-1g.log", GB, log_fixture), ("single-line-500m.json", 500 * MB, json_fixture),
             ("text-2g.txt", 2 * GB, lambda p, n: concat_fixture(p, n, log)),
             ("minified-100m.js", 100 * MB, minified_js_fixture),
             ("utf16le-256m.txt", 256 * MB, lambda p, n: utf16_fixture(p, n, log))]
    # Highlighting (Phase 6): 10 MB source files; sizes are approximate (whole template copies).
    sources = [("source-10m.%s" % lang, 10 * MB, lambda p, n, lang=lang: source_fixture(p, n, lang))
               for lang in ("swift", "c", "js")]
    # Markdown preview (Phase 7): 1 MB.
    markdown = [("markdown-1m.md", MB, markdown_fixture)]
    for name, size, fn in specs + sources + markdown:
        path = os.path.join(out, name)
        # Within 1 byte (the UTF-16 fixture is cut to an even length); sources within 4 KB.
        slack = 4096 if name.startswith(("source-", "markdown-")) else 1
        if not force and os.path.exists(path) and abs(os.path.getsize(path) - size) <= slack:
            print("ok   %s" % path)
            continue
        print("gen  %s (%d MB)..." % (path, size // MB), flush=True)
        fn(path, size)
        print("done %s %d bytes" % (path, os.path.getsize(path)))
    # Restored session (Phase 9, PLAN 7 "30 restored tabs"): 30 files of mixed kinds and sizes (32 KB to 2 MB).
    restore = os.path.join(out, "restore-30")
    os.makedirs(restore, exist_ok=True)
    kinds = [("swift", lambda p, n: source_fixture(p, n, "swift")), ("c", lambda p, n: source_fixture(p, n, "c")),
             ("js", lambda p, n: source_fixture(p, n, "js")), ("md", markdown_fixture), ("log", log_fixture)]
    for i in range(30):
        ext, fn = kinds[i % len(kinds)]
        size = (32 * 1024) << (2 * (i % 3))       # 32 KB, 128 KB, 512 KB
        if i % 10 == 9:
            size = 2 * MB
        path = os.path.join(restore, "file-%02d.%s" % (i, ext))
        if force or not os.path.exists(path):
            # Written under a temporary name: an interrupted run must not leave a short file that counts as done.
            fn(path + ".tmp", size)
            os.replace(path + ".tmp", path)
    print("ok   %s (30 files)" % restore)
    # Folders (Phase 5): 100k small files for the index budgets; 50k files of ~21 KB (about 1 GB) for find in files.
    folder_fixture(os.path.join(out, "folder-100k"), 100_000, 200, "v1")
    folder_fixture(os.path.join(out, "folder-50k-1g"), 50_000, 21_475, "v1")


main()
