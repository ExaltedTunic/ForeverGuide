#!/usr/bin/env python3
"""Build a local ForeverGuide pack using the pinned QuestieDB Forever release."""

import argparse
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
INPUTS = Path("tools/inputs")
OUTPUT = Path("build/ForeverGuide.zip")


def run(tool, *args):
    subprocess.run([sys.executable, "tools/" + tool, *args], cwd=ROOT, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zip", type=Path, help="use a local copy of the pinned release")
    args = parser.parse_args()
    fetch = ["--zip", args.zip.resolve()] if args.zip else []
    run("fetch_questiedb.py", *fetch)
    world = INPUTS / "forever_world.json"
    options = []
    if (ROOT / INPUTS / "forever_flight_links.json").is_file():
        options.extend(["--flight-links", INPUTS / "forever_flight_links.json"])
    if (ROOT / INPUTS / "wago").is_dir():
        options.extend(["--wago-dir", INPUTS / "wago"])
    run("questiedb_ingest.py", "--questiedb", INPUTS / "questiedb-extract/QuestieDB",
        "--out", world, *options)
    build = ROOT / OUTPUT.parent
    build.mkdir(exist_ok=True)
    run("compile_data.py", "--input", world, "--hints", "tools/RouteHints.live.yaml",
        "--out-dir", "Addon/Data/Live", "--band", "1-60", "--live-chunks", "1000",
        "--report", "build/compile-report.txt")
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
