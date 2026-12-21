#!/usr/bin/env python3
"""Wago DB2 taxi and map geometry for the QuestieDB ingest.

Loads the four wago.tools CSV exports from a directory (TaxiNodes,
TaxiPath, TaxiPathNode, UiMapAssignment, build 1.60.1.71037 file
names) and provides:

  * per TaxiPath spline length and duration, ported from
    tools/wago_analysis/durations.py: duration_seconds =
    length_yards / TAXI_SPEED_YARDS_PER_SECOND + delay_total.
    Coordinator decision: the taxi speed is 32.0 yards per second,
    verified from vmangos/core
    src/game/Movement/WaypointMovementGenerator.cpp
    (PLAYER_FLIGHT_SPEED 32.0f). Delay is in seconds (vmangos
    TransportMgr); no ordinary flight path in this export carries
    a nonzero delay, but the term is kept so transport style paths
    price correctly.
  * a match from the shipped travel nodes to TaxiNodes, ported
    from tools/wago_analysis/crosscheck.py: a guide point name
    (TaxiNodes Name_lang before the comma) bridges through the
    flight master name to a shipped node, and the TaxiNode world
    position is verified by converting it through the
    UiMapAssignment rect for the shipped node zone and requiring
    it to land within MATCH_TOLERANCE_PCT zone local percent of
    the shipped node coordinates or, for a guide bridged
    candidate, of the guide point's own transcribed waypoint
    (the master NPC can stand further from the taxi anchor than
    the tolerance while the waypoint sits on it). A positional
    fallback in the
    primary (smallest containing) rect AreaID covers points with
    no guide bridge.
  * duration lookups between TaxiNodes, between shipped travel
    nodes, and between guide points by name.
  * the UiMapAssignment Rect geometry (verified axis mapping from
    tools/wago_analysis/borders.py) shared with the ingest border
    derivation: percent_x = 100 * (Region_4 - Pos_1) /
    (Region_4 - Region_1), percent_y = 100 * (Region_3 - Pos_0) /
    (Region_3 - Region_0).

Deterministic and stdlib only.
"""

import csv
import math
import os
import re
from collections import defaultdict

TAXI_SPEED_YARDS_PER_SECOND = 32.0

# Position verification tolerance for the TaxiNode to shipped node
# match, in zone local percent units (Euclidean in x, y percent
# space). Same value as the Wave 1 crosscheck: true matches are
# almost all under 0.5, and 2.0 stays well below the spacing of
# distinct flight points.
MATCH_TOLERANCE_PCT = 2.0


def find_wago_csv(wago_dir, stem):
    """Find exactly one plain or build-qualified export of a table."""
    candidates = sorted(name for name in os.listdir(wago_dir)
                        if name.startswith(stem + ".") and name.endswith(".csv")
                        and os.path.isfile(os.path.join(wago_dir, name)))
    if not candidates:
        raise FileNotFoundError(
            "no %s CSV found in %s" % (stem, wago_dir))
    if len(candidates) > 1:
        raise ValueError("multiple %s exports in %s, use one build per directory"
                         % (stem, wago_dir))
    return os.path.join(wago_dir, candidates[0])


def wago_exports(wago_dir):
    """Keep all four tables on the same build, including unmarked sets."""
    paths = {}
    builds = set()
    for stem in ("TaxiNodes", "TaxiPath", "TaxiPathNode", "UiMapAssignment"):
        path = find_wago_csv(wago_dir, stem)
        match = re.fullmatch(re.escape(stem) + r"(?:\.([0-9]+(?:\.[0-9]+){3}))?\.csv",
                             os.path.basename(path))
        if not match:
            raise ValueError("invalid %s build suffix in %s" % (stem, path))
        builds.add(match.group(1))
        paths[stem] = path
    if len(builds) != 1:
        raise ValueError("mixed Wago builds, use four exports from one build")
    return paths, builds.pop()


def read_csv_rows(path):
    with open(path, newline="", encoding="utf-8-sig") as handle:
        rows = list(csv.DictReader(handle))
    if not rows:
        raise ValueError("empty Wago table %s" % path)
    seen = set()
    for line, row in enumerate(rows, 2):
        if None in row or None in row.values():
            raise ValueError("incomplete row in %s, line %d" % (path, line))
        key = int(row["ID"])
        if key in seen:
            raise ValueError("duplicate ID %d in %s" % (key, path))
        seen.add(key)
    return rows


def point_name(name_lang):
    """The guide point name of a TaxiNodes row: Name_lang before
    the comma (for example "Stormwind, Elwynn" -> "Stormwind")."""
    return (name_lang or "").split(",")[0].strip()


class Rect:
    """One UiMapAssignment row as a world rect in (Pos_0, Pos_1)."""

    def __init__(self, row):
        self.uimap_id = int(row["UiMapID"])
        self.map_id = int(row["MapID"])
        self.area_id = int(row["AreaID"])
        self.r0 = float(row["Region_0"])
        self.r1 = float(row["Region_1"])
        self.r3 = float(row["Region_3"])
        self.r4 = float(row["Region_4"])
        self.ui_min_0 = float(row.get("UiMin_0") or 0)
        self.ui_min_1 = float(row.get("UiMin_1") or 0)
        self.ui_max_0 = float(row.get("UiMax_0") or 1)
        self.ui_max_1 = float(row.get("UiMax_1") or 1)

    @property
    def p0_min(self):
        return min(self.r0, self.r3)

    @property
    def p0_max(self):
        return max(self.r0, self.r3)

    @property
    def p1_min(self):
        return min(self.r1, self.r4)

    @property
    def p1_max(self):
        return max(self.r1, self.r4)

    @property
    def area(self):
        return (self.p0_max - self.p0_min) * (self.p1_max - self.p1_min)

    def contains(self, pos_0, pos_1):
        return (self.p0_min <= pos_0 <= self.p0_max
                and self.p1_min <= pos_1 <= self.p1_max)


def world_to_percent(rect, pos_0, pos_1):
    """World position to zone local percent through a rect, using
    the verified axis mapping (see the module docstring)."""
    u = (rect.r4 - pos_1) / (rect.r4 - rect.r1) if rect.r4 != rect.r1 else 0.0
    v = (rect.r3 - pos_0) / (rect.r3 - rect.r0) if rect.r3 != rect.r0 else 0.0
    x = 100.0 * (rect.ui_min_0 + u * (rect.ui_max_0 - rect.ui_min_0))
    y = 100.0 * (rect.ui_min_1 + v * (rect.ui_max_1 - rect.ui_min_1))
    return x, y


def percent_to_world(rect, pct_x, pct_y):
    """Inverse of world_to_percent. Returns (Pos_0, Pos_1)."""
    span_u = rect.ui_max_0 - rect.ui_min_0
    span_v = rect.ui_max_1 - rect.ui_min_1
    u = ((pct_x / 100.0) - rect.ui_min_0) / span_u if span_u else 0.0
    v = ((pct_y / 100.0) - rect.ui_min_1) / span_v if span_v else 0.0
    pos_1 = rect.r4 - u * (rect.r4 - rect.r1)
    pos_0 = rect.r3 - v * (rect.r3 - rect.r0)
    return pos_0, pos_1


def path_length_yards(rows):
    """Polyline length of one TaxiPath: the sum of Euclidean
    segment lengths over its TaxiPathNode rows in NodeIndex
    order, using Loc_0 / Loc_1 / Loc_2 as world yards."""
    total = 0.0
    for a, b in zip(rows, rows[1:]):
        dx = float(b["Loc_0"]) - float(a["Loc_0"])
        dy = float(b["Loc_1"]) - float(a["Loc_1"])
        dz = float(b["Loc_2"]) - float(a["Loc_2"])
        total += math.sqrt(dx * dx + dy * dy + dz * dz)
    return total


def path_stats(rows):
    """(length_yards, delay_total, duration_seconds) for one
    TaxiPath from its TaxiPathNode rows (any order; rows are
    sorted by NodeIndex here when the key is present)."""
    rows = sorted(rows, key=lambda r: int(r.get("NodeIndex") or 0))
    length = path_length_yards(rows)
    delay_total = sum(int(float(r.get("Delay") or 0)) for r in rows)
    duration = length / TAXI_SPEED_YARDS_PER_SECOND + delay_total
    return length, delay_total, duration


class TaxiData:
    """The four wago tables plus derived durations and rects."""

    def __init__(self, wago_dir):
        self.wago_dir = wago_dir
        paths, self.game_build = wago_exports(wago_dir)
        self.taxi_nodes = {}
        for row in read_csv_rows(paths["TaxiNodes"]):
            nid = int(row["ID"])
            self.taxi_nodes[nid] = {
                "taxi_node_id": nid,
                "name_lang": row["Name_lang"],
                "point_name": point_name(row["Name_lang"]),
                "pos": (float(row["Pos_0"]), float(row["Pos_1"]),
                        float(row["Pos_2"])),
                "continent_id": int(row["ContinentID"]),
                "flags": int(row["Flags"]),
            }
        self.taxi_paths = {}
        self.paths_by_pair = defaultdict(list)
        self.public_pairs = set()
        for row in read_csv_rows(paths["TaxiPath"]):
            pid = int(row["ID"])
            pair = (int(row["FromTaxiNode"]), int(row["ToTaxiNode"]))
            self.taxi_paths[pid] = pair
            self.paths_by_pair[pair].append(pid)
            if int(row.get("Cost") or 0) > 0:
                self.public_pairs.add(pair)
        # Some scheduled connections are free in both directions.
        # A one-way free transport does not establish a taxi route.
        self.paid_pairs = self.public_pairs.copy()
        self.public_pairs.update((a, b) for a, b in self.paths_by_pair
                                 if a != b and (b, a) in self.paths_by_pair)
        nodes_by_path = defaultdict(list)
        for row in read_csv_rows(paths["TaxiPathNode"]):
            if not row.get("Delay") or int(row["Delay"]) < 0:
                raise ValueError("missing or invalid Delay on TaxiPathNode %s" % row["ID"])
            nodes_by_path[int(row["PathID"])].append(row)
        self.path_durations = {}
        for pid in sorted(self.taxi_paths):
            rows = nodes_by_path.get(pid, [])
            # Some special transports have no spline. A gap in a
            # spline would connect nonadjacent points with a chord.
            indices = sorted(int(r["NodeIndex"]) for r in rows)
            if indices != list(range(len(rows))):
                raise ValueError("invalid NodeIndex sequence on TaxiPath %d" % pid)
            length, delay, duration = path_stats(rows)
            if not math.isfinite(duration):
                raise ValueError("nonfinite geometry on TaxiPath %d" % pid)
            self.path_durations[pid] = {
                "length_yards": length,
                "delay_total": delay,
                "duration_seconds": duration,
                "point_count": len(rows),
            }
        self.rects = [Rect(r) for r in read_csv_rows(paths["UiMapAssignment"])]
        self.rects_by_map = defaultdict(list)
        for rect in self.rects:
            self.rects_by_map[rect.map_id].append(rect)

    def zone_rects(self):
        """The largest MapID 0 or 1 rect per AreaID, as in the
        Wave 1 border prototype: zone maps live on the two
        continent maps, and each real zone has exactly one such
        row in this export."""
        best = {}
        for rect in self.rects:
            if rect.map_id not in (0, 1):
                continue
            if rect.area_id not in best or rect.area > best[rect.area_id].area:
                best[rect.area_id] = rect
        return best

    def rect_conversion(self, continent_id, pos_0, pos_1, area_want=None):
        """(area_id, (x_pct, y_pct), rect) for the smallest rect on
        a continent map that contains the world position,
        optionally restricted to one AreaID. None when no rect
        contains it."""
        best = None
        for rect in self.rects_by_map.get(continent_id, []):
            if area_want is not None and rect.area_id != area_want:
                continue
            if not rect.contains(pos_0, pos_1):
                continue
            if best is None or rect.area < best[0].area:
                best = (rect,)
        if best is None:
            return None
        rect = best[0]
        return rect.area_id, world_to_percent(rect, pos_0, pos_1), rect

    def duration_between_taxi_nodes(self, from_taxi_id, to_taxi_id):
        """Duration in seconds (float) of the directed TaxiPath
        between two TaxiNodes, or None when no such path exists."""
        # Some special transports share placeholder endpoints. Only a
        # pair actually used for pricing needs an unambiguous duration.
        pair = (from_taxi_id, to_taxi_id)
        paths = [self.path_durations[pid] for pid in self.paths_by_pair.get(pair, ())]
        values = {p["duration_seconds"] if p["point_count"] >= 2
                  and p["length_yards"] > 0 else None for p in paths}
        if len(values) > 1:
            raise ValueError("ambiguous TaxiPath durations for %s -> %s" % pair)
        return next(iter(values), None)

    def match_travel_nodes(self, travel_nodes, links_doc):
        """Map shipped travel node id -> sorted list of TaxiNode
        ids, by the crosscheck method in the module docstring.
        Only flight nodes take part."""
        flight_nodes = [n for n in travel_nodes
                        if n.get("kind") == "flight"]
        guide_by_name = defaultdict(list)
        for point in (links_doc or {}).get("points") or []:
            guide_by_name[point.get("name")].append(point)
        shipped_to_taxi = defaultdict(list)
        for nid in sorted(self.taxi_nodes):
            raw = self.taxi_nodes[nid]
            pos_0, pos_1 = raw["pos"][0], raw["pos"][1]
            cont = raw["continent_id"]
            primary = self.rect_conversion(cont, pos_0, pos_1)
            match = None
            # Guide bridged candidates: a guide point of the same
            # point name names a master, and a shipped flight node
            # carries that npc_name.
            bridged = []
            for point in guide_by_name.get(raw["point_name"], []):
                if not point.get("master"):
                    continue
                for node in flight_nodes:
                    if node.get("npc_name") != point["master"]:
                        continue
                    conv = self.rect_conversion(
                        cont, pos_0, pos_1, area_want=node.get("zone_id"))
                    if conv is None:
                        continue
                    dist = math.hypot(node["x"] - conv[1][0],
                                      node["y"] - conv[1][1])
                    # The bridge asserts this TaxiNode is the
                    # guide point itself, so the point's own
                    # transcribed waypoint is a second witness of
                    # the flight point position, independent of
                    # where the master NPC stands. A master can
                    # stand further from the taxi anchor than the
                    # tolerance while the waypoint sits on it
                    # (Fayran Elthas at Summit of Eternity: NPC
                    # spawn 2.69 percent from the converted
                    # TaxiNode, guide waypoint 0.12). The smaller
                    # witness distance verifies the candidate;
                    # name, master, and zone agreement are still
                    # all required.
                    way = point.get("way")
                    if way is not None:
                        dist = min(dist, math.hypot(
                            way[0] - conv[1][0], way[1] - conv[1][1]))
                    bridged.append((dist, node))
            bridged.sort(key=lambda item: item[0])
            if bridged and bridged[0][0] <= MATCH_TOLERANCE_PCT:
                match = bridged[0][1]
            elif primary is not None:
                nearest = None
                for node in flight_nodes:
                    if node.get("zone_id") != primary[0]:
                        continue
                    dist = math.hypot(node["x"] - primary[1][0],
                                      node["y"] - primary[1][1])
                    if nearest is None or dist < nearest[0]:
                        nearest = (dist, node)
                if (nearest is not None
                        and nearest[0] <= MATCH_TOLERANCE_PCT
                        and raw["flags"] != 1024
                        and not raw["name_lang"].startswith("zzOLD")):
                    match = nearest[1]
            if match is not None:
                shipped_to_taxi[match["node_id"]].append(nid)
        return {node_id: sorted(ids)
                for node_id, ids in shipped_to_taxi.items()}

    def duration_between_travel_nodes(self, matched, from_node_id,
                                      to_node_id):
        """Duration in seconds (float) between two shipped travel
        nodes through a match from match_travel_nodes, or None
        when either side is unmatched or no TaxiPath joins them.
        The minimum wins when a node matched several TaxiNodes."""
        durations = []
        for a in matched.get(from_node_id, []):
            for b in matched.get(to_node_id, []):
                dur = self.duration_between_taxi_nodes(a, b)
                if dur is not None:
                    durations.append(dur)
        return min(durations) if durations else None

    def guide_point_taxi_ids(self, links_doc, travel_nodes):
        """A list parallel to links_doc points: the sorted
        TaxiNode ids each guide point resolves to, through the
        shipped travel node that carries the point flight master
        name. Points with no master resolve to an empty list."""
        matched = self.match_travel_nodes(travel_nodes, links_doc)
        result = []
        for point in (links_doc or {}).get("points") or []:
            ids = set()
            for node in travel_nodes:
                if node.get("kind") != "flight":
                    continue
                if point.get("master") is None:
                    continue
                if node.get("npc_name") == point["master"]:
                    ids.update(matched.get(node["node_id"], []))
            result.append(sorted(ids))
        return result

    def duration_between_guide_points(self, links_doc, travel_nodes,
                                      from_name, to_name):
        """Duration in seconds (float) from a guide point name to
        another guide point name, or None when either point is
        unresolved or no TaxiPath joins them."""
        per_point = self.guide_point_taxi_ids(links_doc, travel_nodes)
        points = (links_doc or {}).get("points") or []
        durations = []
        for idx, point in enumerate(points):
            if point.get("name") != from_name:
                continue
            for jdx, other in enumerate(points):
                if other.get("name") != to_name:
                    continue
                for a in per_point[idx]:
                    for b in per_point[jdx]:
                        dur = self.duration_between_taxi_nodes(a, b)
                        if dur is not None:
                            durations.append(dur)
        return min(durations) if durations else None


def load_taxi_data(wago_dir):
    """Load the four wago CSVs from a directory into a TaxiData."""
    return TaxiData(wago_dir)


def public_flights(data, nodes, provisional=()):
    """Match paid and reciprocal free taxi paths to known, faction-compatible masters.

    Use the master's own zone rectangle. Several overlapping rectangles can
    contain the same taxi point. The 80 yard cap tolerates displaced landing
    pads, while rejecting a different town or an unplaced master.
    """
    rects = data.zone_rects()
    positions = []
    pending = {n["node_id"] for n in provisional}
    paid_stops = {a for a, b in data.paid_pairs if (b, a) in data.paid_pairs} if pending else set()
    for node in [*nodes, *provisional]:
        rect = rects.get(node.get("zone_id"))
        if node.get("kind") != "flight" or not rect:
            continue
        side = {"Alliance": 1, "Horde": 2, "Both": 3}.get(node.get("faction"), 0)
        pos = percent_to_world(rect, node["x"], node["y"])
        positions.append((node, rect.map_id, side, pos))
    endpoints = {}
    for tid, taxi in sorted(data.taxi_nodes.items()):
        mask = taxi["flags"] & 3
        if not mask or taxi["name_lang"].startswith("zzOLD"):
            continue
        candidates, nearby = [], []
        for node, continent, side, point in positions:
            if continent != taxi["continent_id"] or not mask & side:
                continue
            distance = math.hypot(point[0] - taxi["pos"][0], point[1] - taxi["pos"][1])
            if node["node_id"] in pending:
                # A title alone cannot add a master. Require a unique
                # close spawn and a paid round trip on the client map.
                if tid in paid_stops and distance <= 25 and side == mask:
                    nearby.append((node, side))
            elif distance <= 80:
                candidates.append((node, side & mask))
        if not candidates:
            candidates = nearby
        if len(candidates) == 1:
            endpoints[tid] = candidates[0]
    edges = []
    for a, b in sorted(data.public_pairs):
        if a not in endpoints or b not in endpoints:
            continue
        origin, src = endpoints[a]
        destination, dest = endpoints[b]
        side = src & dest
        if (not side or origin is destination or
                data.taxi_nodes[a]["continent_id"] != data.taxi_nodes[b]["continent_id"]):
            continue
        seconds = data.duration_between_taxi_nodes(a, b)
        if seconds is None or seconds < 1:
            continue
        for node, tid in ((origin, a), (destination, b)):
            name = data.taxi_nodes[tid]["point_name"]
            aliases = node.setdefault("location_aliases", [])
            if name and name not in aliases:
                aliases.append(name)
        edges.append(dict(kind="flight", from_node_id=origin["node_id"],
                          to_node_id=destination["node_id"], requires=[],
                          faction={1: "Alliance", 2: "Horde", 3: "Both"}[side],
                          cost_seconds=int(math.floor(seconds + 0.5))))
    used = {e[key] for e in edges for key in ("from_node_id", "to_node_id")}
    nodes.extend(n for n in provisional if n["node_id"] in used)
    return edges
