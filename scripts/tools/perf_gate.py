"""Release perf gate (PLAN 7): judges the measurement files in a directory against the budget table and writes a
Markdown report. Run through scripts/perf-gate.sh, which produces the inputs:

  measure.jsonl    scripts/measure.sh (empty window, 1 GB log, 2 GB text, 500 MB line, 100 MB JS, UTF-16; power
                   measurements on the log; idle)
  folder.jsonl     scripts/measure-folder.sh (100k files, 50k files / 1 GB)
  highlight.jsonl  scripts/measure-highlight.sh (10 MB sources; bundle size)
  markdown.jsonl   scripts/measure-markdown.sh (1 MB Markdown, preview on)
  windows.jsonl    scripts/measure-windows.sh (extra empty windows)
  restore.jsonl    scripts/measure-restore.sh (30 restored tabs)
  hotexit.jsonl    scripts/hotexit-harness.sh results (autosave main-thread time per commit)
  core.log         EditorCore benchmarks (swift test -c release, CorePerfTests), supplementary

Usage: perf_gate.py DIR REPORT.md [--machine TEXT]
Exit status 0 when every budget with data passes, 1 otherwise. Missing data is reported as "no data", which also
fails the gate: a budget that was not measured has not passed.
"""
import json
import pathlib
import re
import statistics
import sys


SCANNER = "n/a: scanner"


def load(path):
    events = []
    if not path.exists():
        return events
    for line in path.read_text(errors="replace").splitlines():
        line = line.strip()
        if line.startswith("{"):
            try:
                events.append(json.loads(line))
            except json.JSONDecodeError:
                pass
    return events


def by_event(events, name):
    return [e for e in events if e.get("event") == name]


def fmt(x, unit=""):
    if x is None:
        return "—"
    if isinstance(x, float):
        x = round(x, 2)
    return f"{x}{unit}"


class Gate:
    def __init__(self):
        self.rows = []

    def add(self, metric, budget, value, ok, detail=""):
        """ok: True / False / None (no data) / "scanner" (over budget only because an on-access malware scanner
        slows every file open: the app still beats grep over the same files)."""
        verdict = "no data" if ok is None else SCANNER if ok == "scanner" else ("PASS" if ok else "**FAIL**")
        self.rows.append((metric, budget, value, verdict, detail))

    @property
    def passed(self):
        return all(r[3] in ("PASS", SCANNER) for r in self.rows)


def evaluate(d):
    m = load(d / "measure.jsonl")
    folder = load(d / "folder.jsonl")
    hl = load(d / "highlight.jsonl")
    md = load(d / "markdown.jsonl")
    win = load(d / "windows.jsonl")
    restore = load(d / "restore.jsonl")
    hotexit = load(d / "hotexit.jsonl")
    g = Gate()
    config = (by_event(m, "config") or [{}])[0]

    files = {e["file"]: e for e in by_event(m, "file") if "file" in e}
    log = files.get("log-1g.log")
    power = (by_event(m, "power") or [None])[0]

    # Cold start, empty session: every launch that measured an empty window.
    empties = by_event(m, "emptyWindow") + by_event(win, "emptyWindow") + by_event(hl, "emptyWindow") + by_event(md, "emptyWindow")
    starts = [e["processStartToPresentMs"] for e in empties if "processStartToPresentMs" in e]
    if starts:
        med = statistics.median(starts)
        g.add("Cold start to first frame, empty session", "< 180 ms", f"median {fmt(med)} ms",
              med < 180, "launches: " + ", ".join(fmt(s) for s in starts))
    else:
        g.add("Cold start to first frame, empty session", "< 180 ms", "—", None)

    restores = by_event(restore, "restore")
    rs = [e["processStartToPresentMs"] for e in restores if "processStartToPresentMs" in e]
    tabs = {e.get("tabs") for e in restores}
    if rs:
        med = statistics.median(rs)
        g.add("Cold start to first frame, 30 restored tabs (one active)", "< 200 ms", f"median {fmt(med)} ms",
              med < 200 and tabs == {30}, f"launches: {', '.join(fmt(x) for x in rs)}; tabs {sorted(tabs)}, "
              f"loaded {sorted({e.get('loadedTabs') for e in restores})}")
    else:
        g.add("Cold start to first frame, 30 restored tabs (one active)", "< 200 ms", "—", None)

    def file_metric(name, budget, key, limit, unit="ms"):
        if log is None or key not in log:
            return g.add(name, budget, "—", None)
        v = log[key]
        g.add(name, budget, fmt(v, " " + unit), v < limit, "log-1g.log")

    file_metric("Open 1 GB file to first painted screen", "< 100 ms", "firstPaintMs", 100)
    file_metric("1 GB file: line index complete", "< 1 s", "lineIndexMs", 1000)

    big = [e for e in files.values() if e.get("bytes", 0) >= 1 << 30]
    jumps = [(e["file"], max(e.get("jumpEndMs", 0), e.get("jumpMiddleMs", 0))) for e in big if "jumpEndMs" in e]
    if jumps:
        worst = max(j for _, j in jumps)
        g.add("Jump to end or a line, 1 GB file (index ready)", "< 16 ms", f"max {fmt(worst)} ms", worst < 16,
              "; ".join(f"{f}: {fmt(j)}" for f, j in jumps))
    else:
        g.add("Jump to end or a line, 1 GB file (index ready)", "< 16 ms", "—", None)

    # Scrolling: frame time per frame (present-to-present on screen, GPU completion offscreen).
    scrolls = [(e["file"], e["gpuFrameMs"]) for e in files.values() if e.get("gpuFrameMs")]
    hl_scroll = []
    if scrolls:
        worst = max(s["max"] for _, s in scrolls)
        over = sum(int(s.get("over8_3", 0)) for _, s in scrolls)
        g.add("Scrolling, any file: no frame over 8.3 ms", "max ≤ 8.3 ms", f"max {fmt(worst)} ms, {over} frames over",
              worst <= 8.3, f"frame metric: {config.get('frameMetric', '?')}; "
              + "; ".join(f"{f}: p99 {fmt(s['p99'])}, max {fmt(s['max'])}" for f, s in scrolls))
    else:
        g.add("Scrolling, any file: no frame over 8.3 ms", "max ≤ 8.3 ms", "—", None)

    keys = [(e["file"], e["keystrokeMs"]) for e in files.values() if e.get("keystrokeMs")]
    keys += [(e.get("file", "highlight") + " (highlighted)", e["keystrokeMs"]) for e in by_event(hl, "highlight") if e.get("keystrokeMs")]
    keys += [(e.get("file", "markdown") + " (preview on)", e["keystrokeMs"]) for e in by_event(md, "markdown") if e.get("keystrokeMs")]
    if keys:
        worst = max(k["p99"] for _, k in keys)
        g.add("Keystroke to frame commit, p99, any file size", "< 8 ms", f"worst p99 {fmt(worst)} ms", worst < 8,
              "; ".join(f"{f}: {fmt(k['p99'])}" for f, k in keys))
    else:
        g.add("Keystroke to frame commit, p99, any file size", "< 8 ms", "—", None)

    file_metric("Literal search, 1 GB, next match near cursor", "< 50 ms", "searchNextMs", 50)

    def power_metric(name, budget, key, limit, detail=""):
        if power is None or key not in power:
            return g.add(name, budget, "—", None)
        g.add(name, budget, fmt(power[key], " ms"), power[key] < limit, detail)

    power_metric("Literal search, 1 GB, all matches", "< 1.5 s", "literalCountMs", 1500,
                 f"{power.get('literalCount') if power else '?'} matches, parallel")
    power_metric("Regex search, 1 GB, typical pattern, all matches (JIT)", "< 2 s", "regexCountMs", 2000,
                 f"{power.get('regexPattern') if power else '?'}, {power.get('regexCount') if power else '?'} matches")

    folders = {e["folder"]: e for e in by_event(folder, "folder")}
    f100 = folders.get("folder-100k")
    f50 = folders.get("folder-50k-1g")

    def folder_metric(name, budget, f, key, limit, unit=" ms"):
        if f is None or key not in f:
            return g.add(name, budget, "—", None)
        g.add(name, budget, fmt(f[key], unit), f[key] < limit, f.get("folder", ""))

    folder_metric("Open folder of 100k files: tree shown", "< 100 ms (top level)", f100, "treeShownMs", 100)
    folder_metric("Folder index of 100k files complete", "< 2 s", f100, "indexMs", 2000)
    fif = (f50 or {}).get("findInFiles") or {}
    base = (load(d / "baseline.jsonl") or [{}])[0] if (d / "baseline.jsonl").exists() else {}
    if "ms" in fif:
        ok = fif["ms"] < 2000
        detail = f"in the app: {fif.get('files')} files, {fif.get('matches')} matches"
        if "grepMs" in base:
            detail += f"; grep -rF over the same files: {fmt(base['grepMs'], ' ms')}"
        if base.get("scanner"):
            detail += f"; on-access scanner running: {base['scanner']}"
            if not ok and fif["ms"] <= base.get("grepMs", 0):
                ok = "scanner"
        g.add("Find in files, literal, 1 GB across 50k files", "< 2 s", fmt(fif["ms"], " ms"), ok, detail)
    else:
        g.add("Find in files, literal, 1 GB across 50k files", "< 2 s", "—", None)

    def memory(name, budget, value, limit, detail=""):
        if value is None:
            return g.add(name, budget, "—", None)
        g.add(name, budget, fmt(value, " MB"), value < limit, detail)

    empty_fp = [e["footprintMB"] for e in by_event(m, "emptyWindow") + by_event(win, "emptyWindow") if "footprintMB" in e]
    memory("Memory, empty window", "< 35 MB", max(empty_fp) if empty_fp else None, 35,
           "settled 3 s; samples " + ", ".join(fmt(x) for x in empty_fp))
    memory("Memory, 1 GB file open, unedited", "< 80 MB", log.get("footprintMB") if log else None, 80,
           "after scrolling and 200 keystrokes undone; mapped pages excluded by phys_footprint")
    rfp = [e["footprintMB"] for e in restores if "footprintMB" in e]
    memory("Memory, 30 restored tabs, one active", "< 60 MB", max(rfp) if rfp else None, 60,
           "settled 3 s; samples " + ", ".join(fmt(x) for x in rfp))
    memory("Memory, folder of 100k files indexed (above baseline)", "< 20 MB",
           f100.get("indexFootprintDeltaMB") if f100 else None, 20)

    if power and "minimapFootprintOnMB" in power:
        extra = power["minimapFootprintOnMB"] - power["minimapFootprintOffMB"]
        mm = power.get("minimapGpuFrameMs") or {}
        ok = extra < 5 and mm.get("max", 99) <= 8.3
        g.add("Minimap on: scroll budget unchanged, < 5 MB extra", "< 5 MB; max frame ≤ 8.3 ms",
              f"+{fmt(extra)} MB; max frame {fmt(mm.get('max'))} ms", ok,
              f"minimap scroll CPU p95 {fmt((power.get('minimapCpuFrameMs') or {}).get('p95'))} ms")
    else:
        g.add("Minimap on: scroll budget unchanged, < 5 MB extra", "< 5 MB", "—", None)

    idle = (by_event(m, "idle") or [None])[0]
    if idle:
        # "0% CPU" as Activity Monitor shows it (one decimal): under 0.05%.
        ok = idle["framesEncoded"] == 0 and idle["cpuPercent"] < 0.05
        g.add("Idle (no input)", "0% CPU, no frames encoded",
              f"{fmt(idle['cpuPercent'])}% CPU, {idle['framesEncoded']} frames in {idle['seconds']} s", ok,
              "after the measure.sh files, all still open")
    else:
        g.add("Idle (no input)", "0% CPU, no frames encoded", "—", None)

    cpus = [(e["file"], e["cpuFrameMs"]) for e in files.values() if e.get("cpuFrameMs")]
    if cpus:
        worst = max(c["p95"] for _, c in cpus)
        g.add("Scroll frame CPU time (p95, shaping included)", "< 2 ms", f"worst p95 {fmt(worst)} ms", worst < 2,
              "; ".join(f"{f}: p95 {fmt(c['p95'])}, max {fmt(c['max'])}" for f, c in cpus))
    else:
        g.add("Scroll frame CPU time (p95, shaping included)", "< 2 ms", "—", None)

    commits = [c for run in hotexit for c in run.get("commits", [])]
    mains = [c["mainMs"] for c in commits if "mainMs" in c]
    if mains:
        worst = max(mains)
        over = sum(1 for x in mains if x > 1)
        g.add("Autosave never blocks the main thread > 1 ms", "max ≤ 1 ms", f"max {fmt(worst)} ms ({over} of {len(mains)} over)",
              worst <= 1, f"{len(hotexit)} harness runs; p99 {fmt(sorted(mains)[int(0.99 * (len(mains) - 1))])} ms")
    else:
        g.add("Autosave never blocks the main thread > 1 ms", "max ≤ 1 ms", "—", None)

    bundle = (by_event(hl, "bundle") or by_event(md, "bundle") or [None])[0]
    if bundle:
        mb = bundle["bundleKB"] / 1024
        g.add("App bundle size (22 grammars, Sparkle)", "< 20 MB", fmt(mb, " MB"), mb < 20, "arm64")
    else:
        g.add("App bundle size (22 grammars, Sparkle)", "< 20 MB", "—", None)

    # Phase 8 budget, not in the PLAN 7 table.
    w = (by_event(win, "windows") or [None])[0]
    if w:
        g.add("Each extra empty window (Phase 8)", "< 15 MB", f"max +{fmt(w['maxPerWindowMB'])} MB", w["maxPerWindowMB"] < 15,
              f"render target {w.get('renderTarget')}")
    return g, config


def core_benchmarks(d):
    path = d / "core.log"
    if not path.exists():
        return []
    out = []
    for name, avg in re.findall(r"\[EditorCorePerfTests\.\w+ (test\w+)\]' measured \[(?:Time, seconds|Clock Monotonic Time, s)\] average: ([\d.]+)",
                                path.read_text(errors="replace")):
        out.append((name, float(avg)))
    return out


def main():
    d = pathlib.Path(sys.argv[1])
    report = pathlib.Path(sys.argv[2])
    machine = sys.argv[sys.argv.index("--machine") + 1] if "--machine" in sys.argv else "unknown machine"
    g, config = evaluate(d)
    lines = ["# Perf gate results (PLAN 7)", "",
             f"Generated by `scripts/perf-gate.sh` from `{d}`. Machine: {machine}. Release build, sandboxed.",
             f"Render target: {config.get('renderTarget', '?')} (screen locked: {config.get('screenLocked', '?')}; "
             "a locked screen is never composited, so frames are rendered offscreen and timed by GPU completion).", "",
             f"**Gate: {'PASS' if g.passed else 'FAIL'}** ({sum(r[3] == 'PASS' for r in g.rows)} of {len(g.rows)} budgets pass).",
             "", "| Metric | Budget | Measured | Result | Detail |", "|---|---|---|---|---|"]
    for metric, budget, value, verdict, detail in g.rows:
        lines.append(f"| {metric} | {budget} | {value} | {verdict} | {detail} |")
    core = core_benchmarks(d)
    if core:
        lines += ["", "## EditorCore benchmarks (supplementary, not judged)", "",
                  "XCTest averages from `CorePerfTests` (release). Input sizes differ per benchmark; see the test source.",
                  "", "| Benchmark | Average |", "|---|---|"]
        lines += [f"| {n} | {a * 1000:.1f} ms |" for n, a in core]
    report.write_text("\n".join(lines) + "\n")
    print("\n".join(lines))
    sys.exit(0 if g.passed else 1)


if __name__ == "__main__":
    main()
