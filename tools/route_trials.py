"""Run paired strict journey regressions or a bounded grid search in fresh Lua processes."""
import argparse
import concurrent.futures
import hashlib
import itertools
import json
import math
import re
from pathlib import Path
import subprocess
import time

ROOT = Path(__file__).resolve().parents[1]


def candidates(specs):
    grid = {}
    for spec in specs:
        name, raw = spec.split("=", 1)
        values = list(dict.fromkeys(float(v) for v in raw.split(",")))
        if name in grid or any(not math.isfinite(v) for v in values):
            raise ValueError("duplicate parameter or non-finite number")
        grid[name] = values
    if math.prod(map(len,grid.values())) > 64:
        raise ValueError("limit each sweep to 64 combinations")
    return [dict(zip(grid, values)) for values in itertools.product(*grid.values())]


def fingerprint(root):
    digest = hashlib.sha256()
    files = sorted((root/"Addon/Data/Live").glob("*.lua"))
    if not files:
        raise ValueError("build the world first")
    for path in files:
        digest.update(path.name.encode())
        content = path.read_bytes()
        if path.name == "Manifest.lua":
            content = re.sub(rb'^    \["generated_at"\] = "[0-9TZ:-]+",$', b'', content, flags=re.M)
        digest.update(hashlib.sha256(content).digest())
    return digest.hexdigest()


def summarize(report, target):
    camps = report.get("camps") or {}
    valid = (report.get("profile") == "strict" and not report.get("recoveries")
             and not report.get("coverage") and not report.get("stall")
             and report.get("targetLevel") == target and report["level"] >= target
             and 0 < (report.get("targetSeconds") or 0) < math.inf)
    return dict(valid=valid, seconds=report.get("targetSeconds"), travel=report.get("travelSeconds"),
                zoneChanges=report.get("questZoneChanges"), transitions=report.get("zoneTransitions"),
                campKills=camps.get("fights",0), campSeconds=camps.get("seconds",0),
                questKills=(report.get("combat") or {}).get("fights"), terrain=report.get("terrain"))


def passes(control, result):
    return (control["valid"] and result["valid"] and
            all(result[k] <= control[k] for k in ("seconds","campKills","campSeconds")))


def select(control, trials):
    def key(t):
        return (sum(r["seconds"]/c["seconds"] for c,r in zip(control,t["runs"])), t["id"])
    feasible = [t for t in trials if len(t["runs"]) == len(control)
                and all(passes(c,r) for c,r in zip(control,t["runs"]))]
    return min(feasible,key=key,default=None)


def simulate(root, case, dest, settings):
    level, obs = case
    cmd = ["lua","tools/journey_runner.lua","--trial" if settings else "--journey",
           str(dest),"strict",str(level),str(obs)]
    if settings:
        config = dest.with_suffix(".settings.json")
        config.write_text(json.dumps(settings))
        cmd.append(str(config))
    started = time.monotonic()
    with dest.with_suffix(".log").open("w") as log:
        proc = subprocess.run(cmd, cwd=root, stdout=log, stderr=log)
    if proc.returncode not in (0,2) or not dest.exists():
        raise RuntimeError(f"journey failed, see {dest.with_suffix('.log')}")
    report = json.loads(dest.read_text())
    if (report.get("trial") or {}) != settings:
        raise ValueError("trial settings were ignored")
    row = summarize(report,level)
    row["wallSeconds"] = round(time.monotonic()-started,2)
    return row


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--case", nargs=2, metavar=("LEVEL","PROFILE"), action="append", required=True)
    cli.add_argument("--holdout", nargs=2, metavar=("LEVEL","PROFILE"), action="append", default=[])
    cli.add_argument("--control-root", type=Path, default=ROOT)
    cli.add_argument("--grid", action="append", default=[], metavar="NAME=VALUE,VALUE")
    cli.add_argument("--workers", type=int, choices=range(1,9), default=1)
    cli.add_argument("--out", type=Path, required=True)
    args = cli.parse_args()
    control = args.control_root.resolve()
    world = fingerprint(ROOT)
    if fingerprint(control) != world:
        cli.error("both planners need the same generated world, including terrain")
    grid = candidates(args.grid)
    out = args.out.resolve()
    out.mkdir(parents=True,exist_ok=False)
    def inputs(group, label):
        cases = []
        for i,(level,path) in enumerate(group):
            copy = out/f"{label}{i}.profile.json"
            copy.write_bytes(Path(path).read_bytes())
            cases.append((int(level),copy))
        return cases
    training = inputs(args.case, "train")
    holdout = inputs(args.holdout, "holdout")
    def run(root, cases, name, params):
        return [simulate(root,c,out/f"{name}-{i}.json",params) for i,c in enumerate(cases)]
    def trial(index):
        return dict(id=index,settings=grid[index],runs=run(ROOT,training,f"trial{index}",grid[index]))
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.workers) as pool:
        base = pool.submit(run,control,training,"base",{})
        trials = list(pool.map(trial,range(len(grid))))
        baseline = base.result()
        winner = select(baseline,trials)
        result = dict(world=world, baseline=baseline,trials=trials,
                      winner=winner and winner["id"],passed=winner is not None)
        if winner and holdout:
            base = pool.submit(run,control,holdout,"validationBase",{})
            test = pool.submit(run,ROOT,holdout,"validation",winner["settings"])
            result.update(holdoutBase=base.result(),holdout=test.result())
            result["passed"] = all(passes(a,b) for a,b in zip(base.result(),test.result()))
    if world != fingerprint(ROOT) or world != fingerprint(control):
        raise RuntimeError("inputs changed during the sweep")
    (out/"results.json").write_text(json.dumps(result, indent=2)+"\n")
    print("Selected",winner and winner["settings"],"passed",result["passed"],out/"results.json")
    return 0 if result["passed"] else 1


if __name__=="__main__":
    raise SystemExit(main())
