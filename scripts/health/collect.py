#!/usr/bin/env python3
"""Reads what Switchboard records about itself and macOS's crash reports, and
says what, if anything, needs fixing.

    collect.py collect --out RUN_DIR [--state FILE] [--health DIR] [--reports DIR]
        Writes RUN_DIR/findings.json and RUN_DIR/report.md. Exit 0 when there
        is nothing to act on, 3 when there is. Changes no state: `record` does,
        so a run that dies half way is looked at again next time.

    collect.py record --out RUN_DIR [--state FILE] [--outcome FILE]
        Marks the window collect looked at as seen, and counts an attempt
        against each finding the outcome names.

Inputs: the app's ~/Library/Application Support/Switchboard/Health/ (events-*.jsonl,
metrickit-*.json) and ~/Library/Logs/DiagnosticReports/ (Switchboard*.ips etc).
Standard library only.
"""

import argparse
import datetime as dt
import json
import os
import statistics
import subprocess
import sys
from pathlib import Path

HOME = Path.home()
DEFAULT_HEALTH = Path(os.environ.get("SWITCHBOARD_HEALTH_DATA", HOME / "Library/Application Support/Switchboard/Health"))
DEFAULT_REPORTS = Path(os.environ.get("SWITCHBOARD_CRASH_REPORTS", HOME / "Library/Logs/DiagnosticReports"))
DEFAULT_STATE = HOME / "Library/Application Support/SwitchboardHealth/state.json"
BUNDLE_ID = "dev.switchboard.Switchboard"
EXECUTABLE = "Switchboard"
# The only places a build's dSYM is taken from, colon-separated: the job's own
# clone's dist/ plus SWITCHBOARD_DSYM_DIRS. Symbol names reach the agent's
# prompt, so a dSYM anywhere else on disk is not trusted just for its UUID.
DSYM_DIRS = [Path(p).resolve() for p in
             [str(HOME / "Library/Application Support/SwitchboardHealth/repo/dist")]
             + os.environ.get("SWITCHBOARD_DSYM_DIRS", "").split(":") if p]
# A frame line longer than this is cut; anything outside SAFE_CHARS is dropped.
FRAME_MAX = 300
SAFE_CHARS = set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
                 " _.,:;+-*&#<>()[]{}=/?!@$%^~|'\"")
# The main executable's __TEXT address, which atos adds image offsets to.
TEXT_BASE = 0x100000000
# How many frames of a hang's stack the report shows.
STACK_FRAMES = 40

FIRST_WINDOW = dt.timedelta(days=1)
BASELINE = dt.timedelta(days=14)
# A finding tried this many times without being fixed is left for a person.
MAX_ATTEMPTS = 2

# A span regressed when its p95 grew by both of these, on enough samples.
REGRESSION_RATIO = 1.5
REGRESSION_MIN_MS = 50
MIN_WINDOW_SAMPLES = 5
MIN_BASELINE_SAMPLES = 10
# Hangs shorter than this (while frontmost) are noted but not acted on.
HANG_ACT_MS = 1000
MEMORY_RATIO = 1.5
MEMORY_MIN_MB = 300
MEMORY_CEILING_MB = 2048


def now_utc():
    return dt.datetime.now(dt.timezone.utc)


def parse_time(text):
    return dt.datetime.fromisoformat(text.replace("Z", "+00:00"))


def load_json(path, default):
    try:
        return json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return default


def version_key(text):
    """"0.1.5 (6)" -> (0, 1, 5); unknown parts sort lowest."""
    parts = []
    for piece in text.split(" ")[0].split("."):
        parts.append(int(piece) if piece.isdigit() else -1)
    return tuple(parts)


def fixed_already(finding, attempts):
    """True when a release claimed to fix this and every report of it comes
    from an older version, i.e. from people who have not updated yet."""
    fixed_in = attempts.get(finding["signature"], {}).get("fixed_in")
    versions = finding.get("versions") or []
    return bool(fixed_in and versions and all(version_key(v) < version_key(fixed_in) for v in versions))


def p95(values):
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, int(round(0.95 * (len(ordered) - 1))))]


# MARK: Events


def read_events(health_dir):
    events = []
    for path in sorted(Path(health_dir).glob("events-*.jsonl")):
        for line in path.read_text(errors="replace").splitlines():
            try:
                event = json.loads(line)
                event["_time"] = parse_time(event["time"])
                events.append(event)
            except (ValueError, KeyError):
                continue
    return events


def span_findings(window, baseline):
    findings, table = [], []
    names = sorted({e["name"] for e in window + baseline if e["kind"] == "span" and e.get("name")})
    for name in names:
        now = [e["ms"] for e in window if e["kind"] == "span" and e.get("name") == name]
        before = [e["ms"] for e in baseline if e["kind"] == "span" and e.get("name") == name]
        row = {"name": name, "n": len(now), "median": statistics.median(now) if now else None,
               "p95": p95(now) if now else None, "baseline_p95": p95(before) if before else None,
               "baseline_n": len(before)}
        table.append(row)
        if len(now) < MIN_WINDOW_SAMPLES or len(before) < MIN_BASELINE_SAMPLES:
            continue
        if row["p95"] > REGRESSION_RATIO * row["baseline_p95"] and row["p95"] - row["baseline_p95"] > REGRESSION_MIN_MS:
            versions = sorted({e["version"] for e in window if e.get("name") == name})
            findings.append({
                "versions": versions,
                "signature": f"regression:{name}",
                "kind": "regression",
                "severity": 3,
                "title": f"`{name}` got slower: p95 {row['p95']:.0f} ms, was {row['baseline_p95']:.0f} ms",
                "evidence": (f"{len(now)} samples in the window (median {row['median']:.0f} ms) against "
                             f"{len(before)} in the prior {BASELINE.days} days. Versions in the window: "
                             f"{', '.join(versions)}."),
            })
    return findings, table


# MARK: Stacks
#
# A hang may carry `stack`, the main thread's frames when it was
# noticed, one "Image +0xOFFSET [symbol+delta]" per line, and `uuid`, the
# executable's. Frames in the executable are named here from its dSYM.


def find_dwarf(uuid):
    """The DWARF file inside the dSYM whose UUID matches, or None."""
    if not all(c in "0123456789ABCDEFabcdef-" for c in uuid):
        return None
    candidates = []
    for root in [r for r in DSYM_DIRS if r.is_dir()]:
        try:
            found = subprocess.run(["mdfind", "-onlyin", str(root), f"com_apple_xcode_dsym_uuids == {uuid}"],
                                   capture_output=True, text=True, timeout=30).stdout.split("\n")
            candidates += [Path(p) for p in found if p]
        except (OSError, subprocess.SubprocessError):
            pass
        candidates += sorted(root.glob("**/*.dSYM"))
    for path in candidates:
        path = path.resolve()
        if not any(path.is_relative_to(root) for root in DSYM_DIRS):
            continue
        dsyms = sorted(path.glob("dSYMs/*.dSYM")) if path.suffix == ".xcarchive" else [path]
        for dsym in dsyms:
            for dwarf in sorted((dsym / "Contents/Resources/DWARF").glob("*")):
                if dwarf_arch(dwarf, uuid):
                    return dwarf
    return None


def dwarf_arch(dwarf, uuid):
    """The architecture of `dwarf` whose UUID is `uuid`, or None."""
    try:
        out = subprocess.run(["dwarfdump", "--uuid", str(dwarf)], capture_output=True, text=True, timeout=30).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 3 and parts[0] == "UUID:" and parts[1].upper() == uuid.upper():
            return parts[2].strip("()")
    return None


def atos(dwarf, arch, offsets):
    """Names for `offsets` into the executable, in order; None where atos has none."""
    try:
        out = subprocess.run(["atos", "-o", str(dwarf), "-arch", arch, "-l", hex(TEXT_BASE)]
                             + [hex(TEXT_BASE + o) for o in offsets],
                             capture_output=True, text=True, timeout=60).stdout.splitlines()
    except (OSError, subprocess.SubprocessError):
        return [None] * len(offsets)
    # atos echoes an address it cannot name.
    return [None if not line or line.startswith("0x") else line for line in out] + [None] * (len(offsets) - len(out))


def parse_frame(line):
    """("Switchboard", 0x1234) from "Switchboard +0x1234 ..."; (None, None) if it is not one."""
    parts = line.split(" ", 2)
    if len(parts) >= 2 and parts[1].startswith("+0x"):
        try:
            return parts[0], int(parts[1][3:], 16)
        except ValueError:
            pass
    return None, None


def symbolicate(events, find=find_dwarf, name=atos):
    """Rewrites the executable's frames in each event's `stack` with names from
    its dSYM, and sets `app_frame` to the innermost of them."""
    by_uuid = {}
    for e in events:
        if e.get("stack") and e.get("uuid"):
            by_uuid.setdefault(e["uuid"], []).append(e)
    for uuid, items in by_uuid.items():
        dwarf = find(uuid)
        arch = dwarf_arch(dwarf, uuid) if dwarf else None
        offsets = sorted({o for e in items for image, o in map(parse_frame, e["stack"]) if image == EXECUTABLE})
        names = dict(zip(offsets, name(dwarf, arch, offsets))) if dwarf and arch and offsets else {}
        for e in items:
            stack = []
            for line in e["stack"]:
                image, offset = parse_frame(line)
                named = names.get(offset) if image == EXECUTABLE else None
                stack.append(f"{EXECUTABLE} {named}" if named else line)
            e["stack"] = stack
    for e in events:
        if e.get("stack"):
            e["stack"] = [clean_frame(line) for line in e["stack"] if isinstance(line, str)]
        e["app_frame"] = app_frame(e.get("stack") or [])


def clean_frame(line):
    """A frame line safe to put in the agent's prompt: one line, no backticks,
    only ordinary symbol characters, at most FRAME_MAX long."""
    return "".join(c for c in line if c in SAFE_CHARS)[:FRAME_MAX]


def app_frame(stack):
    """The innermost frame in Switchboard's own code, shortened to its function."""
    for line in stack:
        image, _ = parse_frame(line)
        if image == EXECUTABLE:
            return line  # Not named: "Switchboard +0x..." is the best there is.
        if line.startswith(EXECUTABLE + " "):
            return line[len(EXECUTABLE) + 1:].split(" (in ")[0]
    return None


def blame(event):
    """What a hang is grouped and titled by: its span, else its app frame."""
    return event.get("span") or event.get("app_frame") or "unknown"


def stack_block(event):
    stack = event.get("stack") or []
    if not stack:
        return ""
    shown = stack[:STACK_FRAMES]
    more = f"\n... {len(stack) - len(shown)} more" if len(stack) > len(shown) else ""
    return f"\n\nMain thread when it was noticed ({event['time']}):\n\n```\n" + "\n".join(shown) + more + "\n```"


def hang_findings(window, all_events):
    findings = []
    hangs = [e for e in window if e["kind"] == "hang"]
    acted = [e for e in hangs if e.get("active") and e.get("ms", 0) >= HANG_ACT_MS]
    by_blame = {}
    for e in acted:
        by_blame.setdefault(blame(e), []).append(e)
    for culprit, items in sorted(by_blame.items()):
        worst = max(items, key=lambda e: e["ms"])
        versions = sorted({e["version"] for e in items})
        findings.append({
            "versions": versions,
            "signature": f"hang:{culprit}",
            "kind": "hang",
            "severity": 2,
            "title": f"Main thread hung {len(items)}x (worst {worst['ms'] / 1000:.1f} s) during `{culprit}`",
            "evidence": (f"Hangs of at least {HANG_ACT_MS} ms while Switchboard was frontmost, grouped by "
                         f"the Perf span open on the main thread when the hang was noticed, else the "
                         f"innermost frame of Switchboard's own code on its stack; `unknown` means "
                         f"neither. Versions: {', '.join(versions)}. Times: "
                         + ", ".join(e["time"] for e in items[:10]) + stack_block(worst)),
        })
    # A hangOngoing with no hang after it: the app never recovered.
    for e in [e for e in window if e["kind"] == "hangOngoing"]:
        recovered = any(h["kind"] == "hang" and h.get("span") == e.get("span") and h.get("ms", 0) >= e.get("ms", 0)
                        and dt.timedelta(0) <= h["_time"] - e["_time"] <= dt.timedelta(hours=1)
                        for h in all_events)
        if not recovered:
            culprit = blame(e)
            findings.append({
                "versions": [e["version"]],
                "signature": f"stuck:{culprit}",
                "kind": "stuck",
                "severity": 1,
                "title": f"Main thread stuck and never recovered during `{culprit}` (force-quit or killed)",
                "evidence": (f"hangOngoing at {e['time']} in {e['version']} with no matching hang event after it."
                             + stack_block(e)),
            })
    return findings, len(hangs), len(acted)


def memory_findings(window, baseline):
    now = [e["mb"] for e in window if e["kind"] == "memory" and "mb" in e]
    before = [e["mb"] for e in baseline if e["kind"] == "memory" and "mb" in e]
    if not now:
        return [], None
    peak = max(now)
    summary = {"peak_mb": peak, "baseline_p95_mb": p95(before) if before else None}
    grew = len(before) >= MIN_BASELINE_SAMPLES and peak > MEMORY_RATIO * p95(before) and peak - p95(before) > MEMORY_MIN_MB
    if grew or peak > MEMORY_CEILING_MB:
        return [{
            "versions": sorted({e["version"] for e in window if e["kind"] == "memory"}),
            "signature": "memory",
            "kind": "memory",
            "severity": 4,
            "title": f"Memory footprint peaked at {peak:.0f} MB",
            "evidence": (f"Baseline p95 {summary['baseline_p95_mb'] or 0:.0f} MB over {len(before)} samples. "
                         f"Sampled every 10 minutes; a steady climb points at a leak."),
        }], summary
    return [], summary


# MARK: Crash reports and MetricKit


def is_switchboard_report(path):
    if not path.name.startswith("Switchboard"):
        return False
    try:
        header = json.loads(path.read_text(errors="replace").partition("\n")[0])
    except ValueError:
        return True  # Not .ips JSON (e.g. .hang, .spin); the name is enough.
    return header.get("bundleID") == BUNDLE_ID or header.get("app_name") == "Switchboard" or header.get("name") == "Switchboard"


def summarize_ips(path):
    text = path.read_text(errors="replace")
    head, _, body = text.partition("\n")
    try:
        header, report = json.loads(head), json.loads(body)
    except ValueError:
        return {"version": "?", "exception": "?", "frames": [], "signature_frame": path.name}
    images = report.get("usedImages", [])
    threads = report.get("threads", [])
    crashed = next((t for t in threads if t.get("triggered")), threads[0] if threads else {})
    frames, app_frame = [], None
    for frame in crashed.get("frames", [])[:25]:
        image = images[frame["imageIndex"]].get("name", "?") if frame.get("imageIndex", -1) < len(images) else "?"
        symbol = frame.get("symbol", f"+{frame.get('imageOffset', 0)}")
        frames.append(f"{image}: {symbol}")
        if app_frame is None and image == "Switchboard" and "symbol" in frame:
            app_frame = symbol
    exception = report.get("exception", {})
    return {
        "version": f"{header.get('app_version', '?')} ({header.get('build_version', '?')})",
        "exception": " ".join(filter(None, [exception.get("type"), exception.get("signal"),
                                            report.get("termination", {}).get("indicator")])),
        "frames": frames,
        "signature_frame": app_frame or (frames[0] if frames else path.name),
    }


def crash_findings(reports_dir, seen):
    findings, new = [], []
    directory = Path(reports_dir)
    if not directory.is_dir():
        return findings, new
    grouped = {}
    for path in sorted(directory.iterdir()):
        if path.name in seen or not path.is_file() or not is_switchboard_report(path):
            continue
        new.append(path.name)
        summary = summarize_ips(path) if path.suffix == ".ips" else \
            {"version": "?", "exception": path.suffix.lstrip("."), "frames": [], "signature_frame": path.suffix}
        key = f"crash:{summary['exception']}:{summary['signature_frame']}"
        grouped.setdefault(key, []).append((path, summary))
    for key, items in grouped.items():
        path, summary = items[0]
        findings.append({
            "versions": sorted({s["version"] for _, s in items}),
            "signature": key,
            "kind": "crash",
            "severity": 1,
            "title": f"Crash x{len(items)}: {summary['exception']} at `{summary['signature_frame']}`",
            "evidence": (f"Version {summary['version']}. Crashed thread, top frames:\n"
                         + "\n".join(f"    {f}" for f in summary["frames"][:15])),
            "files": [str(p) for p, _ in items],
        })
    return findings, new


def metrickit_findings(health_dir, seen):
    findings, new = [], []
    for path in sorted(Path(health_dir).glob("metrickit-diagnostics-*.json")):
        if path.name in seen:
            continue
        new.append(path.name)
        payload = load_json(path, {})
        kinds = [k for k in ("crashDiagnostics", "hangDiagnostics", "cpuExceptionDiagnostics",
                             "diskWriteExceptionDiagnostics", "appLaunchDiagnostics") if payload.get(k)]
        if kinds:
            findings.append({
                "signature": f"metrickit:{'+'.join(kinds)}:{path.name}",
                "kind": "metrickit",
                "severity": 2,
                "title": f"MetricKit diagnostics: {', '.join(kinds)}",
                "evidence": "MetricKit call-stack trees; read the file. Frames carry binary UUIDs and offsets.",
                "files": [str(path)],
            })
    return findings, new


# MARK: Commands


def collect(args):
    state = load_json(args.state, {})
    run_time = now_utc()
    since = parse_time(state["last_run"]) if state.get("last_run") else run_time - FIRST_WINDOW
    seen_reports = set(state.get("seen_reports", []))
    seen_metrickit = set(state.get("seen_metrickit", []))

    events = read_events(args.health) if Path(args.health).is_dir() else []
    window = [e for e in events if since < e["_time"] <= run_time]
    baseline = [e for e in events if since - BASELINE < e["_time"] <= since]
    symbolicate([e for e in window if e["kind"] in ("hang", "hangOngoing")])

    findings = []
    crashes, new_reports = crash_findings(args.reports, seen_reports)
    diagnostics, new_metrickit = metrickit_findings(args.health, seen_metrickit) if Path(args.health).is_dir() else ([], [])
    hangs, hang_count, acted_hangs = hang_findings(window, events)
    spans, table = span_findings(window, baseline)
    memory, memory_summary = memory_findings(window, baseline)
    findings = crashes + diagnostics + hangs + spans + memory

    attempts = state.get("attempts", {})
    findings = [f for f in findings if not fixed_already(f, attempts)]
    for finding in findings:
        tried = attempts.get(finding["signature"], {}).get("count", 0)
        finding["attempts"] = tried
        finding["needs_human"] = tried >= MAX_ATTEMPTS
        finding["previous"] = attempts.get(finding["signature"], {}).get("outcome")
    findings.sort(key=lambda f: (f["needs_human"], f["severity"]))
    actionable = [f for f in findings if not f["needs_human"]]

    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    pending = {"last_run": run_time.isoformat(), "seen_reports": sorted(seen_reports | set(new_reports)),
               "seen_metrickit": sorted(seen_metrickit | set(new_metrickit))}
    versions = sorted({e["version"] for e in window})
    (out / "findings.json").write_text(json.dumps({
        "window": {"since": since.isoformat(), "until": run_time.isoformat()},
        "versions": versions,
        "findings": findings,
        "spans": table,
        "hangs": {"all": hang_count, "acted": acted_hangs},
        "memory": memory_summary,
        "pending_state": pending,
    }, indent=2))
    (out / "report.md").write_text(render(since, run_time, versions, findings, table, hang_count, memory_summary, len(window)))
    print(f"{len(actionable)} actionable, {len(findings) - len(actionable)} left for a person, {len(window)} events")
    return 3 if actionable else 0


def render(since, until, versions, findings, table, hang_count, memory, event_count):
    lines = [f"# Switchboard health, {since:%Y-%m-%d %H:%M} to {until:%Y-%m-%d %H:%M} UTC", ""]
    lines.append(f"{event_count} events from {', '.join(versions) or 'no running version'}; "
                 f"{hang_count} hang(s) recorded.")
    if memory:
        lines.append(f"Memory peak {memory['peak_mb']:.0f} MB.")
    lines.append("")
    if not findings:
        lines.append("No findings.")
    for f in findings:
        tag = " (tried twice; needs a person)" if f["needs_human"] else (f" (attempt {f['attempts'] + 1})" if f["attempts"] else "")
        lines += [f"## {f['title']}{tag}", "", f"`{f['signature']}`", "", f["evidence"], ""]
        if f.get("previous"):
            lines += [f"Last attempt: {f['previous']}", ""]
        for path in f.get("files", []):
            lines.append(f"- {path}")
        lines.append("")
    if table:
        lines += ["## Spans", "", "| span | n | median ms | p95 ms | baseline p95 ms |", "|---|---|---|---|---|"]
        fmt = lambda v: "" if v is None else f"{v:.0f}"
        for row in table:
            lines.append(f"| {row['name']} | {row['n']} | {fmt(row['median'])} | {fmt(row['p95'])} | {fmt(row['baseline_p95'])} |")
    return "\n".join(lines) + "\n"


def record(args):
    state = load_json(args.state, {})
    run = load_json(Path(args.out) / "findings.json", {})
    state.update(run.get("pending_state", {}))
    outcome = load_json(args.outcome, {}) if args.outcome else {}
    attempts = state.setdefault("attempts", {})
    stamp = now_utc().isoformat()
    for signature in outcome.get("signatures", []):
        entry = attempts.setdefault(signature, {"count": 0})
        entry["last"] = stamp
        entry["outcome"] = f"{outcome.get('action', '?')}: {outcome.get('summary', '')}".strip()
        # A released fix earns a fresh start; if it recurs, that counts anew.
        if outcome.get("action") == "released":
            entry["count"] = 0
            entry["fixed_in"] = outcome.get("version")
        else:
            entry["count"] = entry.get("count", 0) + 1
    if outcome.get("action") == "released":
        state["last_release"] = stamp
    Path(args.state).parent.mkdir(parents=True, exist_ok=True)
    tmp = Path(str(args.state) + ".tmp")
    tmp.write_text(json.dumps(state, indent=2))
    os.replace(tmp, args.state)
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("collect", "record"):
        p = sub.add_parser(name)
        p.add_argument("--out", required=True)
        p.add_argument("--state", default=str(DEFAULT_STATE))
        if name == "collect":
            p.add_argument("--health", default=str(DEFAULT_HEALTH))
            p.add_argument("--reports", default=str(DEFAULT_REPORTS))
        else:
            p.add_argument("--outcome")
    args = parser.parse_args()
    return collect(args) if args.command == "collect" else record(args)


if __name__ == "__main__":
    sys.exit(main())
