#!/usr/bin/env python3
"""Build optional solo trip advice from a local, unassisted strict journey."""

import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
LIVE = Path("Addon/Data/Live/Itinerary.lua")
LUA = os.environ.get("LUA", "lua")


def stage(root):
    """Isolate unverified advice from the installation and concurrent tests."""
    for folder in ("Addon/Core", "Addon/Data", "Addon/UI", "Addon/Data/Live", "tools"):
        (root / folder).mkdir(parents=True, exist_ok=True)
        for src in (ROOT / folder).glob("*.lua"):
            if src.name == LIVE.name and folder == "Addon/Data/Live":
                continue
            dest = root / folder / src.name
            try:
                dest.symlink_to(src)
            except OSError:
                shutil.copyfile(src, dest)
    (root / LIVE).write_text("-- Control without trip advice.\n")


def run(root, *args, output=None):
    if output is None:
        subprocess.run(args, cwd=root, check=True)
    else:
        with output.open("wb") as out:
            subprocess.run(args, cwd=root, stdout=out, check=True)


def simulate(root, logs, character, level, name, campaign=False):
    profile = {"character": character, "combat": "classic"}
    if campaign:
        profile["campSeconds"] = 60
    config = root / "profile.json"
    config.write_text(json.dumps(profile))
    report = logs / (name + ".json")
    run(root, LUA, "tools/sim_progression.lua", "--journey" if campaign else "--audit-journey",
        report, "strict", str(level), config)
    return json.loads(report.read_bytes())


def action_key(action):
    return action["questId"], 9 if action["kind"] == "TurnIn" else action["objectiveIndex"]


def validate(base, trial, order):
    """Compare actual published actions, never just the C++ estimate."""
    for result in (base, trial):
        if (result["profile"] != "strict" or result.get("stall") or result.get("recoveries")
                or result.get("coverage") or result["level"] != result["targetLevel"]
                or not result.get("targetSeconds") or result["terrain"]["control"]):
            raise ValueError("incomplete or assisted replay")
    for key in ("dataVersion", "tuningVersion", "observations", "targetLevel"):
        if base[key] != trial[key]:
            raise ValueError("unmatched " + key)
    if base["terrain"]["version"] != trial["terrain"]["version"]:
        raise ValueError("terrain changed")
    if trial["targetSeconds"] >= base["targetSeconds"]:
        raise ValueError("no elapsed time saving")
    if trial.get("camps", {}).get("fights", 0) > base.get("camps", {}).get("fights", 0):
        raise ValueError("more camp fights")
    if order is None:  # The ordinary planner owns the continuation.
        return
    if trial.get("camps") or trial["combat"]["fights"] > base["combat"]["fights"]:
        raise ValueError("extra combat")
    expected = [row for row in order if row[0]]
    if Counter(expected) != Counter(map(action_key, base["actions"])):
        raise ValueError("different quest work")
    used = trial.get("itinerary", {})
    if (list(map(action_key, trial["actions"])) != expected or used.get("repairs") != 0
            or used.get("actions") != len(expected)):
        raise ValueError("the addon diverged from the proposed order")
    positions = [i - n for n, i in enumerate(i for i, row in enumerate(order) if not row[0])]
    if [b["index"] for b in used["binds"]] != positions:
        raise ValueError("the addon skipped a bind")


def validate_continuation(base, prefix, full):
    validate(base, full, None)
    if (full["actions"][:len(prefix["actions"])] != prefix["actions"]
            or full.get("itinerary") != prefix.get("itinerary")
            or full["milestones"][str(prefix["level"])] != prefix["targetSeconds"]):
        raise ValueError("campaign departed from the validated prefix")


def search(root, logs, args, base):
    world = root / "world"
    run(root, LUA, "tools/itinerary_export.lua", logs / "control.json", output=world)
    with (root / "bounds.txt").open("w") as out:
        for a, row in zip(base["actions"], base["audit"]["rows"], strict=True):
            if a["kind"] != "TurnIn":
                print(*action_key(a), row["level"], file=out)
    binary = root / ("search.exe" if os.name == "nt" else "search")
    run(root, os.environ.get("CXX", "c++"), "-std=c++17", "-O3",
        ROOT / "tools/itinerary_search.cpp", "-o", binary)
    run(root, binary, str(args.target), str(args.iterations), str(args.seed))
    return root / ("sequence" if args.no_binds else "with_inns")


def build(root, args):
    logs = ROOT / "build" / "itinerary" / args.character
    logs.mkdir(exist_ok=True, parents=True)
    stage(root)
    base = simulate(root, logs, args.character, args.target, "control")
    if args.target == 41:
        full = simulate(root, logs, args.character, 60, "control60", True)
    order = args.order or search(root, logs, args, base)
    raw = order.read_bytes()
    rows = [tuple(map(int, line.split())) for line in raw.splitlines()]
    key = hashlib.sha256(raw + base["dataVersion"].encode() + base["terrain"]["version"].encode()).hexdigest()[:16]
    candidate = root / LIVE
    run(root, LUA, "tools/itinerary_compile.lua", logs / "control.json", order, key, output=candidate)
    trial = simulate(root, logs, args.character, args.target, "trial")
    validate(base, trial, rows)
    if args.target == 41:
        validate_continuation(full, trial, simulate(root, logs, args.character, 60, "trial60", True))
    (logs / "validated.order").write_bytes(raw)
    candidate.replace(ROOT / LIVE)
    print(f"Validated {args.character} through {args.target}. Saved "
          f"{base['targetSeconds'] - trial['targetSeconds']:.0f} modeled seconds.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--character", choices=["NightElfHunter", "NightElfDruid", "OrcHunter"],
                        default="NightElfHunter")
    parser.add_argument("--target", type=int, default=41, help="2 to 41, shorter runs for testing")
    parser.add_argument("--order", type=Path, help="revalidate a previously saved order")
    parser.add_argument("--iterations", type=int, default=65000)
    parser.add_argument("--seed", type=int, default=9)
    parser.add_argument("--no-binds", action="store_true")
    args = parser.parse_args()
    if not 2 <= args.target <= 41 or args.iterations < 0:
        parser.error("invalid level or search budget")
    if args.order:
        args.order = args.order.resolve(strict=True)
    build_dir = ROOT / "build"
    build_dir.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=build_dir) as temp:
        build(Path(temp), args)


if __name__ == "__main__":
    main()
