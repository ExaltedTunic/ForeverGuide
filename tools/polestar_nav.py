"""Verify and isolate the navigation subset of Polestar for local use."""
import hashlib
from pathlib import Path
import re
import subprocess
import tempfile
from zipfile import ZipFile, ZIP_DEFLATED

REV = "79cbcf04f8bce5496ad9e2faecb8aca1255f2cab"
SOURCE = "https://github.com/Polestar-Guides/polestar"
DIGEST = "b8a4ceaf68cc39fbe9d15ff60958d801029ca5004aaadfe599d0cccc413703bb"
PARTS = ("Polestar_Nav", "Polestar_Nav_EK", "Polestar_Nav_Kalimdor")
EXTRA = ("tests/lua/stub_encoding.lua", "THIRD_PARTY.md")


def download(root):
    # Keep the actual upstream source available for inspection. No game guide data
    # is included in the resulting addon or passed to the Lua interpreter.
    dest = root / REV
    if dest.exists():
        return dest
    root.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=root) as tmp:
        checkout = Path(tmp) / "source"
        subprocess.run(["git", "clone", "--depth=1", "--no-checkout", "--branch", "v0.5.1",
                        SOURCE + ".git", str(checkout)], check=True)
        if subprocess.check_output(["git","rev-parse","HEAD"], cwd=checkout, text=True).strip() != REV:
            raise ValueError("Polestar tag changed")
        subprocess.run(["git", "-c", "core.autocrlf=false", "checkout", REV, "--",
                        *("addon/" + p for p in PARTS), *EXTRA], cwd=checkout, check=True)
        verify(checkout)
        checkout.rename(dest)
    return dest


def verify(root):
    digest = hashlib.sha256()
    files = sorted(p for name in PARTS for p in (root/"addon"/name).rglob("*") if p.is_file())
    for path in files + [root/p for p in EXTRA]:
        if path.is_symlink() or not path.resolve().is_relative_to(root.resolve()):
            raise ValueError("Invalid navigation source path")
        digest.update(path.relative_to(root).as_posix().encode() + b"\0"
                      + hashlib.sha256(path.read_bytes()).digest())
    if digest.hexdigest() != DIGEST:
        raise ValueError("Expected unmodified Polestar v0.5.1 source and maps. Check line endings.")


def load_order(root):
    verify(root)
    parts = {}
    for name in PARTS:
        folder = root / "addon" / name
        entries = []
        for line in (folder / (name + ".toc")).read_text(encoding="utf-8-sig").splitlines():
            line = line.strip().replace("\\", "/")
            if not line or line.startswith("#"):
                continue
            path = folder / line
            if path.suffix == ".xml":
                entries.extend(path.parent / item for item in
                               re.findall(r'<Script file="([^"]+)"', path.read_text(encoding="utf8")))
            else:
                entries.append(path)
        parts[name] = entries
    return parts


def isolate(data):
    # Only identifiers and the two part names. Do not decode the binary Lua strings.
    for src, dst in ((b"Polestar_Nav", b"ForeverGuide_Nav"),
                     (b"PolestarPathData", b"ForeverGuidePathData"),
                     (b"PolestarNavChokepoints", b"ForeverGuideNavChokepoints"),
                     (b"PolestarNavCosts", b"ForeverGuideNavCosts")):
        data = data.replace(src, dst)
    return (b"-- ForeverGuide local build, 2026-12-21. Isolated globals and part names.\n"
            b"local Polestar = nil\n" + data)


def package(root, output):
    parts = load_order(root)
    notice = ("Local adaptation of Polestar Nav 0.5.1. Isolated globals and load-on-demand "
              "addon names. No main Polestar dependency. See CREDITS.md, THIRD_PARTY.md "
              "and LICENSE. Router GPL-3.0-or-later. Swiftpath mesh packs GPL-3.0.\n"
              f"Source {SOURCE}/tree/{REV}\n")
    with ZipFile(output, "w", ZIP_DEFLATED) as archive:
        for part, paths in parts.items():
            name = part.replace("Polestar_Nav", "ForeverGuide_Nav")
            toc = ["## Interface: 16001", "## Title: " + name, "## LoadOnDemand: 1",
                   "## X-License: GPL-3.0", "## Version: 0.5.1-fg1"]
            if part != PARTS[0]:
                toc.append("## Dependencies: ForeverGuide_Nav")
            for path in paths:
                rel = path.relative_to(root / "addon" / part).as_posix()
                toc.append(rel.replace("/", "\\"))
                archive.writestr(name + "/" + rel, isolate(path.read_bytes()))
            archive.writestr(f"{name}/{name}.toc", "\n".join(toc)+"\n")
            archive.writestr(name + "/SOURCE.txt", notice)
            for filename in ("CREDITS.md", "LICENSE", "PACK.json"):
                archive.write(root / "addon" / PARTS[0] / filename, name + "/" + filename)
            archive.write(root / "THIRD_PARTY.md", name + "/THIRD_PARTY.md")
