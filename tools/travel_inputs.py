"""Acquire a pinned DB2 export set for local use. No data is bundled."""
import hashlib
from pathlib import Path
import tempfile
import urllib.request

BUILD = "1.60.1.71037"
DIGESTS = {
    "TaxiNodes": "4360793e0edfbb8de62d12d87a69260b6a1bc6314b1e506b141c33e8802d8249",
    "TaxiPath": "3e5c18b53621ca7cd2618447e12498874e6aba7aa7f1f6bfda9a7977979da179",
    "TaxiPathNode": "b0c6a777dbd934bf299c41feda0ed0a3f4845bbf58b373115724e6c6abb585c8",
    "UiMapAssignment": "79267e8be8034e47daab14350411b3acc0b1f64e86efc9d821a217497254ca0a",
}


def acquire(destination, source=None):
    """Publish only a complete verified set. Never alter an existing import."""
    destination = Path(destination)
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.exists():
        if source:
            raise ValueError(f"{destination} already exists. Move it aside before importing.")
        source = destination
    with tempfile.TemporaryDirectory(dir=destination.parent) as root:
        stage = Path(root) / "wago"
        stage.mkdir()
        for table, digest in DIGESTS.items():
            filename = f"{table}.{BUILD}.csv"
            if source:
                path = Path(source) / filename
                if not path.exists():
                    path = Path(source) / f"{table}.csv"
                data = path.read_bytes()
            else:
                url = f"https://wago.tools/db2/{table}/csv?build={BUILD}"
                with urllib.request.urlopen(url, timeout=25) as response:
                    data = response.read(4 * 1024 * 1024)
            if hashlib.sha256(data).hexdigest() != digest:
                raise ValueError(f"Unexpected {table} export. Check build {BUILD} and disable hotfixes.")
            (stage / filename).write_bytes(data)
        if not destination.exists():
            stage.rename(destination)

CROSSINGS_SHA256 = "0920b17a2217dcccf1f39314ef3847f6de2e68d3762bbc47f063435704a0eec6"


def acquire_crossings(destination, source=None):
    """Verify Polestar's pinned crossing records before the existing map checks."""
    from questiedb_ingest import POLESTAR_CROSSINGS_COMMIT

    destination = Path(destination)
    if destination.exists():
        if source:
            raise ValueError(f"{destination} already exists. Move it aside before importing.")
        source = destination
    if source:
        data = Path(source).read_bytes()
    else:
        url = ("https://raw.githubusercontent.com/fitzforge/polestar/"
               f"{POLESTAR_CROSSINGS_COMMIT}/data/crossings.json")
        with urllib.request.urlopen(url, timeout=25) as response:
            data = response.read(1024 * 1024)
    if hashlib.sha256(data).hexdigest() != CROSSINGS_SHA256:
        raise ValueError("Unexpected crossing records. Check the pinned Polestar revision.")
    if not destination.exists():
        destination.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=destination.parent) as root:
            stage = Path(root) / destination.name
            stage.write_bytes(data)
            stage.rename(destination)
