"""Local, independent quest-stream comparison. Never export reference steps."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

import reference_order as guide


def controls(lines, tags):
    """Only unambiguous XP goals and binding/flight stops. Ignore XP conditions."""
    point = None
    for position, line in enumerate(lines):
        if not guide.active(line, tags):
            continue
        text = re.split(r">>|<<|--", line.strip(), 1)[0].strip()
        m = re.fullmatch(r"\.goto\s+(\d+)/(\d+),(-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?)(?:,.*)?", text)
        if m:
            point = [float(x) for x in m.groups()]
        elif re.match(r"^\.(home|fp)\b", text):
            yield position, dict(kind=text.split()[0][1:], point=point)
        else:
            m = re.fullmatch(r"\.xp\s+(\d+)([.+-]\d+)?", text)
            if m and 1 <= int(m[1]) <= 60:
                yield position, dict(kind="xp", level=int(m[1]), offset=m[2] or "")


def schedule(events, cap=20):
    """Move only an unstarted pickup. Preserve all work and charge the new approach."""
    order = list(events)
    peak = count = 0
    for a in order:
        count += (a.get("k") == 0) - (a.get("k") == -1)
        peak = max(peak, count)
    moved = set()
    while True:
        log = {}
        for pos, a in enumerate(order):
            if "q" not in a:
                continue
            q = a["q"]
            if a["k"] == 0:
                log[q] = pos
            elif a["k"] == -1:
                del log[q]
            else:
                log[q] = None
            if len(log) <= cap:
                continue
            choices = {qid for qid, idx in log.items() if idx is not None and qid not in moved}
            next_work = {}
            for j in range(pos+1, len(order)):
                qid = order[j].get("q")
                if qid in choices:
                    next_work.setdefault(qid, j)
            if not next_work:
                raise ValueError("cannot repair quest log without dropping work")
            delayed = max(next_work, key=next_work.get)
            pickup = order.pop(log[delayed])
            order.insert(next_work[delayed]-1, pickup)
            moved.add(delayed)
            break
        else:
            if log:
                raise ValueError("incomplete schedule")
            return order, peak, len(moved)


def parse(bodies, tags):
    timeline = []
    rows, stats = guide.events(bodies, tags, timeline=timeline, controls=controls)
    keep = set(rows)
    actions = [a for a in timeline if "q" not in a or (a["q"], a["k"]) in keep]
    assert [(a["q"], a["k"]) for a in actions if "q" in a] == rows
    stats["xpGoals"] = sum(a.get("kind") == "xp" for a in actions)
    return actions, stats


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("reports", type=Path, nargs="+")
    parser.add_argument("--group", required=True)
    parser.add_argument("--start", required=True)
    parser.add_argument("--end", required=True)
    parser.add_argument("--alias", action="append", default=[])
    args = parser.parse_args()
    tags = set("alliance,nightelf,hunter,forever,era,softcore".split(","))
    chapters = guide.read_archive(args.archive, tags)
    aliases = dict(item.split("=", 1) for item in args.alias)
    bodies = list(guide.chain(chapters, (args.group, args.start), tags, aliases))
    if not re.search(r"^#name " + re.escape(args.end) + r"\s*$", bodies[-1], re.M):
        parser.error("chapter chain did not reach requested end")
    order, stats = parse(bodies, tags)
    with tempfile.TemporaryDirectory() as tmp:
        source = Path(tmp) / "stream.json"
        source.write_text(json.dumps(order))
        command = [os.environ.get("LUA", "lua"), Path(__file__).with_suffix(".lua"), source]
        # Drop unavailable quests before counting slots. No reference order
        # leaves this process and its private temporary directory.
        solo = json.loads(subprocess.check_output([*command, "--filter"]))
        eligible = set(solo["ids"])
        if not eligible:
            parser.error("no complete solo reference work")
        actions = [a for a in order if "q" not in a or a["q"] in eligible]
        order, stats["soloPeak"], stats["deferredPickups"] = schedule(actions)
        source.write_text(json.dumps(order))
        result = json.loads(subprocess.check_output([*command, *args.reports]))
        result["coverage"]["excluded"] = solo["excluded"]
    result["parsed"] = stats
    print(json.dumps(result, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
