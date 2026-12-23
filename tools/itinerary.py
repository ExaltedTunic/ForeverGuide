#!/usr/bin/env python3
"""Search solo quest trips and validate them with the live planner before installation."""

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


def simulate(root, logs, character, level, name, campaign=False, *, pace=None):
    profile = {"character": character, "combat": "classic"}
    if pace is not None:
        profile["campSeconds"] = pace
    elif campaign:
        profile["campSeconds"] = 60
        profile["legacyCampControl"] = True
    config = root / "profile.json"
    config.write_text(json.dumps(profile))
    report = logs / (name + ".json")
    run(root, LUA, "tools/sim_progression.lua", "--journey" if level == 60 else "--audit-journey",
        report, "strict", str(level), config)
    return json.loads(report.read_bytes())


def action_key(action):
    return action["questId"], 9 if action["kind"] == "TurnIn" else action["objectiveIndex"]


def validate_time(base, trial):
    """Require successful, comparable strict runs with an elapsed-time saving."""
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


def validate(base, trial, order):
    """Compare actual published actions, never just the C++ estimate."""
    validate_time(base, trial)
    if trial.get("camps", {}).get("fights", 0) > base.get("camps", {}).get("fights", 0):
        raise ValueError("more camp fights")
    if order is None:  # The ordinary planner owns the continuation.
        return
    if trial.get("camps") or trial["combat"]["fights"] > base["combat"]["fights"]:
        raise ValueError("extra combat")
    validate_order(base, trial, order)


def validate_order(base, trial, order):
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


def validate_campaign(base, seed, trial, order):
    """A different workload is legal only for the full quest-only campaign."""
    for result in (base, trial):
        if result["level"] != 60 or result["targetLevel"] != 60:
            raise ValueError("incomplete campaign")
    if trial.get("camps") or "campSeconds" in trial["observations"]:
        raise ValueError("solo campaign used camps")
    # Only the legacy comparison may enable paid camp visits. In particular,
    # keep profession, kill/drop XP, starter and timing inputs identical.
    observations = dict(base["observations"])
    camp_price = observations.pop("campSeconds", None)
    legacy = observations.pop("legacyCampControl", False)
    if (legacy and camp_price != 60) or (camp_price not in (None, 60) or (base.get("camps") and not camp_price)
            or observations.get("combat") != "classic"):
        raise ValueError("unsupported campaign comparison")
    validate(dict(base, observations=observations), trial, None)
    budget = base["combat"]["fights"] + base.get("camps", {}).get("fights", 0)
    if trial["combat"]["fights"] > min(seed["combat"]["fights"], budget):
        raise ValueError("extra combat")
    validate_order(seed, trial, order)


def prepare_search(root, source, target):
    world = root / "world"
    run(root, LUA, "tools/itinerary_export.lua", source, output=world)
    base = json.loads(source.read_bytes())
    levels = base["levels"] if target == 60 else [v["level"] for v in base["audit"]["rows"]]
    with (root / "bounds.txt").open("w") as out:
        for action, level in zip(base["actions"], levels, strict=True):
            if action["kind"] != "TurnIn":
                print(*action_key(action), level, file=out)
    binary = root / ("search.exe" if os.name == "nt" else "search")
    if not binary.exists():
        run(root, os.environ.get("CXX", "c++"), "-std=c++17", "-O3",
            ROOT / "tools/itinerary_search.cpp", "-o", binary)
    return binary, world


def search(root, args, source, target):
    binary, world = prepare_search(root, source, target)
    # Each new pass starts with the previous legal order. It can move
    # individual pickups independently and relocate entire zone visits.
    if target == 60:
        passes = [("initial", 37000, 0), ("visits", 0, 0), ("campaign", 31500, 12),
                  ("pace", 26000, -6), ("pace", 33000, 30)]
    else:
        passes = [("initial", 65000, 0)]
        if args.refine:
            passes.append(("campaign", 24000, 12))
    prefix = world.read_bytes().rsplit(b"ROUTE", 1)[0]
    for index, (name, iterations, offset) in enumerate(passes):
        if args.iterations is not None and iterations:
            iterations = args.iterations
        intermediate = index < len(passes)-1
        flags = ["sequence"] if intermediate or args.no_binds else []
        run(root, binary, str(target), str(iterations), str(args.seed + offset), name, *flags)
        if intermediate:
            rows = (root / "sequence").read_bytes()
            count = len(rows.splitlines())
            world.write_bytes(prefix + f"ROUTE {count}\n".encode() + rows)
    order = root / ("sequence" if args.no_binds else "with_inns")
    if target == 60:
        adjusted = root / "adjusted.order"
        run(root, LUA, "tools/itinerary_bridges.lua", source, order, output=adjusted)
        order = adjusted
    return order


def compile_order(root, source, order):
    base = json.loads(source.read_bytes())
    raw = order.read_bytes()
    key = hashlib.sha256(raw + base["dataVersion"].encode()
                         + base["terrain"]["version"].encode()).hexdigest()[:16]
    run(root, LUA, "tools/itinerary_compile.lua", source, order, key, output=root / LIVE)
    return [tuple(map(int, line.split())) for line in raw.splitlines()]


def short_route(root, logs, args, target, saved):
    base = simulate(root, logs, args.character, target, "control")
    if target == 41:
        full = simulate(root, logs, args.character, 60, "control60", True)
    source = logs / "control.json"
    order = saved or search(root, args, source, target)
    rows = compile_order(root, source, order)
    trial = simulate(root, logs, args.character, target, "trial")
    validate(base, trial, rows)
    if target == 41:
        validate_continuation(full, trial, simulate(root, logs, args.character, 60, "trial60", True))
    return order, base, trial


def campaign_seed(root, logs, baseline):
    # Some data builds have different starting quests and XP. Retry with
    # a shorter fixed opening and smaller batches before giving up.
    source = logs / "seed60.json"
    for options in [("12", "6", "6"), ("10", "4", "7"), ("9", "6", "7")]:
        try:
            run(root, LUA, "tools/itinerary_seed.lua", baseline, *options, output=source)
        except subprocess.CalledProcessError as error:
            if error.returncode != 3:
                raise
        else:
            return source
    raise ValueError("no quest-only seed to 60, leaving the installed route unchanged")


def compact(root, args, source, order):
    """Reopen verified visits with their binds. Never treat a bind as a quest."""
    binary, world = prepare_search(root, source, 60)
    prefix = world.read_bytes().rsplit(b"ROUTE", 1)[0]
    passes = []
    revisit = getattr(args, "revisit", False)
    if not args.transfers_only and not revisit:
        passes.extend([("join", 155000, 33), ("consolidate", 160000, 5),
                       ("explore", 260000, 113), ("windows", 20000, 40), ("settle", 160000, 22)])
    if not revisit:
        passes.extend([("transfers", 135000, 43), ("connections", 90000, 84)])
    if not args.transfers_only:
        passes.extend([("approaches", 95000, 113), ("combine", 80000, 34),
                       ("opening", 96000, 67)])
    for name, rounds, seed in passes:
        rows = order.read_bytes()
        world.write_bytes(prefix + f"ROUTE {len(rows.splitlines())}\n".encode() + rows)
        budget = rounds if args.iterations is None else args.iterations
        flags = ["sequence"] if args.no_binds else []
        run(root, binary, "60", str(budget), str(args.seed + seed - 9), name, *flags)
        order = root / (name + ".order")
        run(root, LUA, "tools/itinerary_bridges.lua", source, root / "sequence", output=order)
    # The new passes may improve the estimate but fail strict replay.
    # Retain earlier candidates from the same input, newest first.
    return [root / (name + ".order") for name, _, _ in reversed(passes)
            if name in ("opening", "combine", "approaches", "connections", "transfers", "settle", "windows")]


def validate_compaction(control, trial, rows):
    # An equal-work comparison against the quest-only run, independent of
    # the legacy camp price. A reduced crossing count alone is insufficient.
    validate(control, trial, rows)
    for key in ("questZoneChanges", "travelSeconds"):
        if trial[key] >= control[key]:
            raise ValueError("no saving in " + key)
    if (trial["milestones"]["41"] > control["milestones"]["41"]
            or trial["zoneTransitions"] > control["zoneTransitions"]):
        raise ValueError("slower opening or more transport transitions")


def optimize_campaign(root, logs, args, base, source):
    seed = json.loads(source.read_bytes())
    initial = args.order or args.start_order or search(root, args, source, 60)
    rows = compile_order(root, source, initial)
    control = simulate(root, logs, args.character, 60, "campaign")
    validate_campaign(base, seed, control, rows)
    if args.order:
        return initial, control
    prior = (root / LIVE).read_bytes()
    for candidate in compact(root, args, source, initial):
        name = candidate.stem
        try:
            rows = compile_order(root, source, candidate)
        except subprocess.CalledProcessError:
            print(f"Skipping {name} after failed compilation")
            continue
        try:
            trial = simulate(root, logs, args.character, 60, name)
        except subprocess.CalledProcessError as err:
            if err.returncode != 2:
                raise
            print(f"Rejected {name} after a stalled replay")
            continue
        try:
            validate_campaign(base, seed, trial, rows)
            validate_compaction(control, trial, rows)
        except ValueError as err:
            print(f"Rejected {name} ({err})")
            continue
        print(f"Quest-zone changes {control['questZoneChanges']} -> {trial['questZoneChanges']}, "
              f"saved {control['targetSeconds'] - trial['targetSeconds']:.0f} quest-only seconds")
        (logs / "campaign.json").replace(logs / "unmerged.json")
        shutil.copyfile(logs / (name + ".json"), logs / "campaign.json")
        return candidate, trial
    (root / LIVE).write_bytes(prior)
    print("No verified visit savings. Keeping the validated quest-only control.")
    return initial, control


def validate_exchanges(base, trial, pace):
    """Only earned, fully paid replacements may disappear from the quest order."""
    visits = trial.get("camps", {}).get("visits", [])
    if not visits or base.get("camps") or base["level"] != 60:
        raise ValueError("expected a quest-only control and at least one exchange")
    if trial["observations"] != dict(base["observations"], campSeconds=pace):
        raise ValueError("camp pace or character inputs changed")
    validate_time(base, dict(trial, observations=base["observations"]))
    paid, omitted = Counter(), set()
    fights = xp = 0
    for visit in visits:
        q = visit.get("replaces")
        n = visit["fights"]
        if (not q or q in omitted or n < 1 or visit["seconds"] != pace
                or visit["chargedSeconds"] < n * pace
                or not (n-1) * visit["xp"] < visit["xpNeeded"] <= n * visit["xp"]):
            raise ValueError("unverified exchange")
        paid[visit["level"]] += visit["chargedSeconds"]
        omitted.add(q)
        fights += n
        xp += n * visit["xp"]
    camps = trial["camps"]
    if (max(paid.values()) > 600 or sum(paid.values()) * 20 >= trial["targetSeconds"]
            or abs(sum(paid.values()) - camps["chargedSeconds"]) > 0.001
            or (fights, fights * pace, xp) != (camps["fights"], camps["seconds"], camps["xp"])):
        raise ValueError("camp time or XP outside budget")
    if not omitted <= {a["questId"] for a in base["actions"] if a["kind"] == "TurnIn"}:
        raise ValueError("unknown replacement")
    expected = [a for a in base["actions"] if a["questId"] not in omitted]
    if (trial["actions"] != expected or trial["itinerary"]["actions"] != len(expected)
            or trial["itinerary"]["repairs"] or trial["peakLog"] > 19
            or trial["completedQuests"] != base["completedQuests"] - len(omitted)):
        raise ValueError("unexpected quest order")
    for key in ("travelSeconds", "questZoneChanges", "zoneTransitions", "riskPenaltySeconds"):
        if trial[key] > base[key]:
            raise ValueError("regression in " + key)
    if (trial["combat"]["fights"] > base["combat"]["fights"]
            or trial["milestones"]["41"] > base["milestones"]["41"]):
        raise ValueError("extra quest fights or slower opening")
    for a, b in zip(base["itinerary"]["binds"], trial["itinerary"]["binds"], strict=True):
        index = sum(step["questId"] not in omitted for step in base["actions"][:a["index"]])
        if dict(a, index=index) != b:
            raise ValueError("changed hearth bind")


def stage_exchanges(root, logs, control, pace):
    source = logs / "quest-only.json"
    source.write_text(json.dumps(control))
    suffix = logs / "exchanges.lua"
    run(root, LUA, "tools/itinerary_camps.lua", source, output=suffix)
    with (root / LIVE).open("ab") as file:
        file.write(suffix.read_bytes())
    trial = simulate(root, logs, control["observations"]["character"], 60, "optional", pace=pace)
    validate_exchanges(control, trial, pace)
    print(f"Optional camps at {pace}s per kill saved "
          f"{control['targetSeconds'] - trial['targetSeconds']:.0f}s "
          f"with {trial['camps']['fights']} paid fights.")


def build(root, args):
    logs = ROOT / "build" / "itinerary" / args.character / str(args.target)
    logs.mkdir(exist_ok=True, parents=True)
    stage(root)
    if args.quest_control:
        # Reprice an already validated itinerary without re-running the
        # earlier search. Replay the entire order before generating offers.
        order = args.order
        base = json.loads(args.quest_control.read_bytes())
        rows = compile_order(root, args.quest_control, order)
        trial = simulate(root, logs, args.character, 60, "repeat")
        validate_order(base, trial, rows)
        if base != trial:
            raise ValueError("saved quest-only report did not reproduce")
    elif args.target == 60:
        baseline = args.baseline
        if not baseline:
            # Reproduce the former 41 handoff and its paid continuation as
            # the time and total fight budget. No camp setting enters the seed.
            short_route(root, logs, args, 41, None)
            baseline = logs / "trial60.json"
        base = json.loads(baseline.read_bytes())
        if base["observations"]["character"] != args.character:
            raise ValueError("baseline character mismatch")
        source = campaign_seed(root, logs, baseline)
        order, trial = optimize_campaign(root, logs, args, base, source)
    else:
        order, base, trial = short_route(root, logs, args, args.target, args.order)
    if args.camp_pace:
        stage_exchanges(root, logs, trial, args.camp_pace)
    (logs / "validated.order").write_bytes(order.read_bytes())
    (root / LIVE).replace(ROOT / LIVE)
    print(f"Validated {args.character} through {args.target}. Saved "
          f"{base['targetSeconds'] - trial['targetSeconds']:.0f} modeled seconds.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--character", choices=["NightElfHunter", "NightElfDruid", "OrcHunter"],
                        default="NightElfHunter")
    parser.add_argument("--target", type=int, help="60 for the solo campaign, 2 to 41 for a shorter route")
    parser.add_argument("--order", type=Path, help="revalidate a previously saved order")
    parser.add_argument("--start-order", type=Path, help="revalidate and improve a saved level 60 route")
    parser.add_argument("--transfers-only", action="store_true",
                        help="run the two 0.6.2 transfer passes on an already compacted --start-order")
    parser.add_argument("--revisit", action="store_true",
                        help="only optimize repeated Wetlands, Western Plaguelands and Swamp of Sorrows visits")
    parser.add_argument("--camp-pace", type=int, metavar="SECONDS",
                        help="build optional pickup replacements and validate at this kill pace")
    parser.add_argument("--quest-control", type=Path,
                        help="replay a saved strict quest-only report and --order before pricing camps")
    parser.add_argument("--baseline", type=Path, help="matching prior strict level 60 report for the campaign")
    parser.add_argument("--refine", action="store_true", help="extra visit search for a short route")
    parser.add_argument("--iterations", type=int, help="override annealing iterations per search pass")
    parser.add_argument("--seed", type=int, default=9)
    parser.add_argument("--no-binds", action="store_true")
    args = parser.parse_args()
    if args.target is None:
        args.target = 60 if args.character == "NightElfHunter" else 41
    if ((args.target != 60 and not 2 <= args.target <= 41)
            or (args.iterations is not None and args.iterations < 0)):
        parser.error("invalid level or search budget")
    if args.camp_pace is not None and (args.target != 60 or not 20 <= args.camp_pace <= 600):
        parser.error("--camp-pace requires --target 60 and 20 to 600 seconds per kill")
    if args.refine and (args.target == 60 or args.order):
        parser.error("--refine requires a new short search")
    if args.revisit and (not args.start_order or args.transfers_only):
        parser.error("--revisit requires --start-order and excludes --transfers-only")
    if args.transfers_only and not args.start_order:
        parser.error("--transfers-only requires --start-order")
    if args.start_order:
        if args.target != 60 or args.order or args.no_binds:
            parser.error("--start-order requires a level 60 search with saved binds")
        args.start_order = args.start_order.resolve(strict=True)
    if args.quest_control:
        if args.target != 60 or not args.order or args.baseline or args.no_binds:
            parser.error("--quest-control requires --target 60, --order and no --baseline or --no-binds")
        args.quest_control = args.quest_control.resolve(strict=True)
    if args.baseline:
        if args.target != 60:
            parser.error("--baseline requires a level 60 target")
        args.baseline = args.baseline.resolve(strict=True)
    if args.order:
        args.order = args.order.resolve(strict=True)
    build_dir = ROOT / "build"
    build_dir.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=build_dir) as temp:
        build(Path(temp), args)


if __name__ == "__main__":
    main()
