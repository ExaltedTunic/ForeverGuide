"""Find opportunities at earlier stops using a strict --audit-journey report."""
import argparse
import json
from math import hypot, inf
from pathlib import Path


def load(path):
    run = json.loads(path.read_text(encoding="utf8"))
    if (run.get("profile") != "strict" or not run.get("targetSeconds") or
            run.get("stall") or run.get("recoveries") or run.get("coverage") or
            len(run.get("audit", {}).get("rows", [])) != len(run["actions"])):
        raise ValueError("expected a completed strict --audit-journey report")
    return run


def distance(origin, point):
    if (origin["zone"] != point["zoneId"] or not origin.get("dx") or
            not origin.get("dy")):
        return inf
    return hypot((point["x"]-origin["x"])*origin["dx"],
                 (point["y"]-origin["y"])*origin["dy"]) / 100


def review(run):
    """A return is suspect only if *every* stop on it was already available.

    Index the places we actually left. A new level, a full log, a service
    stop or intervening work on the same quest can invalidate the evidence.
    Use one-based action numbers to match the Lua journal.
    """
    audit, actions = run["audit"], run["actions"]
    rows, radius = audit["rows"], audit["radius"]
    limit = audit["capacity"] - audit["reserve"]
    picked = {a["questId"] for a in actions if a["kind"] == "Accept"}
    passed, returns, missed = {}, [], []
    covered = set()
    for i, row in enumerate(rows):
        if row["slots"] < limit:
            for q in row["near"]:
                if q not in picked:
                    passed.setdefault(q, i+1)
        if distance(row, actions[i]) < 2*radius:
            continue
        # Compare the first subsequent visit with this departure. Crossing
        # a zone boundary also ends the visit even on small maps.
        j = i + 1
        while j < len(rows) and distance(row, actions[j]) > radius:
            j += 1
        if j == len(rows) or j in covered:
            continue
        end = j+1
        while end < len(rows) and distance(row, actions[end]) <= radius:
            end += 1
        covered.update(range(j, end))
        peak = max(r["slots"] for r in rows[i:j+1])
        earlier = {a["questId"] for a in actions[i:j]}
        possible, pickups = True, 0
        for k in range(j, end):
            q, kind = actions[k]["questId"], actions[k]["kind"]
            if q in earlier or not rows[k]["ordinary"]:
                possible = False
            elif kind == "Accept":
                if (q in row["near"] and
                        max(r["slots"] for r in rows[i:k+1]) < limit):
                    missed.append(dict(quest=q, departure=i+1, pickup=k+1))
                    pickups += 1
                else:
                    possible = False
            elif kind == "TurnIn":
                possible &= q in row["ready"]
            else:
                possible &= q in row["held"] and q not in row["ready"]
            earlier.add(q)
        after = rows[end] if end < len(rows) else None
        if (possible and peak + pickups <= limit and after
                and row["unlocks"] == after["unlocks"] and row["camps"] == after["camps"]
                and rows[end-1]["level"] == row["level"]
                and all(r["walk"] for r in rows[j:end])):
            returns.append(dict(zone=row["zone"], departure=i+1, first=j+1, last=end))
    return dict(missedPickups=missed, wastedTripCandidates=returns,
                unusedOffers=[dict(quest=q, departure=i) for q,i in sorted(passed.items())])


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("journey", type=Path)
    print(json.dumps(review(load(cli.parse_args().journey)), indent=2))
