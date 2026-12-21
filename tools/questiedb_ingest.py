#!/usr/bin/env python3
"""Offline QuestieDB Forever ingest and normalization to Section 2.3 JSON.

Reads baked CBOR metadata directly from QuestieDB_Forever.toc and support
Lua tables under QuestieDB/support/Forever/. Never reads RestedXP or Zygor
guide data. Emits a clean Section 2.3 quest/dungeon/travel document ready
for tools/compile_data.py.
"""

import argparse
import base64
import csv
import hashlib
import json
import math
import os
import re
import struct
import sys
import zlib
from collections import defaultdict

try:
    import taxi_data
except ImportError:  # pragma: no cover, direct script runs have it
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import taxi_data

DEFAULT_QUESTIEDB_DIR = os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "inputs", "questiedb-extract", "QuestieDB"
)

# Race ID -> internal integer ID (matches Addon/Core/Eligibility.lua RACE_IDS
# plus Forever Skyborne races 95/96).
RACE_BITS = [
    (1 << 0, 1, "Alliance"),    # Human
    (1 << 1, 2, "Horde"),       # Orc
    (1 << 2, 3, "Alliance"),    # Dwarf
    (1 << 3, 4, "Alliance"),    # NightElf
    (1 << 4, 5, "Horde"),       # Undead
    (1 << 5, 6, "Horde"),       # Tauren
    (1 << 6, 7, "Alliance"),    # Gnome
    (1 << 7, 8, "Horde"),       # Troll
    (1 << 8, 9, "Horde"),       # Goblin
    (1 << 9, 10, "Horde"),      # BloodElf
    (1 << 10, 11, "Alliance"),  # Draenei
    (1 << 21, 12, "Alliance"),  # Worgen
    (1 << 32, 95, "Alliance"),  # SkyborneAlliance
    (1 << 33, 96, "Horde"),     # SkyborneHorde
]

# NPC field 15 (npcFlags in src/meta/npcMeta.lua) bit for an
# innkeeper. The value is not guessed: the source enum at
# src/corrections/enum/expansions.lua sets INNKEEPER = 128 in
# both the Classic npcFlags table and the Forever npcFlags
# table (the Forever table is the active flavor for this
# export, per X-Flavor: Forever in the toc), the same table
# whose FLIGHT_MASTER = 8 the flight master decode below uses.
INNKEEPER_NPC_FLAG = 128

# NPC field 15 bit for a flight master, from the same Forever
# npcFlags table: FLIGHT_MASTER = 8. Bit 8192 is STABLEMASTER
# in the Forever table; the tables in the same enum file where
# FLIGHT_MASTER = 8192 belong to other flavors (TBC, Wotlk,
# Cata, MoP) whose data this export does not carry. The flight
# decode below previously accepted "8 or 8192" and shipped 14
# stable masters as flight nodes (fix pass 12 flagged the
# clause; fix pass 13 removed it and censused the graph).
FLIGHT_MASTER_NPC_FLAG = 8

# QuestieDB src/corrections/enum/expansions.lua, Forever.npcFlags.
# A spirit healer spawn can corroborate a release point. It cannot
# determine which graveyard the server assigns.
SPIRIT_HEALER_NPC_FLAG = 32

# NPC field 15 bits for the fix pass 12 utility classes, from
# the same Forever npcFlags table in the source enum (see
# INNKEEPER_NPC_FLAG above): VENDOR = 4, TRAINER = 16,
# STABLEMASTER = 8192, REPAIR = 16384. The table carries no
# finer vendor or trainer bits: nothing in it separates ammo
# vendors from other vendors, or class trainers from profession
# trainers, so those two classes rest on the secondary signals
# documented at their collection sites below (item vendor goods
# for ammo, NPC field 14 subName for trainer class).
VENDOR_NPC_FLAG = 4
TRAINER_NPC_FLAG = 16
STABLEMASTER_NPC_FLAG = 8192
REPAIR_NPC_FLAG = 16384

# Item field 12 (class in src/meta/itemMeta.lua) value for
# projectile items: arrows, shot, and thrown projectiles. An NPC
# sells ammunition exactly when the source's item data (field
# 14, vendors) lists it as a vendor of a class 6 item.
PROJECTILE_ITEM_CLASS = 6

# The class words a class trainer's subName (NPC field 14,
# "Localized NPC title or function, such as Weapon Vendor" in
# src/meta/npcMeta.lua) may carry, title cased from the classKeys
# table of the same source enum file (the Forever table ships
# no classKeys of its own; the Classic table in the same file
# names WARRIOR, PALADIN, HUNTER, ROGUE, PRIEST, SHAMAN, MAGE,
# WARLOCK, and DRUID, plus DEATH_KNIGHT and MONK, for which no
# "<Class> Trainer" subName exists in this source). The class
# is read off the NPC's own subName, never inferred from
# anything else.
CLASS_TRAINER_WORDS = (
    "Warrior", "Paladin", "Hunter", "Rogue", "Priest",
    "Shaman", "Mage", "Warlock", "Druid",
)
_CLASS_TRAINER_SET = frozenset(CLASS_TRAINER_WORDS)


def class_trainer_class(subname):
    """The class word of a "<Class> Trainer" subName, or None.

    Only the literal two word form counts: "Pet Trainer",
    "Portal Trainer", "Weapon Master", "Master Mage", and the
    profession titles are not class trainers by this signal,
    however suggestive they look."""
    if not isinstance(subname, str):
        return None
    parts = subname.split(" ")
    if len(parts) == 2 and parts[1] == "Trainer" \
            and parts[0] in _CLASS_TRAINER_SET:
        return parts[0]
    return None


def load_pet_beast_ids(path):
    """Load the wanted pet teacher beast NPC ids from
    tools/inputs/pet_beasts.csv (fix pass 14).

    The CSV is a Worker A scrape artifact: leading comment lines
    (starting with #) are provenance, and the body carries one
    row per beast that teaches at least one tame-taught pet skill
    rank. Only the npc_id column is read here: identification of
    a pet teacher beast in the source is membership in this
    wanted set, and everything else about the beast (family,
    attack speed, provenance) joins later, in the compiler, from
    the same CSV. Returns a set of ints. Raises ValueError on a
    malformed or duplicate row.
    """
    wanted = set()
    with open(path, encoding="utf-8") as handle:
        lines = [line for line in handle.readlines()
                 if not line.startswith("#")]
    for row in csv.DictReader(lines):
        raw_id = (row.get("npc_id") or "").strip()
        if not raw_id:
            continue
        try:
            nid = int(raw_id)
        except ValueError:
            raise ValueError(
                "pet_beasts row is not an integer npc_id: %r" % (row,))
        if nid in wanted:
            raise ValueError(
                "pet_beasts npc id %d appears twice" % nid)
        wanted.add(nid)
    return wanted


def print_pet_census_report(wanted, emitted, absent, source_path=None):
    """Print the fix pass 14 pet beast census accounting of a
    full ingest run, in the style of the utility census report:
    every wanted beast is accounted for as emitted in the
    pet_beasts list or named as absent from the NPC DB."""
    print("Pet beast census report (fix pass 14):")
    print("  pet beasts: wanted %d (source: %s), "
          "emitted %d, absent from the NPC DB %d"
          % (wanted,
             source_path if source_path else
             "none: no pet_beasts.csv resolved",
             emitted, absent))

ALLIANCE_BASE_MASK = (1 << 0) | (1 << 2) | (1 << 3) | (1 << 6)
HORDE_BASE_MASK = (1 << 1) | (1 << 4) | (1 << 5) | (1 << 7)

CLASS_BITS = [
    (1 << 0, 1),    # Warrior
    (1 << 1, 2),    # Paladin
    (1 << 2, 3),    # Hunter
    (1 << 3, 4),    # Rogue
    (1 << 4, 5),    # Priest
    (1 << 5, 6),    # DeathKnight
    (1 << 6, 7),    # Shaman
    (1 << 7, 8),    # Mage
    (1 << 8, 9),    # Warlock
    (1 << 9, 10),   # Monk
    (1 << 10, 11),  # Druid
]

# Azeroth continents by classic Zone AreaID for flight connectivity.
EK_ZONES = {
    1, 3, 4, 8, 9, 10, 11, 12, 25, 28, 33, 36, 38, 40, 41, 44, 45, 46, 47,
    51, 85, 130, 139, 267, 1497, 1519, 1537, 3430, 3433, 4080,
}
KALIMDOR_ZONES = {
    14, 15, 16, 17, 141, 148, 188, 215, 220, 331, 357, 361, 400, 405, 406,
    440, 490, 493, 616, 618, 1377, 1637, 1638, 1657, 3524, 3525, 3557,
}

# Travel node faction normalization, shared with the compiler
# (tools/compile_data.py normalize_travel_faction): QuestieDB short
# codes and long forms both land on the quest record forms. A
# missing faction means the node is not faction restricted (the
# flight master build below already defaulted a missing source
# faction to "AH"), so it normalizes to Both.
TRAVEL_FACTION_MAP = {
    "A": "Alliance", "Alliance": "Alliance",
    "H": "Horde", "Horde": "Horde",
    "AH": "Both", "Both": "Both",
}


def normalize_travel_faction(raw):
    """Normalize a travel node faction value to Alliance, Horde, or
    Both. Unknown or missing values normalize to Both (no
    restriction), matching the flight master default."""
    if raw is None:
        return "Both"
    return TRAVEL_FACTION_MAP.get(str(raw), "Both")


def factions_compatible(fa, fb):
    """Whether one traveller could use both flight masters: the same
    faction, or either master neutral (Both). Mirrors nodeAllowed in
    Addon/Core/TravelRouter.lua. Takes the normalized long forms;
    never substring match them (the Wave C defect: "Both" contains
    neither "A" nor "H", so every neutral master lost its edges)."""
    return fa == fb or fa == "Both" or fb == "Both"


# Fixed-time boat, zeppelin, and tram connections across Azeroth (v1 estimates).
# Kind and faction are part of the plan 2.3 travel record: boats out
# of Alliance ports and the Deeprun Tram are Alliance, zeppelins are
# Horde, and the goblin ports (Booty Bay, Ratchet) serve Both.
STATIC_TRANSIT_NODES = [
    {"node_id": "boat_menethil", "name": "Menethil Harbor Dock", "zone_id": 11, "x": 4.6, "y": 57.1, "kind": "boat", "faction": "Alliance"},
    {"node_id": "boat_auberdine", "name": "Auberdine Dock", "zone_id": 148, "x": 32.4, "y": 43.8, "kind": "boat", "faction": "Alliance"},
    {"node_id": "boat_theramore", "name": "Theramore Isle Dock", "zone_id": 15, "x": 71.6, "y": 56.5, "kind": "boat", "faction": "Alliance"},
    {"node_id": "boat_ruttheran", "name": "Rut'theran Village Dock", "zone_id": 141, "x": 54.9, "y": 96.0, "kind": "boat", "faction": "Alliance"},
    {"node_id": "boat_bootybay", "name": "Booty Bay Dock", "zone_id": 33, "x": 25.9, "y": 73.1, "kind": "boat", "faction": "Both"},
    {"node_id": "boat_ratchet", "name": "Ratchet Dock", "zone_id": 17, "x": 63.7, "y": 38.6, "kind": "boat", "faction": "Both"},
    {"node_id": "zep_orgrimmar", "name": "Orgrimmar Zeppelin Tower", "zone_id": 14, "x": 50.8, "y": 13.8, "kind": "zeppelin", "faction": "Horde"},
    {"node_id": "zep_undercity", "name": "Undercity Zeppelin Tower", "zone_id": 85, "x": 60.7, "y": 58.8, "kind": "zeppelin", "faction": "Horde"},
    {"node_id": "zep_gromgol", "name": "Grom'gol Zeppelin Tower", "zone_id": 33, "x": 31.4, "y": 29.2, "kind": "zeppelin", "faction": "Horde"},
    {"node_id": "tram_stormwind", "name": "Stormwind Deeprun Tram", "zone_id": 1519, "x": 63.9, "y": 8.4, "kind": "portal", "faction": "Alliance"},
    {"node_id": "tram_ironforge", "name": "Ironforge Deeprun Tram", "zone_id": 1537, "x": 76.2, "y": 51.5, "kind": "portal", "faction": "Alliance"},
    # Travel graph truth pass (2026-11-23): docks and towers for the
    # seven Forever transit routes that had no static nodes. Coordinate
    # provenance is recorded in the pass fix log; values marked there
    # as approximate are anchored on the nearest QuestieDB NPC or
    # object spawn in the same zone, not surveyed in game.
    {"node_id": "boat_southshore", "name": "Southshore Dock", "zone_id": 267, "x": 49.8, "y": 62.4, "kind": "boat", "faction": "Alliance"},
    {"node_id": "boat_stormwind_harbor", "name": "Stormwind Harbor Dock", "zone_id": 1519, "x": 23.8, "y": 25.9, "kind": "boat", "faction": "Alliance"},
    {"node_id": "boat_steamwheedle", "name": "Steamwheedle Port Dock", "zone_id": 440, "x": 51.3, "y": 26.0, "kind": "boat", "faction": "Both"},
    {"node_id": "boat_powderfuse", "name": "Powderfuse Port Dock", "zone_id": 16591, "x": 79.5, "y": 52.7, "kind": "boat", "faction": "Both"},
    {"node_id": "boat_forgotten_coast", "name": "Forgotten Coast Dock", "zone_id": 357, "x": 44.0, "y": 44.0, "kind": "boat", "faction": "Alliance"},
    {"node_id": "boat_feathermoon", "name": "Feathermoon Dock", "zone_id": 357, "x": 31.0, "y": 42.1, "kind": "boat", "faction": "Alliance"},
    {"node_id": "zep_dalaran", "name": "Dalaran Zeppelin Tower", "zone_id": 36, "x": 8.46, "y": 59.21, "kind": "zeppelin", "faction": "Both"},
    {"node_id": "zep_valanaar", "name": "Valanaar Zeppelin Tower", "zone_id": 16593, "x": 58.1, "y": 80.4, "kind": "zeppelin", "faction": "Both"},
    {"node_id": "zep_skywatcher", "name": "Skywatcher Plateau Zeppelin Tower", "zone_id": 215, "x": 33.4, "y": 22.6, "kind": "zeppelin", "faction": "Horde"},
]

STATIC_TRANSIT_EDGES = [
    ("boat_menethil", "boat_auberdine", "boat", 120),
    ("boat_auberdine", "boat_menethil", "boat", 120),
    ("boat_menethil", "boat_theramore", "boat", 140),
    ("boat_theramore", "boat_menethil", "boat", 140),
    ("boat_auberdine", "boat_ruttheran", "boat", 60),
    ("boat_ruttheran", "boat_auberdine", "boat", 60),
    ("boat_bootybay", "boat_ratchet", "boat", 120),
    ("boat_ratchet", "boat_bootybay", "boat", 120),
    ("zep_orgrimmar", "zep_undercity", "zeppelin", 140),
    ("zep_undercity", "zep_orgrimmar", "zeppelin", 140),
    ("zep_orgrimmar", "zep_gromgol", "zeppelin", 140),
    ("zep_gromgol", "zep_orgrimmar", "zeppelin", 140),
    ("zep_undercity", "zep_gromgol", "zeppelin", 120),
    ("zep_gromgol", "zep_undercity", "zeppelin", 120),
    ("tram_stormwind", "tram_ironforge", "portal", 90),
    ("tram_ironforge", "tram_stormwind", "portal", 90),
    # Travel graph truth pass: the seven missing Forever transit
    # routes, directed both ways. Boats 120s, zeppelins 140s.
    ("boat_menethil", "boat_southshore", "boat", 120),
    ("boat_southshore", "boat_menethil", "boat", 120),
    ("boat_southshore", "boat_auberdine", "boat", 120),
    ("boat_auberdine", "boat_southshore", "boat", 120),
    ("boat_stormwind_harbor", "boat_auberdine", "boat", 120),
    ("boat_auberdine", "boat_stormwind_harbor", "boat", 120),
    ("boat_steamwheedle", "boat_powderfuse", "boat", 120),
    ("boat_powderfuse", "boat_steamwheedle", "boat", 120),
    ("boat_feathermoon", "boat_forgotten_coast", "boat", 120),
    ("boat_forgotten_coast", "boat_feathermoon", "boat", 120),
    ("zep_dalaran", "zep_valanaar", "zeppelin", 140),
    ("zep_valanaar", "zep_dalaran", "zeppelin", 140),
    ("zep_valanaar", "zep_skywatcher", "zeppelin", 140),
    ("zep_skywatcher", "zep_valanaar", "zeppelin", 140),
]


def guide_slug(name):
    """Slug for a created flight node id: lowercase, runs of
    non-alphanumeric characters collapse to one underscore."""
    return re.sub(r"[^a-z0-9]+", "_", str(name).lower()).strip("_")


def resolve_guide_zone_id(zone_name, area_names):
    """Resolve a guide zone name to an area id. area_names maps id
    to name (keys may be int or str). The guide sometimes prefixes
    a name the export does not carry ("The Riverglades" in the
    guide, "Riverglades" in the export), so an exact miss retries
    with a leading "The " stripped or added."""
    by_name = {}
    for key, value in area_names.items():
        by_name.setdefault(value, int(key))
    if zone_name in by_name:
        return by_name[zone_name]
    if zone_name.startswith("The ") and zone_name[4:] in by_name:
        return by_name[zone_name[4:]]
    if ("The " + zone_name) in by_name:
        return by_name["The " + zone_name]
    return None


def build_flight_edges_from_links(links_doc, travel_nodes, area_names):
    """Build flight edges from a transcribed flight links document
    (tools/inputs/forever_flight_links.json) instead of the all
    pairs clique. travel_nodes is the list of already emitted
    travel nodes; created flight nodes are appended to it.

    Matching is by flight master NPC name against the flight nodes
    that actually got emitted (the ingest dedups flight masters by
    zone and raw faction, so a master can exist in QuestieDB and
    still have no node). Unmatched points with coordinates get a
    created node, fm_guide_<slug of point name>. Two point entries
    can share one created node (Bragok at Ratchet has an Alliance
    entry and a Horde entry): the node is created once, and if the
    entries disagree on faction the node faction becomes Both,
    while every edge still carries its own entry faction. A
    created node carries requires = [its own node id] as its
    flight discovery key (truth pass item 4); edges always carry
    requires = [].

    A flies_to name resolves to every point entry of that name
    whose faction is compatible with the source entry faction, and
    an edge is emitted per compatible destination node, so a Both
    source fans out to both faction nodes of a destination. Points
    with no coordinates (Nighthaven, druid only) get no node and
    every directed entry touching them is counted as a skip.

    Returns (edges, report) where report itemizes every point as
    matched, created, or skipped, plus the totals."""
    points = links_doc.get("points") or []
    nodes_by_npc = {}
    for node in travel_nodes:
        if node.get("kind") == "flight" and node.get("npc_name"):
            nodes_by_npc.setdefault(node["npc_name"], node)

    report = {"matched": [], "created": [], "skipped_points": [],
              "directed_entries": 0, "edges_created": 0,
              "nighthaven_skips": 0}
    point_node_ids = []
    created_by_id = {}
    for entry in points:
        label = {"name": entry.get("name"),
                 "faction": entry.get("faction"),
                 "master": entry.get("master")}
        if entry.get("way") is None:
            point_node_ids.append(None)
            report["skipped_points"].append(label)
            continue
        matched = nodes_by_npc.get(entry.get("master"))
        if matched is not None:
            point_node_ids.append(matched["node_id"])
            report["matched"].append(dict(label, node_id=matched["node_id"]))
            continue
        node_id = "fm_guide_" + guide_slug(entry.get("name") or "")
        if node_id in created_by_id:
            node = created_by_id[node_id]
            if node["faction"] != entry.get("faction"):
                node["faction"] = "Both"
            point_node_ids.append(node_id)
            report["created"].append(dict(label, node_id=node_id,
                                           shared=True))
            continue
        zone_id = resolve_guide_zone_id(entry.get("zone"), area_names)
        node = {
            "node_id": node_id,
            "kind": "flight",
            "name": (area_names.get(zone_id)
                     or area_names.get(str(zone_id))
                     or entry.get("zone")),
            "npc_name": entry.get("master"),
            "zone_id": zone_id,
            "x": entry["way"][0],
            "y": entry["way"][1],
            # Discovery wiring (truth pass item 4, investigator
            # verdict): a created flight node carries its own node
            # id as its requires key, so the runtime treats the
            # point as undiscovered until the player opens a taxi
            # map in its zone. It is the node's own id used as a
            # discovery key, not an invented NPC id. This applies
            # only to created flight nodes, never to transit nodes.
            "requires": [node_id],
            "faction": entry.get("faction"),
        }
        created_by_id[node_id] = node
        travel_nodes.append(node)
        point_node_ids.append(node_id)
        report["created"].append(dict(label, node_id=node_id))

    points_by_name = {}
    for idx, entry in enumerate(points):
        points_by_name.setdefault(entry.get("name"), []).append(idx)

    edges = []
    seen = set()
    for idx, entry in enumerate(points):
        src_node = point_node_ids[idx]
        for dest_name in entry.get("flies_to") or []:
            report["directed_entries"] += 1
            if src_node is None:
                # Source point has no node (Nighthaven): the whole
                # directed entry is a skip, counted once per entry.
                report["nighthaven_skips"] += 1
                continue
            for dest_idx in points_by_name.get(dest_name, []):
                dest_entry = points[dest_idx]
                if not factions_compatible(entry.get("faction"),
                                           dest_entry.get("faction")):
                    continue
                dest_node = point_node_ids[dest_idx]
                if dest_node is None:
                    # Inbound reference to a skipped point, counted
                    # once per compatible destination entry.
                    report["nighthaven_skips"] += 1
                    continue
                key = (src_node, dest_node, entry.get("faction"))
                if key in seen:
                    continue
                seen.add(key)
                edges.append({
                    "from_node_id": src_node,
                    "to_node_id": dest_node,
                    "kind": "flight",
                    "cost_seconds": None,
                    "requires": [],
                    "faction": entry.get("faction"),
                })
    report["edges_created"] = len(edges)
    return edges, report


# Wago travel data pass (Wave 2a) constants and stamp.
#
# Coordinator decisions recorded here:
# * The stamp block below is written verbatim into the export
#   document under the "wago" key when --wago-dir is given. The
#   compiler reads document["wago"]; keep these key names exact.
# * Flight edge cost_seconds is the TaxiPath duration from
#   tools/taxi_data.py (spline length at 32 yards per second plus
#   any node Delay), rounded to the nearest integer second.
# * The border corroboration shipping gate is a 1000 yard radius
#   to the crossing midpoint with a minimum of 1 point per side.
#   The border report prints counts at BOTH 500 and 1000 yards for
#   every candidate so the choice stays auditable.
# * Fix pass 9 Wave G replaces the shared edge candidate method
#   with overlap band derivation: the rects overlap rather than
#   tile (121 same continent pairs overlap with positive area),
#   so most real borders lie inside an overlap band, not on a
#   shared rect edge. Candidates are every same continent pair
#   whose rects overlap with positive area, plus any pair whose
#   rects merely abut under the old shared edge rule (kept so a
#   pair the shared edge method could see is never lost; the
#   shipped Riverglades / Elwynn pair is an overlap pair whose
#   band centroid is exactly the old shared edge crossing, so it
#   does not move). The crossing point is the centroid of the
#   overlap band (the intersection rectangle), a point inside
#   both zones' maps by construction. The gate is unchanged from
#   the wago pass: at least 1 corroborating point per side
#   within 1000 yards, the standard the real pair passed at
#   10 / 40 and the padding artifact failed with 0 on one side
#   even at 1500 yards. Corroboration points come from
#   collect_export_points, which never counts zone_border
#   travel nodes, so a border node can never corroborate its
#   own pair or any other candidate.
# * BORDER_EDGE_COST_SECONDS ties to the existing project
#   constant ZONE_BORDER_PENALTY_SECONDS = 30 in
#   tools/compile_data.py and zoneBorderPenaltySeconds in
#   Addon/Data/Tuning.lua: 30 seconds is the project's standing
#   price for a zone crossing. Nothing else consumes that
#   constant for these edges, so there is no double charge.
WAGO_STAMP = {
    "source": "wago.tools DB2 exports",
    "game_build": "1.60.1.71037",
    "taxi_speed_yards_per_second": 32,
    "taxi_speed_source": "vmangos/core WaypointMovementGenerator.cpp PLAYER_FLIGHT_SPEED 32.0f",
    "flight_pricing_model": "wago_geometry_v1",
}

BORDER_EDGE_COST_SECONDS = 30
BORDER_TOLERANCE_YARDS = 50.0
BORDER_MIN_SEGMENT_YARDS = 200.0
BORDER_CORROBORATION_RADIUS_YARDS = 1000.0
BORDER_REPORT_RADII_YARDS = (500.0, 1000.0)
BORDER_MIN_POINTS_PER_SIDE = 1

# Polestar crossings pass (2026-12-09) constants and adoption set.
#
# Coordinator decisions recorded here:
# * The crossings input is Polestar's data/crossings.json pinned
#   from fitzforge/polestar branch next at commit
#   ddfb4abe8da121bf2ba9745aea4acf49d6320c26, optionally supplied at
#   tools/inputs/polestar_crossings.json. Its walks derive from
#   Carbonite's ZoneConnections (GPL-3.0), Polestar's own
#   navigation grid, and Polestar player recordings. Provenance
#   and the redistribution limits are recorded in
#   LICENSE.md.
# * A crossings record never moves a shipped border point. A
#   pair the rect derivation already ships is cross-validated
#   only: the crossings report records the per side distance
#   between the shipped crossing point and the crossings
#   endpoint, and disagreements are findings, not edits.
# * A pair the rect derivation does not ship becomes a gap fill
#   candidate at the crossings midpoint (the mean of the two
#   endpoints in world yards), judged by the SAME corroboration
#   gate as the rect candidates: at least
#   BORDER_MIN_POINTS_PER_SIDE export points within
#   BORDER_CORROBORATION_RADIUS_YARDS on each side, counted at
#   both report radii. The gate is applied unchanged. It matters
#   because the rect derivation's own candidate for the
#   Winterspring / Mount Hyjal pair is the centroid of a large
#   overlap band in an empty stretch of Winterspring (0 points
#   within 1000 yards, dropped), while the recorded crossing is
#   corroborated on both sides (8 Winterspring points, 125
#   Mount Hyjal points within 1000 yards of the midpoint).
# * A corroborated gap fill candidate ships only when its pair
#   is in POLESTAR_CROSSINGS_ADOPTED_PAIRS. The adoption set is
#   the owner's scope decision for this pass: the Mount Hyjal
#   entrance, the one zone pair where a zone (616) has no
#   walking connection at all. Every other corroborated
#   unshipped pair is printed in the crossings report as
#   corroborated, not adopted, and ships nothing; extending the
#   set is a new owner decision (see
#   docs/fix-polestar-crossings.md for the census).
# * Round 2 (2026-12-09, owner ruling on Jimmi's Neon High
#   verdict, docs/fix-crossings-round2.md): the adoption set
#   grows by the four corroborated Barrens and Tanaris pairs
#   from the round 1 census: The Barrens / Dustwallow Marsh
#   (17, 15), The Barrens / Mulgore (17, 215), The Barrens /
#   Stonetalon Mountains (17, 406), and Tanaris / Un'Goro
#   Crater (440, 490). The Barrens / Dustwallow pair carries
#   two crossings records, and the ruling adopts only the
#   Carbonite main road record (gate counts 111 / 55); the
#   north record (gate counts 39 / 53) is held for terrain
#   verification in POLESTAR_CROSSINGS_HELD, because whether
#   its path forces low level Horde through Northwatch Hold's
#   Alliance guards is unverified on terrain. Adoption
#   therefore discriminates by crossings record, not only by
#   pair: a held record is reported in its own held state,
#   ships nothing, and never consumes its pair's adoption
#   slot, whichever order the records appear in.
# * The crossings radius and z fields are not carried into the
#   emitted travel nodes: nothing in the planner reads them and
#   the compiler's travel node whitelist drops unknown node
#   fields, so carrying them would be dead data in the export.
#   They remain in the committed input file.
POLESTAR_CROSSINGS_COMMIT = \
    "ddfb4abe8da121bf2ba9745aea4acf49d6320c26"
POLESTAR_CROSSINGS_ADOPTED_PAIRS = frozenset({
    (616, 618),
    (15, 17), (17, 215), (17, 406), (440, 490),
})
# Crossings records held by owner ruling (round 2, 2026-12-09):
# corroborated by the gate but not adopted, each with the
# reason it waits. Keyed by crossings record id.
POLESTAR_CROSSINGS_HELD = {
    "dustwallow-marsh--the-barrens-north":
        "held for terrain verification: the record carries "
        "client walking-grid provenance, but whether the north "
        "entry forces low level Horde through Northwatch "
        "Hold's Alliance guards is unverified on terrain",
}


def price_flight_edges(flight_edges, travel_nodes, links_doc, data):
    """Price flight edges built from a links document with wago
    TaxiPath durations. Each edge cost_seconds becomes the
    duration between the TaxiNodes matched to its endpoint
    travel nodes, rounded to the nearest integer second (half
    up). Unpriced edges keep cost_seconds None and are counted in
    the returned report, never silently dropped."""
    matched = data.match_travel_nodes(travel_nodes, links_doc)
    report = {"priced": 0, "unpriced": 0, "unpriced_edges": []}
    for edge in flight_edges:
        duration = data.duration_between_travel_nodes(
            matched, edge["from_node_id"], edge["to_node_id"])
        if duration is None:
            report["unpriced"] += 1
            report["unpriced_edges"].append(
                (edge["from_node_id"], edge["to_node_id"]))
            continue
        edge["cost_seconds"] = int(math.floor(duration + 0.5))
        report["priced"] += 1
    return report


def print_flight_pricing_report(report):
    """Print the priced versus unpriced accounting of a wago
    pricing pass, in the style of print_flight_links_report."""
    print("Flight pricing report (wago TaxiPath durations):")
    for from_id, to_id in report["unpriced_edges"]:
        print("  unpriced %s -> %s: no TaxiPath between the matched "
              "TaxiNodes, cost_seconds left None" % (from_id, to_id))
    print("Flight pricing totals: %d priced, %d unpriced of %d "
          "flight edges" % (report["priced"], report["unpriced"],
                            report["priced"] + report["unpriced"]))


def nonpositive_cost_edges(edges):
    """The zero cost trap check: edges whose cost_seconds is
    missing or not positive. In a wago priced export every
    emitted travel edge must price above zero; a zero or missing
    cost would make a leg free in the router."""
    return [e for e in edges
            if e.get("cost_seconds") is None or e["cost_seconds"] <= 0]


def collect_export_zone_ids(quest_records, travel_nodes):
    """Zone ids present in the export, from travel nodes and from
    quest records (zone, giver, turn-in, objective zones)."""
    zones = set()
    for node in travel_nodes:
        if node.get("zone_id"):
            zones.add(node["zone_id"])
    for quest in quest_records:
        for key in ("zone_id", "giver_zone_id", "turnin_zone_id"):
            if quest.get(key):
                zones.add(quest[key])
        for obj in quest.get("objectives") or []:
            if obj.get("zone_id"):
                zones.add(obj["zone_id"])
    return zones


def collect_export_points(quest_records, travel_nodes):
    """Corroboration points per zone from the export itself:
    quest givers, objectives, and turn-ins with coordinates, plus
    travel nodes. Returns {zone_id: [(x, y), ...]} in zone local
    percent."""
    points = defaultdict(list)
    for node in travel_nodes:
        if node.get("kind") == "zone_border":
            # Self-corroboration is forbidden: a border node's
            # position is derived, not observed, so it never
            # counts toward its own pair or any other candidate.
            continue
        if node.get("zone_id") and node.get("x") is not None:
            points[node["zone_id"]].append((node["x"], node["y"]))
    for quest in quest_records:
        if quest.get("giver_zone_id") and quest.get("giver_x") is not None:
            points[quest["giver_zone_id"]].append(
                (quest["giver_x"], quest["giver_y"]))
        if quest.get("turnin_zone_id") and quest.get("turnin_x") is not None:
            points[quest["turnin_zone_id"]].append(
                (quest["turnin_x"], quest["turnin_y"]))
        for obj in quest.get("objectives") or []:
            if obj.get("zone_id") and obj.get("x") is not None:
                points[obj["zone_id"]].append((obj["x"], obj["y"]))
    return dict(points)


def _band_spans(ra, rb):
    """The intersection rectangle spans of two rects, in yards:
    (Pos_0 span, Pos_1 span), each clamped at zero when the
    rects do not overlap on that axis."""
    p0 = min(ra.p0_max, rb.p0_max) - max(ra.p0_min, rb.p0_min)
    p1 = min(ra.p1_max, rb.p1_max) - max(ra.p1_min, rb.p1_min)
    return max(0.0, p0), max(0.0, p1)


def derive_overlap_border_candidates(rects, zone_ids):
    """Overlap band border candidates (fix pass 9 Wave G): two
    zones on the same MapID whose rects overlap with positive
    area. The intersection rectangle is the band; the crossing
    point is its centroid, which lies inside both zones' maps.
    Zone order in each candidate is the sorted zone id order,
    matching the node id convention border_<a>_<b>."""
    items = sorted((z, rects[z]) for z in zone_ids if z in rects and z != 0)
    found = []
    for i in range(len(items)):
        for j in range(i + 1, len(items)):
            za, ra = items[i]
            zb, rb = items[j]
            if ra.map_id != rb.map_id:
                continue
            span0, span1 = _band_spans(ra, rb)
            if span0 <= 0.0 or span1 <= 0.0:
                continue
            cross = ((max(ra.p0_min, rb.p0_min)
                      + min(ra.p0_max, rb.p0_max)) / 2.0,
                     (max(ra.p1_min, rb.p1_min)
                      + min(ra.p1_max, rb.p1_max)) / 2.0)
            found.append({
                "zone_a": za,
                "zone_b": zb,
                "map_id": ra.map_id,
                "method": "overlap_band",
                "axis": None,
                "edge_gap_yards": 0.0,
                "shared_segment_yards": round(max(span0, span1), 1),
                "band_p0_span_yards": round(span0, 1),
                "band_p1_span_yards": round(span1, 1),
                "crossing_world": cross,
            })
    return found


def derive_shared_edge_border_candidates(
        rects, zone_ids,
        tolerance=BORDER_TOLERANCE_YARDS,
        min_segment=BORDER_MIN_SEGMENT_YARDS):
    """Border candidates from UiMapAssignment rects over the
    given zones, ported from tools/wago_analysis/borders.py: two
    zones on the same MapID whose rects share a collinear edge
    segment (facing edges within tolerance, no interpenetration
    beyond tolerance, overlap on the other axis at least
    min_segment yards). The crossing point is the midpoint of
    the shared segment with the edge coordinate set to the mean
    of the two edges."""
    items = sorted((z, rects[z]) for z in zone_ids if z in rects and z != 0)
    found = []
    for i in range(len(items)):
        for j in range(i + 1, len(items)):
            za, ra = items[i]
            zb, rb = items[j]
            if ra.map_id != rb.map_id:
                continue
            for axis in ("Pos_0", "Pos_1"):
                if axis == "Pos_0":
                    o_lo = max(ra.p1_min, rb.p1_min)
                    o_hi = min(ra.p1_max, rb.p1_max)
                else:
                    o_lo = max(ra.p0_min, rb.p0_min)
                    o_hi = min(ra.p0_max, rb.p0_max)
                overlap_other = o_hi - o_lo
                if overlap_other < min_segment:
                    continue
                for left, right, zl, zr in ((ra, rb, za, zb),
                                            (rb, ra, zb, za)):
                    if axis == "Pos_0":
                        l_hi, r_lo = left.p0_max, right.p0_min
                        depth = (min(left.p0_max, right.p0_max)
                                 - max(left.p0_min, right.p0_min))
                    else:
                        l_hi, r_lo = left.p1_max, right.p1_min
                        depth = (min(left.p1_max, right.p1_max)
                                 - max(left.p1_min, right.p1_min))
                    gap = r_lo - l_hi
                    if abs(gap) <= tolerance and depth <= tolerance:
                        edge = (l_hi + r_lo) / 2.0
                        mid_other = (o_lo + o_hi) / 2.0
                        cross = ((edge, mid_other) if axis == "Pos_0"
                                 else (mid_other, edge))
                        span0, span1 = _band_spans(ra, rb)
                        found.append({
                            "zone_a": zl,
                            "zone_b": zr,
                            "map_id": ra.map_id,
                            "method": "shared_edge",
                            "axis": axis,
                            "edge_gap_yards": round(gap, 2),
                            "shared_segment_yards": round(overlap_other, 1),
                            "band_p0_span_yards": round(span0, 1),
                            "band_p1_span_yards": round(span1, 1),
                            "crossing_world": cross,
                        })
                        break
    seen = set()
    unique = []
    for cand in found:
        key = (min(cand["zone_a"], cand["zone_b"]),
               max(cand["zone_a"], cand["zone_b"]), cand["axis"])
        if key not in seen:
            seen.add(key)
            unique.append(cand)
    return unique


def derive_border_candidates(rects, zone_ids):
    """All border candidates: overlap band candidates first
    (fix pass 9 Wave G), then shared edge candidates for pairs
    the overlap method did not already surface (pairs whose
    rects merely abut). A pair appears at most once, and the
    overlap crossing wins when both methods see the pair."""
    merged = derive_overlap_border_candidates(rects, zone_ids)
    seen = {(min(c["zone_a"], c["zone_b"]), max(c["zone_a"], c["zone_b"]))
            for c in merged}
    for cand in derive_shared_edge_border_candidates(rects, zone_ids):
        key = (min(cand["zone_a"], cand["zone_b"]),
               max(cand["zone_a"], cand["zone_b"]))
        if key not in seen:
            seen.add(key)
            merged.append(cand)
    return merged


def _area_name(area_names, zone_id):
    name = area_names.get(zone_id)
    if name is None:
        name = area_names.get(str(zone_id))
    return name


def build_border_nodes_and_edges(rects, zone_ids, points_by_zone,
                                 area_names):
    """Derive border candidates, corroborate them against the
    export points, and emit nodes and directed edges for the
    shipped pairs.

    Shipping gate (coordinator decision): at least
    BORDER_MIN_POINTS_PER_SIDE points within
    BORDER_CORROBORATION_RADIUS_YARDS (1000) of the crossing
    midpoint on each side. Counts are recorded at both report
    radii (500 and 1000 yards) for every candidate.

    A shipped pair emits two nodes, border_<zoneA>_<zoneB> in
    zone A and border_<zoneB>_<zoneA> in zone B, kind
    "zone_border", named "<neighbour zone display name> Border",
    at the crossing midpoint in each zone local percent, with no
    faction key and requires []; and two directed edges, kind
    "zone_border", cost_seconds BORDER_EDGE_COST_SECONDS, with
    no faction key.

    Returns (nodes, edges, report)."""
    candidates = derive_border_candidates(rects, zone_ids)
    nodes = []
    edges = []
    report = {"candidates": []}
    for cand in candidates:
        cross_0, cross_1 = cand["crossing_world"]
        counts = {}
        for radius in BORDER_REPORT_RADII_YARDS:
            per_side = {}
            for side_key, zone_key in (("a", "zone_a"), ("b", "zone_b")):
                zone = cand[zone_key]
                rect = rects[zone]
                within = 0
                for (x, y) in points_by_zone.get(zone, []):
                    p0, p1 = taxi_data.percent_to_world(rect, x, y)
                    if math.hypot(p0 - cross_0, p1 - cross_1) <= radius:
                        within += 1
                per_side[side_key] = within
            counts[int(radius)] = per_side
        gate = counts[int(BORDER_CORROBORATION_RADIUS_YARDS)]
        shipped = all(gate[side] >= BORDER_MIN_POINTS_PER_SIDE
                      for side in ("a", "b"))
        entry = {
            "zone_a": cand["zone_a"],
            "zone_b": cand["zone_b"],
            "zone_a_name": _area_name(area_names, cand["zone_a"]),
            "zone_b_name": _area_name(area_names, cand["zone_b"]),
            "axis": cand["axis"],
            "method": cand["method"],
            "edge_gap_yards": cand["edge_gap_yards"],
            "shared_segment_yards": cand["shared_segment_yards"],
            "band_p0_span_yards": cand["band_p0_span_yards"],
            "band_p1_span_yards": cand["band_p1_span_yards"],
            "crossing_world": [round(cross_0, 1), round(cross_1, 1)],
            "counts": counts,
            "shipped": shipped,
        }
        report["candidates"].append(entry)
        if not shipped:
            continue
        za, zb = cand["zone_a"], cand["zone_b"]
        id_a = "border_%d_%d" % (za, zb)
        id_b = "border_%d_%d" % (zb, za)
        for zone, node_id, neighbour in (
                (za, id_a, zb), (zb, id_b, za)):
            pct_x, pct_y = taxi_data.world_to_percent(
                rects[zone], cross_0, cross_1)
            nodes.append({
                "node_id": node_id,
                "kind": "zone_border",
                "name": "%s Border" % _area_name(area_names, neighbour),
                "zone_id": zone,
                "x": round(pct_x, 2),
                "y": round(pct_y, 2),
                "requires": [],
            })
        for from_id, to_id in ((id_a, id_b), (id_b, id_a)):
            edges.append({
                "from_node_id": from_id,
                "to_node_id": to_id,
                "kind": "zone_border",
                "cost_seconds": BORDER_EDGE_COST_SECONDS,
                "requires": [],
            })
    report["shipped"] = sum(1 for c in report["candidates"] if c["shipped"])
    return nodes, edges, report


def print_border_report(report):
    """Print every border candidate with its shared segment
    length, corroboration counts at 500 and 1000 yards per side,
    and its shipped or dropped verdict. Nothing is dropped
    silently."""
    print("Zone border report (wago UiMapAssignment derivation):")
    for cand in report["candidates"]:
        print("  candidate %s (%s) / %s (%s): method %s, band "
              "%.1f x %.1f yd, crossing (%.1f, %.1f), "
              "counts at 500 yd a=%d b=%d, at 1000 yd a=%d b=%d, %s"
              % (cand["zone_a"], cand["zone_a_name"],
                 cand["zone_b"], cand["zone_b_name"],
                 cand["method"],
                 cand["band_p0_span_yards"], cand["band_p1_span_yards"],
                 cand["crossing_world"][0], cand["crossing_world"][1],
                 cand["counts"][500]["a"], cand["counts"][500]["b"],
                 cand["counts"][1000]["a"], cand["counts"][1000]["b"],
                 "shipped" if cand["shipped"] else "dropped"))
    print("Zone border totals: %d candidate(s), %d shipped, %d "
          "dropped" % (len(report["candidates"]), report["shipped"],
                       len(report["candidates"]) - report["shipped"]))


def build_crossings_border_nodes_and_edges(
        rects, points_by_zone, area_names, uimap_to_area,
        crossings_doc, shipped_crossings, adopted_pairs=None,
        held=None):
    """Cross-validate shipped border pairs against the Polestar
    crossings input and gap fill adopted unshipped pairs.

    shipped_crossings maps each pair the rect derivation shipped
    (sorted zone id tuple) to its crossing point in world yards.
    For those pairs this function only measures: the per side
    distance between the shipped crossing point and the crossings
    endpoint, recorded in the report. It emits no nodes for them,
    so a crossings record can never move a shipped border point.

    For a pair the rect derivation did not ship, the crossings
    midpoint (the mean of the two endpoints in world yards) is
    judged by the same corroboration gate as the rect
    candidates: at least BORDER_MIN_POINTS_PER_SIDE export
    points within BORDER_CORROBORATION_RADIUS_YARDS on each
    side, with counts recorded at both report radii. A passing
    candidate whose record id is in held (POLESTAR_CROSSINGS_HELD
    by default, a mapping of record id to the reason it waits)
    is reported as held and emits nothing; the held state is
    checked before adoption, so a held record never consumes
    its pair's adoption slot and a sibling record of the same
    pair can still be adopted. A passing candidate emits nodes
    and edges only when its pair is in adopted_pairs
    (POLESTAR_CROSSINGS_ADOPTED_PAIRS by default) and no record
    of the pair was adopted yet; the nodes sit at the crossings
    endpoints themselves (each side's node at its own endpoint
    in that zone's local percent), named and priced exactly
    like rect derived border nodes. A passing candidate outside
    the adoption set is reported as corroborated, not adopted,
    and emits nothing. A held candidate that fails the gate is
    reported as dropped, like any other: the gate is judged
    first, the hold only speaks for corroborated records.

    Crossings that cannot be converted (an endpoint flagged
    offMap, a UiMap with no area mapping, an area with no
    UiMapAssignment rect, or both endpoints mapping to one area)
    are reported as skipped with the reason. The point-less
    "open" pair records are reported with their shipped status
    only; they carry no point to validate or adopt.

    Returns (nodes, edges, report)."""
    if adopted_pairs is None:
        adopted_pairs = POLESTAR_CROSSINGS_ADOPTED_PAIRS
    if held is None:
        held = POLESTAR_CROSSINGS_HELD
    nodes = []
    edges = []
    report = {"validated": [], "adopted": [], "held": [],
              "corroborated_not_adopted": [], "dropped": [],
              "skipped": [], "open_pairs": []}
    adopted_done = set()
    for crossing in crossings_doc.get("crossings") or []:
        cid = crossing.get("id")
        endpoints = {}
        skip_reason = None
        for side in ("a", "b"):
            ep = crossing.get(side) or {}
            if ep.get("offMap"):
                skip_reason = "endpoint %s is offMap" % side
                break
            area = uimap_to_area.get(ep.get("map"))
            if area is None:
                skip_reason = ("UiMap %s has no area mapping"
                               % ep.get("map"))
                break
            if area not in rects:
                skip_reason = ("area %s has no UiMapAssignment rect"
                               % area)
                break
            endpoints[area] = ep
        if skip_reason is None and len(endpoints) != 2:
            skip_reason = "both endpoints map to the same area"
        if skip_reason is not None:
            report["skipped"].append({"id": cid,
                                      "reason": skip_reason})
            continue
        (za, _ep_a), (zb, _ep_b) = sorted(endpoints.items())
        pair = (za, zb)
        world = {}
        for zone, ep in endpoints.items():
            world[zone] = taxi_data.percent_to_world(
                rects[zone], ep["x"], ep["y"])
        if pair in shipped_crossings:
            cross_0, cross_1 = shipped_crossings[pair]
            distances = {}
            for zone in (za, zb):
                p0, p1 = world[zone]
                distances[zone] = round(
                    math.hypot(p0 - cross_0, p1 - cross_1), 1)
            report["validated"].append({
                "id": cid, "pair": pair, "distances": distances})
            continue
        mid = ((world[za][0] + world[zb][0]) / 2.0,
               (world[za][1] + world[zb][1]) / 2.0)
        counts = {}
        for radius in BORDER_REPORT_RADII_YARDS:
            per_side = {}
            for side_key, zone in (("a", za), ("b", zb)):
                rect = rects[zone]
                within = 0
                for (x, y) in points_by_zone.get(zone, []):
                    p0, p1 = taxi_data.percent_to_world(rect, x, y)
                    if math.hypot(p0 - mid[0], p1 - mid[1]) <= radius:
                        within += 1
                per_side[side_key] = within
            counts[int(radius)] = per_side
        gate = counts[int(BORDER_CORROBORATION_RADIUS_YARDS)]
        corroborated = all(
            gate[side] >= BORDER_MIN_POINTS_PER_SIDE
            for side in ("a", "b"))
        entry = {"id": cid, "pair": pair, "counts": counts}
        if not corroborated:
            report["dropped"].append(entry)
            continue
        if cid in held:
            entry["reason"] = held[cid]
            report["held"].append(entry)
            continue
        if pair not in adopted_pairs or pair in adopted_done:
            report["corroborated_not_adopted"].append(entry)
            continue
        adopted_done.add(pair)
        report["adopted"].append(entry)
        id_a = "border_%d_%d" % (za, zb)
        id_b = "border_%d_%d" % (zb, za)
        for zone, node_id, neighbour in (
                (za, id_a, zb), (zb, id_b, za)):
            ep = endpoints[zone]
            nodes.append({
                "node_id": node_id,
                "kind": "zone_border",
                "name": "%s Border" % _area_name(area_names, neighbour),
                "zone_id": zone,
                "x": round(ep["x"], 2),
                "y": round(ep["y"], 2),
                "requires": [],
            })
        for from_id, to_id in ((id_a, id_b), (id_b, id_a)):
            edges.append({
                "from_node_id": from_id,
                "to_node_id": to_id,
                "kind": "zone_border",
                "cost_seconds": BORDER_EDGE_COST_SECONDS,
                "requires": [],
            })
    for entry in crossings_doc.get("open") or []:
        area_a = uimap_to_area.get(entry.get("a"))
        area_b = uimap_to_area.get(entry.get("b"))
        if area_a is None or area_b is None:
            report["open_pairs"].append(
                {"pair": None, "shipped": False})
            continue
        pair = (min(area_a, area_b), max(area_a, area_b))
        report["open_pairs"].append(
            {"pair": pair, "shipped": pair in shipped_crossings})
    return nodes, edges, report


def print_crossings_report(report):
    """Print the full crossings accounting: every validated
    shipped pair with its per side distances, every adopted,
    held, corroborated-but-not-adopted, and dropped gap fill
    candidate with its gate counts, every skipped crossing
    with its reason, and the point-less open pairs. Nothing is
    dropped silently."""
    print("Polestar crossings report (cross-validation and gap "
          "fill):")
    for entry in report["validated"]:
        dist = ", ".join(
            "zone %d %.1f yd" % (zone, entry["distances"][zone])
            for zone in sorted(entry["distances"]))
        print("  validated %s (pair %d / %d): shipped crossing "
              "point to crossings endpoint, %s"
              % (entry["id"], entry["pair"][0], entry["pair"][1],
                 dist))
    for entry in report["adopted"]:
        print("  adopted %s (pair %d / %d): counts at 500 yd "
              "a=%d b=%d, at 1000 yd a=%d b=%d, shipped from the "
              "crossings input"
              % (entry["id"], entry["pair"][0], entry["pair"][1],
                 entry["counts"][500]["a"],
                 entry["counts"][500]["b"],
                 entry["counts"][1000]["a"],
                 entry["counts"][1000]["b"]))
    for entry in report["held"]:
        print("  held for terrain verification %s (pair %d / %d): "
              "counts at 500 yd a=%d b=%d, at 1000 yd a=%d b=%d, "
              "%s"
              % (entry["id"], entry["pair"][0], entry["pair"][1],
                 entry["counts"][500]["a"],
                 entry["counts"][500]["b"],
                 entry["counts"][1000]["a"],
                 entry["counts"][1000]["b"],
                 entry["reason"]))
    for entry in report["corroborated_not_adopted"]:
        print("  corroborated, not adopted %s (pair %d / %d): "
              "counts at 500 yd a=%d b=%d, at 1000 yd a=%d b=%d"
              % (entry["id"], entry["pair"][0], entry["pair"][1],
                 entry["counts"][500]["a"],
                 entry["counts"][500]["b"],
                 entry["counts"][1000]["a"],
                 entry["counts"][1000]["b"]))
    for entry in report["dropped"]:
        print("  dropped %s (pair %d / %d): counts at 500 yd "
              "a=%d b=%d, at 1000 yd a=%d b=%d, gate not met"
              % (entry["id"], entry["pair"][0], entry["pair"][1],
                 entry["counts"][500]["a"],
                 entry["counts"][500]["b"],
                 entry["counts"][1000]["a"],
                 entry["counts"][1000]["b"]))
    for entry in report["skipped"]:
        print("  skipped %s: %s" % (entry["id"], entry["reason"]))
    for entry in report["open_pairs"]:
        if entry["pair"] is None:
            print("  open pair: unmapped UiMap, not checked")
        else:
            print("  open pair %d / %d: point-less record, pair "
                  "%s" % (entry["pair"][0], entry["pair"][1],
                          "shipped" if entry["shipped"]
                          else "not shipped"))
    print("Polestar crossings totals: %d validated, %d adopted, "
          "%d held, %d corroborated not adopted, %d dropped, "
          "%d skipped, %d open pair(s)"
          % (len(report["validated"]), len(report["adopted"]),
             len(report["held"]),
             len(report["corroborated_not_adopted"]),
             len(report["dropped"]), len(report["skipped"]),
             len(report["open_pairs"])))


def print_flight_links_report(report):
    """Print the full per point accounting of a links based build:
    every guide point matched, created, or skipped, plus totals.
    Nothing is dropped silently."""
    print("Flight links match report:")
    for item in report["matched"]:
        print("  matched %s (%s, master %s) -> %s"
              % (item["name"], item["faction"], item["master"],
                 item["node_id"]))
    for item in report["created"]:
        suffix = " (shared node)" if item.get("shared") else ""
        print("  created %s (%s, master %s) -> %s%s"
              % (item["name"], item["faction"], item["master"],
                 item["node_id"], suffix))
    for item in report["skipped_points"]:
        print("  skipped %s (%s, master %s): no coordinates, no node"
              % (item["name"], item["faction"], item["master"]))
    print("Flight links totals: %d directed list entries, %d flight "
          "edges created, %d skipped entries touching coordinate-less "
          "points" % (report["directed_entries"],
                      report["edges_created"],
                      report["nighthaven_skips"]))
    print("Discovery wiring: every created flight node carries "
          "requires = [its own node_id] as its discovery key (truth "
          "pass item 4, investigator verdict); matched QuestieDB "
          "nodes keep requires = [npc id] and no transit node "
          "carries a requires key.")


def decode_cbor(data, pos=0):
    """Minimal pure-Python CBOR decoder supporting RFC 8949 major types 0..7."""
    b = data[pos]
    pos += 1
    major = b >> 5
    add = b & 31
    if major == 7:
        if add == 20:
            return False, pos
        if add == 21:
            return True, pos
        if add in (22, 23):
            return None, pos
        if add == 24:
            val = data[pos]
            return val, pos + 1
        if add == 25:
            return struct.unpack(">e", data[pos:pos + 2])[0], pos + 2
        if add == 26:
            return struct.unpack(">f", data[pos:pos + 4])[0], pos + 4
        if add == 27:
            return struct.unpack(">d", data[pos:pos + 8])[0], pos + 8
        if add == 31:
            return "BREAK", pos
        return add, pos

    if add < 24:
        val = add
    elif add == 24:
        val = data[pos]
        pos += 1
    elif add == 25:
        val = struct.unpack(">H", data[pos:pos + 2])[0]
        pos += 2
    elif add == 26:
        val = struct.unpack(">I", data[pos:pos + 4])[0]
        pos += 4
    elif add == 27:
        val = struct.unpack(">Q", data[pos:pos + 8])[0]
        pos += 8
    elif add == 31:
        val = None
    else:
        raise ValueError("Unsupported CBOR additional info: %d" % add)

    if major == 0:
        return val, pos
    if major == 1:
        return -1 - val, pos
    if major == 2:
        if val is None:
            chunks = []
            while data[pos] != 0xFF:
                chunk, pos = decode_cbor(data, pos)
                chunks.append(chunk)
            return b"".join(chunks), pos + 1
        return data[pos:pos + val], pos + val
    if major == 3:
        if val is None:
            chunks = []
            while data[pos] != 0xFF:
                chunk, pos = decode_cbor(data, pos)
                chunks.append(chunk)
            return "".join(chunks), pos + 1
        return data[pos:pos + val].decode("utf-8", "replace"), pos + val
    if major == 4:
        arr = []
        if val is None:
            while data[pos] != 0xFF:
                item, pos = decode_cbor(data, pos)
                arr.append(item)
            return arr, pos + 1
        for _ in range(val):
            item, pos = decode_cbor(data, pos)
            arr.append(item)
        return arr, pos
    if major == 5:
        out = {}
        if val is None:
            while data[pos] != 0xFF:
                k, pos = decode_cbor(data, pos)
                v, pos = decode_cbor(data, pos)
                out[k] = v
            return out, pos + 1
        for _ in range(val):
            k, pos = decode_cbor(data, pos)
            v, pos = decode_cbor(data, pos)
            out[k] = v
        return out, pos
    if major == 6:
        return decode_cbor(data, pos)
    raise ValueError("Unsupported CBOR major type: %d" % major)


def parse_toc_metadata(toc_path):
    meta = {}
    with open(toc_path, "r", encoding="utf-8") as handle:
        for line in handle:
            if line.startswith("## X-"):
                key, _, value = line[3:].rstrip("\r\n").partition(":")
                meta[key.strip()] = value.strip()
            elif line.startswith("## Version:"):
                # The release version is a plain toc line, not an
                # X- key. export_questiedb reads it as "Version";
                # without this branch the stamp silently fell back
                # to the hardcoded default and mislabeled any
                # release newer than the pin.
                key, _, value = line[3:].rstrip("\r\n").partition(":")
                meta[key.strip()] = value.strip()
    return meta


# The release version is provenance, not a default. Both real
# releases carry a three-component dotted numeric Version, and
# anything else means the toc did not parse as a QuestieDB
# release. Fail closed (data update hardening, Nov 30, 2026):
# a silent "1.1.4" fallback in this path is what would have
# stamped 1.1.7 content as 1.1.4 once the Version line failed
# to parse for any reason.
RELEASE_VERSION_PATTERN = re.compile(r"^\d+\.\d+\.\d+$")


def source_version_stamp(meta, toc_path=None):
    """Compose the questiedb-forever-<version>-<commit> source
    stamp from parsed toc metadata. Raises ValueError when the
    release Version is missing or malformed; the stamp feeds
    the compiler's data version, so a defaulted or verbatim
    malformed version would mislabel every shipped file."""
    version = meta.get("Version")
    where = " in %s" % toc_path if toc_path else ""
    if version is None:
        raise ValueError(
            "QuestieDB toc%s carries no ## Version: line; refusing "
            "to stamp the export with a defaulted release version"
            % where)
    if not RELEASE_VERSION_PATTERN.match(version):
        raise ValueError(
            "QuestieDB toc%s carries a malformed ## Version: value "
            "%r; refusing to stamp the export" % (where, version))
    commit = meta.get("X-BUILD-COMMIT", "unknown")[:12]
    return "questiedb-forever-%s-%s" % (version, commit)


def get_stored(meta, key):
    val = meta.get(key)
    if val and val.startswith("~") and val.endswith("~") and val[1:-1].isdigit():
        parts = int(val[1:-1])
        return "".join(meta["%s-%d" % (key, i)] for i in range(1, parts + 1))
    return val


def as_text(val):
    if isinstance(val, bytes):
        return val.decode("utf-8", "replace")
    return val


def as_field_map(val):
    """Normalize CBOR scalar rows that arrive as either 1-based maps or lists."""
    if isinstance(val, dict):
        return val
    if isinstance(val, list):
        return {i + 1: item for i, item in enumerate(val) if item is not None}
    return {}


def decode_cbor_field(meta, key, compressed=False):
    raw = get_stored(meta, key)
    if raw is None:
        return None
    blob = base64.b64decode(raw)
    if compressed:
        blob = zlib.decompress(blob)
    val, _ = decode_cbor(blob, 0)
    return val


def parse_quest_xp(support_dir):
    xp_map = {}
    missing = 0
    replacement_chars = 0
    row_re = re.compile(r"\[(\d+)\]\s*=\s*\{\s*(-?\d+)\s*,\s*(\d+)\s*\}")
    for fname in ("xpDB-classic.lua", "xpDB-traces.lua"):
        fpath = os.path.join(support_dir, "QuestXP", fname)
        if not os.path.isfile(fpath):
            # Fix pass 18, B3: a missing xpDB source used to be a
            # silent empty map. Count and warn instead.
            missing += 1
            print("WARNING: quest XP source file missing, treated "
                  "as empty: %s" % fpath)
            continue
        with open(fpath, "r", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                replacement_chars += line.count("\ufffd")
                m = row_re.search(line)
                if m:
                    qid = int(m.group(1))
                    qlevel = int(m.group(2))
                    bxp = int(m.group(3))
                    xp_map[qid] = (qlevel, bxp)
    if missing or replacement_chars:
        print("  quest XP parse: %d source file(s) missing, %d "
              "U+FFFD replacement character(s) in decoded lines"
              % (missing, replacement_chars))
    return xp_map


def parse_dungeons(support_dir):
    dpath = os.path.join(support_dir, "Zones", "dungeons.lua")
    dungeons = {}
    area_to_dungeon = {}
    line_re = re.compile(
        r'^\s*\[(\d+)\]\s*=\s*\{"([^"]+)"\s*,\s*(\{[^}]*\}|nil)\s*,\s*(\d+)'
    )
    dropped = 0
    replacement_chars = 0
    with open(dpath, "r", encoding="utf-8", errors="replace") as handle:
        for line in handle:
            replacement_chars += line.count("\ufffd")
            m = line_re.match(line)
            if not m:
                if line.strip():
                    dropped += 1
                continue
            area_id = int(m.group(1))
            name = m.group(2)
            alts_raw = m.group(3)
            parent_zone = int(m.group(4))
            did = "dng_%d" % area_id
            locations = line[m.end():].partition("--")[0]
            entrances = []
            if locations.lstrip().startswith(",{{"):
                for zone, x, y in re.findall(
                        r"\{\s*(\d+),\s*(\d+(?:\.\d+)?),\s*(\d+(?:\.\d+)?)\s*\}", locations):
                    point = {"zoneId": int(zone), "x": float(x), "y": float(y)}
                    if 0 <= point["x"] <= 100 and 0 <= point["y"] <= 100:
                        entrances.append(point)
            dungeons[did] = {
                "dungeon_id": did,
                "name": name,
                "area_id": area_id,
                "parent_zone": parent_zone,
                "min_level": 1,
                "recommended_level": 1,
                "quest_ids": [],
            }
            if entrances:
                dungeons[did]["entrances"] = entrances
            if area_id in (2257, 2597, 2917, 2918, 3277, 3358, 3820, 4384, 4710, 5031):
                dungeons[did]["activity_kind"] = "other"
            if alts_raw != "nil":
                dungeons[did]["instance_areas"] = [int(alt) for alt in re.findall(r"\d+", alts_raw)]
            area_to_dungeon[area_id] = did
            if alts_raw != "nil":
                for alt in re.findall(r"\d+", alts_raw):
                    area_to_dungeon[int(alt)] = did
    if dropped or replacement_chars:
        print("  dungeon parse: dropped %d non-matching line(s), "
              "%d U+FFFD replacement character(s)"
              % (dropped, replacement_chars))
    return dungeons, area_to_dungeon


def parse_zone_map_tables(support_dir):
    """Parse areaIdToUiMapId, subZoneToParentZone, and uiMapIdToAreaId."""
    def parse_int_map(path):
        mapping = {}
        pair_re = re.compile(r"\[(\d+)\]\s*=\s*(\d+)")
        if not os.path.isfile(path):
            return mapping
        dropped = 0
        replacement_chars = 0
        with open(path, "r", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                replacement_chars += line.count("\ufffd")
                found = list(pair_re.finditer(line))
                if not found and "[" in line:
                    dropped += 1
                for m in found:
                    mapping[int(m.group(1))] = int(m.group(2))
        if dropped or replacement_chars:
            print("  zone map parse (%s): dropped %d "
                  "non-matching line(s), %d U+FFFD replacement "
                  "character(s)"
                  % (os.path.basename(path), dropped,
                     replacement_chars))
        return mapping

    area_to_uimap = parse_int_map(
        os.path.join(support_dir, "Zones", "areaIdToUiMapId.lua"))
    subzone_to_parent = parse_int_map(
        os.path.join(support_dir, "Zones", "subZoneToParentZone.lua"))

    uimap_to_area = {}
    area_names = {}
    u2a_path = os.path.join(support_dir, "Zones", "uiMapIdToAreaId.lua")
    if os.path.isfile(u2a_path):
        line_re = re.compile(r"\[(\d+)\]\s*=\s*(\d+)(?:,\s*--\s*(.+))?")
        u2a_dropped = 0
        u2a_replacements = 0
        with open(u2a_path, "r", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                u2a_replacements += line.count("\ufffd")
                m = line_re.search(line)
                if not m and "[" in line:
                    u2a_dropped += 1
                if m:
                    uid = int(m.group(1))
                    aid = int(m.group(2))
                    comment = (m.group(3) or "").strip()
                    uimap_to_area[uid] = aid
                    if comment and comment != "Referenced dungeon area":
                        area_names.setdefault(aid, comment)
        if u2a_dropped or u2a_replacements:
            print("  zone map parse (uiMapIdToAreaId.lua): dropped "
                  "%d non-matching line(s), %d U+FFFD replacement "
                  "character(s)" % (u2a_dropped, u2a_replacements))
    # Deterministic fallback for any uiMapID not explicitly in uiMapIdToAreaId.lua:
    # prefer parent zones (not listed in subzone_to_parent) and smallest areaId.
    for aid in sorted(area_to_uimap):
        uid = area_to_uimap[aid]
        canonical = subzone_to_parent.get(aid, aid)
        if uid not in uimap_to_area and canonical > 0:
            uimap_to_area[uid] = canonical
    return area_to_uimap, subzone_to_parent, uimap_to_area, area_names


def _genuine_point(pts):
    """First genuine recorded point in one zone's spawn list.

    A genuine point is a numeric pair inside [0, 100]. The
    QuestieDB (-1, -1) sentinel records presence in a zone, not
    a position, so it never qualifies as a coordinate
    (Corrective Pass 7, Family 2, DR5-02); neither does any
    other out-of-range pair. Returns (x, y) or None.
    """
    if not isinstance(pts, (list, tuple)):
        return None
    for pt in pts:
        if isinstance(pt, (list, tuple)) and len(pt) >= 2 \
                and isinstance(pt[0], (int, float)) \
                and not isinstance(pt[0], bool) \
                and isinstance(pt[1], (int, float)) \
                and not isinstance(pt[1], bool) \
                and 0.0 <= float(pt[0]) <= 100.0 \
                and 0.0 <= float(pt[1]) <= 100.0:
            return float(pt[0]), float(pt[1])
    return None


def _is_genuine_pos(pos):
    """True when a (zone_id, x, y) pick carries a genuine
    recorded coordinate rather than a sentinel presence marker."""
    return pos is not None \
        and 0.0 <= pos[1] <= 100.0 and 0.0 <= pos[2] <= 100.0


def _zone_supported(z, supported_zones, normalize_zone_fn=None):
    """True when z (directly or after subzone normalization) sits in
    supported_zones, or when no supported_zones filter was supplied."""
    if supported_zones is None:
        return True
    if z in supported_zones:
        return True
    if normalize_zone_fn is not None:
        nz = normalize_zone_fn(z)
        if nz is not None and nz in supported_zones:
            return True
    return False


def _first_genuine_spawn(spawns, preferred_zone=None,
                         supported_zones=None,
                         normalize_zone_fn=None):
    """First genuine point of an entity, in first_spawn's
    preference order (preferred zone, then ascending zones).

    When supported_zones is given, only a genuine point in one
    of those zones (directly or after subzone normalization)
    qualifies (Corrective Pass 7 closure: the supported travel
    context rule on first_spawn)."""
    if preferred_zone is not None and preferred_zone in spawns:
        pt = _genuine_point(spawns[preferred_zone])
        if pt is not None and _zone_supported(
                preferred_zone, supported_zones, normalize_zone_fn):
            return preferred_zone, pt[0], pt[1]
    for z in sorted(k for k in spawns.keys() if isinstance(k, int)):
        if not _zone_supported(z, supported_zones, normalize_zone_fn):
            continue
        pt = _genuine_point(spawns[z])
        if pt is not None:
            return z, pt[0], pt[1]
    return None


def first_spawn(spawns, preferred_zone=None, supported_zones=None,
                normalize_zone_fn=None):
    """Pick a deterministic (zone_id, x, y) from QuestieDB spawns table.

    The legacy presence pick (the preferred zone's first listed
    point, else the lowest zone's) stands whenever it is a
    genuine coordinate or no genuine point exists anywhere in
    the table: a sentinel-only entity keeps its sentinel here,
    and the compiler's coordinate scrub is what preserves
    missing coordinates for it in the shipped data. When the
    legacy pick is a sentinel but the same entity also records
    a genuine spawn, the genuine spawn is preferred (DR5-02),
    identically regardless of whether the sentinel precedes or
    follows the genuine points in the input. Selection
    identity never changes: this chooses a coordinate for one
    entity, never a different entity.

    Corrective Pass 7 closure (supported travel context rule):
    the genuine preference is an upgrade of an existing
    presence record, and an upgrade may only land where the
    travel system can price a leg to it. When supported_zones
    is given, a genuine point outside those zones (an instance
    area, which is a presence-only context the dungeon arms
    resolve, or a non-zone area such as a continent id, which
    has no travel-graph node) never displaces the presence
    record; the sentinel stands, exactly as it did before
    Family 2. A legacy pick that is itself genuine always
    stands: the rule governs the upgrade, not the entity's own
    first record. Callers that pass no set keep the Family 2
    behaviour unchanged.
    """
    spawns = as_field_map(spawns)
    if not spawns:
        return None
    legacy = None
    if preferred_zone is not None and preferred_zone in spawns:
        pts = spawns[preferred_zone]
        if pts and isinstance(pts[0], (list, tuple)) and len(pts[0]) >= 2:
            legacy = (preferred_zone, float(pts[0][0]), float(pts[0][1]))
    if legacy is None:
        for z in sorted(k for k in spawns.keys() if isinstance(k, int)):
            pts = spawns[z]
            if pts and isinstance(pts[0], (list, tuple)) \
                    and len(pts[0]) >= 2:
                legacy = (z, float(pts[0][0]), float(pts[0][1]))
                break
    if legacy is None or _is_genuine_pos(legacy):
        return legacy
    genuine = _first_genuine_spawn(spawns, preferred_zone,
                                   supported_zones, normalize_zone_fn)
    return genuine if genuine is not None else legacy


def first_spawn_in_zone(spawns, target_zone, normalize_zone_fn=None,
                        supported_zones=None):
    """Return a deterministic (zone_id, x, y) ONLY if the entity spawns
    in target_zone (directly or after zone normalization).

    A genuine point recorded in the zone beats a sentinel at
    the head of the zone's list (DR5-02). A sentinel-only zone
    entry still proves presence in the zone and is returned as
    before; callers that need a coordinate rather than
    presence test the result with _is_genuine_pos.

    Corrective Pass 7 closure: when supported_zones is given
    and the zone (after normalization) is not one of them, the
    zone is a presence-only context (an instance area): a
    genuine point recorded there is reported in presence form,
    coordinates withheld, because an objective anchored on a
    coordinate inside an instance area cannot be priced by the
    travel system and would block the dungeon resolution that
    the presence form exists to feed. Presence itself is never
    withheld.
    """
    if target_zone is None:
        return None
    spawns = as_field_map(spawns)
    if not spawns:
        return None
    norm_target = normalize_zone_fn(target_zone) if normalize_zone_fn else target_zone
    zones = []
    if target_zone in spawns:
        zones.append(target_zone)
    if normalize_zone_fn is not None:
        for z in sorted(k for k in spawns.keys() if isinstance(k, int)):
            if z != target_zone and normalize_zone_fn(z) == norm_target:
                zones.append(z)
    for z in zones:
        pt = _genuine_point(spawns[z])
        if pt is not None:
            if not _zone_supported(z, supported_zones, normalize_zone_fn):
                return z, -1.0, -1.0
            return z, pt[0], pt[1]
    for z in zones:
        pts = spawns[z]
        if pts and isinstance(pts[0], (list, tuple)) and len(pts[0]) >= 2:
            return z, float(pts[0][0]), float(pts[0][1])
    return None


def pick_best_entity_spawn(entity_ids, spawn_map, pref_zone,
                           normalize_zone_fn=None,
                           supported_zones=None):
    """Two-pass spawn selection across candidate entity IDs (fix pass 57).
    Pass 1 prefers any candidate with a spawn strictly inside pref_zone,
    preventing shared-drop items (e.g. Tough Wolf Meat in Dun Morogh and
    Elwynn) from attaching a wrong-zone spawn from an earlier entity ID.
    Pass 2 falls back to the first candidate with any spawn.

    Corrective Pass 7, Family 2 (DR5-02): both passes seek a
    genuine coordinate first, so a sentinel-only candidate no
    longer wins over a later candidate's genuine spawn. When
    no candidate records a genuine spawn, the legacy presence
    result stands: the first candidate with any recorded spawn,
    in the original pass order.

    Corrective Pass 7 closure: when supported_zones is given,
    a candidate's genuine point outside those zones (after
    subzone normalization) does not count as a genuine win (the
    supported travel context rule at the search level); it
    ranks as a presence result in the legacy order, so a
    presence candidate listed earlier still wins over a later
    candidate whose only genuine point sits in an unsupported
    context."""
    if not entity_ids:
        return None, None
    if pref_zone is not None:
        for eid in entity_ids:
            pos = first_spawn_in_zone(
                spawn_map.get(eid), pref_zone, normalize_zone_fn,
                supported_zones)
            if _is_genuine_pos(pos) and _zone_supported(
                    pos[0], supported_zones, normalize_zone_fn):
                return pos, eid
    for eid in entity_ids:
        pos = first_spawn(spawn_map.get(eid), pref_zone,
                          supported_zones, normalize_zone_fn)
        if _is_genuine_pos(pos) and _zone_supported(
                pos[0], supported_zones, normalize_zone_fn):
            return pos, eid
    if pref_zone is not None:
        for eid in entity_ids:
            pos = first_spawn_in_zone(
                spawn_map.get(eid), pref_zone, normalize_zone_fn,
                supported_zones)
            if pos is not None:
                return pos, eid
    for eid in entity_ids:
        pos = first_spawn(spawn_map.get(eid), pref_zone,
                          supported_zones, normalize_zone_fn)
        if pos is not None:
            return pos, eid
    return None, None



def spawn_points(spawns):
    """Flatten a decoded QuestieDB spawns table to a sorted list
    of (zone_id, x, y) tuples, one per recorded spawn point.

    The table normally maps zone id to a list of points. A
    minority of NPCs (every one of them in zone 1 in this source)
    decode as a bare list of point lists instead; as_field_map
    keys that list at 1, which is the NPC's zone, so the same
    walk covers both shapes. A point may itself be wrapped one
    level deep in the list shape, so unwrap once when the first
    element is a list rather than a number.
    """
    out = []
    spawns = as_field_map(spawns)
    for zone in sorted(k for k in spawns.keys()
                       if isinstance(k, int)):
        pts = spawns[zone]
        if not isinstance(pts, (list, tuple)):
            continue
        for pt in pts:
            if isinstance(pt, (list, tuple)) and pt \
                    and isinstance(pt[0], (list, tuple)):
                candidates = pt
            else:
                candidates = [pt]
            for cand in candidates:
                if isinstance(cand, (list, tuple)) \
                        and len(cand) >= 2 \
                        and isinstance(cand[0], (int, float)) \
                        and isinstance(cand[1], (int, float)):
                    out.append((zone, float(cand[0]),
                                float(cand[1])))
    return sorted(set(out))


def collect_item_drop_points(spawns, point_by_zone,
                             normalize_zone_fn=None,
                             supported_zones=None):
    """Record the smallest valid (x, y) drop point per normalized zone.

    When supported_zones is given, points outside supported_zones
    (after subzone normalization) are skipped so continent and
    instance/battleground drop coordinates cannot shadow dungeon or
    presence-only fallback resolution at runtime."""
    for zone, px, py in spawn_points(spawns):
        if not (0.0 <= px <= 100.0 and 0.0 <= py <= 100.0):
            continue
        if normalize_zone_fn is not None:
            zone = normalize_zone_fn(zone) or zone
        if not _zone_supported(zone, supported_zones, normalize_zone_fn):
            continue
        current = point_by_zone.get(zone)
        if current is None or (px, py) < (current["x"], current["y"]):
            point_by_zone[zone] = {
                "zone_id": zone,
                "x": round(px, 2),
                "y": round(py, 2),
            }


def resolve_races_and_faction(mask):
    if mask is None or mask == 0:
        return "Both", None
    races = []
    factions = set()
    for bit, rid, fac in RACE_BITS:
        if mask & bit:
            races.append(rid)
            factions.add(fac)
    if factions == {"Alliance"}:
        faction = "Alliance"
        if (mask & ALLIANCE_BASE_MASK) == ALLIANCE_BASE_MASK:
            return faction, None
    elif factions == {"Horde"}:
        faction = "Horde"
        if (mask & HORDE_BASE_MASK) == HORDE_BASE_MASK:
            return faction, None
    else:
        faction = "Both"
        if ((mask & ALLIANCE_BASE_MASK) == ALLIANCE_BASE_MASK
                and (mask & HORDE_BASE_MASK) == HORDE_BASE_MASK):
            return faction, None
    return faction, (races if races else None)


def resolve_classes(mask):
    if mask is None or mask == 0:
        return None
    out = [cid for bit, cid in CLASS_BITS if mask & bit]
    return out if out else None


def build_exclusive_groups(quests_raw):
    adj = {}
    for qid, q in quests_raw.items():
        ex = q.get(16)
        if not ex:
            continue
        for other in ex:
            if other in quests_raw and other != qid:
                adj.setdefault(qid, set()).add(other)
                adj.setdefault(other, set()).add(qid)
    visited = set()
    group_by_quest = {}
    for qid in sorted(adj):
        if qid in visited:
            continue
        comp = []
        stack = [qid]
        visited.add(qid)
        while stack:
            cur = stack.pop()
            comp.append(cur)
            for nb in adj.get(cur, ()):
                if nb not in visited:
                    visited.add(nb)
                    stack.append(nb)
        if len(comp) > 1:
            gid = "excl_%d" % min(comp)
            for m in comp:
                group_by_quest[m] = gid
    return group_by_quest


# Per-quest CBOR fields fetched beyond the S row. Field 32 is
# requiredMaxLevel, the hard availability cap (Phase 0 audit); it
# was never fetched before fix pass 7 Wave E (data-ingest F2).
# Fix pass 9 Wave A adds the availability fields the intake review
# found dropped (F02): 18 requiredSkill, 19 requiredMinRep, 20
# requiredMaxRep, and 35 requiredRanks are table fields stored
# under separate keys; 25 parentQuest, 30 requiredSpell, 31
# requiredSpecialization, 33 availableUntilCompleted, 34
# availableStartingWith, and 36 disabledByQuest are scalars that
# ride in the S row when present and are fetched here too so a
# separate storage key, if one ever appears, is not missed.
# Fix pass 10 Wave 2 adds 17 zoneOrSort, 23 questFlags, and 24
# specialFlags: all three ride in the S row today (17 and 24 are
# already read from it below) and are fetched here on the same
# not-missed rationale. Field 17 carries the event sort signal
# and field 23 the raid flag; see EVENT_SORT_IDS and the group
# derivation at the quest record build.
QUEST_EXTRA_FIELDS = (2, 3, 8, 9, 10, 12, 13, 14, 16, 17, 18, 19,
                      20, 23, 24, 25, 30, 31, 32, 33, 34, 35, 36)


# Event quests (fix pass 10 Wave 2, frontier pollution). The
# QuestieDB quest row has no event id field: the full 36-field
# layout in src/meta/questMeta.lua is name, startedBy, finishedBy,
# requiredLevel, questLevel, requiredRaces, requiredClasses,
# objectivesText, triggerEnd, objectives, sourceItemId,
# preQuestGroup, preQuestSingle, childQuests, inGroupWith,
# exclusiveTo, zoneOrSort, requiredSkill, requiredMinRep,
# requiredMaxRep, requiredSourceItems, nextQuestInChain,
# questFlags, specialFlags, parentQuest, reputationReward,
# breadcrumbForQuestId, breadcrumbs, extraObjectives,
# requiredSpell, requiredSpecialization, requiredMaxLevel,
# availableUntilCompleted, availableStartingWith, requiredRanks,
# disabledByQuest. No event, seasonal, or quest type field exists
# in it. specialFlags bit 2 (192 quests) is not the signal
# either: in the cmangos semantics the source's own enum cites,
# that bit marks an exploration-or-event OBJECTIVE (samples:
# "The Fargodeep Mine", "The Jasperlode Mine"), not a seasonal
# quest. The real source signal is field 17 (zoneOrSort): a
# negative value is a QuestSort category id, and the source's
# sortKeys enum (src/corrections/enum/quests.lua) names the
# holiday and world-event categories. The event sorts actually
# present in the v1.1.4 Forever data, with quest counts from a
# full census of the extract (2026-11-23):
#   -365 AHN_QIRAJ_WAR: 76 quests. Every "The Alliance Needs ..."
#     and "The Horde Needs ..." war effort turn-in (66 by name,
#     none outside this sort), plus the 8796/8795 and Horde
#     call-to-arms intro talk quests.
#   -366 LUNAR_FESTIVAL: 72 quests, the elder pilgrimage set
#     (8619, 8635, 8636, ...) and the festival quests.
#   -364 DARKMOON_FAIRE: 44 quests, the faire profession and
#     fortune quests (7937 among them).
#   -369 MIDSUMMER: 16 quests, the fire festival set.
#   -368 INVASION: 31 quests, the Scourge invasion set.
#   -22 SEASONAL: 74 quests. In this dataset the seasonal sort
#     carries Winter Veil (6961-6964, 6983, 6984, 7021-7024 and
#     kin; the -404 WINTER_VEIL sort never appears) and
#     Hallow's End (1657 "Stinking Up Southshore", 1658
#     "Crashing the Wickerman Festival", and kin; the -21
#     HALLOWS_END sort never appears either).
# The remaining negative sorts in the data are class, profession,
# reputation, and Forever custom categories, not events. The
# -284 SPECIAL sort (58 quests) is a mixed bag and is NOT gated
# wholesale: it holds the Children's Week chain (proven below)
# alongside Forever library quests and one-offs like 3861
# "CLUCK!".
EVENT_SORT_IDS = frozenset((-365, -366, -364, -369, -368, -22))

# Children's Week carries no sort of its own in this data (the
# -378 CHILDRENS_WEEK sort never appears); its quests sit in the
# -284 SPECIAL sort. Membership is proven from the data itself:
# the prerequisite closure of the two intro quests, 1468
# (Alliance) and 172 (Horde), both named "Children's Week" and
# given by the orphan matrons (NPCs 14450 and 14451). The closure
# over preQuestSingle, preQuestGroup, and childQuests links is
# exactly 14 quests, every one given by an orphan NPC (14305
# Alliance, 14444 Horde): {171, 558, 1468, 1479, 1558, 1687,
# 4822} and {172, 910, 911, 915, 925, 1800, 5502}. The closure
# is computed at export time in childrens_week_quest_ids, not
# hardcoded, so a data change moves it loudly.
CHILDRENS_WEEK_ROOTS = (1468, 172)

# Two Darkmoon Faire quests the sort misses: 7905 and 7926, both
# named "The Darkmoon Faire", are sorted under their capital
# zone (Ironforge 1537, Orgrimmar 1637) instead of -364. Their
# givers are NPCs 14842 and 14843, whose subName in the source
# is "Darkmoon Faire Barker", and both turn in at the faire
# (NPC 14828). Proven from the source rows; named explicitly
# because no field carries the link.
DARKMOON_BARKER_QUEST_IDS = frozenset((7905, 7926))

# NPC ranks that mark a quest target as a group target (fix pass
# 10 Wave 2). The quest row has no type field (see the layout
# above), and questFlags carries no elite or group bit: its
# named bits in the source enum are STAY_ALIVE, PARTY_ACCEPT,
# EXPLORATION, SHARABLE, EPIC (one quest, 7632), RAID, UNKNOWN,
# HIDDEN_REWARDS, and AUTO_REWARDED. The RAID bit (389 quests)
# is the cmangos "can be completed in a raid group" flag and
# sits on ordinary dungeon quests, so it is used only for
# non-dungeon quests (world raid quests like 8446/8447). The
# elite signal is the NPC database's own rank field (NPC field
# 6, named by src/corrections/enum/npcs.lua npcRanks: 1 ELITE,
# 2 RARE_ELITE, 3 BOSS, 4 RARE): a quest whose kill target,
# kill-credit root/group, or collect item's sole NPC drop
# sources (see quest_targets_group, updated in Fix Pass 68)
# carry one of the first three ranks is a group quest. The rank data is
# incomplete in the source: NPC 703 (Lieutenant Fangore, quest
# 180's target) carries no rank field at all (its S row holds
# only fields 1, 4, 5, 9, 12), and no correction file names it,
# so quest 180 is honestly not flagged; NPC 334 (Gath'Ilzogg,
# quest 169) carries rank 1 and NPC 214519 (Gar'im, quest
# 95999) carries rank 1.
GROUP_TARGET_RANKS = frozenset((1, 2, 3))
QUEST_FLAG_RAID = 64


def childrens_week_quest_ids(quests_raw):
    """The Children's Week quest set: the prerequisite closure
    of CHILDRENS_WEEK_ROOTS over the raw quest rows, following
    childQuests (field 14) forward and any quest whose
    preQuestSingle (13) or preQuestGroup (12) names a member.
    See the provenance comment at CHILDRENS_WEEK_ROOTS."""
    children = {}
    for qid, q in quests_raw.items():
        for ch in q.get(14) or []:
            if isinstance(ch, int):
                children.setdefault(qid, []).append(ch)
        for pre in q.get(13) or []:
            if isinstance(pre, int):
                children.setdefault(pre, []).append(qid)
        for pre in q.get(12) or []:
            if isinstance(pre, int):
                children.setdefault(abs(pre), []).append(qid)
    seen = set(q for q in CHILDRENS_WEEK_ROOTS if q in quests_raw)
    frontier = list(seen)
    while frontier:
        nxt = []
        for qid in frontier:
            for ch in children.get(qid, ()):
                if ch in quests_raw and ch not in seen:
                    seen.add(ch)
                    nxt.append(ch)
        frontier = nxt
    return seen


def drop_sources(item_drops, iid):
    """(npc_droppers, object_droppers) for an item id.

    item_drops values grew a third element (vendor sellers) in
    fix pass 57, and two consumers still unpacked two, which
    crashed every full ingest run before it could regenerate the
    world file; the pass 57 zone preference therefore never
    reached the shipped data. Index defensively instead of
    unpacking: the ingest's own table carries three elements,
    older test fixtures still build two (fix pass 58)."""
    drops = item_drops.get(iid) or ()
    nd = drops[0] if len(drops) > 0 else []
    od = drops[1] if len(drops) > 1 else []
    return nd, od


def _name_core(name, form_words):
    """A name reduced to its identifying core: lowercased,
    whitespace collapsed, and any trailing form words removed
    (a node's Vein or Deposit, a yield's Ore)."""
    if not name:
        return ""
    parts = name.lower().split()
    while parts and parts[-1] in form_words:
        parts.pop()
    return " ".join(parts)


def dedicated_node_for(item_name, object_name):
    """True when a gameobject is a dedicated gathering node for
    an item: the object is named for what it yields. The two
    names must have the same core, where the item name may carry
    the yield form Ore and the object name the node forms Vein
    or Deposit (Dark Iron Ore grows in a Dark Iron Deposit;
    Serpentbloom and Gromsblood nodes carry the item's name
    unchanged). A shared vein or chest fails the test for every
    item it happens to drop (no vein is named for the Star Ruby
    it can yield), and an unrelated object fails it too. The
    test reads names only: no item or object id is special
    cased, and dropper fields other than the object's own name
    play no part."""
    item_core = _name_core(item_name, {"ore"})
    if not item_core:
        return False
    return item_core == _name_core(object_name, {"vein", "deposit"})


def quest_targets_group(q, item_drops, npc_ranks):
    """True when a kill objective targets an elite/rare-elite/boss NPC,
    a collect objective can ONLY be obtained from elite/rare-elite/boss
    NPC drops (no normal mob drop, object source, or vendor), or a
    kill-credit objective targets only elite/boss NPCs or an elite/boss
    root. Using all() instead of any() on drop/credit lists prevents a
    single shared dungeon or rare-elite drop source from misclassifying
    ordinary solo collect quests as group-only."""
    obj_table = as_field_map(q.get(10))
    if not obj_table:
        return False

    def ranked(nid):
        return npc_ranks.get(nid) in GROUP_TARGET_RANKS

    for entry in obj_table.get(1) or []:
        if isinstance(entry, (list, tuple)) and entry \
                and ranked(entry[0]):
            return True
    for entry in obj_table.get(3) or []:
        if isinstance(entry, (list, tuple)) and entry:
            nd, od = drop_sources(item_drops, entry[0])
            sources = item_drops.get(entry[0]) or ()
            vendors = sources[2] if len(sources) > 2 else []
            if nd and not od and not vendors and all(ranked(nid) for nid in nd):
                return True
    for entry in obj_table.get(5) or []:
        if isinstance(entry, (list, tuple)) and entry:
            c_ids = entry[0] if isinstance(entry[0], (list, tuple)) \
                else [entry[0]]
            if c_ids and all(ranked(nid) for nid in c_ids):
                return True
            if len(entry) > 1 and ranked(entry[1]):
                return True
    return False


def min_level_known_for(quest_row):
    """Whether the source record carries field 4 (requiredLevel).

    Fix pass 9 Wave A (F01 data half): when the field is absent the
    importer still derives min_level as 1, but the record must say
    the value is not known so the runtime can tell a real level 1
    floor from a missing one. No gating change rides on this."""
    val = quest_row.get(4)
    return isinstance(val, int) and not isinstance(val, bool)


# Taming objectives (fix pass 24, F02). A QuestieDB creature
# objective (objectives field 10, group 1) is a triple {npcId,
# text, iconType}; the icon is the source's own action marker
# (src/corrections/enum/icons.lua: ICON_TYPE_SLAY is 1,
# ICON_TYPE_INTERACT is 17). The ingest used to emit every group 1
# objective as kind "kill", so the 18 "Taming the Beast" quests
# told the player to kill the animal the quest requires taming.
# The positive tame signal in the source is the conjunction of
# two independent fields, both present on exactly those 18 quests
# in the v1.1.4 Forever extract (census 2026-11-24):
#   - the creature objective's icon is ICON_TYPE_INTERACT (17),
#     not slay; 41 group 1 entries carry it, but the rest are
#     heal, capture, feed, and find objectives of other classes,
#     so the icon alone does not prove a tame;
#   - the quest's sourceItemId (field 11) names an item called
#     "Taming Rod"; every taming quest's prose (field 8) reads
#     "Use the Taming Rod to tame a <beast>", and no other quest
#     in the extract has a Taming Rod as its source item.
# Both signals are required. Anything else stays "kill": genuine
# kill objectives are untouched, and other use-item-on-creature
# quests (Lazy Peons and kin) are deliberately not reclassified
# on the icon alone.
OBJECTIVE_ICON_INTERACT = 17
TAMING_ROD_ITEM_NAME = "Taming Rod"


# Kill-first creature corrections (fix pass 31, deep review 4
# lens 6 F1). One shipped objective defeats the classifier's
# signals: quest 2561 (Druid of the Claw) carries an INTERACT
# icon on its sole creature objective, so the classifier returns
# "interact", but the quest's own objective prose (field 8)
# orders the kill first: "Oben Rageclaw wants you to kill his
# soulless body, and then use the Voodoo Charm." The step is a
# kill (its label, the 20 s kill pricing rate, and combat-window
# status all follow the kind), not an interact. A census of all
# 22 creature objectives the Codex generalization moved to
# interact found this as the only one whose prose orders a
# kill; the other 21 are heals, captures, cures, a salute, a
# feed, and speak/find objectives.
# The correction keeps the two-signal discipline of the taming
# exception above: the quest id must be named here AND the
# quest's own prose must order a kill ahead of any item use.
# Either signal alone changes nothing, so a future extract that
# rewrites the prose retires the correction instead of letting
# it misclassify silently.
CREATURE_KIND_CORRECTIONS = {2561: "kill"}


def prose_orders_kill_first(objective_texts):
    """Whether the quest's objective prose (field 8) orders a
    kill ahead of any item use: the word "kill" appears, and
    appears before the first "use" when both appear."""
    if not objective_texts:
        return False
    text = as_text(objective_texts[0]).lower()
    kill_at = text.find("kill")
    if kill_at < 0:
        return False
    use_at = text.find("use")
    return use_at < 0 or kill_at < use_at


def classify_creature_objective(entry, source_item_name,
                                quest_id=None, objective_texts=None):
    """Kind and verb for a creature (group 1) objective entry.

    Use verified tools for named item interactions. Preserve the
    INTERACT icon as an interaction when its specific action is unknown.
    The kill-first corrections above apply only when the caller
    supplies the quest id and the objective prose and both
    signals agree."""
    icon = entry[2] if isinstance(entry, (list, tuple)) \
        and len(entry) > 2 else None
    if icon == OBJECTIVE_ICON_INTERACT:
        if source_item_name == TAMING_ROD_ITEM_NAME:
            return "use", "tame"
        if source_item_name == "Foreman's Blackjack":
            return "use", "wake"
        corrected = CREATURE_KIND_CORRECTIONS.get(quest_id)
        if corrected is not None \
                and prose_orders_kill_first(objective_texts):
            return corrected, None
        return "interact", None
    return "kill", None


def decode_pair_requirement(val):
    """A {id, value} pair field (18, 19, 20) as an (id, value)
    tuple, or None when absent or the {0, 0} empty pair."""
    if isinstance(val, dict):
        val = [val.get(1), val.get(2)]
    if not isinstance(val, (list, tuple)) or len(val) < 2:
        return None
    first, second = val[0], val[1]
    if isinstance(first, bool) or isinstance(second, bool):
        return None
    if not isinstance(first, int) or not isinstance(second, int):
        return None
    if first == 0 and second == 0:
        return None
    return first, second


def decode_rank_requirements(val):
    """Field 35 (requiredRanks): a list of {skillId, value} pairs.
    Returns a list of (skill_id, value) tuples, dropping {0, 0}
    empty pairs; empty when the field is absent or carries none."""
    out = []
    if not isinstance(val, (list, tuple)):
        return out
    for entry in val:
        pair = decode_pair_requirement(entry)
        if pair is not None:
            out.append(pair)
    return out


def scalar_field_value(quest_row, fidx):
    """A scalar quest field as an int when present and non-zero,
    else None (the census rule for the F02 scalar fields)."""
    val = quest_row.get(fidx)
    if isinstance(val, bool) or not isinstance(val, int):
        return None
    if val == 0:
        return None
    return val


def resolve_entity_pos_detailed(pair, pref_zone, npc_spawns,
                                obj_spawns, item_drops, npc_names,
                                obj_names, item_names,
                                supported_zones=None,
                                normalize_zone_fn=None):
    """Resolve a startedBy/finishedBy pair to (pos, npc_id, kind,
    entity_name).

    pos and npc_id keep the exact semantics resolve_entity_pos has
    always had (an item starter reached through an NPC drop still
    reports that NPC id). kind and entity_name are the fix pass 9
    Wave A addition (F13 data half): the starter entity itself, as
    the source distinguishes it, one of "npc", "object", or "item",
    with the entity's decoded name. A genuine supported-zone spawn
    beats a sentinel presence entry on an earlier entity; when no
    genuine supported spawn resolves, the first presence record
    stands, and when no spawn resolves at all, the fallback still
    reports the first listed entity so a starter is never silently
    anonymized."""
    pair = as_field_map(pair)
    if not pair:
        return None, None, None, None
    npcs = pair.get(1) or []
    objs = pair.get(2) or []
    items = pair.get(3) or []
    fallback = None

    def consider_entity(pos, npc_id, kind, entity_name):
        nonlocal fallback
        if pos is None:
            return None
        if _is_genuine_pos(pos) and _zone_supported(
                pos[0], supported_zones, normalize_zone_fn):
            return pos, npc_id, kind, entity_name
        if fallback is None:
            fallback = (pos, npc_id, kind, entity_name)
        return None

    for nid in npcs:
        pos = first_spawn(npc_spawns.get(nid), pref_zone,
                          supported_zones, normalize_zone_fn)
        hit = consider_entity(pos, nid, "npc", npc_names.get(nid))
        if hit is not None:
            return hit
    for oid in objs:
        pos = first_spawn(obj_spawns.get(oid), pref_zone,
                          supported_zones, normalize_zone_fn)
        hit = consider_entity(pos, None, "object", obj_names.get(oid))
        if hit is not None:
            return hit
    for iid in items:
        nd, od = drop_sources(item_drops, iid)
        for nid in nd:
            pos = first_spawn(npc_spawns.get(nid), pref_zone,
                              supported_zones, normalize_zone_fn)
            hit = consider_entity(pos, nid, "item", item_names.get(iid))
            if hit is not None:
                return hit
        for oid in od:
            pos = first_spawn(obj_spawns.get(oid), pref_zone,
                              supported_zones, normalize_zone_fn)
            hit = consider_entity(pos, None, "item", item_names.get(iid))
            if hit is not None:
                return hit
    if fallback is not None:
        return fallback
    if npcs:
        return None, npcs[0], "npc", npc_names.get(npcs[0])
    if objs:
        return None, None, "object", obj_names.get(objs[0])
    if items:
        return None, None, "item", item_names.get(items[0])
    return None, None, None, None


def zone_dimensions_from_rects(zone_rects):
    """Per-zone world dimensions from UiMapAssignment rects (fix
    pass 9 Wave A, F07 data half). zone_rects maps area id to a
    taxi_data.Rect (the MapID 0/1 selection zone_rects() makes).
    The axis mapping is the verified one: percent x runs over
    Region_1 to Region_4, so x_span is that rect side in yards and
    y_span is the Region_0 to Region_3 side."""
    dims = {}
    for area_id in sorted(zone_rects):
        if int(area_id) <= 0:
            # AreaID 0 in this selection is the continent map
            # itself, not a zone; AreaID 1 is Dun Morogh
            # (UiMapID 1426, MapID 0) and carries its real
            # world dimensions.
            continue
        rect = zone_rects[area_id]
        dims[int(area_id)] = {
            "x_span": round(abs(rect.r4 - rect.r1), 3),
            "y_span": round(abs(rect.r3 - rect.r0), 3),
        }
    return dims


def attach_location_aliases(travel_nodes, links_doc, area_names):
    """Attach guide location names to flight nodes (fix pass 9
    Wave A, F06 data half). Each guide point is matched to a flight
    node by flight master NPC name plus resolved zone plus faction
    compatibility, the same key the intake verifier's replay used,
    and the point name (the location a taxi label shows, for
    example "Darkshire") is recorded on the node as a
    location_aliases entry. Points with no coordinates (Nighthaven)
    have no node by design and are skipped. Returns the number of
    points matched."""
    nodes_by_master = {}
    for node in travel_nodes:
        if node.get("kind") == "flight" and node.get("npc_name"):
            nodes_by_master.setdefault(node["npc_name"], []).append(node)
    matched = 0
    for entry in (links_doc or {}).get("points") or []:
        if entry.get("way") is None:
            continue
        candidates = list(nodes_by_master.get(entry.get("master")) or [])
        zone_id = resolve_guide_zone_id(entry.get("zone"), area_names)
        if zone_id is not None:
            zoned = [n for n in candidates
                     if n.get("zone_id") == zone_id]
            if zoned:
                candidates = zoned
        faction = entry.get("faction")
        if faction:
            compat = [n for n in candidates
                      if factions_compatible(
                          faction, n.get("faction") or "Both")]
            if compat:
                candidates = compat
        if not candidates:
            continue
        node = sorted(candidates,
                      key=lambda n: str(n.get("node_id")))[0]
        aliases = node.setdefault("location_aliases", [])
        if entry.get("name") and entry["name"] not in aliases:
            aliases.append(entry["name"])
        matched += 1
    for node in travel_nodes:
        if node.get("location_aliases"):
            node["location_aliases"] = sorted(node["location_aliases"])
    return matched


def required_max_level(quest_row):
    """Source field 32 (requiredMaxLevel) as an int, or None."""
    val = quest_row.get(32)
    if isinstance(val, bool) or not isinstance(val, int):
        return None
    return val


def capped_max_useful_level(level, cap):
    """max_useful_level for a quest: level + 6 by tuning, lowered
    to the source requiredMaxLevel cap when one is present."""
    useful = level + 6
    if cap is not None:
        useful = min(useful, cap)
    return useful


def known_xp_or_none(xp_val):
    """A zero base-XP row is the consumer's unknown value (Phase 0
    audit, Section 4): record it as unknown (None), never as a
    known zero (data-ingest F12)."""
    if xp_val is None or xp_val == 0:
        return None
    return xp_val


def filter_prereq_refs(raw_ids, valid_qids, quest_id, field, warnings,
                       signed=False):
    """Keep prerequisite references that resolve to a real quest.
    References that do not resolve are itemized into warnings
    instead of being dropped silently (data-ingest F8): the
    compiler's broken-prereq error checks can only see what the
    ingest passes through, so the ingest report is where a dangling
    source reference surfaces. With signed=True, group entries may
    be negative (the exclusive-branch marker); resolution tests the
    absolute value and the warning keeps the signed source value."""
    kept = []
    for ref in raw_ids or []:
        if not isinstance(ref, int) or isinstance(ref, bool):
            continue
        probe = abs(ref) if signed else ref
        if probe in valid_qids:
            kept.append(ref)
        else:
            warnings.append({
                "quest_id": quest_id,
                "field": field,
                "referenced_id": ref,
                "warning": "dangling_prereq_reference",
            })
    return kept


# Objective counts from objectivesText prose (F03).
#
# Every objective record the ingest emits used to carry count 1
# (8,172 objectives in the v1.1.4 Forever export), because no
# QuestieDB field carries the real count. The counts exist only
# in field 8 (objectivesText), and in this extract that field is
# prose, not quest-log form: a census of all 6,129 field 8
# entries found zero in ": 0/N" denominator form. The prose
# carries the counts in running text instead: "Kill 10 Kobold
# Vermin, then return to Marshal McBride.", "Salma Saldean needs
# 8 Goretusk livers...", "Free nine Servants of Razelikh, three
# Servants of Sevine...". The matcher below recovers a count only
# when a number mention in the prose names the objective at the
# first non-filler token after the mention (the anchor rule).
# There is deliberately NO positional fallback: field 8 entries
# include flavor and return lines (quest 25 has 5 entries for 1
# objective) and their order can differ from the objective
# emission order (quest 2681), so positional guessing would
# misassign. The algorithm was validated by prototype against
# the real extract before it landed here: 2,170 objectives
# assigned, a 40 of 40 random-sample audit clean, and 16 of 16
# trap spot-checks passing.

PROSE_TOKEN_RE = re.compile(r"[A-Za-z0-9]+(?:[-'][A-Za-z0-9]+)*")

NUMBER_WORDS = {
    "two": 2, "three": 3, "four": 4, "five": 5, "six": 6,
    "seven": 7, "eight": 8, "nine": 9, "ten": 10, "eleven": 11,
    "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15,
    "sixteen": 16, "seventeen": 17, "eighteen": 18,
    "nineteen": 19, "twenty": 20, "thirty": 30, "forty": 40,
    "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80,
    "ninety": 90,
}

TENS_WORDS = {
    "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50,
    "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
}

ONES_WORDS = {
    "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
    "six": 6, "seven": 7, "eight": 8, "nine": 9,
}

MENTION_FILLER = frozenset((
    "of", "the", "a", "an", "all", "load", "loads", "piece",
    "pieces", "vial", "vials"))

NAME_DESCRIPTORS = frozenset((
    "freed", "slain", "killed", "defeated", "destroyed"))

IRREGULAR_STEMS = {
    "teeth": "tooth", "feet": "foot", "geese": "goose",
    "oxen": "ox", "children": "child",
}

COUNT_ELIGIBLE_KINDS = frozenset(("kill", "collect", "interact", "use"))


def tokenize_prose(text):
    """Prose tokens for the F03 matcher: hyphenated compounds
    stay whole, so "99-Year-Old" is one token and never a
    number."""
    return PROSE_TOKEN_RE.findall(str(text).lower())


def mention_value(token):
    """The numeric value of a prose token that mentions a
    number, or None: an all-digits token, a number word (two to
    twenty, or the tens thirty to ninety), or a hyphenated
    tens-ones compound ("twenty-four" is 24)."""
    if token.isdigit():
        return int(token)
    if token in NUMBER_WORDS:
        return NUMBER_WORDS[token]
    if "-" in token:
        parts = token.split("-")
        if len(parts) == 2 and parts[0] in TENS_WORDS \
                and parts[1] in ONES_WORDS:
            return TENS_WORDS[parts[0]] + ONES_WORDS[parts[1]]
    return None


def token_stems(token):
    """The stem set of one token. Two tokens are equal for
    matching when their stem sets intersect, which is what lets
    prose plurals (axes, wolves, teeth, thieves) match the
    singular names in objective notes."""
    out = {token}
    if token in IRREGULAR_STEMS:
        out.add(IRREGULAR_STEMS[token])
    if token.endswith("'s") and len(token) > 2:
        out.add(token[:-2])
    for form in list(out):
        if form.endswith("ies") and len(form) > 3:
            out.add(form[:-3] + "y")
        if form.endswith("ves") and len(form) > 3:
            out.add(form[:-3] + "f")
            out.add(form[:-3] + "fe")
        if form.endswith("es") and len(form) > 2:
            out.add(form[:-2])
        if form.endswith("s") and not form.endswith("ss") \
                and len(form) > 1:
            out.add(form[:-1])
        if form.endswith("men") and len(form) > 3:
            out.add(form[:-3] + "man")
    return out


def _name_variants(name):
    """Token-list variants of one objective name: the name as
    written, plus a variant with a trailing descriptor word
    stripped (kill-credit notes say "Servants of Razelikh
    Freed" where the prose just says "Servants of Razelikh").
    A name carrying any digit token is dropped entirely (the
    "Green Hills of Stranglethorn - Page 4" shape: its page
    number is part of the name, never a count)."""
    if not name:
        return []
    tokens = tokenize_prose(as_text(name))
    if not tokens or any(t.isdigit() for t in tokens):
        return []
    variants = [tokens]
    if len(tokens) > 1 and tokens[-1] in NAME_DESCRIPTORS:
        variants.append(tokens[:-1])
    return variants


def objective_match_keys(objective):
    """(keys, full_keys) for one objective. Names come from the
    objective notes, plus target_npc_name for kind kill only:
    collect and interact objectives key on notes alone, so a
    kill count in prose can never land on a collect objective
    through its drop source's name. Keys are every suffix of
    each name variant, except single-token keys shorter than 3
    characters. Full keys are the untruncated variants, used
    only for the ambiguity tiebreak."""
    names = [objective.get("notes")]
    if objective.get("kind") == "kill" or objective.get("use_item_id"):
        names.append(objective.get("target_npc_name"))
    keys = []
    full_keys = []
    seen = set()
    for name in names:
        for variant in _name_variants(name):
            full_keys.append(variant)
            for start in range(len(variant)):
                suffix = tuple(variant[start:])
                if len(suffix) == 1 and len(suffix[0]) < 3:
                    continue
                if suffix not in seen:
                    seen.add(suffix)
                    keys.append(suffix)
    return keys, full_keys


def _key_matches_at(key, window, anchor):
    """Whether a key matches the window tokens starting exactly
    at the anchor, token equality by stem-set intersection."""
    if anchor + len(key) > len(window):
        return False
    for offset, key_token in enumerate(key):
        if not (token_stems(window[anchor + offset])
                & token_stems(key_token)):
            return False
    return True


def quest_merchant(side, sellers, droppers, identities, anchor, supported, normalize, rects):
    """Choose a supported seller friendly to the given side.

    The quest's actual contact is more useful than its category zone
    (e.g. Cherry Grog in Booty Bay). Prefer that map, then the same
    continent. World distance breaks ties, without asserting a walk
    between disconnected maps. The live router prices the result.
    """
    home = normalize(anchor[0]) if _is_genuine_pos(anchor) else None
    origin = rects.get(home)
    best = None
    for nid in sellers:
        npc = identities.get(nid, {})
        if (nid in droppers or not npc.get("name") or not npc.get("flags", 0) & VENDOR_NPC_FLAG
                or npc.get("friendly_faction") not in (side, "AH")):
            continue
        for point in npc["spawns_raw"]:
            if not _is_genuine_pos(point) or not _zone_supported(point[0], supported, normalize):
                continue
            zone = normalize(point[0])
            rect = rects.get(zone)
            rank = 0 if home == zone else 2
            distance = math.inf
            if rect and origin and rect.map_id == origin.map_id:
                rank = min(rank, 1)
                a, b = taxi_data.percent_to_world(origin, *anchor[1:])
                x, y = taxi_data.percent_to_world(rect, *point[1:])
                distance = math.hypot(a-x, b-y)
            key = (rank, distance, nid, point)
            if best is None or key < best:
                best = key
    if best is None:
        return None, None
    return best[3], best[2]


def matching_item_objectives(qid, quests, item_names):
    """Recover a missing item list from a mutually exclusive variant.

    Require both links, identical title, contacts and objective text,
    plus every item name in that text. Keep the receiving quest's own
    masks and prerequisites. Normal source and count resolution still
    applies, including leaving unplaced items unplaced.
    """
    q = quests[qid]
    text = q.get(8)
    if (q.get(9) or q.get(10) or not q.get(16) or not q.get(1)
            or not q.get(2) or q.get(2) != q.get(3)
            or not isinstance(text, (list, tuple)) or len(text) != 1
            or not isinstance(text[0], (bytes, str))):
        return {}
    tokens = tokenize_prose(as_text(text[0]))
    found = None
    for other in q[16]:
        peer = quests.get(other) or {}
        if (qid not in (peer.get(16) or []) or peer.get(9)
                or any(peer.get(k) != q[k] for k in (1, 2, 3, 8))):
            continue
        table = as_field_map(peer.get(10))
        if set(table) != {3} or not table[3]:
            continue
        if found is not None:
            return {}
        found = table
    if not found:
        return {}
    for entry in found[3]:
        if not isinstance(entry, (list, tuple)) or not entry:
            return {}
        key = tokenize_prose(as_text(item_names.get(entry[0])) or "")
        if not key or not any(_key_matches_at(key, tokens, i) for i in range(len(tokens))):
            return {}
    return found


def delivery_counts(objectives, texts, item_names):
    """Require every item and quantity in the source instructions.

    Many item records carry no quantity. A default count of one is
    useful for estimating effort but never proves we have enough.
    Also decline ambiguous names, duplicate costs and use-item steps.
    """
    if not (objectives and isinstance(texts, (list, tuple)) and len(texts) == 1
            and isinstance(texts[0], (bytes, str))):
        return
    tokens = tokenize_prose(as_text(texts[0]))
    if not ({"bring", "give", "deliver", "return", "needs", "buy"} & set(tokens)):
        return
    items = {}
    for o in objectives:
        item, count = o.get("target_item_id"), o.get("count")
        if (o.get("kind") != "collect" or o.get("verb") not in (None, "buy")
                or o.get("use_item_id") or item in items or not item or not count):
            return
        name = tokenize_prose(as_text(item_names.get(item) or ""))
        if not name or any(t.isdigit() for t in name):
            return
        seen = []
        for i, token in enumerate(tokens):
            n = 1 if token in ("a", "an", "one") else mention_value(token)
            if not n:
                continue
            start = i+1
            if tokens[start:start+2] == ["pieces", "of"]:
                start += 2
            if _key_matches_at(name, tokens, start):
                seen.append(n)
        if seen != [count]:
            return
        items[item] = count
    return sorted([k, v] for k, v in items.items())


def apply_objective_counts(objectives, obj_texts):
    """Assign objective counts from field 8 prose (F03).

    objectives is the finished objectives list of one quest
    (after the explore and talk fallbacks); obj_texts is the
    raw field 8 value. Each objective record's count is updated
    in place. Returns the matcher stats for this quest:
    assigned (objectives that received a count), ambiguous
    (mentions matching several objectives with no unique
    longest full-name winner), unmatched (assignable mentions
    matching no eligible objective), conflicts (objectives
    matched with two different values, which receive neither),
    and suspicious (mentions above 255, skipped). A mention of
    value 1 is a no-op. Only kinds kill, collect, and interact
    are eligible, and no positional fallback exists."""
    stats = {"assigned": 0, "ambiguous": 0, "unmatched": 0,
             "conflicts": 0, "suspicious": 0}
    texts = []
    for entry in obj_texts or []:
        if isinstance(entry, (str, bytes)):
            text = as_text(entry)
            if text and text.strip():
                texts.append(text)
    if not texts:
        return stats
    tokens = tokenize_prose(" ".join(texts))
    mentions = []
    for idx, token in enumerate(tokens):
        value = mention_value(token)
        if value is not None:
            mentions.append((idx, value))
    if not mentions:
        return stats
    prepared = []
    for pos, objective in enumerate(objectives):
        if objective.get("kind") not in COUNT_ELIGIBLE_KINDS:
            continue
        keys, full_keys = objective_match_keys(objective)
        if keys:
            prepared.append((pos, keys, full_keys))
    candidates = {}
    for m_idx, (tok_idx, value) in enumerate(mentions):
        if value > 255:
            stats["suspicious"] += 1
            continue
        if value < 2:
            continue
        end = tok_idx + 1 + 8
        if m_idx + 1 < len(mentions):
            end = min(end, mentions[m_idx + 1][0])
        window = tokens[tok_idx + 1:end]
        anchor = None
        for w_idx, w_token in enumerate(window):
            if w_token not in MENTION_FILLER:
                anchor = w_idx
                break
        matched = []
        if anchor is not None:
            for pos, keys, full_keys in prepared:
                if any(_key_matches_at(key, window, anchor)
                       for key in keys):
                    matched.append((pos, full_keys))
        if not matched:
            stats["unmatched"] += 1
            continue
        winner = None
        if len(matched) == 1:
            winner = matched[0][0]
        else:
            best_len = 0
            best = []
            for pos, full_keys in matched:
                longest = 0
                for full in full_keys:
                    if _key_matches_at(tuple(full), window, anchor):
                        longest = max(longest, len(full))
                if longest > best_len:
                    best_len = longest
                    best = [pos]
                elif longest == best_len and longest > 0:
                    best.append(pos)
            if best_len > 0 and len(best) == 1:
                winner = best[0]
        if winner is None:
            stats["ambiguous"] += 1
            continue
        candidates.setdefault(winner, set()).add(value)
    for pos, values in candidates.items():
        if len(values) > 1:
            stats["conflicts"] += 1
            continue
        objectives[pos]["count"] = next(iter(values))
        stats["assigned"] += 1
    return stats


def print_utility_census_report(census, shipped):
    """Print the fix pass 12 utility NPC census accounting of a
    full ingest run, in the style of the other derivation
    reports: every identified NPC is accounted for as shipped
    in a first class list or named as census only, with the
    reason."""
    print("Utility NPC census report (fix pass 12):")
    print("  repair: shipped %d (npcFlags REPAIR bit)"
          % shipped["repair"])
    print("  stable masters: shipped %d (npcFlags STABLEMASTER "
          "bit; subName only records excluded as contaminated)"
          % shipped["stable_masters"])
    print("  trainers: TRAINER bit %d; shipped as class trainers "
          "%d (bit plus \"<Class> Trainer\" subName); census only: "
          "pet %d, portal %d, weapon master %d, demon %d, other "
          "subName %d, no subName %d; class subName without the "
          "bit %d (excluded, template contaminated set)"
          % (census["trainer_bit"], shipped["class_trainers"],
             census["trainer_pet"], census["trainer_portal"],
             census["trainer_weapon_master"],
             census["trainer_demon"],
             census["trainer_other_subname"],
             census["trainer_no_subname"],
             census["trainer_pattern_without_bit"]))
    print("  vendors: VENDOR bit %d; shipped as ammo vendors %d "
          "(item goods signal: sells a projectile item; %d of "
          "them also carry the VENDOR bit); census only %d, "
          "including %d with the literal subName \"Reagent "
          "Vendor\""
          % (census["vendor_bit"], shipped["ammo_vendors"],
             census["ammo_with_vendor_bit"],
             census["vendor_bit"] - census["ammo_with_vendor_bit"],
             census["vendor_reagent_subname"]))


def print_taming_report(stats):
    """Print the F02 taming reclassification accounting of a full
    ingest run, in the style of the other derivation reports."""
    print("Taming objective report (F02, fix pass 24):")
    print("  creature objectives reclassified kill -> use with "
          "verb \"tame\" (INTERACT icon plus Taming Rod source "
          "item): %d" % stats["reclassified"])


def print_objective_count_report(stats):
    """Print the F03 matcher accounting of a full ingest run,
    in the style of the other derivation reports: nothing the
    matcher did is silent."""
    print("Objective count report (F03, objectivesText prose):")
    print("  assigned %d, ambiguous %d, unmatched %d, conflicts "
          "%d, suspicious %d"
          % (stats["assigned"], stats["ambiguous"],
             stats["unmatched"], stats["conflicts"],
             stats["suspicious"]))
    print("  U+FFFD replacement characters in decoded quest "
          "names: %d (fix pass 18, B5)"
          % stats.get("name_replacement_chars", 0))


# Forever 1.1.15 moves the log headings of these quests to outdoor
# zones. Keep the previous dungeon settings. The release still ships
# both instances, including the Ruins entrance and its objective areas.
# Limit this correction to the verified source and exact changed rows.
def quest_area(source, qid, area):
    if source == "questiedb-forever-1.1.15-8495a119bb78":
        if area == 153 and qid in (92401, 92415, 92421, 92422, 95189,
                                  95195, 95204, 95216, 95250, 97288,
                                  97289, 97291, 97292):
            return 16611
        if area == 19 and qid == 8181:
            return 1977
    return area


def combat_rates(text):
    """Read numeric item -> NPC records only. Never execute database Lua."""
    result = {}
    item = None
    for line in text.splitlines():
        line = line.split("--", 1)[0].strip()
        if line.startswith("}"):
            item = None
        elif line.startswith("["):
            match = re.fullmatch(r"\[(\d+)\]\s*=\s*(.*?),?", line)
            if not match:
                raise ValueError("Malformed combat rate row %r" % line)
            key, value = match.groups()
            if value == "{":
                item = int(key)
            elif item is not None:
                result[item, int(key)] = value if value == "DropKeys.WOWHEAD" else float(value)
    return result



def combat_drop_rates(support_dir):
    directory = os.path.join(support_dir, "DropTables")
    with open(os.path.join(directory, "classicItemDrops.lua"), encoding="utf8") as src:
        result = combat_rates(src.read().split("QuestieClassicItemDrops.cmangosData")[1])
    with open(os.path.join(directory, "itemDropCorrections.lua"), encoding="utf8") as src:
        edits = combat_rates(src.read().split("QuestieItemDropCorrections.Era = {")[1])
    # A public sample can count kills by players without the quest.
    # Never invert it to estimate attempts. Keep the server table in
    # that case and use explicit numeric corrections when present.
    result.update((pair, value) for pair, value in edits.items() if value != "DropKeys.WOWHEAD")
    return result


def camp_inputs(quests, identities, dimensions, outdoor):
    """Only mark normal kill targets with a local group of recorded spawns."""
    if not dimensions:
        return
    for quest in quests:
        for obj in quest["objectives"]:
            if (obj["kind"] != "kill" or obj.get("count", 0) < 6
                    or obj.get("mob_max_level", 0) < 38):
                continue
            mob = identities.get(obj.get("target_npc_id"))
            zone, x, y = obj.get("zone_id"), obj.get("x"), obj.get("y")
            size = dimensions.get(zone)
            if (not mob or mob.get("friendly_faction") or zone not in outdoor
                    or not size or not x or not y or min(size["x_span"], size["y_span"]) <= 0):
                continue
            # Count distinct points on this exact map. A parent area alone
            # cannot establish distance to an instance or subzone spawn.
            nearby = {(a, b) for z, a, b in mob["spawns_raw"]
                      if z == zone and 0 < a < 100 and 0 < b < 100
                      and ((a-x)*size["x_span"])**2 + ((b-y)*size["y_span"])**2 <= (250*100)**2}
            if len(nearby) >= 5:
                obj["camp_spawns"] = len(nearby)


def combat_inputs(quests, levels, drops, rewards, rates):
    for quest in quests:
        for obj in quest["objectives"]:
            npc = obj.get("target_npc_id")
            if npc not in levels or obj["kind"] not in ("kill", "collect"):
                continue
            if obj["kind"] == "collect":
                item = obj.get("target_item_id")
                mobs, objects, sellers = drops.get(item, ((), (), ()))
                rate = rates.get((item, npc))
                if (not item or obj.get("source_quest_id") or obj.get("verb") == "buy"
                        or npc not in mobs or objects or sellers or rewards.get(item)
                        or not rate or not 0 < rate <= 100):
                    continue
                obj["drop_pct"] = rate
            obj["mob_min_level"], obj["mob_max_level"] = levels[npc]


def export_questiedb(questiedb_dir, out_json_path, flight_links_path=None,
                     wago_dir=None, pet_beasts_path=None,
                     polestar_crossings_path=None):
    if polestar_crossings_path is None:
        # Default: the pinned crossings input committed beside
        # this script, so every canonical ingest (including the
        # check_live_data invocation, which passes no crossings
        # argument) consumes the same input. An empty string
        # disables the crossings step entirely.
        candidate = os.path.join(
            os.path.dirname(os.path.abspath(__file__)),
            "inputs", "polestar_crossings.json")
        if os.path.isfile(candidate):
            polestar_crossings_path = candidate
    elif polestar_crossings_path == "":
        polestar_crossings_path = None
    toc_path = os.path.join(questiedb_dir, "QuestieDB_Forever.toc")
    support_dir = os.path.join(questiedb_dir, "support", "Forever")
    meta = parse_toc_metadata(toc_path)

    source_version = source_version_stamp(meta, toc_path)

    quest_ids = decode_cbor_field(meta, "X-Quest-IDS", compressed=True)
    npc_ids = decode_cbor_field(meta, "X-Npc-IDS", compressed=True)
    obj_ids = decode_cbor_field(meta, "X-Object-IDS", compressed=True)
    item_ids = decode_cbor_field(meta, "X-Item-IDS", compressed=True)

    # Decode NPC spawns and flight master flags.
    npc_spawns = {}
    npc_names = {}
    npc_ranks = {}
    combat_levels = {}
    flight_masters, possible_masters = {}, {}
    innkeepers = {}
    # Fix pass 12 utility classes, collected in the same full
    # decode loop for the same reason as the innkeepers above:
    # an NPC no quest touches is still identifiable. Raw records
    # mirror the innkeeper shape; the record build below turns
    # them into export records. npc_identity keeps every NPC's
    # name, zone field, and raw spawns because the ammo vendor
    # identification happens later, in the item decode, and
    # needs them for NPCs this loop had no other reason to keep.
    repair_npcs = {}
    stable_masters = {}
    class_trainers = {}
    # Fix pass 14 pet teacher beasts, collected in the same full
    # decode loop: the wanted set comes from the scraped
    # pet_beasts.csv (see load_pet_beast_ids), and a wanted NPC
    # is emitted as a first class record with the signal
    # "pet_teacher". NPC fields 4 and 5 are minLevel and
    # maxLevel (src/meta/npcMeta.lua) and ride along, because a
    # pet's level range is part of the beast record the compiler
    # ships.
    pet_beasts_wanted = load_pet_beast_ids(pet_beasts_path) \
        if pet_beasts_path else set()
    pet_beasts = {}
    npc_identity = {}
    utility_census = {
        "vendor_bit": 0,
        "vendor_reagent_subname": 0,
        "trainer_bit": 0,
        "trainer_class_pattern": 0,
        "trainer_pet": 0,
        "trainer_portal": 0,
        "trainer_weapon_master": 0,
        "trainer_demon": 0,
        "trainer_other_subname": 0,
        "trainer_no_subname": 0,
        "trainer_pattern_without_bit": 0,
    }
    for nid in npc_ids:
        row = as_field_map(decode_cbor_field(meta, "X-Npc-%d-S" % nid))
        name = as_text(row.get(1))
        if name:
            npc_names[nid] = name
        # NPC field 6 is the cmangos creature rank (npcRanks in
        # the source enum: 1 elite, 2 rare elite, 3 boss, 4
        # rare). Absent means the source carries no rank for
        # this NPC, which is not the same as rank 0; see
        # GROUP_TARGET_RANKS for what rides on it.
        # QuestieDB npcMeta fields 4 and 5 are the level range.
        # Normal rank is normally omitted in this sparse extract.
        lo, hi = row.get(4), row.get(5)
        if (row.get(6, 0) == 0 and type(lo) is int and type(hi) is int
                and 1 <= lo <= hi <= 63):
            combat_levels[nid] = (lo, hi)
        rank = row.get(6)
        if isinstance(rank, int) and not isinstance(rank, bool):
            npc_ranks[nid] = rank
        # NPC field 13 is friendlyToFaction (src/meta/npcMeta.lua):
        # "Player factions this NPC is friendly to: A, H, AH, or
        # nil when hostile to both." Field 12 factionID is a
        # FactionTemplate id and is NOT this signal. Fix pass 19
        # captures it on every raw first class record below (and
        # on npc_identity, so the later ammo build can carry it)
        # as friendly_faction; a non-string value reads as None.
        # CBOR text arrives as bytes in this decoder, so the
        # value goes through as_text first, exactly like the
        # name (field 1), the subName (field 14), and the flight
        # master faction read below.
        friendly_raw = as_text(row.get(13))
        friendly_faction = friendly_raw \
            if isinstance(friendly_raw, str) else None
        sp = decode_cbor_field(meta, "X-Npc-%d-7" % nid)
        if sp:
            npc_spawns[nid] = sp
        flags = row.get(15) or 0
        # Innkeepers (fix pass 11 Wave F), mirroring the flight
        # master collection below: every NPC in the source is
        # decoded in this loop, not only quest referenced ones, so
        # an innkeeper no quest touches is still identifiable.
        # Two signals, recorded per NPC in the export record:
        # "name" when the decoded name starts with "Innkeeper ",
        # and "npc_flag" when field 15 carries the source enum's
        # INNKEEPER bit (see INNKEEPER_NPC_FLAG). Raw spawns ride
        # along unnormalized; zone normalization happens where
        # normalize_zone is in scope, at the record build below.
        signals = []
        if name and name.startswith("Innkeeper "):
            signals.append("name")
        if flags & INNKEEPER_NPC_FLAG:
            signals.append("npc_flag")
        if signals:
            innkeepers[nid] = {
                "npc_id": nid,
                "name": name,
                "zone_field": row.get(9)
                if isinstance(row.get(9), int) else None,
                "spawns_raw": spawn_points(sp),
                "signals": signals,
                "friendly_faction": friendly_faction,
            }
        # Fix pass 12 utility identification. The npcFlags bit is
        # the required primary signal for repair NPCs, stable
        # masters, and class trainers: field 14 subName alone is
        # demonstrably contaminated in this source (its stable
        # master set includes a "World Stable Master" template
        # and creatures like "Risen Charger"; its class trainer
        # set includes the "World X Trainer" templates and an
        # NPC literally named "UNUSED (Reuse me)"), so a subName
        # never identifies on its own. For class trainers the
        # subName is the required second signal, and it supplies
        # the class word itself.
        subname = as_text(row.get(14))
        zone_field = row.get(9) if isinstance(row.get(9), int) \
            else None
        npc_identity[nid] = {
            "name": name,
            "zone_field": zone_field,
            "spawns_raw": spawn_points(sp),
            "flags": flags,
            "friendly_faction": friendly_faction,
        }
        if flags & REPAIR_NPC_FLAG:
            repair_npcs[nid] = {
                "npc_id": nid,
                "name": name,
                "zone_field": zone_field,
                "spawns_raw": spawn_points(sp),
                "signals": ["npc_flag"],
                "subname": subname,
                "friendly_faction": friendly_faction,
            }
        if flags & STABLEMASTER_NPC_FLAG:
            stable_masters[nid] = {
                "npc_id": nid,
                "name": name,
                "zone_field": zone_field,
                "spawns_raw": spawn_points(sp),
                "signals": ["npc_flag"],
                "subname": subname,
                "friendly_faction": friendly_faction,
            }
        trainer_class = class_trainer_class(subname)
        if flags & TRAINER_NPC_FLAG:
            utility_census["trainer_bit"] += 1
            if trainer_class is not None:
                utility_census["trainer_class_pattern"] += 1
                class_trainers[nid] = {
                    "npc_id": nid,
                    "name": name,
                    "zone_field": zone_field,
                    "spawns_raw": spawn_points(sp),
                    "signals": ["npc_flag", "subname_class"],
                    "subname": subname,
                    "class": trainer_class,
                    "friendly_faction": friendly_faction,
                }
            elif subname == "Pet Trainer":
                utility_census["trainer_pet"] += 1
            elif subname == "Portal Trainer":
                utility_census["trainer_portal"] += 1
            elif subname == "Weapon Master":
                utility_census["trainer_weapon_master"] += 1
            elif subname == "Demon Trainer":
                utility_census["trainer_demon"] += 1
            elif subname:
                utility_census["trainer_other_subname"] += 1
            else:
                utility_census["trainer_no_subname"] += 1
        elif trainer_class is not None:
            utility_census["trainer_pattern_without_bit"] += 1
        if flags & VENDOR_NPC_FLAG:
            utility_census["vendor_bit"] += 1
            if subname == "Reagent Vendor":
                utility_census["vendor_reagent_subname"] += 1
        if nid in pet_beasts_wanted:
            min_level = row.get(4)
            max_level = row.get(5)
            pet_beasts[nid] = {
                "npc_id": nid,
                "name": name,
                "zone_field": zone_field,
                "spawns_raw": spawn_points(sp),
                "signals": ["pet_teacher"],
                "min_level": min_level
                if isinstance(min_level, int) else None,
                "max_level": max_level
                if isinstance(max_level, int) else None,
                "friendly_faction": friendly_faction,
            }
        # Trust the Forever flight-master bit. A missing flag field
        # requires separate corroboration by the client taxi graph.
        # A stable master can never qualify through its title.
        provisional = (wago_dir and not flight_links_path and row.get(15) is None
                       and subname in ("Flight Master", "Flight Mistress")
                       and friendly_faction in ("A", "H", "AH"))
        if flags & FLIGHT_MASTER_NPC_FLAG or provisional:
            pos = first_spawn(sp, row.get(9))
            if pos is not None:
                masters = possible_masters if provisional else flight_masters
                masters[nid] = {
                    "npc_id": nid,
                    "name": name or ("Flight Master %d" % nid),
                    "zone_id": pos[0],
                    "x": pos[1],
                    "y": pos[2],
                    "faction": as_text(row.get(13)),
                }

    # Decode Object spawns.
    obj_spawns = {}
    obj_names = {}
    for oid in obj_ids:
        row = as_field_map(decode_cbor_field(meta, "X-Object-%d-S" % oid))
        name = as_text(row.get(1))
        if name:
            obj_names[oid] = name
        sp = decode_cbor_field(meta, "X-Object-%d-4" % oid)
        if sp:
            obj_spawns[oid] = sp

    # Decode Item drop NPCs/Objects for collect objectives.
    item_drops = {}
    # Item field 6 (questRewards in src/meta/itemMeta.lua): the
    # quests that reward the item. Collected for every item here;
    # the Stage B item source emission at the end of this export
    # keeps the entries for collect objective items (Council
    # Pass 5 step 4).
    item_rewards = {}
    item_names = {}
    projectile_sellers = {}
    for iid in item_ids:
        row = as_field_map(decode_cbor_field(meta, "X-Item-%d-S" % iid))
        name = as_text(row.get(1))
        if name:
            item_names[iid] = name
        nd = decode_cbor_field(meta, "X-Item-%d-2" % iid) or []
        od = decode_cbor_field(meta, "X-Item-%d-3" % iid) or []
        vd = decode_cbor_field(meta, "X-Item-%d-14" % iid) or []
        if nd or od or vd:
            item_drops[iid] = (nd, od, vd)
        rd = decode_cbor_field(meta, "X-Item-%d-6" % iid) or []
        if rd:
            item_rewards[iid] = rd
        # Fix pass 12: the ammo vendor goods signal. Item field
        # 14 (vendors in src/meta/itemMeta.lua) lists the NPCs
        # that sell an item; an NPC sells ammunition exactly
        # when it is listed for a projectile item (field 12
        # class == PROJECTILE_ITEM_CLASS). The npcFlags VENDOR
        # bit alone cannot say this (it covers every vendor in
        # the game), and the subName cannot either (most
        # projectile sellers are general goods vendors), so the
        # goods record is the only honest ammo signal in the
        # source. Note the item field 11 ammoType does NOT serve
        # here: in this source it is set on the bows and guns
        # that consume ammunition, not on the projectiles.
        if row.get(12) == PROJECTILE_ITEM_CLASS:
            for vendor_id in decode_cbor_field(
                    meta, "X-Item-%d-14" % iid) or []:
                if isinstance(vendor_id, int):
                    projectile_sellers.setdefault(
                        vendor_id, set()).add(iid)

    # Ammo vendor raw records, built from the goods signal
    # above and the identity map from the NPC decode. Signals
    # record what fired: "vendor_goods" always (it is the
    # defining signal), plus "npc_flag" when the NPC also
    # carries the VENDOR bit. One seller in the real source
    # (Burkrum, 6028) carries no VENDOR bit; his record ships
    # on the goods signal alone and says so.
    ammo_vendors = {}
    for nid in sorted(projectile_sellers):
        identity = npc_identity.get(nid)
        if identity is None:
            continue
        signals = []
        if identity["flags"] & VENDOR_NPC_FLAG:
            signals.append("npc_flag")
        signals.append("vendor_goods")
        ammo_vendors[nid] = {
            "npc_id": nid,
            "name": identity["name"],
            "zone_field": identity["zone_field"],
            "spawns_raw": identity["spawns_raw"],
            "signals": signals,
            "projectile_item_ids": sorted(projectile_sellers[nid]),
            "friendly_faction": identity.get("friendly_faction"),
        }
    utility_census["ammo_goods"] = len(ammo_vendors)
    utility_census["ammo_with_vendor_bit"] = sum(
        1 for rec in ammo_vendors.values()
        if "npc_flag" in rec["signals"])

    # Decode all Quests.
    quests_raw = {}
    for qid in quest_ids:
        srow = as_field_map(decode_cbor_field(meta, "X-Quest-%d-S" % qid))
        for fidx in QUEST_EXTRA_FIELDS:
            val = decode_cbor_field(meta, "X-Quest-%d-%d" % (qid, fidx))
            if val is not None:
                srow[fidx] = val
        quests_raw[qid] = srow

    xp_map = parse_quest_xp(support_dir)
    cw_quest_ids = childrens_week_quest_ids(quests_raw)
    dungeons, area_to_dungeon = parse_dungeons(support_dir)
    area_to_uimap, subzone_to_parent, uimap_to_area, area_names = parse_zone_map_tables(support_dir)
    excl_groups = build_exclusive_groups(quests_raw)

    # Reverse nextQuestInChain / childQuests to find prev_quest_id candidates.
    prev_candidates = {}
    for qid, q in quests_raw.items():
        nxt = q.get(22)
        if isinstance(nxt, int) and nxt in quests_raw and nxt != qid:
            prev_candidates.setdefault(nxt, []).append(qid)
        for ch in q.get(14) or []:
            if isinstance(ch, int) and ch in quests_raw and ch != qid:
                prev_candidates.setdefault(ch, []).append(qid)

    def normalize_zone(z):
        if z is None or z <= 0:
            return None
        return subzone_to_parent.get(z, z)

    # Corrective Pass 7 closure (supported travel context rule):
    # the zones a genuine spawn point may anchor an objective
    # or entity record in. A zone qualifies when the travel
    # system knows it as a world zone: it carries a travel node
    # (a static transit node or a flight master) or, when the
    # wago data is present, zone dimensions from its rect. An
    # instance area never qualifies, even entrance-backed: it
    # is a presence-only context whose objectives resolve
    # through the dungeon arms, and a coordinate anchored
    # inside one cannot be priced. Non-zone areas (continent
    # ids) qualify on neither arm. The wago load is shared with
    # the travel pricing block below, which reuses wago_data.
    instance_areas = set(area_to_dungeon)
    travel_context_zones = set()
    for node in STATIC_TRANSIT_NODES:
        zid = node.get("zone_id")
        if isinstance(zid, int):
            travel_context_zones.add(zid)
            travel_context_zones.add(normalize_zone(zid))
    for fm in flight_masters.values():
        zid = fm.get("zone_id")
        if isinstance(zid, int):
            travel_context_zones.add(zid)
            travel_context_zones.add(normalize_zone(zid))
    wago_data = taxi_data.load_taxi_data(wago_dir) if wago_dir else None
    vendor_rects = wago_data.zone_rects() if wago_data is not None else {}
    if wago_data is not None:
        for zid in vendor_rects:
            zid = int(zid)
            if zid == 0:
                # Rect key 0 is the continent entry, not a
                # zone. Key 1 is Dun Morogh's own rect: the
                # border derivation ships zone 1 border nodes
                # from it and the router prices legs into zone
                # 1, so it is a supported context here even
                # though the dimensions table (a separate
                # shipped-data decision) carries no entry for
                # it.
                continue
            travel_context_zones.add(zid)
            travel_context_zones.add(normalize_zone(zid))
    travel_context_zones.discard(None)
    supported_zones = travel_context_zones - instance_areas

    def resolve_entity_pos(pair, pref_zone, quest_supported=None):
        pos, npc_id, _kind, _name = resolve_entity_pos_detailed(
            pair, pref_zone, npc_spawns, obj_spawns, item_drops,
            npc_names, obj_names, item_names,
            supported_zones=quest_supported
            if quest_supported is not None else supported_zones,
            normalize_zone_fn=normalize_zone)
        return pos, npc_id

    def contact_for_side(pair, selected, side, zone, allowed):
        # Only override positive evidence of an opposing contact. Unknown
        # faction and item drops do not prove that an NPC is a quest giver.
        if not selected or npc_identity.get(selected, {}).get(
                "friendly_faction") != ("H" if side == "A" else "A"):
            return None
        candidates = []
        for nid in as_field_map(pair).get(1) or []:
            if npc_identity.get(nid, {}).get("friendly_faction") not in (side, "AH"):
                continue
            pos = first_spawn(npc_spawns.get(nid), zone, allowed, normalize_zone)
            if not _is_genuine_pos(pos) or not _zone_supported(pos[0], allowed, normalize_zone):
                continue
            zid = normalize_zone(pos[0])
            if zid and zid > 0:
                candidates.append((zid != zone, nid, zid, pos[1], pos[2]))
        if not candidates:
            return {"unplaced": True}
        _, nid, zid, x, y = min(candidates)
        return dict(npc_id=nid, name=npc_names.get(nid), zone_id=zid,
                    x=round(x, 2), y=round(y, 2))

    quest_records = []
    ingest_warnings = []
    name_replacement_chars = 0
    f03_totals = {"assigned": 0, "ambiguous": 0, "unmatched": 0,
                  "conflicts": 0, "suspicious": 0}
    f02_totals = {"reclassified": 0}
    valid_qids = set(quests_raw.keys())
    for qid in sorted(quests_raw):
        q = quests_raw[qid]
        name = q.get(1)
        if isinstance(name, bytes):
            name = name.decode("utf-8", "replace")
            name_replacement_chars += name.count("\ufffd")
        if not name:
            name = "Quest %d" % qid

        zone_or_sort = quest_area(source_version, qid, q.get(17))
        dungeon_id = None
        if isinstance(zone_or_sort, int) and zone_or_sort in area_to_dungeon:
            dungeon_id = area_to_dungeon[zone_or_sort]

        pref_zone = normalize_zone(zone_or_sort) if isinstance(zone_or_sort, int) and zone_or_sort > 0 else None

        # The quest's own instance areas join its supported set:
        # the rule forbids CROSS-context displacement (a Zul'Gurub
        # quest anchored in Alterac Valley), never a record in
        # the quest's own instance context (a battleground
        # quest's own battleground spawns stand, as they always
        # have; those quests are excluded on other grounds).
        quest_supported = supported_zones
        if dungeon_id is not None:
            drec = dungeons[dungeon_id]
            own_areas = {drec["area_id"]}
            own_areas.update(drec.get("instance_areas") or [])
            quest_supported = supported_zones | own_areas

        giver_pos, giver_npc, giver_kind, giver_entity_name = \
            resolve_entity_pos_detailed(
                q.get(2), pref_zone, npc_spawns, obj_spawns,
                item_drops, npc_names, obj_names, item_names,
                supported_zones=quest_supported,
                normalize_zone_fn=normalize_zone)
        turnin_pos, turnin_npc = resolve_entity_pos(q.get(3), pref_zone,
                                                    quest_supported)

        if pref_zone is None:
            if giver_pos is not None:
                pref_zone = normalize_zone(giver_pos[0])
            elif turnin_pos is not None:
                pref_zone = normalize_zone(turnin_pos[0])
        # Fallback zone_id for non-zone QuestSort quests with no coords.
        zone_id = pref_zone if pref_zone is not None else 0

        min_level = max(1, int(q.get(4) or 1))
        quest_level = int(q.get(5) or min_level)
        if quest_level < 1:
            quest_level = min_level

        xp_row = xp_map.get(qid)
        if xp_row is not None:
            decay_level = xp_row[0] if xp_row[0] > 0 else quest_level
            xp_val = known_xp_or_none(xp_row[1])
        else:
            decay_level = quest_level
            xp_val = None

        faction, race_ids = resolve_races_and_faction(q.get(6))
        class_ids = resolve_classes(q.get(7))

        # Prerequisites per questiedb-audit.md Note B: single wins over group.
        prereq_groups = []
        single = filter_prereq_refs(q.get(13), valid_qids, qid,
                                    "preQuestSingle", ingest_warnings)
        group = filter_prereq_refs(q.get(12), valid_qids, qid,
                                   "preQuestGroup", ingest_warnings,
                                   signed=True)
        if single:
            prereq_groups.append(sorted(set(single)))
        elif group:
            for entry in group:
                skip_excl = entry < 0
                req_id = abs(entry)
                members = [req_id]
                if not skip_excl:
                    for ex_id in quests_raw[req_id].get(16) or []:
                        if isinstance(ex_id, int) and ex_id in valid_qids and ex_id not in members:
                            members.append(ex_id)
                prereq_groups.append(sorted(set(members)))

        # Objectives resolution.
        objectives = []
        obj_table = as_field_map(q.get(10))
        if not obj_table:
            obj_table = matching_item_objectives(qid, quests_raw, item_names)
        obj_texts = q.get(8) or []
        idx_counter = 0

        def add_obj(kind, target_pos, count=1, notes=None, target_npc=None,
                    target_item=None, verb=None, use_item=None, use_item_name=None,
                    instruction=None):
            nonlocal idx_counter
            idx_counter += 1
            rec = {
                "objective_id": "q%d_%d" % (qid, idx_counter),
                "kind": kind,
                "count": max(1, int(count or 1)),
                "x": round(target_pos[1], 2) if target_pos else None,
                "y": round(target_pos[2], 2) if target_pos else None,
                "zone_id": normalize_zone(target_pos[0]) if target_pos else (zone_id if zone_id > 0 else None),
            }
            if target_npc is not None:
                rec["target_npc_id"] = target_npc
                t_name = npc_names.get(target_npc)
                if t_name:
                    rec["target_npc_name"] = t_name
            if target_item is not None:
                rec["target_item_id"] = target_item
            if notes:
                if isinstance(notes, bytes):
                    notes = notes.decode("utf-8", "replace")
                rec["notes"] = str(notes)
            if verb:
                rec["verb"] = verb
            if instruction:
                rec["instruction"] = as_text(instruction)
            if use_item is not None:
                rec["use_item_id"] = use_item
                rec["use_item_name"] = use_item_name
            objectives.append(rec)

        if isinstance(obj_table, dict):
            # 1: creature objectives. The default kind is kill;
            # the F02 classifier reclassifies only the proven
            # tame entries (see classify_creature_objective).
            source_item_id = q.get(11)
            source_item_name = item_names.get(source_item_id) \
                if isinstance(source_item_id, int) else None
            for entry in obj_table.get(1) or []:
                if isinstance(entry, (list, tuple)) and entry:
                    nid = entry[0]
                    pos = first_spawn(npc_spawns.get(nid), pref_zone,
                                      quest_supported, normalize_zone)
                    note = (entry[1] if len(entry) > 1 and entry[1] else None) or npc_names.get(nid)
                    kind, verb = classify_creature_objective(
                        entry, source_item_name,
                        quest_id=qid, objective_texts=obj_texts)
                    if verb == "tame":
                        f02_totals["reclassified"] += 1
                    add_obj(kind, pos, 1, note, target_npc=nid, verb=verb,
                            use_item=source_item_id if kind == "use" else None,
                            use_item_name=source_item_name,
                            instruction=obj_texts[0] if kind == "interact" and obj_texts else None)
            # 2: objects
            for entry in obj_table.get(2) or []:
                if isinstance(entry, (list, tuple)) and entry:
                    oid = entry[0]
                    pos = first_spawn(obj_spawns.get(oid), pref_zone,
                                      quest_supported, normalize_zone)
                    note = (entry[1] if len(entry) > 1 and entry[1] else None) or obj_names.get(oid)
                    add_obj("interact", pos, 1, note)
            # 3: items (fix pass 57: two-pass zone preference across NPC
            # droppers, object droppers, and vendor sellers so shared-drop
            # items pick same-zone spawns instead of another starter zone)
            for entry in obj_table.get(3) or []:
                if isinstance(entry, (list, tuple)) and entry:
                    iid = entry[0]
                    nd, od, vd = item_drops.get(iid, ([], [], []))
                    pos = None
                    src_npc = None
                    # Corrective Pass 7, Family 2 (DR5-02): the
                    # search seeks a genuine coordinate across
                    # every pass and dropper kind; a sentinel
                    # presence result is remembered as the
                    # fallback (in legacy pass order) and used
                    # only when no genuine spawn exists anywhere,
                    # so sentinel-only items keep their legacy
                    # record exactly.
                    fallback = None
                    fallback_src = None

                    def consider(p, src):
                        nonlocal pos, src_npc, fallback, fallback_src
                        if p is None:
                            return
                        if _is_genuine_pos(p) and _zone_supported(
                                p[0], quest_supported, normalize_zone):
                            if pos is None:
                                pos, src_npc = p, src
                        elif fallback is None:
                            fallback, fallback_src = p, src

                    # Pass 1: strictly inside pref_zone (NPC -> Object -> Vendor)
                    if pref_zone is not None:
                        for nid in nd:
                            consider(first_spawn_in_zone(
                                npc_spawns.get(nid), pref_zone,
                                normalize_zone,
                                supported_zones=quest_supported), nid)
                            if pos is not None:
                                break
                        if pos is None:
                            for oid in od:
                                consider(first_spawn_in_zone(
                                    obj_spawns.get(oid), pref_zone,
                                    normalize_zone,
                                    supported_zones=quest_supported), None)
                                if pos is not None:
                                    break
                        if pos is None:
                            for vid in vd:
                                consider(first_spawn_in_zone(
                                    npc_spawns.get(vid), pref_zone,
                                    normalize_zone,
                                    supported_zones=quest_supported), vid)
                                if pos is not None:
                                    break
                    # Pass 2: fallback to first spawn in any zone
                    if pos is None:
                        p, s = pick_best_entity_spawn(
                            nd, npc_spawns, pref_zone, normalize_zone,
                            supported_zones=quest_supported)
                        consider(p, s)
                    if pos is None:
                        p, _ = pick_best_entity_spawn(
                            od, obj_spawns, pref_zone, normalize_zone,
                            supported_zones=quest_supported)
                        consider(p, None)
                    if pos is None:
                        p, s = pick_best_entity_spawn(
                            vd, npc_spawns, pref_zone, normalize_zone,
                            supported_zones=quest_supported)
                        consider(p, s)
                    if pos is None and fallback is not None:
                        pos, src_npc = fallback, fallback_src
                    note = (entry[1] if len(entry) > 1 and entry[1] else None) or item_names.get(iid)
                    # Item field 14 alone includes non-merchants
                    # (e.g. the Warsong report messengers). Require
                    # the selected NPC's vendor flag as well and
                    # preserve any ambiguous vendor/drop source.
                    merchant = (src_npc in vd and src_npc not in nd
                                and npc_identity.get(src_npc, {}).get("flags", 0)
                                & VENDOR_NPC_FLAG)
                    if merchant:
                        args = (vd, nd, npc_identity, giver_pos or turnin_pos,
                                supported_zones, normalize_zone, vendor_rects)
                        pos, src_npc = quest_merchant("A" if faction == "Alliance" else "H", *args)
                    add_obj("collect", pos, 1, note, target_npc=src_npc,
                            target_item=iid, verb="buy" if merchant else None)
                    if merchant and faction == "Both":
                        place, seller = quest_merchant("A", *args)
                        if (place, seller) != (pos, src_npc):
                            alternate = {"unplaced": True}
                            if place:
                                alternate = {
                                    "target_npc_id": seller, "target_npc_name": npc_names[seller],
                                    "zone_id": normalize_zone(place[0]),
                                    "x": round(place[1], 2), "y": round(place[2], 2),
                                }
                            objectives[-1]["alliance_vendor"] = alternate
            # 5: kill credit
            for entry in obj_table.get(5) or []:
                if isinstance(entry, (list, tuple)) and entry:
                    c_ids = entry[0] if isinstance(entry[0], (list, tuple)) else [entry[0]]
                    root_id = entry[1] if len(entry) > 1 else None
                    # Corrective Pass 7, Family 2 (DR5-02): same
                    # genuine-first search as the item block; a
                    # sentinel result is the fallback, in legacy
                    # order, when nothing genuine exists.
                    pos = None
                    src_npc = None
                    fallback = None
                    fallback_src = None

                    def consider_kc(p, src):
                        nonlocal pos, src_npc, fallback, fallback_src
                        if p is None:
                            return
                        if _is_genuine_pos(p) and _zone_supported(
                                p[0], quest_supported, normalize_zone):
                            if pos is None:
                                pos, src_npc = p, src
                        elif fallback is None:
                            fallback, fallback_src = p, src

                    if root_id:
                        consider_kc(first_spawn_in_zone(
                            npc_spawns.get(root_id), pref_zone,
                            normalize_zone,
                            supported_zones=quest_supported), root_id)
                    if pos is None:
                        p, s = pick_best_entity_spawn(
                            c_ids, npc_spawns, pref_zone, normalize_zone,
                            supported_zones=quest_supported)
                        consider_kc(p, s)
                    if pos is None and root_id:
                        consider_kc(first_spawn(
                            npc_spawns.get(root_id), pref_zone,
                            quest_supported, normalize_zone), root_id)
                    if pos is None and fallback is not None:
                        pos, src_npc = fallback, fallback_src
                    note = (entry[2] if len(entry) > 2 and entry[2] else None) or npc_names.get(src_npc)
                    add_obj("kill", pos, 1, note, target_npc=src_npc)
            # 6: spell
            for entry in obj_table.get(6) or []:
                note = entry[1] if isinstance(entry, (list, tuple)) and len(entry) > 1 else None
                add_obj("use", giver_pos, 1, note or (obj_texts[0] if obj_texts else None))

        trig = q.get(9)
        if not objectives and isinstance(trig, (list, tuple)) and len(trig) >= 2:
            t_text = as_text(trig[0])
            t_spawns = trig[1] if isinstance(trig[1], dict) else {}
            pos = first_spawn(t_spawns, pref_zone, quest_supported,
                              normalize_zone)
            add_obj("explore", pos, 1, t_text)

        if not objectives:
            # Simple talk/delivery quest.
            tpos = turnin_pos or giver_pos
            if tpos is not None:
                add_obj("talk", tpos, 1, npc_names.get(turnin_npc or giver_npc) or name)

        # Objective counts from the field 8 prose (F03), applied
        # to the finished objectives list; see
        # apply_objective_counts. Totals ride in the export
        # document and print with the other derivation reports.
        quest_f03 = apply_objective_counts(objectives, obj_texts)
        for stat_key in f03_totals:
            f03_totals[stat_key] += quest_f03[stat_key]

        if zone_id == 0:
            for o in objectives:
                if o.get("zone_id"):
                    zone_id = o["zone_id"]
                    break

        special_flags = q.get(24) or 0
        is_repeatable = bool(special_flags & 1)

        # Event and group derivation (fix pass 10 Wave 2). The
        # event signal is the negative zoneOrSort value (a
        # QuestSort category) plus the two proven supplements;
        # see EVENT_SORT_IDS, CHILDRENS_WEEK_ROOTS, and
        # DARKMOON_BARKER_QUEST_IDS. The group signal is the
        # raid flag on a non-dungeon quest, or an elite ranked
        # objective target; see GROUP_TARGET_RANKS.
        sort_id = zone_or_sort if isinstance(zone_or_sort, int) \
            and zone_or_sort < 0 else None
        is_event = bool(sort_id in EVENT_SORT_IDS
                        or qid in cw_quest_ids
                        or qid in DARKMOON_BARKER_QUEST_IDS)
        quest_flags = q.get(23) or 0
        is_group = bool(
            (quest_flags & QUEST_FLAG_RAID and dungeon_id is None)
            or quest_targets_group(q, item_drops, npc_ranks))
        prev_list = sorted(set(prev_candidates.get(qid, [])))
        prev_id = prev_list[0] if len(prev_list) == 1 else None

        if dungeon_id is not None:
            dungeons[dungeon_id]["quest_ids"].append(qid)
            d_min = dungeons[dungeon_id]["min_level"]
            if d_min == 1 or min_level < d_min:
                dungeons[dungeon_id]["min_level"] = min_level
            if quest_level > dungeons[dungeon_id]["recommended_level"]:
                dungeons[dungeon_id]["recommended_level"] = quest_level

        qrec = {
            "quest_id": qid,
            "name": name,
            "min_level": min_level,
            "min_level_known": min_level_known_for(q),
            "level": decay_level,
            "quest_level": quest_level,
            "max_useful_level": capped_max_useful_level(
                decay_level, required_max_level(q)),
            "required_max_level": required_max_level(q),
            "faction": faction,
            "class_id": class_ids[0] if class_ids and len(class_ids) == 1 else None,
            "class_ids": class_ids if class_ids and len(class_ids) > 1 else None,
            "race_id": race_ids[0] if race_ids and len(race_ids) == 1 else None,
            "race_ids": race_ids if race_ids and len(race_ids) > 1 else None,
            "zone_id": zone_id,
            "giver_npc_id": giver_npc,
            "giver_npc_name": npc_names.get(giver_npc) if giver_npc else None,
            "giver_kind": giver_kind,
            "giver_entity_name": giver_entity_name,
            "giver_x": round(giver_pos[1], 2) if giver_pos else None,
            "giver_y": round(giver_pos[2], 2) if giver_pos else None,
            "giver_zone_id": normalize_zone(giver_pos[0]) if giver_pos else (zone_id if zone_id > 0 else None),
            "turnin_npc_id": turnin_npc,
            "turnin_npc_name": npc_names.get(turnin_npc) if turnin_npc else None,
            "turnin_x": round(turnin_pos[1], 2) if turnin_pos else None,
            "turnin_y": round(turnin_pos[2], 2) if turnin_pos else None,
            "turnin_zone_id": normalize_zone(turnin_pos[0]) if turnin_pos else (zone_id if zone_id > 0 else None),
            "objectives": objectives,
            "xp": xp_val,
            "prev_quest_id": prev_id,
            "prereq_groups": prereq_groups,
            "exclusive_group_id": excl_groups.get(qid),
            "dungeon_id": dungeon_id,
            "chain_id": None,
            "is_repeatable": is_repeatable,
            "is_event": is_event,
            "is_group": is_group,
            "source_version": source_version,
        }
        for side, label in (("A", "Alliance"), ("H", "Horde")):
            if faction not in ("Both", label):
                continue
            for field, role, nid in ((2, "giver", giver_npc), (3, "turnin", turnin_npc)):
                if not nid or (field == 2 and giver_kind != "npc"):
                    continue
                pair = q.get(field)
                if nid not in (as_field_map(pair).get(1) or []):
                    continue
                alt = contact_for_side(pair, nid, side, pref_zone, quest_supported)
                if alt:
                    qrec.setdefault("faction_stops", {}).setdefault(label, {})[role] = alt
        # Only straightforward same-contact hand-ins. Leave deliveries
        # with a field task, escort, initial quest item or event alone.
        if (giver_kind == "npc" and giver_npc and giver_npc == turnin_npc
                and giver_pos and giver_pos == turnin_pos and not class_ids
                and not (q.get(9) or q.get(11) or dungeon_id or is_event
                         or is_repeatable or is_group)
                and any(o.get("x") is None or o.get("verb") == "buy" for o in objectives)):
            proof = delivery_counts(objectives, obj_texts, item_names)
            if proof:
                qrec["delivery_counts"] = proof
        if sort_id is not None:
            qrec["sort_id"] = sort_id
        if (isinstance(obj_texts, (list, tuple)) and len(obj_texts) == 1
                and as_text(obj_texts[0]) == "This quest is no longer available within the game."):
            qrec["source_unavailable"] = True
        # Availability fields carried from the source (fix pass 9
        # Wave A, F02 ingest half). A field is emitted only when
        # the source carries a real value: pair fields not {0, 0},
        # scalars non-zero, the ranks list non-empty.
        skill_pair = decode_pair_requirement(q.get(18))
        if skill_pair is not None:
            qrec["required_skill"] = {
                "skill_id": skill_pair[0], "value": skill_pair[1]}
        min_rep_pair = decode_pair_requirement(q.get(19))
        if min_rep_pair is not None:
            qrec["required_min_rep"] = {
                "faction_id": min_rep_pair[0], "value": min_rep_pair[1]}
        max_rep_pair = decode_pair_requirement(q.get(20))
        if max_rep_pair is not None:
            qrec["required_max_rep"] = {
                "faction_id": max_rep_pair[0], "value": max_rep_pair[1]}
        parent_quest = scalar_field_value(q, 25)
        if parent_quest is not None:
            qrec["parent_quest"] = parent_quest
        required_spell = scalar_field_value(q, 30)
        if required_spell is not None:
            qrec["required_spell"] = required_spell
        required_specialization = scalar_field_value(q, 31)
        if required_specialization is not None:
            qrec["required_specialization"] = required_specialization
        available_until = scalar_field_value(q, 33)
        if available_until is not None:
            qrec["available_until_completed"] = available_until
        available_starting = scalar_field_value(q, 34)
        if available_starting is not None:
            qrec["available_starting_with"] = available_starting
        rank_pairs = decode_rank_requirements(q.get(35))
        if rank_pairs:
            qrec["required_ranks"] = [
                {"skill_id": sid, "value": val}
                for sid, val in rank_pairs]
        disabled_by = scalar_field_value(q, 36)
        if disabled_by is not None:
            qrec["disabled_by_quest"] = disabled_by
        quest_records.append(qrec)

    # Filter out dungeons that have zero quests.
    dungeon_list = [
        d for d in sorted(dungeons.values(), key=lambda x: x["dungeon_id"])
        if d["quest_ids"]
    ]
    for d in dungeon_list:
        d["quest_ids"].sort()

    # Build Azeroth travel graph (flight masters + static boat/zep/tram).
    travel_nodes = list(STATIC_TRANSIT_NODES)
    fm_nodes_by_continent = {"EK": [], "Kalimdor": []}
    seen_fm_zones = {}
    provisional_nodes = []
    for nid in sorted(flight_masters.keys() | possible_masters.keys()):
        fm = flight_masters.get(nid) or possible_masters[nid]
        zid = normalize_zone(fm["zone_id"]) or fm["zone_id"]
        fac = fm["faction"] or "AH"
        key = (zid, fac)
        # Separate towns in a zone can have different flight masters.
        # The DB2 matcher resolves them by faction and position.
        if (not wago_data or flight_links_path) and key in seen_fm_zones:
            continue
        seen_fm_zones[key] = True
        node_id = "fm_%d" % nid
        node = {
            "node_id": node_id,
            "kind": "flight",
            "name": area_names.get(zid) or fm["name"],
            "npc_name": fm["name"],
            "zone_id": zid,
            "x": round(fm["x"], 2),
            "y": round(fm["y"], 2),
            "requires": [nid],
            "faction": normalize_travel_faction(fac),
        }
        if nid in possible_masters:
            provisional_nodes.append(node)
            continue
        travel_nodes.append(node)
        if zid in EK_ZONES:
            fm_nodes_by_continent["EK"].append(node)
        elif zid in KALIMDOR_ZONES:
            fm_nodes_by_continent["Kalimdor"].append(node)

    travel_edges = []
    for frm, to, kind, cost in STATIC_TRANSIT_EDGES:
        travel_edges.append({
            "from_node_id": frm,
            "to_node_id": to,
            "kind": kind,
            "cost_seconds": cost,
            "requires": [],
        })
    flight_links_stamp = None
    if flight_links_path:
        # Travel graph truth pass: flight edges come only from the
        # transcribed real flight network, never the clique.
        with open(flight_links_path, "r", encoding="utf-8") as handle:
            links_doc = json.load(handle)
        flight_edges, links_report = build_flight_edges_from_links(
            links_doc, travel_nodes, area_names)
        travel_edges.extend(flight_edges)
        print_flight_links_report(links_report)
        src = links_doc.get("source") or {}
        flight_links_stamp = {
            "title": src.get("title"),
            "url": src.get("url"),
            "game_build": src.get("game_build"),
            "fetched": src.get("fetched"),
        }
    elif wago_data:
        flight_edges = taxi_data.public_flights(wago_data, travel_nodes, provisional_nodes)
        travel_edges.extend(flight_edges)
        print("Matched %d directional flights to flight masters." % len(flight_edges))
    else:
        # No verified network was supplied. A pair of friendly flight
        # masters does not establish that a flight exists between them.
        print("No flight links supplied. Omitting unverified flight edges.")

    zone_dimensions = None
    wago_stamp = None
    crossings_stamp = None
    if wago_dir:
        # Wago travel data pass (Wave 2a): price the links built
        # flight edges from TaxiPath durations, derive and emit
        # corroborated zone border nodes and edges, and stamp the
        # export. Without --wago-dir nothing in this block runs
        # and behavior is exactly as before.
        data = wago_data if wago_data is not None \
            else taxi_data.load_taxi_data(wago_dir)
        if flight_links_path:
            pricing_report = price_flight_edges(
                flight_edges, travel_nodes, links_doc, data)
            print_flight_pricing_report(pricing_report)
        export_points = collect_export_points(
            quest_records, travel_nodes)
        border_nodes, border_edges, border_report = \
            build_border_nodes_and_edges(
                data.zone_rects(),
                collect_export_zone_ids(quest_records, travel_nodes),
                export_points,
                area_names)
        travel_nodes.extend(border_nodes)
        travel_edges.extend(border_edges)
        print_border_report(border_report)
        if polestar_crossings_path:
            # Polestar crossings pass (2026-12-09): cross-validate
            # the shipped border pairs and gap fill the adopted
            # unshipped pairs from the pinned crossings input,
            # under the same corroboration gate. Runs after the
            # rect derivation so a crossings record can never move
            # a border point the derivation shipped.
            with open(polestar_crossings_path, "rb") as handle:
                crossings_bytes = handle.read()
            crossings_doc = json.loads(
                crossings_bytes.decode("utf-8"))
            shipped_crossings = {}
            for entry in border_report["candidates"]:
                if entry["shipped"]:
                    key = (min(entry["zone_a"], entry["zone_b"]),
                           max(entry["zone_a"], entry["zone_b"]))
                    shipped_crossings[key] = tuple(
                        entry["crossing_world"])
            crossings_nodes, crossings_edges, crossings_report = \
                build_crossings_border_nodes_and_edges(
                    data.zone_rects(), export_points, area_names,
                    uimap_to_area, crossings_doc, shipped_crossings)
            travel_nodes.extend(crossings_nodes)
            travel_edges.extend(crossings_edges)
            print_crossings_report(crossings_report)
            crossings_stamp = {
                "title": "Polestar crossings (data/crossings.json)",
                "url": "https://github.com/fitzforge/polestar/blob/"
                       "next/data/crossings.json",
                "repo": "fitzforge/polestar",
                "branch": "next",
                "commit": POLESTAR_CROSSINGS_COMMIT,
                "fetched": "2026-12-09",
                "sha256": hashlib.sha256(crossings_bytes).hexdigest(),
                "underlying": "Carbonite ZoneConnections (GPL-3.0), "
                              "Polestar navigation grid, Polestar "
                              "player recordings",
                "crossings": len(crossings_doc.get("crossings") or []),
                "adopted_pairs": [list(pair) for pair in sorted(
                    POLESTAR_CROSSINGS_ADOPTED_PAIRS)],
                "held_crossings": [
                    {"id": cid, "reason": reason}
                    for cid, reason in sorted(
                        POLESTAR_CROSSINGS_HELD.items())],
            }
        # Fix pass 9 Wave A (F07 data half): the same MapID 0/1
        # rects the border derivation consumed also carry each
        # zone's world dimensions; export them so the compiler can
        # ship per-zone spans from forever_world.json alone.
        zone_dimensions = zone_dimensions_from_rects(data.zone_rects())
        # The canonical inputs have a pinned build. Candidate exports
        # must carry their own provenance. Plain filenames are unknown.
        wago_stamp = dict(WAGO_STAMP, game_build=data.game_build)

    if flight_links_path:
        # Fix pass 9 Wave A (F06 data half): guide location names
        # ride on the travel node records as location_aliases, so
        # the compiler step reproduces them from the export alone.
        attach_location_aliases(travel_nodes, links_doc, area_names)

    # Innkeeper records (fix pass 11 Wave F), emitted as a first
    # class list alongside the travel nodes, the way flight
    # masters ride out as travel nodes. The compiler's build_inns
    # consumes the real spawn list (not only a first spawn pick):
    # it unions every listed spawn with the quest role sightings
    # and applies its most frequent spawn rule to the union, so
    # the full list is what build_inns needs and nothing about a
    # preferred spawn is decided here. The top level zone_id, x,
    # and y are the first_spawn style position (the NPC's own
    # zone field preferred) for readers that want one point.
    # Zone ids are normalized through subzone_to_parent here,
    # matching the quest giver and turn-in records, because
    # normalize_zone only exists from this point in the function.
    def first_class_records(raw_map, extra_keys=()):
        """Build export records from raw first class NPC maps
        (the innkeeper build below is the original of this
        shape): zone ids normalized through subzone_to_parent,
        the top level position a first spawn style pick (the
        NPC's own zone field preferred), the full spawn list and
        the identification signals riding along, plus any class
        specific extra keys the raw record carries."""
        records = []
        for nid in sorted(raw_map):
            raw_rec = raw_map[nid]
            spawns = [{
                "zone_id": normalize_zone(z) or z,
                "x": round(x, 2),
                "y": round(y, 2),
            } for z, x, y in raw_rec["spawns_raw"]]
            # First spawn pick, mirroring first_spawn: the NPC's
            # own zone field wins when it has a spawn there, else
            # the lowest sorted zone (spawns_raw is already
            # sorted).
            pos = None
            for cand in raw_rec["spawns_raw"]:
                if cand[0] == raw_rec["zone_field"]:
                    pos = cand
                    break
            if pos is None and raw_rec["spawns_raw"]:
                pos = raw_rec["spawns_raw"][0]
            if pos is not None:
                zone_id = normalize_zone(pos[0]) or pos[0]
                pos_x, pos_y = round(pos[1], 2), round(pos[2], 2)
            elif raw_rec["zone_field"] is not None:
                zone_id = normalize_zone(raw_rec["zone_field"]) \
                    or raw_rec["zone_field"]
                pos_x, pos_y = None, None
            else:
                zone_id, pos_x, pos_y = None, None, None
            record = {
                "npc_id": nid,
                "name": raw_rec["name"],
                "zone_id": zone_id,
                "x": pos_x,
                "y": pos_y,
                "spawns": spawns,
                "signals": list(raw_rec["signals"]),
            }
            # Fix pass 14: pet beast raw records carry the NPC's
            # minLevel and maxLevel (fields 4 and 5); no other
            # first class raw map sets these keys, so the other
            # lists are byte unchanged by this passthrough.
            for level_key in ("min_level", "max_level"):
                if level_key in raw_rec:
                    record[level_key] = raw_rec[level_key]
            # Fix pass 19: friendly_faction rides through this
            # same extra_keys mechanism for every first class
            # list (see the call sites below). The mechanism
            # drops None values, which is acceptable ONLY because
            # absence in the export then means exactly "source
            # NPC field 13 (friendlyToFaction) was nil", i.e.
            # hostile to both; the compiler maps absence to
            # "Hostile" on that basis.
            for key in extra_keys:
                if raw_rec.get(key) is not None:
                    record[key] = raw_rec[key]
            records.append(record)
        return records

    innkeeper_records = first_class_records(
        innkeepers, ("friendly_faction",))
    healer_records = first_class_records({
        nid: dict(identity, npc_id=nid, signals=["npc_flag", "name"])
        for nid, identity in npc_identity.items()
        if identity["flags"] & SPIRIT_HEALER_NPC_FLAG
        and identity["name"] == "Spirit Healer"
        and identity["friendly_faction"] in ("A", "H", "AH")
    }, ("friendly_faction",))

    # Fix pass 12 utility records, the same first class shape.
    # Repair NPCs and stable masters rest on their npcFlags bit
    # alone; class trainers add the subName class word; ammo
    # vendors rest on the item goods signal. The subName rides
    # on repair and stable records as provenance (it is the
    # NPC's stated function text), never as an identifier.
    repair_records = first_class_records(
        repair_npcs, ("subname", "friendly_faction"))
    stable_records = first_class_records(
        stable_masters, ("subname", "friendly_faction"))
    trainer_records = first_class_records(
        class_trainers, ("subname", "class", "friendly_faction"))
    ammo_records = first_class_records(
        ammo_vendors, ("projectile_item_ids", "friendly_faction"))
    print_utility_census_report(utility_census, {
        "repair": len(repair_records),
        "stable_masters": len(stable_records),
        "class_trainers": len(trainer_records),
        "ammo_vendors": len(ammo_records),
    })

    # Fix pass 14 pet beast records, the same first class shape.
    pet_records = first_class_records(
        pet_beasts, ("friendly_faction",))
    pet_absent = len(pet_beasts_wanted) - len(pet_records)
    print_pet_census_report(len(pet_beasts_wanted),
                            len(pet_records), pet_absent,
                            source_path=pet_beasts_path)

    print_objective_count_report(
        dict(f03_totals,
             name_replacement_chars=name_replacement_chars))
    print_taming_report(f02_totals)

    # Item source emission (Council Pass 5 step 4, Stage B). For
    # every item a shipped quest asks the player to collect (the
    # field 3 objective items, the only items the planner ever
    # looks up), record the source evidence the extract itself
    # proves: the quests that reward the item (item field 6) and
    # one representative drop point per zone, taken from the
    # recorded spawns of the item's NPC droppers (item field 2)
    # where the extract carries real coordinates. When the NPC
    # droppers prove no point, a gameobject dropper (item
    # field 3) that is a dedicated gathering node for the item
    # proves the point from its own spawns instead (the object
    # drop extension below; dedicated_node_for defines the
    # dedication test). A zone-only
    # spawn (the -1, -1 sentinel) is presence in a zone, not a
    # point, and emits nothing; an item with no proven source of
    # either kind gets no entry, so absence in this map means the
    # extract proves nothing for the item. The representative
    # point per zone is the smallest recorded point among the
    # item's droppers in that zone (spawn_points order), and
    # zones are normalized the way objective zones are.
    objective_item_ids = set()
    for raw_quest in quests_raw.values():
        obj_table = as_field_map(raw_quest.get(10))
        if isinstance(obj_table, dict):
            for entry in obj_table.get(3) or []:
                if isinstance(entry, (list, tuple)) and entry \
                        and isinstance(entry[0], int) \
                        and not isinstance(entry[0], bool):
                    objective_item_ids.add(entry[0])
    item_sources = {}
    source_stats = {"reward": 0, "points": 0, "point_total": 0}
    for iid in sorted(objective_item_ids):
        entry = {}
        rewards = sorted({r for r in item_rewards.get(iid) or []
                          if isinstance(r, int)
                          and not isinstance(r, bool)})
        if rewards:
            entry["reward_quests"] = rewards
            source_stats["reward"] += 1
        npc_droppers = (item_drops.get(iid) or ((), (), ()))[0]
        point_by_zone = {}

        for nid in npc_droppers:
            collect_item_drop_points(
                npc_spawns.get(nid), point_by_zone,
                normalize_zone_fn=normalize_zone,
                supported_zones=supported_zones)
        if not point_by_zone:
            # Dedicated gathering nodes (Stage B object-drop
            # extension, Nov 28, 2026): when the item's NPC
            # droppers prove no point at all, a gameobject
            # dropper (item field 3) that is a dedicated node
            # for the item (dedicated_node_for: the object is
            # named for what it yields) proves the point the
            # same way, from its own recorded spawns. Items
            # whose NPC droppers prove any point keep the
            # Stage B answer unchanged. Item-container drops
            # (item field 4) are never consulted.
            object_droppers = (item_drops.get(iid)
                               or ((), (), ()))[1]
            for oid in object_droppers:
                if dedicated_node_for(item_names.get(iid),
                                      obj_names.get(oid)):
                    collect_item_drop_points(
                        obj_spawns.get(oid), point_by_zone,
                        normalize_zone_fn=normalize_zone,
                        supported_zones=supported_zones)
        if point_by_zone:
            entry["drop_points"] = [point_by_zone[z]
                                    for z in sorted(point_by_zone)]
            source_stats["points"] += 1
            source_stats["point_total"] += len(point_by_zone)
        if entry:
            item_sources[str(iid)] = entry
    print("Item sources: %d items emitted (%d with reward quests, "
          "%d with drop points, %d points total)."
          % (len(item_sources), source_stats["reward"],
             source_stats["points"], source_stats["point_total"]))
    combat_inputs(quest_records, combat_levels, item_drops, item_rewards,
                  combat_drop_rates(support_dir))
    camp_inputs(quest_records, npc_identity, zone_dimensions, supported_zones)
    doc = {
        "source_version": source_version,
        "ingest_warnings": ingest_warnings,
        "objective_counts": f03_totals,
        "quests": quest_records,
        "dungeons": dungeon_list,
        "travel_nodes": travel_nodes,
        "travel_edges": travel_edges,
        "innkeepers": innkeeper_records,
        "spirit_healers": healer_records,
        "repair_npcs": repair_records,
        "stable_masters": stable_records,
        "class_trainers": trainer_records,
        "ammo_vendors": ammo_records,
        "pet_beasts": pet_records,
        "item_sources": item_sources,
        "zone_to_uimap": {str(k): v for k, v in sorted(area_to_uimap.items())},
        "subzone_to_parent": {str(k): v for k, v in sorted(subzone_to_parent.items())},
        "uimap_to_area": {str(k): v for k, v in sorted(uimap_to_area.items())},
        "area_names": {str(k): v for k, v in sorted(area_names.items())},
    }
    if zone_dimensions is not None:
        doc["zone_dimensions"] = {
            str(k): v for k, v in sorted(zone_dimensions.items())}
    if flight_links_stamp is not None:
        doc["flight_links"] = flight_links_stamp
    if wago_stamp is not None:
        doc["wago"] = wago_stamp
    if crossings_stamp is not None:
        doc["polestar_crossings"] = crossings_stamp
    os.makedirs(os.path.dirname(os.path.abspath(out_json_path)), exist_ok=True)
    with open(out_json_path, "w", encoding="utf-8", newline="\n") as handle:
        json.dump(doc, handle, separators=(",", ":"))
    if ingest_warnings:
        print("Ingest warnings: %d dangling prerequisite reference(s) "
              "itemized in the export document (ingest_warnings)."
              % len(ingest_warnings))
    return len(quest_records), len(dungeon_list), len(travel_nodes), len(travel_edges)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--questiedb", default=DEFAULT_QUESTIEDB_DIR)
    parser.add_argument("--out", default="tools/fixtures/forever_world.json")
    parser.add_argument(
        "--flight-links", default=None,
        help="Path to a transcribed flight links JSON document; without "
             "it the graph uses paid DB2 paths when available.")
    parser.add_argument(
        "--wago-dir", default=None,
        help="Directory holding the four wago.tools DB2 CSV "
             "exports; when given together with --flight-links, "
             "flight edges are priced from TaxiPath durations, "
             "corroborated zone border edges are emitted, and the "
             "wago stamp block is written into the export.")
    parser.add_argument(
        "--pet-beasts", default=None,
        help="Path to the pet_beasts.csv wanted list for the fix "
             "pass 14 pet beast emission (default: pet_beasts.csv "
             "beside the --out file when present; pass an empty "
             "value to disable the emission).")
    parser.add_argument(
        "--polestar-crossings", default=None,
        help="Path to the pinned Polestar crossings JSON document "
             "(default: tools/inputs/polestar_crossings.json "
             "beside this script when present; pass an empty "
             "value to disable). Consumed only together with "
             "--wago-dir: crossings cross-validate the shipped "
             "border pairs and gap fill the adopted unshipped "
             "pairs under the same corroboration gate.")
    args = parser.parse_args()
    pet_beasts_path = args.pet_beasts
    if pet_beasts_path is None:
        candidate = os.path.join(
            os.path.dirname(os.path.abspath(args.out)),
            "pet_beasts.csv")
        if os.path.isfile(candidate):
            pet_beasts_path = candidate
        else:
            # Fix pass 18, B1: pet emission used to zero silently
            # (exit 0) when the beside file was absent.
            print("WARNING: pet_beasts.csv not found beside the "
                  "output file (looked for %s); pet beast emission "
                  "will be EMPTY for this ingest." % candidate)
    if pet_beasts_path == "":
        pet_beasts_path = None
    q, d, n, e = export_questiedb(args.questiedb, args.out,
                                  flight_links_path=args.flight_links,
                                  wago_dir=args.wago_dir,
                                  pet_beasts_path=pet_beasts_path,
                                  polestar_crossings_path=args.polestar_crossings)
    print(f"Exported QuestieDB Forever: {q} quests, {d} dungeons, {n} travel nodes, {e} travel edges -> {args.out}")


if __name__ == "__main__":
    main()
