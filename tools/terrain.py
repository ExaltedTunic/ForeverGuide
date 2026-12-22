"""Precompute directed walks for a local build using Polestar Nav 0.5.1."""
import argparse
from collections import defaultdict
import hashlib
from itertools import permutations
import json
import math
from pathlib import Path
import subprocess
import tempfile

import taxi_data

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / 'build'
LIVE = ROOT / 'Addon/Data/Live'


def world(rects, p):
    return taxi_data.percent_to_world(rects[p[0]], p[1]/100, p[2]/100)


def pack(point):
    return point[1]*10001 + point[2]


def emit(path, rects, results, digest):
    """The Lua key packs two coordinates. Values store path and swim deciyards."""
    lines = ['-- Local Polestar Nav v0.5.1 directed walks. See LICENSE.md.',
             'local _, FG = ...', 'FG.Terrain.Attach(FG.Data, { schema=1,',
             f'  version="{digest}", maps={{']
    for z in sorted(rects):
        r = rects[z]
        x, y = taxi_data.percent_to_world(r, 0, 0)
        u, v = taxi_data.percent_to_world(r, 100, 100)
        lines.append(f'    [{z}]={{{r.map_id},{x},{(u-x)/100},{y},{(v-y)/100}}},')
    lines.extend(['  }, walks={'])
    zones = defaultdict(lambda: defaultdict(lambda: defaultdict(dict)))
    for (side, a, b), (yards, wet) in sorted(results.items()):
        if side not in ('Alliance','Horde') or a[0] != b[0]:
            raise ValueError('Invalid walk key')
        if not 0 <= wet <= yards < 99999:
            raise ValueError('Invalid walk distance')
        zones[a[0]][side][pack(a)][pack(b)] = round(yards*10)*1000000 + round(wet*10)
    for z, sides in sorted(zones.items()):
        lines.append(f'    [{z}]={{')
        for side, origins in sorted(sides.items()):
            lines.append(f'      {side}={{')
            for start, row in sorted(origins.items()):
                values = ','.join(f'[{k}]={v}' for k,v in sorted(row.items()))
                lines.append(f'        [{start}]={{{values}}},')
            lines.append('      },')
        lines.append('    },')
    lines.extend(['  }', '})', ''])
    path.write_text('\n'.join(lines), encoding='utf8')


def select(rects, side, zones, journeys, depth=4):
    """Price all same-zone transfers, local alternatives and observed trips."""
    nodes, quests, sites = defaultdict(set), defaultdict(set), defaultdict(set)
    records = subprocess.check_output(["lua", "tools/terrain_points.lua", side],
                                      cwd=ROOT, text=True)
    for line in records.splitlines():
        group, *values = line.split()
        p = tuple(map(int,values))
        z = p[0]
        if z not in rects:
            continue
        if group == 'node':
            nodes[z].add(p)
        elif z in zones:
            quests[group,z].add(p)
            sites[z].add(p)
    pairs = set()
    for points in [*nodes.values(), *quests.values()]:
        pairs.update(permutations(points, 2))
    for z, stops in sites.items():
        for p in stops:
            for choices, count in ((stops,3),(nodes[z],1)):
                nearby = sorted(choices-{p}, key=lambda q:(math.dist(world(rects,p),world(rects,q)),q))
                for q in nearby[:count]:
                    pairs.update(((p,q),(q,p)))
    for path in journeys:
        data = json.loads(path.read_text(encoding='utf8'))
        if (data.get("profile") != "strict" or data.get("stall") or data.get("recoveries")
                or not data.get("targetSeconds") or data.get("coverage")):
            raise ValueError("Use a completed strict ForeverGuide journey")
        trip = [(a['zoneId'], math.floor(a['x']*100+.5), math.floor(a['y']*100+.5))
                for a in data['actions'] if a.get('x') is not None and a.get('y') is not None
                and 0 <= a['x'] <= 100 and 0 <= a['y'] <= 100]
        for i,p in enumerate(trip):
            z = p[0]
            if z not in rects:
                continue
            # Cover swaps across intervening pickups, stopping at a border.
            for q in trip[i+1:i+1+depth]:
                if q[0] != z:
                    break
                pairs.update(((p,q),(q,p)))
            if (i and trip[i-1][0] != z) or (i+1 < len(trip) and trip[i+1][0] != z):
                for q in nodes[z]:
                    pairs.update(((p,q),(q,p)))
    return sorted((a,b) for a,b in pairs if math.dist(world(rects,a),world(rects,b)) >= 10)


def walk_id(a, b):
    return ','.join(map(str,(*a,*b[1:])))


def parse(lines):
    cache = {}
    for line in lines:
        key, yards, wet = line.split(maxsplit=2)
        if yards == '-':
            cache[key] = None
        else:
            dist, water = float(yards), float(wet)
            if not 0 < dist < 99999 or not 0 <= water < 99999:
                raise ValueError("Invalid navigation result")
            cache[key] = (dist, min(water,dist))
    return cache


def export(path, rects, side, pairs, cache):
    results = {(side,a,b):cache[walk_id(a,b)] for a,b in pairs if cache[walk_id(a,b)]}
    digest = hashlib.sha256(str(sorted(results.items())).encode()).hexdigest()[:16]
    emit(path, rects, results, digest)
    print(f"Terrain {digest} for {side}: {len(results)}/{len(pairs)} directed walks, "
          f"{len(pairs)-len(results)} use ordinary estimates")


def measure(root, side, rects, pairs, workers, directory):
    from concurrent.futures import ThreadPoolExecutor
    import polestar_nav
    parts = polestar_nav.load_order(root)
    files = directory / "files"
    files.write_text("".join(f"{p}\n" for entries in parts.values() for p in entries),encoding="utf8")
    cache_path = BUILD / f"terrain-0.5.1-71037-{side}.txt"
    cache = parse(cache_path.read_text().splitlines()) if cache_path.exists() else {}
    missing = [(a,b) for a,b in pairs if walk_id(a,b) not in cache]
    print(f"Computing {len(missing)} walks across {workers} workers", flush=True)

    def run(index):
        queries = directory / f"queries{index}"
        output = directory / f"walks{index}"
        with queries.open("w") as fp:
            for a,b in missing[index::workers]:
                print(walk_id(a,b), side, rects[a[0]].map_id, *world(rects,a), *world(rects,b), file=fp)
        subprocess.run(["lua","tools/terrain_walk.lua", root / "tests/lua/stub_encoding.lua",
                        files,queries,output],cwd=ROOT,check=True)
        lines = output.read_text().splitlines()
        if len(lines) != len(missing[index::workers]):
            raise ValueError("Incomplete navigation batch")
        return lines

    if missing:
        with ThreadPoolExecutor(max_workers=workers) as pool:
            for lines in pool.map(run, range(min(workers, len(missing)))):
                cache.update(parse(lines))
                with cache_path.open("a") as fp:
                    fp.writelines(line+"\n" for line in lines)
    return cache


def main():
    import polestar_nav
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--navigation-dir", type=Path)
    source.add_argument("--download-navigation", action="store_true")
    parser.add_argument("--terrain-journey", type=Path, action="append", default=[])
    parser.add_argument("--terrain-faction", choices=["Alliance","Horde"], default="Alliance")
    parser.add_argument("--terrain-zones", default="10,11,33,148,405,16591")
    parser.add_argument("--terrain-depth", type=int, choices=range(1,9), default=4,
                        help="number of following stops to measure in both directions")
    parser.add_argument("--terrain-workers", type=int, default=2)
    args = parser.parse_args()
    if not 1 <= args.terrain_workers <= 16:
        parser.error("choose between 1 and 16 workers")
    BUILD.mkdir(exist_ok=True)
    wago = ROOT / "tools/inputs/wago"
    if not wago.is_dir():
        parser.error("first build with --travel-dir or --download-travel")
    rects = taxi_data.TaxiData(wago).zone_rects()
    zones = set(rects) if args.terrain_zones == 'all' else set(map(int,args.terrain_zones.split(',')))
    if zones - rects.keys():
        parser.error("unknown map area")
    root = (args.navigation_dir.resolve() if args.navigation_dir else
            polestar_nav.download(ROOT / "tools/inputs/polestar"))
    side = args.terrain_faction
    with tempfile.TemporaryDirectory(dir=BUILD) as stage:
        directory = Path(stage)
        polestar_nav.package(root, directory/"ForeverGuide_Nav.zip")
        pairs = select(rects, side, zones, args.terrain_journey, args.terrain_depth)
        cache = measure(root, side, rects, pairs, args.terrain_workers, directory)
        export(directory/"Terrain.lua", rects, side, pairs, cache)
        (directory/"Terrain.lua").replace(LIVE/"Terrain.lua")
        (directory/"ForeverGuide_Nav.zip").replace(BUILD/"ForeverGuide_Nav.zip")


if __name__ == "__main__":
    main()
