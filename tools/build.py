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
    args = parser.parse_args()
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
