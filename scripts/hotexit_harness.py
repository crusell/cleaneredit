"""Hot-exit kill -9 harness (PLAN 8, Phase 2 exit criterion). Run through scripts/hotexit-harness.sh.

Each run:
  1. writes 14 files (UTF-8, CRLF, Windows-1252, UTF-8 with BOM, small to ~100 KB) to Fixtures/hotexit/,
  2. launches the sandboxed Release app with --hotexit-drive (fresh harness session), opens the files by Apple Event
     (sandbox grants, as from Finder); the app adds 6 Untitled tabs and edits/moves/scrolls/switches tabs at random,
     logging every tab's state (text hash, selection, scroll) after each step,
  3. sends SIGKILL at a random moment, relaunches with --hotexit-verify and compares the restored session.

Pass conditions per run:
  - 20 tabs in the original order (files by path, Untitled by position), no load failures, conflicts or missing files;
  - every tab's text, selection and scroll equal its state at some moment between G and the kill, where G is the
    latest moment the debounce guarantees was captured: the kill time minus the 10 s maximum delay, any edit
    followed by a 1 s pause, any tab switch (each + 0.5 s slack for writing);
  - the active tab likewise; every restored dirty file saves in place through its bookmark (no panel) and the bytes
    on disk decode to the restored text.

--folder (Phase 5): the files' directory is opened as the window's folder too (same Apple Event); the restored
session must bring it back (same real path, sidebar shown, index built with every file) along with the tabs.

--large FIXTURE (Phase 3): file 13 is an APFS clone of FIXTURE (the 1 GB log) named big.log. The app dirties it
before "ready" and writes the session, so every kill leaves a dirty 1 GB buffer. Its state is a digest of its piece
spans (see HotExitHarness.digest); additionally it must come back restored from the large-tier journal, dirty, and
its saved file must have the SHA-256 the app reports for the restored text.
"""
import argparse
import hashlib
import json
import os
import random
import shutil
import signal
import statistics
import subprocess
import sys
import threading
import time

DEBOUNCE = 1.0
MAX_DELAY = 10.0
EPS = 0.5
FILES = 14
EXTRA_ARGS = []   # --debounce-override sets ["--debounce", X]: a negative control that must fail
LARGE = None      # path of the fixture cloned as big.log (--large)
FOLDER = False    # also open Fixtures/hotexit as the window's folder (--folder)
LARGE_THRESHOLD = 8 << 20


def span_digest(size):
    """HotExitHarness.digest of an unedited large file: one original span."""
    rec = bytes([0]) + (0).to_bytes(8, "little") + size.to_bytes(8, "little")
    return "p" + fnv(rec)


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(8 << 20)
            if not b:
                return h.hexdigest()
            h.update(b)


def fnv(data: bytes) -> str:
    h = 0xCBF29CE484222325
    for b in data:
        h = ((h ^ b) * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return format(h, "x")


def make_files(directory, rng):
    """Writes the files; returns [(path, encoding, utf8 text bytes as the editor holds them)]."""
    shutil.rmtree(directory, ignore_errors=True)
    os.makedirs(directory)
    out = []
    for k in range(FILES):
        if LARGE and k == FILES - 1:
            path = os.path.join(directory, "big.log")
            subprocess.run(["cp", "-c", LARGE, path], check=True)       # APFS clone: instant, no space
            out.append((os.path.realpath(path), "utf-8", None))
            continue
        n = rng.randint(3, 1200)
        lines = []
        for i in range(n):
            extra = " lorem ipsum" * rng.randint(0, 6)
            if k % 3 == 0 and k != 0 and i % 7 == 0:
                extra += " 日本語 😀"
            lines.append(f"file {k} line {i}{extra}")
        text = "\n".join(lines) + "\n"
        path = os.path.join(directory, f"f{k:02d}.txt")
        if k == 1:
            text = text.replace("\n", "\r\n")
            raw, enc = text.encode(), "utf-8"
        elif k == 2:
            text = text + "café\n"
            raw, enc = text.encode("cp1252"), "cp1252"
        elif k == 3:
            raw, enc = b"\xef\xbb\xbf" + text.encode(), "utf-8-sig"
        else:
            raw, enc = text.encode(), "utf-8"
        with open(path, "wb") as f:
            f.write(raw)
        out.append((os.path.realpath(path), enc, text.encode()))
    return out


class Reader(threading.Thread):
    def __init__(self, stream):
        super().__init__(daemon=True)
        self.stream, self.events, self.cv = stream, [], threading.Condition()

    def run(self):
        for line in self.stream:
            try:
                e = json.loads(line)
            except ValueError:
                continue
            with self.cv:
                self.events.append(e)
                self.cv.notify_all()

    def wait_for(self, name, timeout):
        end = time.time() + timeout
        with self.cv:
            while True:
                for e in self.events:
                    if e.get("event") == name:
                        return e
                left = end - time.time()
                if left <= 0:
                    return None
                self.cv.wait(left)


def same_state(a, b):
    return (a["h"] == b["h"] and a["n"] == b["n"] and list(a["sel"]) == list(b["sel"])
            and a["sc"][0] == b["sc"][0] and abs(a["sc"][1] - b["sc"][1]) < 1e-6 and abs(a["sc"][2] - b["sc"][2]) < 1e-6)


def check(drive, verify, files, kill_t, errors):
    """Returns the lost-typing window in seconds (kill time minus the first edit not restored), or None."""
    ready = next(e for e in drive if e["event"] == "ready")
    layout, ready_t = ready["tabs"], ready["t"]
    states = [e for e in drive if e["event"] == "s"]

    # G: the latest moment whose state the debounce guarantees reached disk before the kill.
    cands = [kill_t - MAX_DELAY - EPS, ready_t]
    times = [e["t"] for e in states]
    for j, t in enumerate(times):
        nxt = times[j + 1] if j + 1 < len(times) else kill_t
        if nxt - t > DEBOUNCE + EPS and t + DEBOUNCE + EPS < kill_t:
            cands.append(t)
    prev_active = ready["active"]
    for e in states:
        if e["i"] != prev_active and e["t"] + EPS < kill_t:
            cands.append(e["t"])          # tab switch: captured right away
        prev_active = e["i"]
    g = max(c for c in cands if c <= kill_t)

    by_path = {p: (enc, data) for p, enc, data in files}
    initial = []
    big = None
    for i, t in enumerate(layout):
        data = by_path[t["path"]][1] if t["kind"] == "file" else b""
        if data is None:
            big = i
            size = os.path.getsize(t["path"])
            initial.append({"h": span_digest(size), "n": size, "sel": [0, 0], "sc": [0, 0.0, 0.0]})
        else:
            initial.append({"h": fnv(data), "n": len(data), "sel": [0, 0], "sc": [0, 0.0, 0.0]})
    timeline = [[(ready_t, initial[i])] for i in range(len(layout))]
    actives = [(ready_t, ready["active"])]
    for e in states:
        timeline[e["i"]].append((e["t"], e))
        actives.append((e["t"], e["i"]))

    def acceptable(series):
        before = [v for t, v in series if t <= g]
        return ([before[-1]] if before else []) + [v for t, v in series if g < t <= kill_t]

    restored = next((e for e in verify if e["event"] == "restored"), None)
    tabs = {e["i"]: e for e in verify if e["event"] == "tab"}
    if restored is None:
        errors.append("verify: no restore report")
        return None
    if restored["count"] != len(layout):
        errors.append(f"tab count {restored['count']} != {len(layout)}")
        return None
    if FOLDER:
        want = ready.get("folder")
        if not want:
            errors.append("drive: no folder open at ready")
        elif restored.get("folder") != want:
            errors.append(f"folder {restored.get('folder')} != {want}")
        elif not restored.get("sidebar"):
            errors.append("folder restored without its sidebar")
        elif restored.get("folderFiles", -1) < len(files):
            errors.append(f"folder index has {restored.get('folderFiles')} files, expected >= {len(files)}")
    if restored["active"] not in acceptable(actives):
        errors.append(f"active tab {restored['active']} not in {acceptable(actives)}")

    lost_from = None
    for i, t in enumerate(layout):
        r = tabs.get(i)
        if r is None or "error" in r:
            errors.append(f"tab {i}: {r and r.get('error') or 'missing report'}")
            continue
        if r["kind"] != t["kind"] or (t["kind"] == "file" and r.get("path") != t["path"]):
            errors.append(f"tab {i}: {r['kind']} {r.get('path')} != {t['kind']} {t.get('path')}")
            continue
        ok = [v for v in acceptable(timeline[i]) if same_state(v, r)]
        if not ok:
            last = timeline[i][-1][1]
            errors.append(f"tab {i}: restored h={r['h']} n={r['n']} sel={r['sel']} sc={r['sc']} matches no state "
                          f"since G (kill-G={kill_t - g:.2f}s; last h={last['h']} n={last['n']} sel={last['sel']} sc={last['sc']})")
            continue
        if r["h"] != initial[i]["h"] and not r["dirty"]:
            errors.append(f"tab {i}: changed text restored as clean")
        if r["conflict"] or r["missing"]:
            errors.append(f"tab {i}: conflict={r['conflict']} missing={r['missing']}")
        if i == big and not (r["dirty"] and r.get("journal")):
            errors.append(f"tab {i}: 1 GB buffer restored dirty={r['dirty']} journal={r.get('journal')}")
        # First logged event of this tab after the restored state = first lost edit.
        idx = max(k for k, (tt, v) in enumerate(timeline[i]) if tt <= kill_t and same_state(v, r))
        if idx + 1 < len(timeline[i]):
            t_lost = timeline[i][idx + 1][0]
            lost_from = t_lost if lost_from is None else min(lost_from, t_lost)

    for e in verify:
        if e["event"] != "saved":
            continue
        i = e["i"]
        if not e["ok"]:
            errors.append(f"tab {i}: save failed: {e.get('error')}")
            continue
        enc = by_path[layout[i]["path"]][0]
        if i == big:
            if sha256_file(layout[i]["path"]) != tabs[i].get("sha"):
                errors.append(f"tab {i}: saved 1 GB file does not match the restored text")
            continue
        with open(layout[i]["path"], "rb") as f:
            raw = f.read()
        if fnv(raw.decode(enc).encode()) != tabs[i]["h"]:
            errors.append(f"tab {i}: saved file does not match the restored text")
    if not any(e["event"] == "done" for e in verify):
        errors.append("verify did not finish")
    return None if lost_from is None else kill_t - lost_from


def run_once(seed, app, binary, fixtures, log):
    rng = random.Random(seed)
    files = make_files(os.path.join(fixtures, "hotexit"), rng)
    errors = []
    proc = subprocess.Popen([binary, "--hotexit-drive", "--session-name", "harness", "--session-reset",
                             "--seed", str(seed), "--files", str(FILES)] + EXTRA_ARGS + (["--large"] if LARGE else [])
                            + (["--folder"] if FOLDER else []),
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    reader = Reader(proc.stdout)
    reader.start()
    launched = reader.wait_for("launched", 30)
    kill_t = None
    if launched is None:
        errors.append("drive: no launch")
    else:
        folder = [os.path.realpath(os.path.join(fixtures, "hotexit"))] if FOLDER else []
        subprocess.run(["open", "-a", app] + folder + [p for p, _, _ in files], check=True)
        ready = reader.wait_for("ready", 30)
        if ready is None:
            errors.append("drive: not ready")
        elif LARGE and reader.wait_for("bigReady", 60) is None:
            errors.append("drive: 1 GB buffer not ready")
        else:
            time.sleep(rng.uniform(1.0 if LARGE else 0.2, 16.0 if launched["continuous"] else 12.0))
            kill_t = time.time()
    if proc.poll() is None:
        if kill_t is None:
            kill_t = time.time()
        os.kill(proc.pid, signal.SIGKILL)
    proc.wait()
    reader.join(5)
    drive = list(reader.events)
    result = {"seed": seed, "continuous": bool(launched and launched["continuous"]),
              "steps": sum(1 for e in drive if e["event"] == "s"),
              "commits": [e for e in drive if e["event"] == "commit"]}
    lost = None
    if not errors:
        v = subprocess.run([binary, "--hotexit-verify", "--session-name", "harness"],
                           capture_output=True, text=True, timeout=300)
        verify = []
        for line in v.stdout.splitlines():
            try:
                verify.append(json.loads(line))
            except ValueError:
                pass
        restored = next((e for e in verify if e["event"] == "restored"), {})
        result["orphans"] = restored.get("orphans")
        for e in verify:
            if e["event"] == "tab" and "journal" in e:
                result["bigRestoreLoadMs"] = e.get("loadMs")
            if e["event"] == "saved" and e.get("bytes", 0) >= LARGE_THRESHOLD:
                result["bigSaveMs"] = e.get("ms")
        lost = check(drive, verify, files, kill_t, errors)
    result["lostSeconds"] = lost
    result["errors"] = errors
    result["ok"] = not errors
    log.write(json.dumps(result) + "\n")
    log.flush()
    return result


def pct(values, p):
    if not values:
        return None
    s = sorted(values)
    return s[min(len(s) - 1, int(round(p / 100 * (len(s) - 1))))]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--runs", type=int, default=100)
    ap.add_argument("--first-seed", type=int, default=1)
    ap.add_argument("--app", required=True)
    ap.add_argument("--fixtures", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--debounce-override", type=float)
    ap.add_argument("--large")
    ap.add_argument("--folder", action="store_true")
    a = ap.parse_args()
    if a.folder:
        global FOLDER
        FOLDER = True
    if a.debounce_override:
        EXTRA_ARGS.extend(["--debounce", str(a.debounce_override)])
    if a.large:
        global LARGE
        LARGE = os.path.realpath(a.large)
    binary = os.path.join(a.app, "Contents/MacOS/CleanerEdit")
    failures, lost, main_ms, write_ms = 0, [], [], []
    all_results = []
    with open(a.out, "w") as log:
        for k in range(a.runs):
            seed = a.first_seed + k
            r = run_once(seed, a.app, binary, a.fixtures, log)
            all_results.append(r)
            if not r["ok"]:
                failures += 1
            if r["lostSeconds"] is not None:
                lost.append(r["lostSeconds"])
            for c in r["commits"]:
                main_ms.append(c["mainMs"])
                write_ms.append(c["writeMs"])
            status = "ok" if r["ok"] else "FAIL " + "; ".join(r["errors"][:3])
            lost_s = "-" if r["lostSeconds"] is None else f"{r['lostSeconds']:.2f}s"
            print(f"run {k + 1}/{a.runs} seed {seed}: {status} (steps {r['steps']}, lost {lost_s})", flush=True)
    big = {}
    for key in ("bigRestoreLoadMs", "bigSaveMs"):
        vals = [r[key] for r in all_results if r.get(key) is not None]
        if vals:
            big[key] = {"p50": pct(vals, 50), "max": max(vals)}
    summary = {"runs": a.runs, "failures": failures, "large": bool(LARGE), **big,
               "lostSecondsMax": max(lost) if lost else 0, "lostSecondsMedian": statistics.median(lost) if lost else 0,
               "runsWithLoss": len(lost),
               "captureMainMs": {"p50": pct(main_ms, 50), "p99": pct(main_ms, 99), "max": max(main_ms) if main_ms else None},
               "writeMs": {"p50": pct(write_ms, 50), "p99": pct(write_ms, 99), "max": max(write_ms) if write_ms else None},
               "commits": len(main_ms)}
    print(json.dumps(summary))
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
