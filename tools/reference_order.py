"""Evaluate shared quest actions across a local guide and strict 1-60 replays.

Only the aggregate comparison goes to stdout. The input archive is read as
text, never executed. This offline approximation does not simulate guide UI,
conditional script execution or unmatched travel.
"""
import argparse
from collections import Counter, defaultdict
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import zipfile


def active(line, tags):
    """Filter simple slash alternatives and whitespace conjunctions at 1x."""
    if "<<" not in line:
        return True
    expr = line.split("<<", 1)[1].split("--")[0].lower().strip()
    expr = re.sub(r"xprate\s*>\s*1(?:\.\d+)?", "false", expr)
    return any(all((t[1:] not in tags if t.startswith("!") else t in tags)
                   for t in option.split()) for option in expr.split("/") if option.strip())


def read_archive(path, tags):
    chapters = {}
    with zipfile.ZipFile(path) as archive:
        for file in archive.infolist():
            if not file.filename.lower().endswith(".lua"):
                continue
            source = archive.read(file).decode("utf-8-sig").replace("\r", "")
            for body in re.split(r"\bRegisterGuide\s*\(\s*\[\[", source)[1:]:
                body = body.split("]]", 1)[0]
                header = body.split("\nstep", 1)[0]
                group = re.search(r"^#group (.+)$", header, re.M)
                name = re.search(r"^#name (.+)$", header, re.M)
                if not group or not name:
                    continue
                if any(not active(line, tags) for line in header.splitlines()
                       if line.strip().startswith("<<")):
                    continue
                key = (group[1].strip(), name[1].strip())
                if key in chapters:
                    raise ValueError("ambiguous chapter " + str(key))
                chapters[key] = body
    return chapters


def chapter_key(group, value):
    parts = value.strip().rsplit(chr(92), 1)
    return tuple(parts) if len(parts) == 2 else (group, parts[0])


def expand(chapters, key, tags, stack=()):
    if key in stack:
        raise ValueError("cyclic include")
    lines = []
    for line in chapters[key].splitlines():
        if not line.lstrip().startswith("#include "):
            lines.append(line)
            continue
        if not active(line, tags):
            continue
        source, _, section = line.strip()[9:].split("<<", 1)[0].strip().partition("@")
        text = expand(chapters, chapter_key(key[0], source), tags, stack + (key,))
        if section:
            start, stop = section.split("-", 1)
            text = text[text.index("#label " + start):text.index("#label " + stop)]
            if not text:
                raise ValueError("empty include")
        lines.append(text)
    return "\n".join(lines)


def chain(chapters, key, tags, aliases):
    """Follow the first matching 1x branch. Never silently skip a broken link."""
    visited = set()
    while key:
        if key in visited:
            raise ValueError("cyclic next chapter")
        visited.add(key)
        yield expand(chapters, key, tags)
        options = []
        for line in chapters[key].splitlines():
            if line.startswith("#next ") and active(line, tags):
                for item in line[6:].split("<<", 1)[0].split(";"):
                    group, name = chapter_key(key[0], item)
                    options.append((group, aliases.get(name, name)))
        key = next((k for k in options if k in chapters), None)
        if options and key is None:
            raise ValueError("unresolved next chapter " + str(options))


def events(bodies, tags, completed_in=None, timeline=None, controls=None):
    """Record the first explicit progress command per objective per pickup."""
    held, done, rows = {}, set(), []
    counts = Counter()
    for body in bodies:
        counts["chapters"] += 1
        for step in re.split(r"^\s*step\b", body, flags=re.M)[1:]:
            lines = step.splitlines()
            if not lines or not active(lines[0], tags):
                continue
            cmds = []
            extra = dict(controls(lines[1:], tags)) if controls else {}
            for position, line in enumerate(lines[1:]):
                if position in extra:
                    cmds.append((None, 0, extra[position]))
                m = re.match(r"\s*\.([a-zA-Z]+)\s*(\d+)?(?:,(\d+))?", line)
                if m and active(line, tags):
                    cmds.append((m[1].lower(), int(m[2] or 0), int(m[3] or 0)))
            if any(t in {"dungeon", "skill"} or
                   (t in {"isonquest", "isquestcomplete"} and q not in held) or
                   (t == "isquestturnedin" and q not in done) or
                   (t == "isnotonquest" and q in held) or
                   (t == "isquestavailable" and q in done) for t, q, _ in cmds):
                continue
            if timeline is not None:
                if any(cmd == "group" for cmd, _, _ in cmds):
                    counts["groupStepsExcluded"] += 1
                    continue
            for cmd, q, index in cmds:
                if cmd is None:
                    timeline.append(index)
                    continue
                previous_count = len(rows)
                if not q or q in done:
                    continue
                if cmd == "accept" and q not in held:
                    held[q] = set()
                    rows.append((q, 0))
                elif cmd == "complete" and q in held and index and index not in held[q]:
                    held[q].add(index)
                    rows.append((q, index))
                elif cmd == "abandon" and q in held:
                    del held[q]
                    rows = [r for r in rows if r[0] != q]
                    if timeline is not None:
                        timeline[:] = [a for a in timeline if a.get("q") != q]
                elif cmd == "turnin" and q in held:
                    del held[q]
                    done.add(q)
                    if completed_in is not None:
                        completed_in[q] = counts["chapters"]
                    rows.append((q, -1))
                if timeline is not None and len(rows) > previous_count:
                    timeline.append(dict(q=q, k=rows[-1][1], chapter=counts["chapters"]))
            counts["peakBeforeMatching"] = max(counts["peakBeforeMatching"], len(held))
    counts.update(turnIns=len(done), openQuests=len(held))
    return [r for r in rows if r[0] in done], dict(counts)


def key_of(a):
    return a["questId"], -1 if a["kind"] == "TurnIn" else a["objectiveIndex"]


def match(rows, reports):
    """Retain complete identical work only. Never invent missing objectives."""
    work = defaultdict(set)
    for q, k in rows:
        work[q].add(k)
    for report in reports:
        found = defaultdict(set)
        for a in report["actions"]:
            q, k = key_of(a)
            found[q].add(k)
        work = {q: ks for q, ks in work.items() if found.get(q) == ks}
    # A projected guide may overfill the Classic log. Remove the longest
    # lifetime at the first overflow from every order via the intersection.
    keep = set(work)
    while True:
        end = {q: i for i, (q, k) in enumerate(rows) if k == -1}
        log = {}
        for i, (q, k) in enumerate(rows):
            if q not in keep:
                continue
            if k == 0:
                log[q] = i
            elif k == -1:
                del log[q]
            if len(log) > 20:
                keep.remove(max(log, key=lambda v: (end[v] - log[v], -v)))
                break
        else:
            break
    actions = {key_of(a): a for a in reports[0]["actions"]}
    return [actions[q, k] for q, k in rows if q in keep], len(work) - len(keep)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("replays", type=Path, nargs="+")
    parser.add_argument("--group", required=True)
    parser.add_argument("--start", required=True)
    parser.add_argument("--end", required=True)
    parser.add_argument("--alias", action="append", default=[], metavar="OLD=NEW")
    parser.add_argument("--tags", default="alliance,nightelf,hunter,forever,era,softcore")
    args = parser.parse_args()
    if len(args.replays) < 2:
        parser.error("supply at least two strict reports")
    tags = set(args.tags.lower().split(","))
    chapters = read_archive(args.archive, tags)
    aliases = dict(item.split("=", 1) for item in args.alias)
    bodies = list(chain(chapters, (args.group, args.start), tags, aliases))
    if not re.search(r"^#name " + re.escape(args.end) + r"\s*$", bodies[-1], re.M):
        parser.error("chapter chain ended before the requested final chapter")
    completed_in = {}
    rows, stats = events(bodies, tags, completed_in)
    reports = [json.loads(p.read_bytes()) for p in args.replays]
    actions, stats["overCapacityRemoved"] = match(rows, reports)
    # Keep a position in the complete parsed quest stream so the comparison
    # can count legs that only became adjacent after filtering.
    positions = {pair: i for i, pair in enumerate(rows, 1)}
    actions = [dict(a, sourcePosition=positions[key_of(a)]) for a in actions]
    used = {completed_in[a["questId"]] for a in actions}
    stats["representedChapters"] = len(used)
    stats["lastMatchedChapter"] = max(used, default=0)
    compare = Path(__file__).resolve().with_name("compare_trips.lua")
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "matched.json"
        path.write_text(json.dumps({"actions": actions}))
        output = subprocess.check_output([os.environ.get("LUA", "lua"), compare,
                                          "--target", "60", path, *args.replays])
    result = json.loads(output)
    if result["quests"] != len({a["questId"] for a in actions}):
        raise ValueError("the replays disagree on action kinds or coordinates")
    print(json.dumps(dict(result, reference=stats)))


if __name__ == "__main__":
    main()
