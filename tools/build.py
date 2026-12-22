#!/usr/bin/env python3
"""Build a local ForeverGuide pack using the pinned QuestieDB Forever release."""

import argparse
from pathlib import Path
import subprocess
import sys
import tempfile

import travel_inputs

ROOT = Path(__file__).resolve().parents[1]
INPUTS = Path("tools/inputs")
OUTPUT = Path("build/ForeverGuide.zip")


def run(tool, *args):
    subprocess.run([sys.executable, "tools/" + tool, *args], cwd=ROOT, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zip", type=Path, help="use a local copy of the pinned release")
    parser.add_argument("--xp-corrections", type=Path,
                        help="read local quest XP corrections from a CSV with id and xp columns")
    travel = parser.add_mutually_exclusive_group()
    travel.add_argument("--download-travel", action="store_true",
                        help="download and verify the four pinned DB2 CSVs from Wago")
    travel.add_argument("--travel-dir", type=Path, help="import and verify a local copy of the four CSVs")
    crossings = parser.add_mutually_exclusive_group()
    crossings.add_argument("--download-crossings", action="store_true",
                           help="verify and import the pinned public Polestar crossing records")
    crossings.add_argument("--crossings", type=Path, help="verify and import a local crossings.json")
    nav = parser.add_mutually_exclusive_group()
    nav.add_argument("--navigation-dir", type=Path, help="use an unmodified Polestar 0.5.1 source tree")
    nav.add_argument("--download-navigation", action="store_true", help="fetch and verify Polestar 0.5.1 via git")
    parser.add_argument("--terrain-journey", type=Path, action="append", default=[],
                        help="also precompute local alternatives from this strict journey")
    parser.add_argument("--terrain-faction", choices=["Alliance","Horde"], default="Alliance")
    parser.add_argument("--terrain-zones", default="10,11,33,148,405,16591", help="area IDs or all")
    parser.add_argument("--terrain-depth", type=int, choices=range(1,9), default=4,
                        help="number of following stops to measure in both directions")
    parser.add_argument("--terrain-workers", type=int, default=2)
    parser.add_argument("--optimize-route", choices=["NightElfHunter", "NightElfDruid", "OrcHunter"],
                        help="build and validate solo trip advice using Lua 5.1 and a C++17 compiler")
    parser.add_argument("--route-target", type=int, choices=[41, 60], help="short route or quest-only campaign")
    args = parser.parse_args()
    if args.route_target and not args.optimize_route:
        parser.error("--route-target requires --optimize-route")
    if args.optimize_route and not (args.navigation_dir or args.download_navigation):
        parser.error("route optimization requires a terrain build")
    if args.terrain_journey and not (args.navigation_dir or args.download_navigation):
        parser.error("terrain journeys require navigation")
    if (args.navigation_dir or args.download_navigation) and not (
            args.download_travel or args.travel_dir or (ROOT / INPUTS / "wago").is_dir()):
        parser.error("navigation needs --travel-dir or --download-travel")
    xp = []
    if args.xp_corrections:
        if not args.xp_corrections.is_file():
            parser.error("Expected a readable XP corrections CSV.")
        xp.extend(["--xp-corrections", args.xp_corrections.resolve()])
    elif not (ROOT / INPUTS / "warcraftdb_xp.csv").is_file():
        print("Some quest rewards are unknown. Use --xp-corrections to supply a local id,xp CSV.",
              file=sys.stderr)
    if args.download_travel or args.travel_dir:
        try:
            travel_inputs.acquire(ROOT / INPUTS / "wago", args.travel_dir)
        except (OSError, ValueError) as exc:
            parser.error(f"Travel import failed ({exc}). Supply --travel-dir with matching local CSVs.")
    if args.download_crossings or args.crossings:
        if not (ROOT / INPUTS / "wago").is_dir():
            parser.error("Crossings require map exports. Use --travel-dir or --download-travel.")
        try:
            travel_inputs.acquire_crossings(ROOT / INPUTS / "polestar_crossings.json", args.crossings)
        except (OSError, ValueError) as exc:
            parser.error(f"Crossing import failed ({exc}). Supply --crossings with the pinned JSON.")
    fetch = ["--zip", args.zip.resolve()] if args.zip else []
    run("fetch_questiedb.py", *fetch)
    world = INPUTS / "forever_world.json"
    options = []
    if (ROOT / INPUTS / "forever_flight_links.json").is_file():
        options.extend(["--flight-links", INPUTS / "forever_flight_links.json"])
    if (ROOT / INPUTS / "wago").is_dir():
        options.extend(["--wago-dir", INPUTS / "wago"])
    else:
        print("Reduced travel data. Use --download-travel or --travel-dir for map geometry and taxi paths.",
              file=sys.stderr)
    run("questiedb_ingest.py", "--questiedb", INPUTS / "questiedb-extract/QuestieDB",
        "--out", world, *options)
    build = ROOT / OUTPUT.parent
    build.mkdir(exist_ok=True)
    run("compile_data.py", "--input", world, "--hints", "tools/RouteHints.live.yaml",
        "--out-dir", "Addon/Data/Live", "--band", "1-60", "--live-chunks", "1000",
        "--report", "build/compile-report.txt", *xp)
    if args.navigation_dir or args.download_navigation:
        nav_args = (["--navigation-dir", args.navigation_dir.resolve()] if args.navigation_dir
                    else ["--download-navigation"])
        for path in args.terrain_journey:
            nav_args.extend(["--terrain-journey", path.resolve()])
        run("terrain.py", *nav_args, "--terrain-workers", str(args.terrain_workers),
            "--terrain-depth", str(args.terrain_depth), "--terrain-faction", args.terrain_faction, "--terrain-zones", args.terrain_zones)
        print("Local navigation addons ready at build/ForeverGuide_Nav.zip")
    if args.optimize_route:
        run("itinerary.py", "--character", args.optimize_route,
            *(["--target", str(args.route_target)] if args.route_target else []))
    with tempfile.TemporaryDirectory(dir=build) as stage:
        pack = Path(stage) / OUTPUT.name
        run("build_pack.py", "--out", pack)
        run("build_pack.py", "--check", pack)
        pack.replace(ROOT / OUTPUT)
    print("Local addon ready at", OUTPUT)


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as exc:
        sys.exit(exc.returncode)
