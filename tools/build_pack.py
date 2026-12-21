#!/usr/bin/env python3
"""Package or verify the files required by the ForeverGuide client.

Run tools/build.py first to generate local data. Optional measured tuning
can be embedded with --profile for use on your own machine.
"""

import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ADDON_DIR = os.path.join(ROOT, "Addon")
PACK_ROOT = "ForeverGuide"


def tree_files(base):
    """Only ship the TOC, its dependencies, bindings and addon textures."""
    root = Path(base).resolve()
    files = {"ForeverGuide.toc", "Bindings.xml", "Media/Arrow.tga", "Media/Cog.tga"}
    for line in (root / "ForeverGuide.toc").read_text(encoding="utf-8-sig").splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        entry = Path(line.replace("\\", "/"))
        if entry.is_absolute() or ".." in entry.parts or entry.suffix != ".lua":
            raise ValueError("Invalid TOC dependency: " + line)
        files.add(entry.as_posix())
    for name in sorted(files):
        path = root / name
        if path.resolve() != path or not path.is_file() or not path.stat().st_size:
            raise ValueError("Missing or unsafe addon file: " + name)
    return sorted(files)


def short_sha():
    try:
        result = subprocess.run(
            ["git", "-C", ROOT, "rev-parse", "--short", "HEAD"],
            capture_output=True, text=True)
        if result.returncode == 0 and result.stdout.strip():
            return result.stdout.strip()
    except OSError:
        pass
    return "unknown"


def profile_source(path):
    """Validate against shipped objective IDs with the same model as the CLI."""
    result = subprocess.run(["lua", "tools/profile_tuning.lua", os.path.abspath(path)],
                            cwd=ROOT, capture_output=True)
    if result.returncode:
        raise ValueError(result.stderr.decode(errors="replace").splitlines()[0])
    source = result.stdout
    tag = hashlib.sha256(source).hexdigest()[:12].encode("ascii")
    return source + b'Tuning.version = Tuning.version .. "+obs.' + tag + b'"\n'


def with_profile(tuning, profile):
    mark = b'if type(FG) == "table" then'
    if tuning.count(mark) != 1:
        raise ValueError("unexpected Tuning layout")
    return tuning.replace(mark, profile + mark)


def build(out_path, profile=None):
    files = tree_files(ADDON_DIR)
    with tempfile.TemporaryDirectory() as tmp:
        staging = os.path.join(tmp, PACK_ROOT)
        for rel in files:
            dest = Path(staging) / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(Path(ADDON_DIR) / rel, dest)
        if profile:
            tuning = os.path.join(staging, "Data", "Tuning.lua")
            with open(tuning, "rb") as handle:
                data = with_profile(handle.read(), profile)
            with open(tuning, "wb") as handle:
                handle.write(data)
        with zipfile.ZipFile(out_path, "w",
                             zipfile.ZIP_DEFLATED) as zf:
            dirs = set()
            for rel in files:
                parts = rel.split("/")
                for i in range(1, len(parts)):
                    dirs.add("/".join(parts[:i]))
            for name in sorted(dirs):
                zf.writestr(PACK_ROOT + "/" + name + "/", "")
            zf.writestr(PACK_ROOT + "/", "")
            for rel in files:
                arc = PACK_ROOT + "/" + rel.replace(os.sep, "/")
                zf.write(os.path.join(staging,
                                      rel.replace("/", os.sep)), arc)
    print("PACK BUILT: %s (%d files)" % (out_path, len(files)))
    return 0


def check(zip_path, profile=None):
    files = tree_files(ADDON_DIR)
    expected = {}
    for rel in files:
        arc = PACK_ROOT + "/" + rel.replace(os.sep, "/")
        with open(os.path.join(ADDON_DIR, rel), "rb") as handle:
            expected[arc] = handle.read()
    if profile:
        tuning = PACK_ROOT + "/Data/Tuning.lua"
        expected[tuning] = with_profile(expected[tuning], profile)
    with zipfile.ZipFile(zip_path) as zf:
        actual_names = [n for n in zf.namelist()
                        if not n.endswith("/")]
        problems = []
        if sorted(actual_names) != sorted(expected):
            problems.append(
                "file set differs: only in zip %s, only in tree %s"
                % (sorted(set(actual_names) - set(expected)),
                   sorted(set(expected) - set(actual_names))))
        for arc in sorted(set(actual_names) & set(expected)):
            if zf.read(arc) != expected[arc]:
                problems.append("content differs: %s" % arc)
    if problems:
        print("PACK CHECK FAILED: %s" % "; ".join(problems))
        return 1
    if profile:
        print("PACK CHECK OK: %s matches the profiled addon (%d files)"
              % (zip_path, len(expected)))
        return 0
    print("PACK CHECK OK: %s matches the addon manifest "
          "(%d files, byte-for-byte)"
          % (zip_path, len(expected)))
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", default=None,
                        help="output zip path (default: "
                             "ForeverGuide-<shortsha>.zip in the "
                             "current directory)")
    parser.add_argument("--check", default=None,
                        help="compare an existing zip against the "
                             "Addon tree and exit")
    parser.add_argument("--profile", help="embed optional measured solo observations (requires Lua 5.1)")
    args = parser.parse_args(argv)
    try:
        profile = profile_source(args.profile) if args.profile else None
    except (OSError, ValueError) as exc:
        parser.error(str(exc))
    try:
        tree_files(ADDON_DIR)
    except (OSError, ValueError) as exc:
        parser.error(str(exc))
    if args.check:
        return check(args.check, profile)
    out_path = args.out or os.path.join(
        os.getcwd(), "ForeverGuide-%s.zip" % short_sha())
    return build(out_path, profile)


if __name__ == "__main__":
    sys.exit(main())
