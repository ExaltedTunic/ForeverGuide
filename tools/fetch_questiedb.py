#!/usr/bin/env python3
"""Fetch or unpack the pinned QuestieDB Forever data for a local build.
The source archive and extracted data must stay outside version control.
Pass --zip PATH to work from an existing copy. The checksum is verified
before any files are extracted.
"""

import argparse
import hashlib
import os
import shutil
import sys
import tempfile
import time
import urllib.request
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
INPUTS_DIR = os.path.join(ROOT, "tools", "inputs")
ZIP_NAME = "QuestieDB-1.1.14-Forever.zip"
DEFAULT_ZIP = os.path.join(INPUTS_DIR, ZIP_NAME)
EXTRACT_DIR = os.path.join(INPUTS_DIR, "questiedb-extract")
RELEASE_URL = ("https://github.com/Questie/QuestieDB/releases/"
               "download/v1.1.14/QuestieDB-1.1.14-Forever.zip")
PINNED_SHA256 = ("f91074895699ef38252c2a25d20097171a3a66e6332c77d272fe077c08bfed6a")


def sha256_of(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def fail(message):
    sys.stderr.write("fetch_questiedb: %s\n" % message)


def download(url, dest):
    request = urllib.request.Request(
        url, headers={"User-Agent": "ForeverGuide fetch_questiedb"})
    with urllib.request.urlopen(request) as response:
        with open(dest, "wb") as handle:
            shutil.copyfileobj(response, handle)


def obtain_zip(local_zip):
    """Return (zip_path, origin_description) or None on failure."""
    if local_zip:
        if not os.path.isfile(local_zip):
            fail("local zip not found: %s" % local_zip)
            return None
        return local_zip, "local zip %s" % local_zip
    if os.path.isfile(DEFAULT_ZIP):
        return DEFAULT_ZIP, "existing %s" % DEFAULT_ZIP
    handle, tmp = tempfile.mkstemp(dir=INPUTS_DIR,
                                   prefix=".questiedb-download-")
    os.close(handle)
    try:
        print("downloading %s" % RELEASE_URL)
        download(RELEASE_URL, tmp)
    except Exception as error:  # network and HTTP failures land here
        os.unlink(tmp)
        fail("download failed: %s" % error)
        return None
    actual = sha256_of(tmp)
    if actual != PINNED_SHA256:
        os.unlink(tmp)
        fail("SHA-256 mismatch for downloaded release asset\n"
             "  expected (pinned): %s\n"
             "  actual:            %s\n"
             "  refusing to save or extract; nothing was touched"
             % (PINNED_SHA256, actual))
        return None, "hash_mismatch"
    os.replace(tmp, DEFAULT_ZIP)
    os.chmod(DEFAULT_ZIP, 0o644)
    return DEFAULT_ZIP, "downloaded release asset"


def materialize(zip_path):
    """Extract a verified zip into EXTRACT_DIR via a temp sibling."""
    tmp = tempfile.mkdtemp(dir=INPUTS_DIR, prefix=".questiedb-extract-")
    try:
        with zipfile.ZipFile(zip_path) as archive:
            archive.extractall(tmp)
            for info in archive.infolist():
                if info.is_dir():
                    continue
                stamp = time.mktime(info.date_time + (0, 0, -1))
                os.utime(os.path.join(tmp, info.filename),
                         (stamp, stamp))
    except zipfile.BadZipFile as error:
        shutil.rmtree(tmp, ignore_errors=True)
        fail("not a readable zip archive: %s (%s)" % (zip_path, error))
        return False
    toc = os.path.join(tmp, "QuestieDB", "QuestieDB_Forever.toc")
    if not os.path.isfile(toc):
        shutil.rmtree(tmp, ignore_errors=True)
        fail("archive does not contain QuestieDB/QuestieDB_Forever.toc;"
             " refusing to materialize it")
        return False
    return install_staged(tmp)


def install_staged(tmp):
    """Swap a fully extracted staging tree into EXTRACT_DIR,
    failure-atomically.

    The previous extract is renamed aside first, not deleted.
    If the staged tree cannot be renamed into place, the
    previous tree is renamed back, so a failed run leaves the
    old extract byte-identical and no staging or backup residue
    behind. Only once the new tree is in place is the previous
    one deleted. A rename failure is reported and returns
    False; it never propagates with the extract already gone.
    """
    backup = None
    if os.path.isdir(EXTRACT_DIR):
        backup = tmp + ".previous"
        try:
            os.rename(EXTRACT_DIR, backup)
        except OSError as error:
            shutil.rmtree(tmp, ignore_errors=True)
            fail("could not move the existing extract aside: %s"
                 % error)
            return False
    try:
        os.rename(tmp, EXTRACT_DIR)
    except OSError as error:
        shutil.rmtree(tmp, ignore_errors=True)
        if backup is not None:
            try:
                os.rename(backup, EXTRACT_DIR)
            except OSError as restore_error:
                fail("installing the new extract failed (%s) and "
                     "restoring the previous extract failed too "
                     "(%s); the previous extract is preserved at "
                     "%s" % (error, restore_error, backup))
                return False
        fail("could not install the new extract: %s" % error)
        return False
    if backup is not None:
        shutil.rmtree(backup, ignore_errors=True)
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--zip", default=None,
        help="local QuestieDB release zip to use instead of the "
             "default path or a download (offline use); the pinned "
             "SHA-256 check applies unchanged")
    args = parser.parse_args()

    os.makedirs(INPUTS_DIR, exist_ok=True)
    obtained = obtain_zip(args.zip)
    if obtained is None:
        return 2
    zip_path, origin = obtained
    if zip_path is None:
        return 1

    actual = sha256_of(zip_path)
    if actual != PINNED_SHA256:
        fail("SHA-256 mismatch for %s\n"
             "  expected (pinned): %s\n"
             "  actual:            %s\n"
             "  refusing to extract; the extract directory was "
             "not touched" % (zip_path, PINNED_SHA256, actual))
        return 1
    print("source: %s" % origin)
    print("SHA-256 verified: %s" % actual)

    if not materialize(zip_path):
        return 1
    count = sum(len(files) for _dir, _sub, files in os.walk(EXTRACT_DIR))
    print("extracted %d files into %s" % (count, EXTRACT_DIR))
    return 0


if __name__ == "__main__":
    sys.exit(main())
