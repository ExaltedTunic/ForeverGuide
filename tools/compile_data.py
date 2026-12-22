#!/usr/bin/env python3
"""Offline data compiler for the WoW Forever addon, Milestone 1.3.

Reads synthetic quest records in the plan Section 2.3 shape (fixture input
mode), validates them per plan Section 2.5, computes derived values per
plan Section 2.6, applies user-authored RouteHints, and emits versioned
Lua tables to Addon/Data plus a human-readable validation report.

Pipeline (plan Section 2.4, Steps 1 to 8): ingest and pin, normalize,
build the graph, validate, compute derived values, apply RouteHints,
emit, report.

Input format note: the compiler reads one JSON document in the plan
Section 2.3 shape. Two producers feed it: synthetic fixtures (the
Milestone 1 test path) and tools/questiedb_ingest.py, which exports a
live QuestieDB Forever build into the same shape. An optional Phase 3
Capture patch (--capture, produced by tools/ingest_capture.py) is
applied before derived values are computed. The input shape is fixed
by plan Section 2.3; the compiler does not redefine it. A record that
disagrees with the model is a hard error. The compile report states
which input mode a given build used; see Compiler.report.

Determinism (Resolution R-A): every key is sorted before emitting Lua.
No wall-clock timestamp appears in any generated Lua file except the one
build-metadata field in Data/Manifest.lua, which the byte comparison
excludes. Two clean builds on identical inputs produce byte-identical
files, including identical data versions.

Standard library only. No RestedXP or Zygor data is read, ever.
"""

import argparse
import csv
import hashlib
import heapq
import json
import math
import os
import sys
from datetime import datetime, timezone
from urllib.parse import urlparse

COMPILER_VERSION = "1.0.0"
# Base of the data version. The build suffix is derived from the
# shipped data content (see Compiler.compute_data_version), per plan
# Section 2.4 Step 7 and Resolution R-A. The contract, decided in
# fix pass 51: the version means "the shipped data content changed".
# The payload hashes parsed and derived table content, never the
# emitted file bytes, so a formatting-only emission change keeps
# the version; the Manifest is built after the version is computed
# and stays outside the payload by construction. A wall-clock
# rebuild on identical inputs keeps the same version.
DATA_VERSION_BASE = "0.1.0"
BAND_MAX_LEVEL = 10
BAND_LABEL = "1-10"
XP_DECAY_STATUS = "VERIFIED"
# Verified Forever XP decay table, Questie QuestieXP.lua getAdjustedXP
# (cmangos formula), see docs/phase0/questiedb-audit.md section 4.
# mult = clamp(mult_slope * (questLevel - charLevel) + mult_intercept,
# mult_min, mult_max); xp = baseXP * mult / 10; then the rounding
# buckets: xp at or below max_xp rounds to step, offset upward first.
XP_DECAY_TABLE = {
    "mult_slope": 2,
    "mult_intercept": 20,
    "mult_min": 1,
    "mult_max": 10,
    "rounding_buckets": [
        {"max_xp": 100, "step": 5, "offset": 2},
        {"max_xp": 500, "step": 10, "offset": 5},
        {"max_xp": 1000, "step": 25, "offset": 12},
        {"step": 50, "offset": 25},
    ],
    "source": "Questie QuestieXP.lua getAdjustedXP, cmangos formula",
}

# Bridge value discount schedule, plan Section 2.6 Step 4 (O-16, Jimmi 0.6).
# Fixtures (band 1-10) keep 3 hops; live 1-60 builds extend lookahead to 6
# hops along the same geometric 0.6^k schedule so long multi-step storylines
# surface their downstream payoff cleanly.
BRIDGE_DISCOUNTS = (0.6, 0.36, 0.216)
BRIDGE_MAX_HOPS = 3
LIVE_BRIDGE_DISCOUNTS = (0.6, 0.36, 0.216, 0.1296, 0.07776, 0.046656)
LIVE_BRIDGE_MAX_HOPS = 6

# Independent overworld value floor for live 1-60 builds: a non-dungeon quest
# at or above this level and base XP carries standalone leveling value even
# when its downstream chain eventually enters a dungeon.
OVERWORLD_VALUABLE_MIN_XP = 600
OVERWORLD_VALUABLE_MIN_LEVEL = 12

# Objective time estimates, plan Section 2.6 Step 3 (Jimmi starting
# values). These are estimates, not measured values, and are marked as
# such in the emitted data. Capture calibration replaces them in Phase 3.
KILL_SECONDS_PER_UNIT = 20
COLLECT_SECONDS_PER_UNIT = 12
INTERACT_SECONDS_PER_UNIT = 10
OBJECTIVE_SECONDS_CAP = 600
TURNIN_SECONDS = 15

# Travel model v1 constants, plan Section 2.7. Starting estimates,
# marked UNVERIFIED in the manifest until Capture calibration.
GROUND_SPEED_YPS = 7
GROUND_FACTOR_OPEN = 1.3
GROUND_FACTOR_DENSE = 1.6
GROUND_FACTOR_INDOOR = 2.0
FLIGHT_BASE_SECONDS = 60
FLIGHT_SECONDS_PER_1000_YARDS = 30
# Shared flight pricing model, wago_geometry_v1.
# One definition for the compiler and the runtime router:
# Addon/Core/TravelRouter.lua flightCost implements exactly this
# rule and Data/Tuning.lua documents it. A flight edge with a
# recorded cost_seconds costs that; the live ingest bakes that cost
# into flight edges from wago TaxiPath geometry (the TaxiPath
# spline length at 32 yards per second, the vmangos
# PLAYER_FLIGHT_SPEED). Any other flight edge costs
# FLIGHT_BASE_SECONDS flat per leg: the flat value survives only as
# the fallback for edges with no recorded cost, which the fixture
# data and any unmatched edge still need. Zone-local percentage
# coordinates are never subtracted across zones (they are not
# comparable; the old formula priced every flight in a narrow 60
# to 102 second band regardless of the real route). The within-zone
# ground walks to and from the flight masters are priced separately
# (dock walks here, ground graph edges in the router). Durations
# are geometry-derived and pending Capture calibration.
# FLIGHT_SECONDS_PER_1000_YARDS is not read by this model.
FLIGHT_PRICING_MODEL = "wago_geometry_v1"

# Objective required counts (fix pass 7 Wave E, data-ingest F1;
# corrected fix pass 18, F-D1): F03 parses required counts from
# objective prose where it can match them; only unmatched
# objectives keep the floor count of 1. The manifest and the
# compile report must say so honestly: compiled
# completion_seconds is a floor for quests whose objectives did
# not match, not an estimate of the full count.
OBJECTIVE_COUNTS_NOTE = (
    "Objective required counts are parsed from objective prose "
    "where the ingest matched them (live source stamp: 2170 "
    "objectives assigned a count above 1, max 200; 3 ambiguous; "
    "19 suspicious) and 6002 objectives ship at count 1. The 313 "
    "unmatched objectives keep the floor count of 1, so compiled "
    "completion_seconds stays a floor for those quests, not a "
    "full estimate.")

# Travel node faction normalization, shared with the ingest
# (tools/questiedb_ingest.py normalize_travel_faction): QuestieDB
# short codes and long forms both land on the quest record forms.
TRAVEL_FACTION_MAP = {
    "A": "Alliance", "Alliance": "Alliance",
    "H": "Horde", "Horde": "Horde",
    "AH": "Both", "Both": "Both",
}

# Kind inference for travel nodes whose source carries no kind
# (the shipped ingest output before Wave C, and the hand-authored
# static nodes): the node_id prefixes are the ingest's own naming.
TRAVEL_KIND_PREFIXES = (
    ("fm_", "flight"),
    ("flight_", "flight"),
    ("boat_", "boat"),
    ("zep_", "zeppelin"),
    ("zeppelin_", "zeppelin"),
    ("tram_", "portal"),
    ("portal_", "portal"),
    ("border_", "zone_border"),
)


# Edge kinds the runtime router prices (TravelRouter
# directEdgeCost and edgeTitle): anything else compiles into a
# graph the router cannot price as intended (fix pass 42, A5).
TRAVEL_EDGE_KINDS = ("flight", "boat", "zeppelin", "portal",
                     "zone_border")

# Transit kinds whose edges are expected to come in pairs. A
# missing reverse edge is a routing fact worth surfacing as a
# compile warning, not an error: the runtime graph is directed
# as shipped. Directional cost asymmetry on a paired edge is
# legitimate TaxiPath geometry and never warns (fix pass 42, A5).
ONE_WAY_WARN_KINDS = ("flight", "boat", "zeppelin", "portal")


def _is_number(value):
    return isinstance(value, (int, float)) \
        and not isinstance(value, bool)


def _valid_coord_pair(x, y):
    """A shipped map coordinate pair is real only when both halves
    are present and inside [0, 100]. The QuestieDB -1 sentinel and
    any other out-of-range value mean the spawn is unknown."""
    return x is not None and y is not None and 0 <= x <= 100 \
        and 0 <= y <= 100


# Faction capital area ids in the source data. At a capital inn
# GetBindLocation returns the city (zone) name itself, so an
# innkeeper spawn in one of these zones keys the inn table under
# the zone's area name. Everywhere else the bind name is a town
# (subzone) name, which the world export does not carry as text;
# those inns key only through a named place the export does carry
# (a travel node's location alias) near the spawn.
CAPITAL_ZONE_IDS = (1497, 1519, 1537, 1637, 1638, 1657)

# Map units (the 0-100 zone coordinate scale) within which a
# travel node's location alias names the place an innkeeper
# spawn belongs to.
INN_ALIAS_RADIUS = 8.0


def normalize_travel_faction(raw):
    """Normalize a travel node faction value, or None when absent
    or unrecognized (an unrecognized value is no restriction)."""
    if raw is None:
        return None
    return TRAVEL_FACTION_MAP.get(str(raw))


# Fix pass 19: NPC friendlyToFaction mapping (the export's
# friendly_faction, from NPC field 13 in the source: "A", "H",
# "AH", or absent when the source field was nil). This is NOT
# the travel faction vocabulary: "AH" ships as "Neutral" here,
# never "Both", and absence ships as "Hostile", because absence
# in the export means exactly that the source field was nil,
# which the source meta defines as hostile to both. The runtime
# filter passes an entry whose faction is absent (older data),
# "Neutral", or the player's own faction; "Hostile" never
# passes.
FRIENDLY_FACTION_MAP = {
    "A": "Alliance",
    "H": "Horde",
    "AH": "Neutral",
}


def map_friendly_faction(raw):
    """Map an export friendly_faction value to the shipped
    faction word: A -> Alliance, H -> Horde, AH -> Neutral, and
    anything else (including absence) -> Hostile."""
    return FRIENDLY_FACTION_MAP.get(raw, "Hostile")


def flight_links_stamp(raw):
    """Human readable provenance stamp for the ingest flight links
    block, or None when the block is absent or carries no usable
    source. The stamp is "<short source label>, live build
    <game_build>": the short label is the guide URL host plus
    "flight guide" (for example "wowforever.be flight guide"),
    falling back to the guide title when no URL is present. A block
    with no game_build stamps the label alone."""
    if not isinstance(raw, dict):
        return None
    label = None
    url = raw.get("url")
    if isinstance(url, str) and url:
        host = urlparse(url if "://" in url else "//" + url).hostname
        if host:
            label = "%s flight guide" % host
    if label is None:
        title = raw.get("title")
        if isinstance(title, str) and title.strip():
            label = title.strip()
    if label is None:
        return None
    game_build = raw.get("game_build")
    if isinstance(game_build, str) and game_build.strip():
        return "%s, live build %s" % (label, game_build.strip())
    return label


def wago_stamp(raw):
    """Human readable provenance stamp for the ingest wago block,
    or None when the block is absent or carries no usable source.
    The stamp is "<source>, build <game_build>" (for example
    "wago.tools DB2 exports, build 1.60.1.71037"). A block with no
    game_build stamps the source alone."""
    if not isinstance(raw, dict):
        return None
    source = raw.get("source")
    if not isinstance(source, str) or not source.strip():
        return None
    game_build = raw.get("game_build")
    if isinstance(game_build, str) and game_build.strip():
        return "%s, build %s" % (source.strip(), game_build.strip())
    if isinstance(game_build, (int, float)) and not isinstance(
            game_build, bool):
        return "%s, build %s" % (source.strip(), game_build)
    return source.strip()


def wago_taxi_speed(raw):
    """Taxi speed in yards per second from the ingest wago block,
    or None when the block is absent or carries no numeric speed."""
    if not isinstance(raw, dict):
        return None
    speed = raw.get("taxi_speed_yards_per_second")
    if isinstance(speed, bool) or not isinstance(speed, (int, float)):
        return None
    return speed


# ---------------------------------------------------------------------------
# XP corrections: the warcraftdb cross-check (2026-11-23).
#
# The cross-check pulled every quest's XP from
# forever.warcraftdb.com (per-quest node API, data.rewards.xp) and
# compared it against the shipped QuestieDB Forever 1.1.4 values.
# Verdict: no global multiplier discrepancy and no dungeon
# multiplier; below shipped quest level 60 the two sources agree
# almost exactly (91.7 percent exact, near-misses a 0.95 to 1.05
# rounding band). Two defects stood out:
#
#   1. Quests whose shipped quest_level is 60 match exactly only
#      31.6 percent of the time, with shipped XP running 5 to 9
#      times the hosted value. The shipped values are the formula
#      level-table numbers (the 9,950 ceiling repeated across
#      unrelated quests: breadcrumbs, talk quests, event turn-ins)
#      where the hosted data carries authored rewards (75, 180,
#      725, 925). This is the class behind the fix pass 9 "8796
#      hijack": the planner chased 9,950 XP the hosted data says
#      is 75.
#   2. 1,273 of the 5,991 matched quests ship with no XP value
#      at all, so the planner prices them blind.
#
# The compiler therefore applies two rules, and only two, from
# the versioned source pull in tools/inputs/warcraftdb_xp.csv:
#
#   Rule 1 (level-60 class): shipped quest_level 60, shipped XP
#   present, hosted/shipped ratio outside the 0.95 to 1.05 band:
#   adopt the hosted XP.
#   Rule 2 (missing fill): the shipped record carries no XP
#   value (null, or 0, which normalization already treats as
#   unknown per data-ingest F12) and the source carries one:
#   adopt the hosted XP, at any level.
#
# Everything else stays exactly as shipped: the near-miss band,
# every under-60 mismatch (including the two dungeon quests
# where hosted runs about twice shipped, 7488 and 4363, which
# are recorded observations, not corrections), and the hosted
# quests absent from the shipped data (no quests are added).
# ---------------------------------------------------------------------------

XP_UNCHANGED = object()


def xp_correction_decision(quest_level, shipped_xp, hosted_xp):
    """One quest's XP correction decision.

    Returns the XP value to adopt, or XP_UNCHANGED to keep the
    shipped record exactly as it is. quest_level is the record's
    level field, which is what quest_lua ships as quest_level.
    The band test is exact integer arithmetic (hosted/shipped
    outside 0.95 to 1.05), never floats.
    """
    if hosted_xp is None:
        return XP_UNCHANGED
    if shipped_xp is not None and shipped_xp == hosted_xp:
        # Already carrying the hosted value: nothing to correct
        # or fill. This is also what makes reapplying the
        # corrections a no-op, including for records a first pass
        # set to the hosted zero.
        return XP_UNCHANGED
    if isinstance(shipped_xp, int) and not isinstance(
            shipped_xp, bool) and shipped_xp > 0:
        if quest_level == 60 and (
                hosted_xp * 100 < shipped_xp * 95
                or hosted_xp * 100 > shipped_xp * 105):
            return hosted_xp
        return XP_UNCHANGED
    # No shipped value: fill from the hosted value at any level.
    return hosted_xp


def load_xp_corrections(path):
    """Load a warcraftdb XP source pull (CSV).

    Leading comment lines (starting with #) are provenance: each
    "key: value" line lands in the returned header dict, and the
    compiler stamps source and pulled into the manifest. The CSV
    body needs at least the id and xp columns. Returns
    (corrections, header) with corrections mapping quest id to
    hosted XP. Raises ValueError on a malformed row or a
    duplicate quest id.
    """
    corrections = {}
    header = {}
    with open(path, encoding="utf-8") as handle:
        lines = handle.readlines()
    body = []
    for line in lines:
        if line.startswith("#"):
            text = line[1:].strip()
            if ":" in text:
                key, value = text.split(":", 1)
                header[key.strip()] = value.strip()
            continue
        body.append(line)
    for row in csv.DictReader(body):
        raw_id = (row.get("id") or "").strip()
        raw_xp = (row.get("xp") or "").strip()
        if not raw_id:
            continue
        try:
            qid = int(raw_id)
            xp = int(raw_xp)
        except ValueError:
            raise ValueError(
                "xp corrections row is not integer id/xp: %r" % (row,))
        if xp < 0:
            raise ValueError(
                "xp corrections row has negative xp: %r" % (row,))
        if qid in corrections:
            raise ValueError(
                "xp corrections quest id %d appears twice" % qid)
        corrections[qid] = xp
    return corrections, header


def _pet_csv_body(path):
    """Read a pet scrape CSV the way load_xp_corrections reads
    its CSV: leading comment lines (starting with #) are
    provenance and land in the returned header dict; the rest is
    the CSV body. Returns (rows, header) with rows the DictReader
    row dicts."""
    header = {}
    with open(path, encoding="utf-8") as handle:
        lines = handle.readlines()
    body = []
    for line in lines:
        if line.startswith("#"):
            text = line[1:].strip()
            if ":" in text:
                key, value = text.split(":", 1)
                header[key.strip()] = value.strip()
            continue
        body.append(line)
    return list(csv.DictReader(body)), header


def _pet_id_list(raw, row, label):
    out = []
    for part in (raw or "").split(";"):
        part = part.strip()
        if not part:
            continue
        try:
            out.append(int(part))
        except ValueError:
            raise ValueError(
                "%s row has a non-integer id %r: %r" % (label, part, row))
    return out


def _pet_name_list(raw):
    return sorted({part.strip() for part in (raw or "").split(";")
                   if part.strip()})


def load_pet_skills(path):
    """Load pet_skills.csv (fix pass 14): one row per tame-taught
    (skill, rank) pair. Returns (rows, header) with each row a
    dict: skill, rank, pet_level, tp_cost, teacher_ids (list of
    ints, ascending), learnable_families (sorted list), sources.
    Raises ValueError on a malformed row or a duplicate pair."""
    raw_rows, header = _pet_csv_body(path)
    rows = []
    seen = set()
    for row in raw_rows:
        skill = (row.get("skill") or "").strip()
        if not skill:
            continue
        try:
            rank = int((row.get("rank") or "").strip())
            pet_level = int((row.get("pet_level") or "").strip())
            tp_cost = int((row.get("tp_cost") or "").strip())
        except ValueError:
            raise ValueError(
                "pet_skills row is not integer rank/level/cost: %r"
                % (row,))
        if (skill, rank) in seen:
            raise ValueError(
                "pet_skills pair %s rank %d appears twice"
                % (skill, rank))
        seen.add((skill, rank))
        rows.append({
            "skill": skill,
            "rank": rank,
            "pet_level": pet_level,
            "tp_cost": tp_cost,
            "teacher_ids": sorted(_pet_id_list(
                row.get("teacher_ids"), row, "pet_skills")),
            "learnable_families": _pet_name_list(
                row.get("learnable_families")),
            "sources": (row.get("sources") or "").strip(),
        })
    return rows, header


def load_pet_families(path):
    """Load pet_families.csv (fix pass 14): one row per pet
    family. Returns (families, header) with families mapping the
    family name to damage, health, and armor multipliers
    (numbers), diet (list, CSV order), and signature (string,
    empty when the family has none). Raises ValueError on a
    malformed row or a duplicate family."""
    raw_rows, header = _pet_csv_body(path)
    families = {}
    for row in raw_rows:
        name = (row.get("family") or "").strip()
        if not name:
            continue
        if name in families:
            raise ValueError("pet_families family %s appears twice"
                             % name)
        try:
            damage = float((row.get("damage") or "").strip())
            health = float((row.get("health") or "").strip())
            armor = float((row.get("armor") or "").strip())
        except ValueError:
            raise ValueError(
                "pet_families row is not numeric: %r" % (row,))
        families[name] = {
            "damage": damage,
            "health": health,
            "armor": armor,
            "diet": [part.strip() for part in
                     (row.get("diet") or "").split(";") if part.strip()],
            "signature": (row.get("signature_ability") or "").strip(),
        }
    return families, header


def load_pet_beasts_csv(path):
    """Load pet_beasts.csv (fix pass 14): one row per beast that
    teaches at least one tame-taught rank. Returns (beasts,
    header) with beasts mapping NPC id to family_petopia,
    family_warcraftdb (empty string when the cross-check has
    none), attack_speed (number, or None when no source lists
    one), and provenance. Raises ValueError on a malformed row
    or a duplicate NPC id."""
    raw_rows, header = _pet_csv_body(path)
    beasts = {}
    for row in raw_rows:
        raw_id = (row.get("npc_id") or "").strip()
        if not raw_id:
            continue
        try:
            nid = int(raw_id)
        except ValueError:
            raise ValueError(
                "pet_beasts row is not an integer npc_id: %r" % (row,))
        if nid in beasts:
            raise ValueError("pet_beasts npc id %d appears twice" % nid)
        raw_speed = (row.get("attack_speed") or "").strip()
        speed = None
        if raw_speed:
            try:
                speed = float(raw_speed)
            except ValueError:
                raise ValueError(
                    "pet_beasts row has a non-numeric attack_speed: "
                    "%r" % (row,))
        beasts[nid] = {
            "family_petopia": (row.get("family_petopia") or "").strip(),
            "family_warcraftdb": (row.get("family_warcraftdb")
                                  or "").strip(),
            "attack_speed": speed,
            "provenance": (row.get("provenance") or "").strip(),
        }
    return beasts, header


def apply_xp_corrections_to_document(document, corrections):
    """Apply the XP correction rules to a raw input document.

    Mutates the xp field of the document's quest records in
    place and returns the application stats: corrected (rule 1),
    filled (rule 2 with a positive hosted value), filled_zero
    (rule 2 with hosted 0, which normalization treats as unknown
    exactly like the null it replaces, so the fill is recorded
    provenance rather than a value change). Applying the same
    corrections a second time changes nothing and reports zero
    actions: every record the first pass touched then carries
    the hosted value, and a record already carrying the hosted
    value is neither a correction nor a fill.
    """
    stats = {"corrected": 0, "filled": 0, "filled_zero": 0,
             "value_changes": 0, "deletions": 0}
    quests = document.get("quests")
    if not isinstance(quests, list):
        return stats
    for raw in quests:
        if not isinstance(raw, dict):
            continue
        qid = raw.get("quest_id")
        if isinstance(qid, bool) or not isinstance(qid, int):
            continue
        if qid not in corrections:
            continue
        shipped = raw.get("xp")
        decision = xp_correction_decision(
            raw.get("level"), shipped, corrections[qid])
        if decision is XP_UNCHANGED:
            continue
        raw["xp"] = decision
        if isinstance(shipped, int) and not isinstance(
                shipped, bool) and shipped > 0:
            stats["corrected"] += 1
            if decision == 0:
                # Adopting the hosted zero deletes the shipped
                # value: normalization treats 0 as unknown, so
                # the quest ships with no XP value at all.
                stats["deletions"] += 1
            else:
                stats["value_changes"] += 1
        elif decision == 0:
            # No-op by definition: 0 normalizes to unknown exactly
            # like the missing value it replaces (fix pass 18,
            # F-D4: never counted as a real change).
            stats["filled_zero"] += 1
        else:
            stats["filled"] += 1
            stats["value_changes"] += 1
    return stats


def apply_quest_corrections_to_document(document, corrections):
    """Apply quest and objective metadata corrections before normalization."""
    quests = document.get("quests")
    if not isinstance(quests, list):
        return
    by_id = {raw["quest_id"]: raw for raw in quests
             if isinstance(raw, dict) and type(raw.get("quest_id")) is int}

    if isinstance(corrections, dict):
        patches = corrections.get("quest_patches") or {}
        removed_from_dungeon = set()
        for qid_raw, patch in patches.items():
            try:
                qid = int(qid_raw)
            except (TypeError, ValueError):
                continue
            raw = by_id.get(qid)
            if raw is None or not isinstance(patch, dict):
                continue
            for field, value in patch.items():
                if field in ("reason", "objective_patches"):
                    continue
                if field == "dungeon_id" and value is None \
                        and raw.get("dungeon_id") is not None:
                    removed_from_dungeon.add(qid)
                raw[field] = value
            obj_patches = patch.get("objective_patches")
            if isinstance(obj_patches, dict):
                for obj in raw.get("objectives") or []:
                    if isinstance(obj, dict):
                        oid = obj.get("objective_id")
                        if oid in obj_patches \
                                and isinstance(obj_patches[oid], dict):
                            for ofield, ovalue in obj_patches[oid].items():
                                obj[ofield] = ovalue
        if removed_from_dungeon:
            for dng in document.get("dungeons") or []:
                if isinstance(dng, dict) \
                        and isinstance(dng.get("quest_ids"), list):
                    dng["quest_ids"] = [
                        q for q in dng["quest_ids"]
                        if q not in removed_from_dungeon
                    ]


def infer_travel_kind(node_id, raw_kind):
    """The node's kind: the source kind when present, else inferred
    from the node_id prefix, else None."""
    if raw_kind:
        return raw_kind
    if isinstance(node_id, str):
        for prefix, kind in TRAVEL_KIND_PREFIXES:
            if node_id.startswith(prefix):
                return kind
    return None
BOAT_DEFAULT_SECONDS = 120
ZONE_BORDER_PENALTY_SECONDS = 30
HEARTH_SAVE_THRESHOLD_SECONDS = 120
# Fixed dungeon entry cost, plan 2.7. Mirrors Tuning.lua
# dungeonEntrySeconds; the reference estimate assumes reachability.
DUNGEON_ENTRY_SECONDS = 120

# Cluster radius in v1, plan Section 2.6 Step 5. One conversion, shared
# with the planner (Data/Tuning.lua clusterRadiusYards divided by
# mapUnitYards): 100 yards divided by 10 yards per map unit is 10 map
# units. The compiler compares map units, so the radius is written as
# yards divided by yards per unit, never as a bare number.
MAP_UNIT_YARDS = 10
CLUSTER_RADIUS_YARDS = 100
CLUSTER_RADIUS = CLUSTER_RADIUS_YARDS / MAP_UNIT_YARDS
# Live micro-hub clustering bounds (fix pass 56): when zone_dimensions
# are present, clusters use true yard complete-linkage with a bounded
# spatial diameter and quest-level spread instead of single-linkage
# chaining across entire zones.
CLUSTER_MAX_DIAMETER_YARDS = 300
CLUSTER_MAX_LEVEL_SPREAD = 3


def load_wago_quest_xp(quest_xp_path, quest_v2_path):
    """Load optional Wago QuestXP.csv + QuestV2.csv DB2 exports and
    return {quest_id: xp} for filling missing quest XP rewards."""
    xp_by_level = {}
    with open(quest_xp_path, "r", encoding="utf-8-sig", newline="") as f:
        reader = csv.DictReader(f)
        for row in reader:
            try:
                lvl = int(row.get("ID") or row.get("Level") or 0)
            except (TypeError, ValueError):
                continue
            if lvl <= 0:
                continue
            diffs = {}
            for d in range(10):
                val = (row.get("Difficulty_%d" % d)
                       or row.get("Difficulty[%d]" % d))
                if val is not None and str(val).strip() != "":
                    try:
                        diffs[d] = int(float(val))
                    except ValueError:
                        pass
            if diffs:
                xp_by_level[lvl] = diffs
    out = {}
    with open(quest_v2_path, "r", encoding="utf-8-sig", newline="") as f:
        reader = csv.DictReader(f)
        for row in reader:
            try:
                qid = int(row.get("ID") or 0)
                lvl = int(row.get("QuestLevel") or row.get("Level") or 0)
                diff = int(row.get("RewardXPDifficulty")
                           or row.get("Difficulty") or 0)
            except (TypeError, ValueError):
                continue
            if qid > 0 and lvl in xp_by_level and diff in xp_by_level[lvl]:
                xp_val = xp_by_level[lvl][diff]
                if xp_val > 0:
                    out[qid] = xp_val
    return out

OBJECTIVE_KINDS = ("kill", "collect", "talk", "explore", "use", "escort",
                   "interact")
FACTIONS = ("Alliance", "Horde", "Both")


class CompileError(Exception):
    """Raised when the build must fail. Carries the error list."""

    def __init__(self, errors):
        super().__init__("compile failed with %d error(s)" % len(errors))
        self.errors = errors


# ---------------------------------------------------------------------------
# Reader interface. FixtureReader is the only reader in this wave. A
# QuestieDB reader plugs in later behind the same interface (read returns
# the plan Section 2.3 document: quests, travel nodes and edges,
# dungeons, exclusive groups, source version).
# ---------------------------------------------------------------------------

def read_normalized_bytes(path):
    """Read a text file with CRLF normalized to LF so source hashes and
    derived versions stay identical across Windows and POSIX checkouts."""
    with open(path, "rb") as handle:
        return handle.read().replace(b"\r\n", b"\n")


class FixtureReader:
    """Reads synthetic quest records from a JSON fixture file."""

    def read(self, path):
        raw_bytes = read_normalized_bytes(path)
        source_hash = hashlib.sha256(raw_bytes).hexdigest()
        try:
            document = json.loads(raw_bytes.decode("utf-8"))
        except (ValueError, UnicodeDecodeError) as exc:
            raise CompileError([("malformed_input",
                                 "input file %s is not valid JSON: %s"
                                 % (path, exc))])
        if isinstance(document, list):
            # Bare quest list, the M1.2 fixture shape
            # (tools/fixtures/quests.json). Wrap it as a document; the
            # per-quest source_version values pin the version below.
            document = {"quests": document}
        if not isinstance(document, dict):
            raise CompileError([("malformed_input",
                                 "input file %s must hold a JSON object "
                                 "or a JSON list of quest records"
                                 % path)])
        return document, source_hash


# ---------------------------------------------------------------------------
# Minimal YAML reader for RouteHints.yaml. The hints file holds a list of
# flat mappings with scalar values only, so a small purpose-built parser
# keeps this tool standard library only. It accepts a top-level list, or
# a mapping with a "hints" key holding the list.
# ---------------------------------------------------------------------------

def _yaml_scalar(text):
    text = text.strip()
    if len(text) >= 2 and text[0] == text[-1] and text[0] in ("'", '"'):
        quote = text[0]
        body = text[1:-1]
        if quote == "'":
            return body.replace("''", "'")
        return body.replace('\\"', '"').replace("\\\\", "\\")
    if text in ("null", "~", ""):
        return None
    if text == "true":
        return True
    if text == "false":
        return False
    try:
        return int(text)
    except ValueError:
        pass
    try:
        return float(text)
    except ValueError:
        pass
    return text


def _strip_yaml_comment(line):
    in_single = False
    in_double = False
    for index, char in enumerate(line):
        if char == "'" and not in_double:
            in_single = not in_single
        elif char == '"' and not in_single:
            in_double = not in_double
        elif char == "#" and not in_single and not in_double:
            if index == 0 or line[index - 1] in (" ", "\t"):
                return line[:index]
    return line


def parse_hints_yaml(text, path):
    """Parse the flat RouteHints YAML shape. Returns a list of dicts."""
    lines = []
    for number, raw in enumerate(text.splitlines(), 1):
        stripped = _strip_yaml_comment(raw).rstrip()
        if not stripped.strip():
            continue
        lines.append((number, stripped))
    if not lines:
        return []
    items = []
    current = None
    current_indent = None
    in_hints_list = False
    for number, line in lines:
        indent = len(line) - len(line.lstrip(" "))
        body = line.strip()
        if body == "hints:":
            in_hints_list = True
            continue
        if body.startswith("- ") or body == "-":
            if current is not None:
                items.append(current)
            current = {}
            current_indent = indent
            body = body[2:].strip()
            if not body:
                continue
        elif current is None:
            raise CompileError([("malformed_hints",
                                 "%s line %d: expected a list item"
                                 % (path, number))])
        elif indent <= current_indent and not in_hints_list:
            raise CompileError([("malformed_hints",
                                 "%s line %d: unexpected mapping entry"
                                 % (path, number))])
        if ":" not in body:
            raise CompileError([("malformed_hints",
                                 "%s line %d: expected key: value"
                                 % (path, number))])
        key, value = body.split(":", 1)
        key = key.strip()
        value = value.strip()
        if not key:
            raise CompileError([("malformed_hints",
                                 "%s line %d: empty key" % (path, number))])
        current[key] = _yaml_scalar(value)
    if current is not None:
        items.append(current)
    return items


def load_hints(path):
    """Read RouteHints.yaml. Returns (hints, sha256, version)."""
    raw_bytes = read_normalized_bytes(path)
    digest = hashlib.sha256(raw_bytes).hexdigest()
    text = raw_bytes.decode("utf-8")
    hints = parse_hints_yaml(text, path)
    version = "hints-" + digest[:12]
    return hints, digest, version


# ---------------------------------------------------------------------------
# Lua emission. Every key sorted, every value deterministic.
# ---------------------------------------------------------------------------

def _lua_sort_key(key):
    if isinstance(key, bool):
        return (2, str(key))
    if isinstance(key, (int, float)):
        return (0, key)
    return (1, str(key))


_ESCAPE_CACHE = {}


def lua_escape(text):
    cached = _ESCAPE_CACHE.get(text)
    if cached is not None and type(text) is str:
        return cached
    escaped = (text.replace("\\", "\\\\").replace('"', '\\"')
                   .replace("\n", "\\n").replace("\r", "\\r")
                   .replace("\t", "\\t"))
    if type(text) is str:
        _ESCAPE_CACHE[text] = escaped
    return escaped


def _sorted_lua_keys(value):
    """Keys in _lua_sort_key order. When every key is an exact str,
    or every key is an exact int (bools excluded), natural ordering
    is that same order (the sort key is (1, key) or (0, key)), so the
    key function is skipped; any other mix uses it."""
    kinds = {type(key) for key in value}
    if len(kinds) == 1 and (str in kinds or int in kinds):
        return sorted(value)
    return sorted(value, key=_lua_sort_key)


def lua_value(value, indent):
    kind = type(value)
    if kind is str:
        return '"%s"' % lua_escape(value)
    if kind is int:
        return str(value)
    if value is None:
        return "nil"
    if value is True:
        return "true"
    if value is False:
        return "false"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, float):
        if value == int(value) and abs(value) < 1e15:
            return str(value)
        return repr(value)
    if isinstance(value, str):
        return '"%s"' % lua_escape(value)
    if isinstance(value, list):
        if not value:
            return "{}"
        scalar = all(isinstance(item, (int, float, str, bool))
                     for item in value)
        pad = "  " * (indent + 1)
        if scalar:
            # Scalars render the same at every indent, so the parts
            # serve both the inline and the multiline layout.
            parts = [lua_value(item, indent) for item in value]
            if sum(len(p) for p in parts) <= 60:
                return "{ " + ", ".join(parts) + " }"
            inner = ",\n".join([pad + p for p in parts])
        else:
            inner = ",\n".join([pad + lua_value(item, indent + 1)
                                for item in value])
        return "{\n" + inner + ",\n" + ("  " * indent) + "}"
    if isinstance(value, dict):
        if not value:
            return "{}"
        pad = "  " * (indent + 1)
        lines = []
        for key in _sorted_lua_keys(value):
            if isinstance(key, int):
                rendered_key = "[%d]" % key
            else:
                rendered_key = '["%s"]' % lua_escape(str(key))
            lines.append("%s%s = %s" % (
                pad, rendered_key, lua_value(value[key], indent + 1)))
        return "{\n" + ",\n".join(lines) + ",\n" + ("  " * indent) + "}"
    raise TypeError("cannot emit Lua value of type %s" % type(value).__name__)


def lua_live_file(header_lines, table, slot_name=None, merge_chunk=False):
    lines = list(header_lines)
    lines.append("local _, FG = ...")
    lines.append("local payload = " + lua_value(table, 0))
    lines.append("if type(FG) == \"table\" then")
    lines.append("  FG.Data = FG.Data or {}")
    if merge_chunk and slot_name:
        lines.append("  FG.Data.%s = FG.Data.%s or {}" % (slot_name, slot_name))
        lines.append("  for k, v in pairs(payload) do")
        lines.append("    FG.Data.%s[k] = v" % slot_name)
        lines.append("  end")
    elif slot_name:
        lines.append("  FG.Data.%s = payload" % slot_name)
    lines.append("end")
    lines.append("return payload")
    lines.append("")
    return "\n".join(lines)


def lua_file(header_lines, table):
    lines = list(header_lines)
    lines.append("return " + lua_value(table, 0))
    lines.append("")
    return "\n".join(lines)


def file_header(source_version, source_hash, hints_version, data_version):
    return [
        "-- Generated by tools/compile_data.py, compiler version %s."
        % COMPILER_VERSION,
        "-- Source version: %s." % source_version,
        "-- Source hash: %s." % source_hash,
        "-- RouteHints version: %s." % hints_version,
        "-- Data version: %s." % data_version,
        "-- Do not hand-edit. Rebuild with: python3 tools/compile_data.py",
        "",
    ]


REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def stable_source_path(input_path):
    """Stable identifier for the input, independent of checkout location.
    A path inside the repo is stored relative to the repo root; a path
    outside it is stored by file name. The source hash carries identity;
    this field is only a human-readable identifier."""
    absolute = os.path.abspath(input_path)
    relative = os.path.relpath(absolute, REPO_ROOT)
    if relative != ".." and not relative.startswith(".." + os.sep):
        return relative.replace(os.sep, "/")
    return os.path.basename(absolute)


def round4(value):
    return round(float(value), 4)


# ---------------------------------------------------------------------------
# Compiler.
# ---------------------------------------------------------------------------

class Compiler:
    def __init__(self, document, source_hash, source_path, hints,
                 hints_hash, hints_version, band_label=BAND_LABEL,
                 live_chunks=0, capture_patch=None, capture_hash=None,
                 xp_corrections=None, xp_corrections_header=None,
                 xp_corrections_hash=None,
                 pet_skills=None, pet_families=None, pet_beasts=None,
                 pet_csv_hashes=None, missing_side_files=None,
                 quest_corrections=None):
        self.document = document
        self.source_hash = source_hash
        self.source_path = stable_source_path(source_path)
        self.hints = hints
        self.hints_hash = hints_hash
        self.hints_version = hints_version
        self.band_label = band_label
        self.band_max_level = 60 if band_label == "1-60" else BAND_MAX_LEVEL
        self.live_chunks = int(live_chunks or 0)
        self.capture_patch = capture_patch
        self.capture_hash = capture_hash
        self.xp_corrections = xp_corrections
        self.xp_corrections_header = xp_corrections_header or {}
        self.xp_corrections_hash = xp_corrections_hash
        self.xp_corrections_stats = None
        self.quest_corrections = quest_corrections
        self.pet_skills = pet_skills
        self.pet_families = pet_families
        self.pet_beasts_csv = pet_beasts
        self.pet_csv_hashes = pet_csv_hashes
        self.missing_side_files = list(missing_side_files or [])
        self.coercion_skips = {
            "area_names_non_integer_keys": 0,
            "capture_patch_malformed_quest_keys": 0,
        }
        self.pets_stats = None
        self.data_version = None
        self.bridge_chains_table = None
        self.bridge_chains_stats = None
        self.utility_stats = None
        self.errors = []
        self.warnings = []
        self.quests = {}
        self.source_version = None
        self.flight_links_stamp = None
        self.wago_stamp = None
        self.wago_taxi_speed = None
        self.dungeons = {}
        self.travel_nodes = {}
        self.travel_edges = []
        # Per-axis zone dimensions in yards, keyed by integer zone
        # id, from the export's zone_dimensions block (fix pass 9
        # Wave B, F07). Ground pricing converts each axis through
        # the zone's rect; a zone absent here falls back to
        # MAP_UNIT_YARDS per map point on both axes.
        self.zone_dimensions = {
            int(zone_id): dims
            for zone_id, dims in document.get("zone_dimensions",
                                              {}).items()
        }
        # Item source evidence (Council Pass 5 step 4, Stage B):
        # the ingest's per-item record of what the QuestieDB
        # extract proves about where a collect objective's item
        # comes from (quest rewards, dropper spawn points). Parsed
        # here into integer keys; build_item_sources emits it as
        # the ItemSources side table. An input without the block
        # (fixture worlds) compiles to an empty table.
        self.item_sources = {}
        raw_item_sources = document.get("item_sources") or {}
        if not isinstance(raw_item_sources, dict):
            self.error("malformed_input",
                       "item_sources must be an object keyed by "
                       "item id")
            raw_item_sources = {}
        for raw_id, raw_entry in raw_item_sources.items():
            try:
                iid = int(raw_id)
            except (TypeError, ValueError):
                iid = -1
            if iid < 1 or not isinstance(raw_entry, dict):
                self.error("malformed_input",
                           "item_sources key %r must be a positive "
                           "integer item id with an object entry"
                           % (raw_id,))
                continue
            entry = {}
            rewards = raw_entry.get("reward_quests")
            if rewards is not None:
                if not isinstance(rewards, list) or any(
                        isinstance(r, bool) or not isinstance(r, int)
                        or r < 1 for r in rewards):
                    self.error("malformed_input",
                               "item %d: reward_quests must be a "
                               "list of positive integer quest ids"
                               % iid)
                    continue
                if rewards:
                    entry["reward_quests"] = sorted(set(rewards))
            points = raw_entry.get("drop_points")
            if points is not None:
                if not isinstance(points, list):
                    self.error("malformed_input",
                               "item %d: drop_points must be a list"
                               % iid)
                    continue
                clean_points = []
                bad_point = False
                for point in points:
                    if not isinstance(point, dict) \
                            or not isinstance(point.get("zone_id"),
                                              int) \
                            or isinstance(point.get("zone_id"),
                                          bool) \
                            or not _valid_coord_pair(point.get("x"),
                                                     point.get("y")):
                        self.error("malformed_input",
                                   "item %d: each drop point needs "
                                   "an integer zone_id and a "
                                   "coordinate pair inside [0, 100]"
                                   % iid)
                        bad_point = True
                        break
                    clean_points.append({
                        "zone_id": point["zone_id"],
                        "x": round(float(point["x"]), 2),
                        "y": round(float(point["y"]), 2),
                    })
                if bad_point:
                    continue
                if clean_points:
                    entry["drop_points"] = sorted(
                        clean_points,
                        key=lambda p: (p["zone_id"], p["x"], p["y"]))
            if entry:
                self.item_sources[iid] = entry
        self.exclusive_groups = {}
        self.clusters = {}
        self.quest_cluster = {}
        self.overworld_valuable = set()
        self.applied_hints = []
        self.hint_conflicts = []
        self.excluded_ids = []
        self.unknown_ids = []
        self.retained_ids = []
        self.generated_at = datetime.now(timezone.utc).strftime(
            "%Y-%m-%dT%H:%M:%SZ")

    def error(self, code, message):
        self.errors.append((code, message))

    def warn(self, code, quest_id, message):
        self.warnings.append((code, quest_id, message))

    def fail_if_errors(self):
        if self.errors:
            raise CompileError(self.errors)

    # -- Step 1: ingest and pin -------------------------------------------
    def pin_source_version(self):
        doc = self.document
        top = doc.get("source_version")
        versions = set()
        quests = doc.get("quests")
        if isinstance(quests, list):
            for raw in quests:
                if isinstance(raw, dict) and raw.get("source_version"):
                    versions.add(raw["source_version"])
        if top is not None:
            if not isinstance(top, str) or not top:
                self.error("missing_source_version",
                           "top-level source_version must be a string")
            else:
                self.source_version = top
                if versions and versions != {top}:
                    self.error("source_version_mismatch",
                               "top-level source_version %r disagrees with "
                               "per-quest source_version values %s"
                               % (top, sorted(versions)))
        elif len(versions) == 1:
            self.source_version = versions.pop()
        elif len(versions) > 1:
            self.error("source_version_mismatch",
                       "per-quest source_version values disagree: %s"
                       % sorted(versions))
        else:
            self.error("missing_source_version",
                       "no source_version recorded in the input document")
        if not isinstance(quests, list):
            self.error("malformed_input",
                       "input document must hold a quests list")
        # Flight links provenance rides at document level alongside
        # source_version: the ingest stamps a flight_links block
        # only when its flight links builder ran, so an absent block
        # leaves the stamp None and the outputs exactly as before.
        self.flight_links_stamp = flight_links_stamp(
            doc.get("flight_links"))
        # Wago provenance rides at document level the same way: the
        # ingest stamps a wago block only when its wago geometry
        # builder ran, so an absent block leaves both stamps None
        # and the outputs exactly as before.
        self.wago_stamp = wago_stamp(doc.get("wago"))
        self.wago_taxi_speed = wago_taxi_speed(doc.get("wago"))
        self.fail_if_errors()

    # -- Step 2: normalize --------------------------------------------------
    def normalize(self):
        doc = self.document
        # Ingest warnings ride in the export document (fix pass 7
        # Wave E, data-ingest F8): dangling prerequisite references
        # the ingest filtered out are itemized here as compile
        # warnings, so they surface in the compile report instead of
        # vanishing between the two tools.
        for entry in doc.get("ingest_warnings") or []:
            if isinstance(entry, dict):
                self.warn(
                    "dangling_prereq_reference",
                    entry.get("quest_id"),
                    "quest %s: %s references quest %s, which does not "
                    "exist in the source; the reference was dropped "
                    "at ingest" % (entry.get("quest_id"),
                                   entry.get("field"),
                                   entry.get("referenced_id")))
        seen = set()
        for raw in doc.get("quests", []):
            if not isinstance(raw, dict):
                self.error("malformed_input",
                           "quest record must be an object, got %r"
                           % (raw,))
                continue
            self.normalize_quest(raw, seen)
        self.fail_if_errors()
        self.normalize_dungeons()
        self.normalize_travel()
        self.normalize_exclusive_groups()
        self.fail_if_errors()

    def _need_int(self, raw, field, qid, minimum=None):
        value = raw.get(field)
        if isinstance(value, bool) or not isinstance(value, int):
            self.error("malformed_input",
                       "quest %s: %s must be an integer, got %r"
                       % (qid, field, value))
            return None
        if minimum is not None and value < minimum:
            self.error("malformed_input",
                       "quest %s: %s must be at least %d, got %d"
                       % (qid, field, minimum, value))
            return None
        return value

    def _opt_int(self, raw, field, qid):
        value = raw.get(field)
        if value is None:
            return None
        if isinstance(value, bool) or not isinstance(value, int):
            self.error("malformed_input",
                       "quest %s: %s must be an integer or null, got %r"
                       % (qid, field, value))
            return None
        return value

    def _opt_pair(self, raw, field, qid, id_key):
        """A {id_key, value} pair record (fix pass 9 Wave A, F02
        data half) as a clean dict, or None when absent. A present
        but malformed pair is a compile error, never a silent
        drop."""
        value = raw.get(field)
        if value is None:
            return None
        if not isinstance(value, dict):
            self.error("malformed_input",
                       "quest %s: %s must be an object or null, got %r"
                       % (qid, field, value))
            return None
        first = value.get(id_key)
        second = value.get("value")
        for part in (first, second):
            if isinstance(part, bool) or not isinstance(part, int):
                self.error("malformed_input",
                           "quest %s: %s pair values must be integers, "
                           "got %r" % (qid, field, value))
                return None
        return {id_key: first, "value": second}

    def _opt_ranks(self, raw, qid):
        """Field 35 required_ranks: a list of {skill_id, value}
        pair dicts, or None when absent or empty."""
        value = raw.get("required_ranks")
        if value is None:
            return None
        if not isinstance(value, list):
            self.error("malformed_input",
                       "quest %s: required_ranks must be a list or "
                       "null, got %r" % (qid, value))
            return None
        out = []
        for entry in value:
            pair = self._opt_pair({"required_ranks": entry},
                                  "required_ranks", qid, "skill_id")
            if pair is not None:
                out.append(pair)
        return out if out else None

    def _opt_number(self, raw, field, qid):
        value = raw.get(field)
        if value is None:
            return None
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            self.error("malformed_input",
                       "quest %s: %s must be a number or null, got %r"
                       % (qid, field, value))
            return None
        if isinstance(value, float) and not math.isfinite(value):
            self.error("malformed_input",
                       "quest %s: %s must be finite, got %r"
                       % (qid, field, value))
            return None
        return value

    def normalize_quest(self, raw, seen):
        qid = raw.get("quest_id")
        if isinstance(qid, bool) or not isinstance(qid, int):
            self.error("malformed_input",
                       "quest record has no integer quest_id: %r" % (raw,))
            return
        if qid in seen:
            self.error("duplicate_quest_id",
                       "quest id %d appears twice" % qid)
            return
        seen.add(qid)
        name = raw.get("name")
        if not isinstance(name, str) or not name:
            self.error("malformed_input",
                       "quest %d: name must be a non-empty string" % qid)
            return
        min_level = self._need_int(raw, "min_level", qid, minimum=1)
        level = self._need_int(raw, "level", qid, minimum=1)
        required_max_level = self._opt_int(raw, "required_max_level",
                                           qid)
        faction = raw.get("faction")
        if faction not in FACTIONS:
            self.error("malformed_input",
                       "quest %d: faction must be Alliance, Horde, or Both, "
                       "got %r" % (qid, faction))
            return
        zone_id = raw.get("zone_id")
        if isinstance(zone_id, bool) or not isinstance(zone_id, int):
            self.error("missing_zone_id",
                       "quest %d has no zone_id" % qid)
            return
        if min_level is None or level is None:
            return
        quest = {
            "quest_id": qid,
            "name": name,
            "min_level": min_level,
            "level": level,
            # The source record's own questLevel, carried only so
            # compute_warnings can flag where it differs from the
            # shipped level (the XP row's level), per the Phase 0
            # audit (fix pass 48, Opus intake V2). Never emitted:
            # quest_lua writes its fields explicitly.
            "source_quest_level": self._opt_int(raw, "quest_level",
                                                qid),
            "max_useful_level": self._opt_int(raw, "max_useful_level",
                                              qid),
            "required_max_level": required_max_level,
            "faction": faction,
            "class_id": self._opt_int(raw, "class_id", qid),
            "race_id": self._opt_int(raw, "race_id", qid),
            "zone_id": zone_id,
            "giver_npc_id": self._opt_int(raw, "giver_npc_id", qid),
            "giver_npc_name": raw.get("giver_npc_name"),
            "giver_kind": raw.get("giver_kind")
            if raw.get("giver_kind") in ("npc", "object", "item")
            else None,
            "giver_entity_name": raw.get("giver_entity_name"),
            "faction_stops": raw.get("faction_stops"),
            "min_level_known": bool(raw.get("min_level_known", True)),
            "required_skill": self._opt_pair(
                raw, "required_skill", qid, "skill_id"),
            "required_min_rep": self._opt_pair(
                raw, "required_min_rep", qid, "faction_id"),
            "required_max_rep": self._opt_pair(
                raw, "required_max_rep", qid, "faction_id"),
            "parent_quest": self._opt_int(raw, "parent_quest", qid),
            "required_spell": self._opt_int(raw, "required_spell", qid),
            "required_specialization": self._opt_int(
                raw, "required_specialization", qid),
            "available_until_completed": self._opt_int(
                raw, "available_until_completed", qid),
            "available_starting_with": self._opt_int(
                raw, "available_starting_with", qid),
            "required_ranks": self._opt_ranks(raw, qid),
            "disabled_by_quest": self._opt_int(
                raw, "disabled_by_quest", qid),
            "giver_x": self._opt_number(raw, "giver_x", qid),
            "giver_y": self._opt_number(raw, "giver_y", qid),
            "giver_zone_id": self._opt_int(raw, "giver_zone_id", qid),
            "turnin_npc_id": self._opt_int(raw, "turnin_npc_id", qid),
            "turnin_npc_name": raw.get("turnin_npc_name"),
            "turnin_x": self._opt_number(raw, "turnin_x", qid),
            "turnin_y": self._opt_number(raw, "turnin_y", qid),
            "turnin_zone_id": self._opt_int(raw, "turnin_zone_id", qid),
            "objectives": [],
            "xp": None,
            "xp_known": False,
            "prev_quest_id": self._opt_int(raw, "prev_quest_id", qid),
            "prereq_groups": None,
            "prereq_field_present": ("prereq_groups" in raw
                                     and raw.get("prereq_groups") is not None),
            "exclusive_group_id": raw.get("exclusive_group_id"),
            "dungeon_id": raw.get("dungeon_id"),
            "chain_id": raw.get("chain_id"),
            "is_repeatable": bool(raw.get("is_repeatable", False)),
            # Frontier pollution fields (fix pass 10 Wave 2):
            # the ingest derives is_event from the QuestieDB
            # zoneOrSort category and proven supplements, and
            # is_group from the raid flag and elite ranked
            # objective targets. sort_id is the raw negative
            # QuestSort category, carried for provenance.
            "is_event": bool(raw.get("is_event", False)),
            "source_unavailable": bool(raw.get("source_unavailable", False)),
            "is_group": bool(raw.get("is_group", False)),
            "sort_id": self._opt_int(raw, "sort_id", qid),
            "source_version": raw.get("source_version"),
            "source_raw": {},
        }
        if quest["exclusive_group_id"] is not None and not isinstance(
                quest["exclusive_group_id"], str):
            self.error("malformed_input",
                       "quest %d: exclusive_group_id must be a string or "
                       "null" % qid)
            return
        if quest["dungeon_id"] is not None and not isinstance(
                quest["dungeon_id"], str):
            self.error("malformed_input",
                       "quest %d: dungeon_id must be a string or null"
                       % qid)
            return
        if quest["chain_id"] is not None and not isinstance(
                quest["chain_id"], str):
            self.error("malformed_input",
                       "quest %d: chain_id must be a string or null" % qid)
            return
        if required_max_level is not None:
            # Source requiredMaxLevel (QuestieDB field 32) is a hard
            # availability cap: the game withdraws the quest above
            # it. max_useful_level must never exceed it (data-ingest
            # F2: quest 8166 shipped max_useful_level 51 against a
            # source cap of 49). With no explicit max_useful_level,
            # the implied default is level + 6 (the tuning value the
            # ingest emits and the runtime gap mirrors), so the cap
            # is emitted as max_useful_level itself or the cap would
            # be lost downstream (fix pass 7 Wave E).
            base_useful = quest["max_useful_level"]
            if base_useful is None:
                base_useful = level + 6
            quest["max_useful_level"] = min(base_useful,
                                            required_max_level)
        xp = raw.get("xp")
        if xp is not None:
            if isinstance(xp, bool) or not isinstance(xp, int) or xp < 0:
                self.error("malformed_input",
                           "quest %d: xp must be a non-negative integer or "
                           "null, got %r" % (qid, xp))
                return
            if xp == 0:
                # A zero base-XP row is the consumer's unknown value
                # (Phase 0 audit, Section 4): record XP as unknown,
                # never as a known zero (data-ingest F12, fix pass 7
                # Wave E). compute_warnings flags it xp_unknown.
                quest["xp"] = None
                quest["xp_known"] = False
            else:
                quest["xp"] = xp
                quest["xp_known"] = True
        if "class_ids" in raw and raw["class_ids"] is not None:
            quest["class_ids"] = self._normalize_id_list(
                raw, "class_ids", qid)
        if "race_ids" in raw and raw["race_ids"] is not None:
            quest["race_ids"] = self._normalize_id_list(
                raw, "race_ids", qid)
        if quest.get("class_ids") is not None and \
                quest["class_id"] is not None:
            if len(quest["class_ids"]) != 1 or \
                    quest["class_ids"][0] != quest["class_id"]:
                self.error("restriction_conflict",
                           "quest %d: class_id %s disagrees with "
                           "class_ids %s" % (qid, quest["class_id"],
                                             quest["class_ids"]))
                return
        if quest.get("race_ids") is not None and \
                quest["race_id"] is not None:
            if len(quest["race_ids"]) != 1 or \
                    quest["race_ids"][0] != quest["race_id"]:
                self.error("restriction_conflict",
                           "quest %d: race_id %s disagrees with race_ids "
                           "%s" % (qid, quest["race_id"],
                                   quest["race_ids"]))
                return
        if quest.get("class_ids") is not None and \
                len(quest["class_ids"]) == 1 and \
                quest["class_id"] is None:
            quest["class_id"] = quest["class_ids"][0]
        if quest.get("race_ids") is not None and \
                len(quest["race_ids"]) == 1 and \
                quest["race_id"] is None:
            quest["race_id"] = quest["race_ids"][0]
        self.normalize_prereqs(raw, quest)
        self.normalize_objectives(raw, quest)
        # Sentinel coordinates (fix pass 10 Wave 4): the QuestieDB
        # export marks a missing spawn coordinate with -1, and the
        # compiler used to pass it through as a real position, so
        # 194 quests shipped giver (-1, -1) flagged as having giver
        # coordinates and 1,173 objectives sat at (-1, -1). For a
        # QuestieDB source, whose coordinates are map percentages,
        # any giver, turn-in or objective pair with a coordinate
        # outside [0, 100] (or only half a pair) is missing data, not a
        # position: both halves become None here, before every
        # derived value (has_giver_coords, travel pairs, objective
        # seconds) is computed from them. The range is enforced
        # for QuestieDB sources only: the synthetic fixture worlds
        # deliberately use abstract unit coordinates (their zones
        # carry no dimensions and distances are expressed directly
        # in units, e.g. x=710), and their pins rest on that
        # convention.
        if self.source_version is not None \
                and self.source_version.startswith("questiedb"):
            if not _valid_coord_pair(quest["giver_x"],
                                     quest["giver_y"]):
                quest["giver_x"] = None
                quest["giver_y"] = None
            if not _valid_coord_pair(quest["turnin_x"],
                                     quest["turnin_y"]):
                quest["turnin_x"] = None
                quest["turnin_y"] = None
            for objective in quest["objectives"]:
                if not _valid_coord_pair(objective["x"],
                                         objective["y"]):
                    objective["x"] = None
                    objective["y"] = None
        # Any correction to an item or quantity voids the source
        # text proof. Never infer it from a default count of one.
        costs = raw.get("delivery_counts")
        objs = quest["objectives"]
        if (costs and objs and all(o.get("target_item_id") and o["kind"] == "collect"
                                    and o.get("verb") in (None, "buy")
                                    and not o.get("use_item_id") for o in objs)
                and costs == sorted([o["target_item_id"], o["count"]] for o in objs)):
            quest["bag_delivery"] = True
        self.quests[qid] = quest

    def _normalize_id_list(self, raw, field, qid):
        value = raw.get(field)
        if not isinstance(value, list) or not value:
            self.error("malformed_input",
                       "quest %d: %s must be a non-empty list of integer "
                       "ids" % (qid, field))
            return None
        clean = []
        for member in value:
            if isinstance(member, bool) or not isinstance(member, int) \
                    or member < 1:
                self.error("malformed_input",
                           "quest %d: %s member must be a positive integer "
                           "id, got %r" % (qid, field, member))
                return None
            clean.append(member)
        return sorted(set(clean))

    def normalize_prereqs(self, raw, quest):
        qid = quest["quest_id"]
        groups = raw.get("prereq_groups")
        if groups is None:
            quest["prereq_groups"] = []
            return
        if not isinstance(groups, list):
            self.error("malformed_input",
                       "quest %d: prereq_groups must be a list" % qid)
            return
        clean = []
        for group in groups:
            if not isinstance(group, list):
                self.error("malformed_input",
                           "quest %d: each prereq group must be a list"
                           % qid)
                return
            members = []
            for member in group:
                if isinstance(member, bool) or not isinstance(member, int):
                    self.error("malformed_input",
                               "quest %d: prereq group member must be an "
                               "integer quest id, got %r" % (qid, member))
                    return
                members.append(member)
            clean.append(sorted(set(members)))
        quest["prereq_groups"] = clean

    def normalize_objectives(self, raw, quest):
        qid = quest["quest_id"]
        objectives = raw.get("objectives")
        if not isinstance(objectives, list):
            self.error("malformed_input",
                       "quest %d: objectives must be a list" % qid)
            return
        for index, item in enumerate(objectives):
            if not isinstance(item, dict):
                self.error("malformed_input",
                           "quest %d: objective %d must be an object"
                           % (qid, index))
                return
            objective_id = item.get("objective_id")
            if not isinstance(objective_id, str) or not objective_id:
                objective_id = "o%d" % (index + 1)
            kind = item.get("kind", item.get("type"))
            if item.get("kind") is None and item.get("type") is not None:
                quest["source_raw"]["objective_%s_kind" % objective_id] = \
                    "type field used in place of kind"
            if kind not in OBJECTIVE_KINDS:
                self.error("malformed_input",
                           "quest %d: objective %s has unknown kind %r"
                           % (qid, objective_id, kind))
                return
            count = item.get("count")
            if isinstance(count, bool) or not isinstance(count, int):
                self.error("malformed_input",
                           "quest %d: objective %s count must be an integer"
                           % (qid, objective_id))
                return
            if count < 1:
                self.error("objective_count",
                           "quest %d: objective %s count is %d, must be at "
                           "least 1" % (qid, objective_id, count))
                return
            objective = {
                "objective_id": objective_id,
                "kind": kind,
                "count": count,
                "target_npc_id": self._opt_int(item, "target_npc_id", qid),
                "target_item_id": self._opt_int(item, "target_item_id", qid),
                "x": self._opt_number(item, "x", qid),
                "y": self._opt_number(item, "y", qid),
                "zone_id": self._opt_int(item, "zone_id", qid),
            }
            if any(k in item for k in ("mob_min_level", "mob_max_level", "drop_pct")):
                lo = self._opt_int(item, "mob_min_level", qid)
                hi = self._opt_int(item, "mob_max_level", qid)
                rate = self._opt_number(item, "drop_pct", qid)
                if (not lo or not hi or not 1 <= lo <= hi <= 63
                        or not objective["target_npc_id"]
                        or not ((kind == "kill" and rate is None)
                                or (kind == "collect" and objective["target_item_id"]
                                    and item.get("verb") != "buy" and not item.get("source_quest_id")
                                    and rate and 0 < rate <= 100))):
                    self.error("malformed_input", "quest %d: invalid combat estimate" % qid)
                    return
                objective["mob_min_level"] = lo
                objective["mob_max_level"] = hi
                spawns = self._opt_int(item, "camp_spawns", qid)
                if spawns and spawns >= 5 and objective["kind"] == "kill":
                    objective["camp_spawns"] = spawns
                if rate is not None:
                    objective["drop_pct"] = rate
            if item.get("target_npc_name") is not None:
                objective["target_npc_name"] = item.get("target_npc_name")
            # Fix pass 24 (F02): the ingest's verb signal (for
            # example "tame" on a reclassified taming objective)
            # rides through beside notes, verbatim and optional.
            verb = item.get("verb")
            if isinstance(verb, str) and verb:
                objective["verb"] = verb
            if "alliance_vendor" in item:
                vendor = item["alliance_vendor"]
                if (kind != "collect" or verb != "buy" or quest["faction"] != "Both"
                        or not isinstance(vendor, dict)):
                    self.error("malformed_input", "quest %d: invalid merchant variant" % qid)
                elif vendor == {"unplaced": True}:
                    objective["alliance_vendor"] = vendor
                else:
                    point = {
                        "target_npc_id": self._opt_int(vendor, "target_npc_id", qid),
                        "target_npc_name": vendor.get("target_npc_name"),
                        "zone_id": self._opt_int(vendor, "zone_id", qid),
                        "x": self._opt_number(vendor, "x", qid),
                        "y": self._opt_number(vendor, "y", qid),
                    }
                    if (None in point.values() or not isinstance(point["target_npc_name"], str)
                            or not point["target_npc_name"] or point["zone_id"] <= 0
                            or point["target_npc_id"] <= 0 or not 0 <= point["x"] <= 100
                            or not 0 <= point["y"] <= 100):
                        self.error("malformed_input", "quest %d: invalid merchant point" % qid)
                    else:
                        objective["alliance_vendor"] = point
            instruction = item.get("instruction")
            if isinstance(instruction, str) and instruction:
                objective["instruction"] = instruction
            use_item_id = self._opt_int(item, "use_item_id", qid)
            if use_item_id is not None:
                objective["use_item_id"] = use_item_id
                objective["use_item_name"] = item.get("use_item_name")
            notes = item.get("notes")
            if notes is not None:
                objective["notes"] = notes
            quest["objectives"].append(objective)

    def normalize_dungeons(self):
        dungeons = self.document.get("dungeons", [])
        if dungeons is None:
            dungeons = []
        if not isinstance(dungeons, list):
            self.error("malformed_input",
                       "dungeons must be a list")
            return
        for raw in dungeons:
            if not isinstance(raw, dict):
                self.error("malformed_input",
                           "dungeon record must be an object")
                continue
            dungeon_id = raw.get("dungeon_id")
            if not isinstance(dungeon_id, str) or not dungeon_id:
                self.error("malformed_input",
                           "dungeon record has no dungeon_id string")
                continue
            if dungeon_id in self.dungeons:
                self.error("duplicate_dungeon_id",
                           "dungeon id %r appears twice" % dungeon_id)
                continue
            quest_ids = raw.get("quest_ids", [])
            if not isinstance(quest_ids, list) or any(
                    isinstance(q, bool) or not isinstance(q, int)
                    for q in quest_ids):
                self.error("malformed_input",
                           "dungeon %s: quest_ids must be a list of quest "
                           "ids" % dungeon_id)
                continue
            d_rec = {
                "dungeon_id": dungeon_id,
                "name": raw.get("name", dungeon_id),
                "min_level": raw.get("min_level"),
                "recommended_level": raw.get("recommended_level"),
                "quest_ids": sorted(set(quest_ids)),
            }
            if raw.get("area_id") is not None:
                d_rec["area_id"] = raw.get("area_id")
            if raw.get("parent_zone") is not None:
                d_rec["parent_zone"] = raw.get("parent_zone")
            for field in ("entrances", "instance_areas", "activity_kind"):
                if raw.get(field) is not None:
                    d_rec[field] = raw[field]
            self.dungeons[dungeon_id] = d_rec

    def normalize_travel(self):
        nodes = self.document.get("travel_nodes", [])
        if nodes is None:
            nodes = []
        if not isinstance(nodes, list):
            self.error("malformed_input", "travel_nodes must be a list")
            return
        for raw in nodes:
            if not isinstance(raw, dict):
                self.error("malformed_input",
                           "travel node must be an object")
                continue
            node_id = raw.get("node_id")
            if not isinstance(node_id, str) or not node_id:
                self.error("malformed_input",
                           "travel node has no node_id string")
                continue
            if node_id in self.travel_nodes:
                self.error("duplicate_travel_node",
                           "travel node %r appears twice" % node_id)
                continue
            t_node = {
                "node_id": node_id,
                "kind": infer_travel_kind(node_id, raw.get("kind")),
                "faction": normalize_travel_faction(raw.get("faction")),
                "zone_id": raw.get("zone_id"),
                "x": raw.get("x"),
                "y": raw.get("y"),
                "cooldown_seconds": raw.get("cooldown_seconds", 0),
                "requires": raw.get("requires", []),
                "source": raw.get("source", "v1 estimate"),
            }
            if raw.get("name") is not None:
                t_node["name"] = raw.get("name")
            if raw.get("npc_name") is not None:
                t_node["npc_name"] = raw.get("npc_name")
            aliases = raw.get("location_aliases")
            if isinstance(aliases, list) and aliases:
                t_node["location_aliases"] = [
                    str(a) for a in aliases if a]
            self.travel_nodes[node_id] = t_node
        edges = self.document.get("travel_edges", [])
        if edges is None:
            edges = []
        if not isinstance(edges, list):
            self.error("malformed_input", "travel_edges must be a list")
            return
        for raw in edges:
            if not isinstance(raw, dict):
                self.error("malformed_input",
                           "travel edge must be an object")
                continue
            self.travel_edges.append({
                "from_node_id": raw.get("from_node_id"),
                "to_node_id": raw.get("to_node_id"),
                "kind": raw.get("kind"),
                "faction": normalize_travel_faction(raw.get("faction")),
                "requires": raw.get("requires", []),
                "cost_seconds": raw.get("cost_seconds"),
                "source": raw.get("source", "v1 estimate"),
            })

    def normalize_exclusive_groups(self):
        declared = self.document.get("exclusive_groups", {})
        if declared is None:
            declared = {}
        if not isinstance(declared, dict):
            self.error("malformed_input",
                       "exclusive_groups must be an object")
            return
        for group_id, members in declared.items():
            if not isinstance(members, list):
                self.error("malformed_input",
                           "exclusive group %r must hold a list" % group_id)
                continue
            self.exclusive_groups[group_id] = sorted(set(members))
        for quest in self.quests.values():
            group_id = quest["exclusive_group_id"]
            if group_id is not None:
                self.exclusive_groups.setdefault(group_id, []).append(
                    quest["quest_id"])
        for group_id in self.exclusive_groups:
            self.exclusive_groups[group_id] = sorted(
                set(self.exclusive_groups[group_id]))
        # Write the group back onto every member quest. The runtime
        # group check only runs when the quest itself carries
        # exclusive_group_id, so a member listed only in a top-level
        # declared group would otherwise escape the check. A quest in
        # two groups is a conflict: the singular field cannot hold it.
        for group_id in sorted(self.exclusive_groups):
            for member in self.exclusive_groups[group_id]:
                if member not in self.quests:
                    continue
                existing = self.quests[member]["exclusive_group_id"]
                if existing is None:
                    self.quests[member]["exclusive_group_id"] = group_id
                elif existing != group_id:
                    self.error("exclusive_group_conflict",
                               "quest %d is in exclusive groups %r and %r"
                               % (member, existing, group_id))

    # -- Step 3: build the graph, Step 4: validate --------------------------
    def build_graph(self):
        for quest in self.quests.values():
            quest["downstream_ids"] = []
        for quest in self.quests.values():
            qid = quest["quest_id"]
            for group in quest["prereq_groups"]:
                for member in group:
                    if member not in self.quests:
                        # Missing reference: validate_graph reports it as
                        # a broken prereq error right after this step.
                        continue
                    self.quests[member]["downstream_ids"].append(qid)
            prev = quest["prev_quest_id"]
            if prev is not None and prev in self.quests and \
                    qid not in self.quests[prev]["downstream_ids"]:
                self.quests[prev]["downstream_ids"].append(qid)
        for quest in self.quests.values():
            quest["downstream_ids"] = sorted(set(quest["downstream_ids"]))
            quest["is_leaf"] = len(quest["downstream_ids"]) == 0

    def validate_graph(self):
        for quest in self.quests.values():
            qid = quest["quest_id"]
            prev = quest["prev_quest_id"]
            if prev is not None and prev not in self.quests:
                self.error("broken_prereq",
                           "quest %d: prev_quest_id %d does not exist"
                           % (qid, prev))
            for group in quest["prereq_groups"]:
                for member in group:
                    if member not in self.quests:
                        self.error("broken_prereq",
                                   "quest %d: prereq group references "
                                   "quest id %d, which does not exist"
                                   % (qid, member))
            # Fix pass 42 (A4): the four availability reference
            # fields Eligibility resolves at runtime get the same
            # check. A dangling id there silently behaves as a
            # quest that is never completed and never in the log,
            # which makes disabled_by_quest and
            # available_until_completed permanently inert and
            # available_starting_with and parent_quest permanently
            # blocking, with no compile error naming the typo.
            for field in ("parent_quest", "disabled_by_quest",
                          "available_until_completed",
                          "available_starting_with"):
                ref = quest[field]
                if ref is not None and ref not in self.quests:
                    self.error("broken_prereq",
                               "quest %d: %s %d does not exist"
                               % (qid, field, ref))
        self.fail_if_errors()
        self.check_cycles()
        self.check_dungeons()
        self.check_exclusive_groups()
        self.check_travel()
        self.fail_if_errors()

    def check_cycles(self):
        prev_edges = {}
        for quest in self.quests.values():
            if quest["prev_quest_id"] is not None:
                prev_edges[quest["quest_id"]] = quest["prev_quest_id"]
        for start in sorted(prev_edges):
            seen = []
            node = start
            while node in prev_edges:
                if node in seen:
                    cycle = seen[seen.index(node):] + [node]
                    self.error("prev_cycle",
                               "cycle in prev_quest_id links: %s"
                               % " -> ".join(str(n) for n in cycle))
                    break
                seen.append(node)
                node = prev_edges[node]
        prereq_edges = {}
        for quest in self.quests.values():
            members = set()
            for group in quest["prereq_groups"]:
                members.update(group)
            if quest["prev_quest_id"] is not None:
                members.add(quest["prev_quest_id"])
            prereq_edges[quest["quest_id"]] = sorted(members)
        state = {}

        def visit(node, stack):
            state[node] = 1
            stack.append(node)
            for nxt in prereq_edges.get(node, []):
                if state.get(nxt) == 1:
                    cycle = stack[stack.index(nxt):] + [nxt]
                    self.error("prereq_cycle",
                               "cycle in prereq groups: quest %d requires "
                               "itself through %s"
                               % (node, " -> ".join(str(n) for n in cycle)))
                    return
                if state.get(nxt) is None:
                    visit(nxt, stack)
            stack.pop()
            state[node] = 2

        for start in sorted(prereq_edges):
            if state.get(start) is None:
                visit(start, [])
        self.fail_if_errors()

    def _known_zone_ids(self):
        """Zone ids the compiler's own zone tables know, or None
        when the document declares no zone tables at all (a
        fixture shape with nothing to check membership against).
        The tables are the zone_dimensions block and the
        zone_to_uimap registry; quest zones (quest, giver,
        turn-in, objective) and dungeon parent zones and area
        ids join the set, since the export's tables do not list
        every zone a quest can sit in. (area_names is not a
        source: it carries display names for a subset of zones
        only.) Travel nodes and dungeon entrances must sit in
        a known zone when a set exists (fix pass 42, A5); the
        shipped input satisfies this for every node and
        entrance."""
        zones = set(self.zone_dimensions)
        zone_to_uimap = self.document.get("zone_to_uimap") or {}
        if isinstance(zone_to_uimap, dict):
            for key in zone_to_uimap:
                try:
                    zones.add(int(key))
                except (TypeError, ValueError):
                    continue
        if not zones:
            return None
        for quest in self.quests.values():
            for field in ("zone_id", "giver_zone_id",
                          "turnin_zone_id"):
                value = quest.get(field)
                if isinstance(value, int) \
                        and not isinstance(value, bool):
                    zones.add(value)
            for objective in quest.get("objectives", []):
                value = objective.get("zone_id")
                if isinstance(value, int) \
                        and not isinstance(value, bool):
                    zones.add(value)
        for dungeon in self.dungeons.values():
            for field in ("parent_zone", "area_id"):
                value = dungeon.get(field)
                if isinstance(value, int) \
                        and not isinstance(value, bool):
                    zones.add(value)
        return zones

    def check_dungeons(self):
        zones = self._known_zone_ids()
        for dungeon_id, dungeon in self.dungeons.items():
            # Fix pass 42 (A5): entrance records are priced by
            # TravelRouter.DungeonEntranceRoute, which reads
            # zoneId, x, and y off each record. A malformed
            # entrance used to compile clean and surface only as
            # a runtime entrance pricing failure.
            entrances = dungeon.get("entrances")
            if entrances is not None:
                if not isinstance(entrances, list):
                    self.error("broken_dungeon_entrance",
                               "dungeon %s: entrances must be a list"
                               % dungeon_id)
                else:
                    for entrance in entrances:
                        if not isinstance(entrance, dict):
                            self.error(
                                "broken_dungeon_entrance",
                                "dungeon %s: entrance record must "
                                "be an object, got %r"
                                % (dungeon_id, entrance))
                            continue
                        zone_id = entrance.get("zoneId")
                        if not isinstance(zone_id, int) \
                                or isinstance(zone_id, bool) \
                                or (zones is not None
                                    and zone_id not in zones):
                            self.error(
                                "broken_dungeon_entrance",
                                "dungeon %s: entrance zoneId %r is "
                                "not in the zone tables"
                                % (dungeon_id, zone_id))
                        for field in ("x", "y"):
                            if not _is_number(entrance.get(field)):
                                self.error(
                                    "broken_dungeon_entrance",
                                    "dungeon %s: entrance %s must "
                                    "be numeric, got %r"
                                    % (dungeon_id, field,
                                       entrance.get(field)))
            for qid in dungeon["quest_ids"]:
                if qid not in self.quests:
                    self.error("broken_dungeon",
                               "dungeon %s lists quest id %d, which does "
                               "not exist" % (dungeon_id, qid))
                    continue
                if self.quests[qid]["dungeon_id"] is None:
                    self.error("dungeon_outcome_missing_tag",
                               "dungeon %s outcome quest %d has no "
                               "dungeon_id" % (dungeon_id, qid))
        for quest in self.quests.values():
            dungeon_id = quest["dungeon_id"]
            if dungeon_id is not None and dungeon_id not in self.dungeons:
                self.error("broken_dungeon",
                           "quest %d: dungeon_id %r has no dungeon record"
                           % (quest["quest_id"], dungeon_id))

    def check_exclusive_groups(self):
        for group_id, members in self.exclusive_groups.items():
            for member in members:
                if member not in self.quests:
                    self.error("broken_exclusive_group",
                               "exclusive group %r contains quest id %d, "
                               "which does not exist" % (group_id, member))

    def check_travel(self):
        zones = self._known_zone_ids()
        # Fix pass 42 (A5): node shape. normalize_travel copies
        # zone_id, x, and y raw; the runtime prices walks from
        # them, so an unknown zone or a non-numeric coordinate
        # is a compile error, not a runtime surprise.
        for node_id, node in self.travel_nodes.items():
            zone_id = node.get("zone_id")
            if not isinstance(zone_id, int) \
                    or isinstance(zone_id, bool) \
                    or (zones is not None and zone_id not in zones):
                self.error("broken_travel_node",
                           "travel node %r has zone_id %r, which is "
                           "not in the zone tables"
                           % (node_id, zone_id))
            for field in ("x", "y"):
                if not _is_number(node.get(field)):
                    self.error("broken_travel_node",
                               "travel node %r: %s must be numeric, "
                               "got %r"
                               % (node_id, field, node.get(field)))
        pairs = set()
        for edge in self.travel_edges:
            pairs.add((edge.get("from_node_id"),
                       edge.get("to_node_id")))
        for edge in self.travel_edges:
            for field in ("from_node_id", "to_node_id"):
                node = edge.get(field)
                if node not in self.travel_nodes:
                    self.error("broken_travel_edge",
                               "travel edge %s -> %s references node %r, "
                               "which does not exist"
                               % (edge.get("from_node_id"),
                                  edge.get("to_node_id"), node))
            # Fix pass 42 (A5): edge kind membership and cost
            # shape. A negative cost_seconds would be emitted as
            # is into a Dijkstra with no negative edge guard, and
            # an unknown kind prices as an unusable transit edge.
            if edge.get("kind") not in TRAVEL_EDGE_KINDS:
                self.error("broken_travel_edge",
                           "travel edge %s -> %s has kind %r, which "
                           "is not one of %s"
                           % (edge.get("from_node_id"),
                              edge.get("to_node_id"), edge.get("kind"),
                              ", ".join(TRAVEL_EDGE_KINDS)))
            cost = edge.get("cost_seconds")
            if cost is not None:
                if not _is_number(cost):
                    self.error("broken_travel_edge",
                               "travel edge %s -> %s: cost_seconds "
                               "must be numeric, got %r"
                               % (edge.get("from_node_id"),
                                  edge.get("to_node_id"), cost))
                elif cost < 0:
                    self.error("broken_travel_edge",
                               "travel edge %s -> %s: cost_seconds "
                               "is negative (%r)"
                               % (edge.get("from_node_id"),
                                  edge.get("to_node_id"), cost))
            # Fix pass 42 (A5): a one-way transit edge is a
            # routing fact the compiler surfaces as a warning.
            # Only a missing reverse edge warns; a paired edge
            # whose reverse cost differs is legitimate
            # directional geometry and stays silent.
            if edge.get("kind") in ONE_WAY_WARN_KINDS \
                    and (edge.get("to_node_id"),
                         edge.get("from_node_id")) not in pairs:
                self.warn("one_way_transit_edge", None,
                          "travel edge %s -> %s (%s) has no reverse "
                          "edge; the route is one way"
                          % (edge.get("from_node_id"),
                             edge.get("to_node_id"), edge.get("kind")))

    # -- Step 4 continued: warnings -----------------------------------------
    def _dungeon_area_map(self):
        """Area id to dungeon id, mirroring the runtime's
        Eligibility.dungeonIdByArea: dungeon ids in sorted order,
        each claiming its area_id and then its instance_areas
        keys, first claim wins."""
        by_area = {}
        for dungeon_id in sorted(self.dungeons):
            dungeon = self.dungeons[dungeon_id]
            area_id = dungeon.get("area_id")
            if area_id is not None and area_id not in by_area:
                by_area[area_id] = dungeon_id
            for area in dungeon.get("instance_areas") or {}:
                if area not in by_area:
                    by_area[area] = dungeon_id
        return by_area

    def quest_has_representation(self, quest):
        """Corrective Pass 7, Family 1 (DR-R5-01): does this
        coordinate-less quest carry a representation the runtime
        already executes, sufficient for its actual activity
        type? The arms mirror the runtime's own resolution
        vocabulary (Planner.resolveAcquisition and
        Eligibility.ZoneDropDungeon), evaluated over the
        compiler's tables:

        - Instance: the quest's dungeon_id resolves to a
          shipped dungeon record carrying at least one
          entrance. A dungeon classification alone is not a
          representation: entrance-less records (the
          battleground records, activity_kind "other") prove
          no execution context.
        - Zone-drop: the quest has no dungeon_id of its own,
          and a collect objective names a target NPC with no
          coordinate whose zone is an instance area of an
          entrance-backed dungeon (ZoneDropDungeon's exact
          conditions).
        - Merchant: a faction-specific seller carries a genuine
          objective coordinate. ForFaction supplies that point only
          on the correct side. Both can return a completed job.
        - Drop point: a collect objective's target item has
          an emitted ItemSources drop point, the acquisition
          location resolveAcquisition adopts as a waypoint.

        An item starter, a prerequisite link, or a spawn
        recorded for the same NPC in another quest's record is
        not a standalone representation: the planner holds an
        item-started Accept by design (fix pass 10 Wave 4),
        and a dependency confers bridge value only through a
        quest that is itself executable."""
        dungeon_id = quest["dungeon_id"]
        if dungeon_id is not None:
            dungeon = self.dungeons.get(dungeon_id)
            return bool(dungeon and dungeon.get("entrances"))
        area_map = None
        for obj in quest["objectives"]:
            if obj["kind"] != "collect":
                continue
            seller = obj.get("alliance_vendor")
            if (seller and obj.get("verb") == "buy"
                    and _valid_coord_pair(seller.get("x"), seller.get("y"))):
                return True
            if obj["target_item_id"] is not None:
                entry = self.item_sources.get(obj["target_item_id"])
                if entry and entry.get("drop_points"):
                    return True
            if obj["target_npc_id"] is None:
                continue
            if obj["x"] is not None and obj["y"] is not None:
                continue
            if area_map is None:
                area_map = self._dungeon_area_map()
            zone = obj["zone_id"]
            if zone is None:
                zone = quest["zone_id"]
            drop_id = area_map.get(zone)
            if drop_id is not None:
                drop = self.dungeons.get(drop_id)
                if drop and drop.get("entrances"):
                    return True
        return False

    def compute_warnings(self):
        for quest in self.quests.values():
            qid = quest["quest_id"]
            # Phase 0 audit requirement (fix pass 48, Opus
            # intake V2): a row whose source questLevel differs
            # from the shipped level (the XP row's level) is
            # flagged, so the discrepancy is named in every
            # compile report instead of shipping silently.
            src_level = quest.get("source_quest_level")
            if src_level is not None and src_level != quest["level"]:
                self.warn("level_mismatch", qid,
                          "quest %d: source quest_level %d differs "
                          "from shipped level %d"
                          % (qid, src_level, quest["level"]))
            if not quest["prereq_field_present"]:
                self.warn("eligibility_unknown", qid,
                          "quest %d: prereq field missing in the source, "
                          "eligibility is unknown, not ineligible" % qid)
                self.unknown_ids.append(qid)
            if not quest["xp_known"]:
                self.warn("xp_unknown", qid,
                          "quest %d: xp is null or unknown" % qid)
            has_giver = quest["giver_x"] is not None and \
                quest["giver_y"] is not None
            has_objective = any(
                obj["x"] is not None and obj["y"] is not None
                for obj in quest["objectives"])
            quest["has_giver_coords"] = has_giver
            quest["has_objective_coords"] = has_objective
            if not has_giver:
                self.warn("missing_giver_coord", qid,
                          "quest %d: missing giver coordinate" % qid)
            for obj in quest["objectives"]:
                if obj["x"] is None or obj["y"] is None:
                    self.warn("missing_objective_coord", qid,
                              "quest %d: objective %s missing coordinate"
                              % (qid, obj["objective_id"]))
            if not has_giver and not has_objective:
                # Corrective Pass 7, Family 1 (DR-R5-01): the
                # exclusion claim must be established against the
                # full representation vocabulary, not against one
                # coordinate class. A quest with no giver and no
                # objective coordinate is excluded only when it
                # also has no legitimate representation for its
                # activity type (quest_has_representation below):
                # an entrance-backed dungeon record, a zone-drop
                # acquisition, or an emitted drop point. The
                # coordinate warnings above stay factual either
                # way; representation permits consideration, and
                # the runtime eligibility and planning gates
                # remain authoritative for everything else.
                if self.quest_has_representation(quest):
                    quest["excluded_from_planning"] = False
                else:
                    self.warn("cannot_route", qid,
                              "quest %d: no giver coordinate and no "
                              "objective coordinate, and no other "
                              "representation, cannot be routed, "
                              "excluded from planning" % qid)
                    quest["excluded_from_planning"] = True
                    self.excluded_ids.append(qid)
            else:
                quest["excluded_from_planning"] = False
        for edge in self.travel_edges:
            if edge.get("cost_seconds") is None:
                self.warn("travel_edge_no_cost", None,
                          "travel edge %s -> %s has no cost estimate"
                          % (edge.get("from_node_id"),
                             edge.get("to_node_id")))

    def compute_overworld_valuable(self):
        """Classify each quest by its reachable outcomes, plan Section
        2.4 Step 5. A quest has independent overworld value when it is
        not a dungeon outcome and either it unlocks nothing through a
        prereq group, so it is worth doing for its own reward, or any
        quest it unlocks through a prereq group has overworld value.
        A chain link alone confers no value: plan 2.3 forbids
        inferring a prerequisite from prev_quest_id, so a quest whose
        only downstream is a chain successor is not overworld-valuable
        through that link. A chain whose only outcome is a dungeon
        outcome has no overworld value at any link: the root of such a
        chain is not overworld-reachable just because it has no
        prerequisites. Computed to a fixpoint from the leaves up.
        Quests with no overworld value and no dungeon outcome are
        warned as reachable only through a dungeon outcome."""
        outcome_ids = set()
        for dungeon in self.dungeons.values():
            outcome_ids.update(dungeon["quest_ids"])
        prereq_downstream = {qid: set() for qid in self.quests}
        for qid, quest in self.quests.items():
            for group in quest["prereq_groups"]:
                for member in group:
                    if member in prereq_downstream:
                        prereq_downstream[member].add(qid)
        valuable = set()
        if self.band_max_level > BAND_MAX_LEVEL:
            # In full 1-60 world builds, an open-world quest carrying full
            # standalone leveling XP has independent overworld value even if
            # a later follow-up in its chain enters a dungeon. Low-XP dungeon
            # breadcrumbs stay blocked unless their dungeon is enabled.
            for qid, quest in self.quests.items():
                if qid in outcome_ids:
                    continue
                if quest.get("xp_known") and (quest.get("xp") or 0) >= \
                        OVERWORLD_VALUABLE_MIN_XP and \
                        (quest.get("level") or 0) >= \
                        OVERWORLD_VALUABLE_MIN_LEVEL:
                    valuable.add(qid)
        changed = True
        while changed:
            changed = False
            for qid in sorted(self.quests):
                if qid in outcome_ids or qid in valuable:
                    continue
                downstream = prereq_downstream[qid]
                if not downstream or any(d in valuable
                                         for d in downstream):
                    valuable.add(qid)
                    changed = True
        self.overworld_valuable = valuable
        for quest in self.quests.values():
            qid = quest["quest_id"]
            if qid in outcome_ids or qid in valuable:
                continue
            self.warn("dungeon_only_path", qid,
                      "quest %d: reachable only through a dungeon outcome, "
                      "no overworld path" % qid)

    # -- Step 5: derived values ---------------------------------------------
    def compute_unlock_depth(self):
        memo = {}

        def depth(qid):
            if qid in memo:
                return memo[qid]
            children = self.quests[qid]["downstream_ids"]
            if not children:
                memo[qid] = 0
            else:
                memo[qid] = 1 + max(depth(child) for child in children)
            return memo[qid]

        for qid in sorted(self.quests):
            self.quests[qid]["unlock_depth"] = depth(qid)

    def _ground_yards(self, dx, dy, zone_id):
        """Yard length of a map-point delta inside one zone, per
        axis (fix pass 9 Wave B, F07): dx_yards = dx / 100 *
        x_span and dy_yards = dy / 100 * y_span from the zone's
        dimensions entry, Euclidean length of the converted
        vector. A zone with no entry falls back to MAP_UNIT_YARDS
        per point on both axes, equivalent to x_span = y_span =
        MAP_UNIT_YARDS * 100. Mirrors TravelRouter.groundSeconds."""
        dims = self.zone_dimensions.get(zone_id)
        x_span = MAP_UNIT_YARDS * 100
        y_span = x_span
        if dims is not None:
            if dims.get("x_span") is not None:
                x_span = dims["x_span"]
            if dims.get("y_span") is not None:
                y_span = dims["y_span"]
        dx_yards = dx / 100 * x_span
        dy_yards = dy / 100 * y_span
        return math.sqrt(dx_yards * dx_yards + dy_yards * dy_yards)

    def _leg_seconds(self, start, end, factor, zone_id=None):
        """Ground time for one same-zone leg, plan Section 2.7.
        Per-axis yard distance (see _ground_yards) at
        GROUND_SPEED_YPS with the given ground factor. The zone is
        the explicit zone_id when given, else the start point's
        zone (position tuples carry it at index 2). A leg with a
        missing endpoint contributes zero; the quest is flagged
        cannot-route separately when it has no usable coordinates
        at all."""
        if start is None or end is None:
            return 0.0
        if zone_id is None and len(start) > 2:
            zone_id = start[2]
        distance = self._ground_yards(end[0] - start[0],
                                      end[1] - start[1], zone_id)
        return distance * factor / GROUND_SPEED_YPS

    def _flight_seconds(self, from_node, to_node, edge):
        """Flight cost under the shared model FLIGHT_PRICING_MODEL
        (wago_geometry_v1; see the constant for the full definition,
        mirrored in TravelRouter.lua flightCost): a recorded edge
        cost wins (the live ingest bakes it from wago TaxiPath
        geometry at 32 yards per second), otherwise the flat
        FLIGHT_BASE_SECONDS per leg as the fallback for costless
        edges. Percentage coordinates are never subtracted across
        zones."""
        if edge.get("cost_seconds") is not None:
            return edge.get("cost_seconds")
        return FLIGHT_BASE_SECONDS

    def _edge_seconds(self, edge, from_node, to_node):
        """Cost of one direct transit edge, or None when the edge
        carries no usable cost. A boat or zeppelin edge with no
        recorded cost uses the 120 second unknown-schedule default
        from plan 2.7."""
        if edge.get("kind") == "flight":
            return self._flight_seconds(from_node, to_node, edge)
        cost = edge.get("cost_seconds")
        if cost is not None:
            return cost
        if edge.get("kind") in ("boat", "zeppelin"):
            return BOAT_DEFAULT_SECONDS
        return None

    def _transit_edges_between(self, from_zone, to_zone):
        """Edges whose endpoint nodes sit in from_zone and to_zone,
        in travel_edges order, as (edge, from_node, to_node). A pure
        index over the full scan _transit_seconds used to repeat per
        call: endpoint ids and node zones are fixed once parsed (only
        edge costs move later, and costs are read at call time), and
        the index rebuilds whenever either collection changes size or
        identity, so the result always matches the full scan."""
        key = (id(self.travel_edges), len(self.travel_edges),
               id(self.travel_nodes), len(self.travel_nodes))
        index = getattr(self, "_transit_index", None)
        if index is None or index[0] != key:
            pairs = {}
            for edge in self.travel_edges:
                from_node = self.travel_nodes.get(edge.get("from_node_id"))
                to_node = self.travel_nodes.get(edge.get("to_node_id"))
                if from_node is None or to_node is None:
                    continue
                pairs.setdefault(
                    (from_node.get("zone_id"), to_node.get("zone_id")),
                    []).append((edge, from_node, to_node))
            index = (key, pairs)
            self._transit_index = index
        return index[1].get((from_zone, to_zone), ())

    def _transit_seconds(self, from_zone, to_zone, start, end):
        """Cheapest priced direct transit edge between two zones, or
        None when no edge connects them. Each edge is priced from the
        traveller's actual position, plan 2.7 fix pass 3 dock-walk
        decision: the walk to the departure node, the edge itself,
        then the walk from the arrival node to the destination, all
        on open ground. The cheapest edge cost alone no longer wins:
        the cheapest priced total wins, so a dear edge next door can
        beat a cheap edge across the zone. A node without coordinates
        contributes a zero walk on its side. Edges are directed; only
        an edge whose endpoint nodes sit in the two zones counts. No
        multi-hop routing in the compiler reference: since fix pass
        9 Wave B the runtime legSeconds prices through the router's
        multi-hop solve, so this direct-edge figure is a lower
        bound reference, not a mirror of the runtime price.
        The compiler is a fresh-state reference: every edge is
        priced with no requires check, since it cannot know the
        player's flight paths; the runtime prices the edge the
        player can actually use."""
        best = None
        for edge, from_node, to_node in self._transit_edges_between(
                from_zone, to_zone):
            cost = self._edge_seconds(edge, from_node, to_node)
            if cost is None:
                continue
            total = cost
            if from_node.get("x") is not None and \
                    from_node.get("y") is not None:
                total += self._leg_seconds(
                    start, (from_node["x"], from_node["y"]),
                    GROUND_FACTOR_OPEN, zone_id=from_zone)
            if to_node.get("x") is not None and \
                    to_node.get("y") is not None:
                total += self._leg_seconds(
                    (to_node["x"], to_node["y"]), end,
                    GROUND_FACTOR_OPEN, zone_id=to_zone)
            if best is None or total < best:
                best = total
        return best

    def _path_seconds(self, start, end, factor, dungeon_id):
        """Time for one leg of the reference path, or None when no
        path exists. Same-zone legs ride on the ground. A cross-zone
        leg prices through the travel graph; with no transit edge it
        has no path, never a straight-line ground estimate (plan 2.7
        coordinate contract). A dungeon quest uses the fixed entry
        cost, matching the runtime legSeconds Pickup and Running
        branch; the reference estimate assumes the dungeon is
        reachable."""
        if start is None or end is None:
            return 0.0
        if start[2] == end[2]:
            return self._leg_seconds(start, end, factor)
        if dungeon_id is not None:
            return DUNGEON_ENTRY_SECONDS
        return self._transit_seconds(start[2], end[2], start, end)

    def _pairs_ground_seconds(self, from_node, to_node):
        """Ground walk seconds between two nodes, mirroring
        TravelRouter.groundSeconds exactly (per-axis yard
        conversion from the shared zone's dimensions, Euclidean
        distance via sqrt of squares, not hypot, so the float
        result matches the runtime bit for bit at the same
        inputs). Both nodes sit in one zone (the caller only pairs
        same-zone nodes), so the from node's zone supplies the
        rect."""
        dx = to_node["x"] - from_node["x"]
        dy = to_node["y"] - from_node["y"]
        dist = self._ground_yards(dx, dy, from_node.get("zone_id"))
        return dist * GROUND_FACTOR_OPEN / GROUND_SPEED_YPS

    def travel_seconds_for_quest(self, quest):
        """Travel for the full reachable path, plan Section 2.6 Step 3
        and O-19: giver to every objective in order to turn-in. A leg
        with no path makes the whole travel unavailable (None), never
        a straight-line ground estimate. Missing legs fall back to the
        nearest known point: no giver means the trip starts at the
        first objective, no turn-in means it ends at the giver."""
        if quest["dungeon_id"] is not None:
            factor = GROUND_FACTOR_INDOOR
        else:
            factor = GROUND_FACTOR_OPEN
        zone = quest["zone_id"]
        giver = None
        if quest["giver_x"] is not None and quest["giver_y"] is not None:
            giver_zone = quest["giver_zone_id"] if \
                quest["giver_zone_id"] is not None else zone
            giver = (quest["giver_x"], quest["giver_y"], giver_zone)
        points = []
        for obj in quest["objectives"]:
            if obj["x"] is not None and obj["y"] is not None:
                obj_zone = obj["zone_id"] if obj["zone_id"] is not None \
                    else zone
                points.append((obj["x"], obj["y"], obj_zone))
        turnin = None
        if quest["turnin_x"] is not None and quest["turnin_y"] is not None:
            turnin_zone = quest["turnin_zone_id"] if \
                quest["turnin_zone_id"] is not None else zone
            turnin = (quest["turnin_x"], quest["turnin_y"], turnin_zone)
        waypoints = []
        if giver is not None:
            waypoints.append(giver)
        waypoints.extend(points)
        if turnin is not None:
            waypoints.append(turnin)
        elif giver is not None:
            waypoints.append(giver)
        if len(waypoints) < 2:
            return 0.0
        total = 0.0
        for index in range(len(waypoints) - 1):
            leg = self._path_seconds(waypoints[index],
                                     waypoints[index + 1], factor,
                                     quest["dungeon_id"])
            if leg is None:
                return None
            total += leg
        return total

    def compute_objective_seconds(self):
        for quest in self.quests.values():
            total = 0
            for obj in quest["objectives"]:
                if obj["kind"] == "kill":
                    total += KILL_SECONDS_PER_UNIT * obj["count"]
                elif obj["kind"] == "collect":
                    total += COLLECT_SECONDS_PER_UNIT * obj["count"]
                else:
                    total += INTERACT_SECONDS_PER_UNIT * obj["count"]
            total = min(total, OBJECTIVE_SECONDS_CAP)
            quest["objective_seconds"] = total
            quest["objective_seconds_is_estimate"] = True
            quest["turnin_seconds"] = TURNIN_SECONDS
            travel = self.travel_seconds_for_quest(quest)
            quest["travel_seconds"] = \
                round4(travel) if travel is not None else None
            quest["travel_unavailable"] = travel is None
            if travel is None:
                quest["completion_seconds"] = None
            else:
                quest["completion_seconds"] = round4(
                    total + TURNIN_SECONDS + quest["travel_seconds"])

    def newly_unlocks(self, source_id, target_id, already, counted):
        """True when completing the chain newly makes target eligible.
        already holds the completed set the runtime tests against; the
        compiled values are a fresh-state reference, so that set is
        empty here (nothing is completed yet). A prereq group already
        satisfied by a completed quest counts zero, since source adds
        nothing for that group. The target must have every group
        satisfied by the completed set plus source itself plus targets
        already counted in earlier hops, and at least one group newly
        satisfied by source or a counted target. A group empty in the
        source is satisfied vacuously. No group is inferred from
        prev_quest_id: a chain link is not a prerequisite (plan 2.3),
        matching the runtime, which tests prereq groups only."""
        target = self.quests[target_id]
        available = set(already)
        available.add(source_id)
        available.update(counted)
        groups = [list(group) for group in target["prereq_groups"]]
        if not groups:
            return False
        newly = False
        for group in groups:
            if not group:
                # A group empty in the source is satisfied vacuously.
                continue
            satisfied_by_already = any(m in already for m in group)
            satisfied_by_available = any(m in available for m in group)
            if not satisfied_by_available:
                return False
            if satisfied_by_available and not satisfied_by_already:
                newly = True
        return newly

    def compute_bridge_values(self):
        raw = {}
        # Bridge chains (live recompute optimization pass, Wave 2
        # lever 2): while the fresh-state walk below counts targets
        # per source, record the chain structure the runtime fast
        # path replays: per counted target its hop and its parents
        # (the source itself for targets in its downstream, plus
        # every quest counted in an earlier hop whose downstream
        # holds the target, which is exactly the set of unlockers
        # the walk's next layer can carry the target from). The
        # runtime walk stays authoritative: the shipped chain only
        # guides it, and any divergence under the current state
        # discards the guided result for the unmodified walk.
        bridge_max_hops = (LIVE_BRIDGE_MAX_HOPS
                           if self.band_max_level > BAND_MAX_LEVEL
                           else BRIDGE_MAX_HOPS)
        bridge_discounts = (LIVE_BRIDGE_DISCOUNTS
                            if self.band_max_level > BAND_MAX_LEVEL
                            else BRIDGE_DISCOUNTS)
        chain_entries = {}
        downstream_sets = {
            qid: set(quest["downstream_ids"])
            for qid, quest in self.quests.items()
        }
        for source_id in sorted(self.quests):
            contributions = {}
            # Fresh-state reference: the completed set is empty, the
            # same set the runtime tests against. Ancestors of the
            # source are not treated as completed; in the F4
            # partial-history case the source is in the log with its
            # prerequisite absent from completed, and the runtime
            # counts the unlock there.
            already = set()
            counted = set()
            layer = sorted(self.quests[source_id]["downstream_ids"])
            for hop in range(1, bridge_max_hops + 1):
                if not layer:
                    break
                counted_this_hop = []
                pending = []
                for current in layer:
                    if current in counted:
                        continue
                    if self.quests[current]["completion_seconds"] is None:
                        # No reachable path: the target contributes no
                        # bridge value and no bridge time, and its
                        # downstream is not explored from here. Crediting
                        # its XP with no time would be the O-19 spike.
                        continue
                    group_id = self.quests[current].get(
                        "exclusive_group_id")
                    if group_id is not None:
                        # Exclusive branch already taken: a target that
                        # shares its group with the source or with a
                        # target already counted cannot be taken after
                        # them, so it counts zero. It is not retried
                        # and its downstream is not explored from here,
                        # matching the runtime exclusiveConflict. The
                        # layer is sorted, so the lower-ID member wins.
                        conflict = False
                        if self.quests[source_id].get(
                                "exclusive_group_id") == group_id:
                            conflict = True
                        else:
                            for member in self.exclusive_groups.get(
                                    group_id, []):
                                if member != current and (
                                        member in counted or
                                        member in counted_this_hop):
                                    conflict = True
                                    break
                        if conflict:
                            continue
                    if self.newly_unlocks(source_id, current, already,
                                          counted):
                        target = self.quests[current]
                        xp_value = target["xp"] if target["xp_known"] else 0
                        discount = bridge_discounts[hop - 1]
                        contributions[current] = (
                            xp_value * discount,
                            target["completion_seconds"] * discount,
                            hop)
                        counted_this_hop.append(current)
                        parents = []
                        if current in downstream_sets[source_id]:
                            parents.append(source_id)
                        for parent_id in sorted(counted):
                            if current in downstream_sets[parent_id]:
                                parents.append(parent_id)
                        chain_entries.setdefault(source_id, []).append({
                            "t": current,
                            "h": hop,
                            "p": sorted(parents),
                        })
                    else:
                        # Not yet satisfiable: retry at a later hop,
                        # when more of the chain has been counted.
                        pending.append(current)
                counted.update(counted_this_hop)
                next_set = set(pending)
                for cid in counted_this_hop:
                    next_set.update(self.quests[cid]["downstream_ids"])
                layer = sorted(next_set)
            raw[source_id] = contributions
        # Finish the bridge chains table: the reverse index is the
        # exact transpose of the chains (every quest mapped to the
        # sorted sources whose chain contains it as a target),
        # bound_xp is the undiscounted base XP sum over a source's
        # chain targets (a closure bound for later waves), and
        # closures holds each source's full downstream closure
        # within bridge_max_hops, counted or not, which is the set
        # the runtime per-source cache watches for completion
        # changes. The table ships as its own FG.Data.bridgeChains
        # slot in BridgeChains.lua, outside the five emitted
        # tables, but its content is mixed into the
        # compute_data_version payload (fix pass 18, F-D2), so a
        # chains change does move the data version.
        reverse = {}
        bound_xp = {}
        total_entries = 0
        for source_id in sorted(chain_entries):
            entries = chain_entries[source_id]
            total_entries += len(entries)
            bound = 0
            for entry in entries:
                target = self.quests[entry["t"]]
                if target["xp_known"] and target["xp"] is not None:
                    bound += target["xp"]
                reverse.setdefault(entry["t"], []).append(source_id)
            bound_xp[source_id] = bound
        for quest_id in reverse:
            reverse[quest_id] = sorted(reverse[quest_id])
        closures = {}
        for source_id in sorted(self.quests):
            seen = {source_id}
            frontier = [source_id]
            closure = []
            for _ in range(bridge_max_hops):
                next_frontier = []
                for qid in frontier:
                    for did in self.quests[qid]["downstream_ids"]:
                        if did not in seen:
                            seen.add(did)
                            closure.append(did)
                            next_frontier.append(did)
                frontier = next_frontier
                if not frontier:
                    break
            if closure:
                closures[source_id] = sorted(closure)
        self.bridge_chains_table = {
            "chains": chain_entries,
            "reverse": reverse,
            "bound_xp": bound_xp,
            "closures": closures,
        }
        if bridge_max_hops != BRIDGE_MAX_HOPS:
            self.bridge_chains_table["max_hops"] = bridge_max_hops
        self.bridge_chains_stats = {
            "sources": len(chain_entries),
            "entries": total_entries,
            "reverse_size": len(reverse),
            "closures": len(closures),
        }
        # No dedup here: each quest keeps the full value of every
        # unlock it newly makes eligible. A shared unlock counts once
        # only when the Planner sums a cluster score
        # (Addon/Core/Planner.lua cluster loop), so no quest is
        # stripped to a leaf by the emitted fields.
        for qid in sorted(self.quests):
            value = sum(v for v, _, _ in raw[qid].values())
            time_value = sum(t for _, t, _ in raw[qid].values())
            self.quests[qid]["bridge_value"] = round4(value)
            self.quests[qid]["bridge_time_seconds"] = round4(time_value)

    def compute_clusters(self):
        # Live micro-hub clustering (fix pass 57): when zone_dimensions
        # are present, anchor each quest to its own zone (so cross-zone
        # shared-drop spawns like Dwarven Outfitters cannot pollute
        # another starter zone's cluster), measure distances in true
        # yards via zone_dimensions, and use complete-linkage
        # agglomerative merging bounded by CLUSTER_MAX_DIAMETER_YARDS
        # (300 yd) and CLUSTER_MAX_LEVEL_SPREAD (3 levels) with
        # matching dungeon_id. Dimension-less synthetic fixture inputs
        # keep the v1 10-map-unit rule so fixture contracts hold.
        use_micro_hubs = bool(self.zone_dimensions)
        points = {}
        for quest in self.quests.values():
            point = None
            q_zone = quest["zone_id"]
            g_zone = quest["giver_zone_id"]
            if use_micro_hubs:
                # Prefer an objective located inside the quest's own
                # zone (or giver zone).
                for obj in quest["objectives"]:
                    if obj["x"] is not None and obj["y"] is not None:
                        oz = (obj["zone_id"] if obj["zone_id"] is not None
                              else q_zone)
                        if oz == q_zone or (g_zone is not None and oz == g_zone):
                            point = (obj["x"], obj["y"], oz)
                            break
                # If no objective sits in the quest's zone (cross-zone
                # shared drop or delivery), anchor to the giver so the
                # quest stays in its real zone's hub.
                if point is None and quest["giver_x"] is not None and \
                        quest["giver_y"] is not None:
                    zone = g_zone if g_zone is not None else q_zone
                    point = (quest["giver_x"], quest["giver_y"], zone)
            if point is None:
                for obj in quest["objectives"]:
                    if obj["x"] is not None and obj["y"] is not None:
                        point = (obj["x"], obj["y"], obj["zone_id"]
                                 if obj["zone_id"] is not None
                                 else q_zone)
                        break
            if point is None and quest["giver_x"] is not None and \
                    quest["giver_y"] is not None:
                zone = g_zone if g_zone is not None else q_zone
                point = (quest["giver_x"], quest["giver_y"], zone)
            points[quest["quest_id"]] = point

        ids = sorted(points)
        groups = {}
        if use_micro_hubs:
            by_zone = {}
            for qid in ids:
                pt = points[qid]
                if pt is None:
                    self.quest_cluster[qid] = None
                    continue
                by_zone.setdefault(pt[2], []).append(qid)
            for z_id in sorted(by_zone, key=lambda v: (-1 if v is None else v)):
                z_qids = by_zone[z_id]
                dims = self.zone_dimensions.get(z_id)
                x_span = (dims["x_span"] if dims and dims.get("x_span")
                          else MAP_UNIT_YARDS * 100)
                y_span = (dims["y_span"] if dims and dims.get("y_span")
                          else MAP_UNIT_YARDS * 100)
                yard_pts = {}
                q_levels = {}
                q_dungeons = {}
                for qid in z_qids:
                    px, py, _ = points[qid]
                    yard_pts[qid] = (px / 100.0 * x_span, py / 100.0 * y_span)
                    q = self.quests[qid]
                    q_levels[qid] = int(q.get("quest_level") or q.get("level") or 1)
                    q_dungeons[qid] = q.get("dungeon_id")
                # Build all admissible pairs within the diameter and level bounds.
                pair_dists = {}
                cand_pairs = []
                for idx, left in enumerate(z_qids):
                    lx, ly = yard_pts[left]
                    ll = q_levels[left]
                    ld = q_dungeons[left]
                    for right in z_qids[idx + 1:]:
                        if ld != q_dungeons[right]:
                            continue
                        if abs(ll - q_levels[right]) > CLUSTER_MAX_LEVEL_SPREAD:
                            continue
                        rx, ry = yard_pts[right]
                        d_yd = math.hypot(lx - rx, ly - ry)
                        if d_yd <= CLUSTER_MAX_DIAMETER_YARDS:
                            pair_dists[(left, right)] = d_yd
                            cand_pairs.append((round(d_yd, 4), left, right))
                cand_pairs.sort()
                # Complete-linkage merge: merge two clusters only if every
                # cross-pair is within CLUSTER_MAX_DIAMETER_YARDS and the
                # combined level span is within CLUSTER_MAX_LEVEL_SPREAD.
                member_root = {qid: qid for qid in z_qids}
                cluster_members = {qid: [qid] for qid in z_qids}
                cluster_min_lvl = {qid: q_levels[qid] for qid in z_qids}
                cluster_max_lvl = {qid: q_levels[qid] for qid in z_qids}
                for _, left, right in cand_pairs:
                    rl = member_root[left]
                    rr = member_root[right]
                    if rl == rr:
                        continue
                    new_min = min(cluster_min_lvl[rl], cluster_min_lvl[rr])
                    new_max = max(cluster_max_lvl[rl], cluster_max_lvl[rr])
                    if new_max - new_min > CLUSTER_MAX_LEVEL_SPREAD:
                        continue
                    ml = cluster_members[rl]
                    mr = cluster_members[rr]
                    ok = True
                    for a in ml:
                        for b in mr:
                            key = (a, b) if a < b else (b, a)
                            if key not in pair_dists:
                                ok = False
                                break
                        if not ok:
                            break
                    if not ok:
                        continue
                    keep, drop = (rl, rr) if rl < rr else (rr, rl)
                    for qm in cluster_members[drop]:
                        member_root[qm] = keep
                    cluster_members[keep].extend(cluster_members[drop])
                    del cluster_members[drop]
                    cluster_min_lvl[keep] = new_min
                    cluster_max_lvl[keep] = new_max
                    del cluster_min_lvl[drop]
                    del cluster_max_lvl[drop]
                for root_id, members in cluster_members.items():
                    groups[root_id] = sorted(members)
        else:
            parent = {}

            def find(item):
                while parent[item] != item:
                    parent[item] = parent[parent[item]]
                    item = parent[item]
                return item

            def union(left, right):
                left_root = find(left)
                right_root = find(right)
                if left_root != right_root:
                    parent[max(left_root, right_root)] = min(left_root,
                                                             right_root)

            for qid in points:
                parent[qid] = qid
            for index, left in enumerate(ids):
                if points[left] is None:
                    continue
                for right in ids[index + 1:]:
                    if points[right] is None:
                        continue
                    if points[left][2] != points[right][2]:
                        continue
                    distance = math.hypot(points[left][0] - points[right][0],
                                          points[left][1] - points[right][1])
                    if distance <= CLUSTER_RADIUS:
                        union(left, right)
            for qid in ids:
                if points[qid] is None:
                    self.quest_cluster[qid] = None
                    continue
                groups.setdefault(find(qid), []).append(qid)
        for members in groups.values():
            cluster_id = "c%d" % min(members)
            for qid in members:
                self.quest_cluster[qid] = cluster_id
                self.quests[qid]["cluster_id"] = cluster_id
        self.clusters = {}
        for members in groups.values():
            cluster_id = "c%d" % min(members)
            self.clusters[cluster_id] = sorted(members)
        for cluster_id, members in sorted(self.clusters.items()):
            if len(members) == 1:
                qid = members[0]
                self.warn("single_quest_cluster", qid,
                          "cluster %s holds only quest %d and no nearby "
                          "objective, possible data gap or genuinely "
                          "isolated quest" % (cluster_id, qid))

    def compute_dungeon_prereqs(self):
        for dungeon in self.dungeons.values():
            shared = set()
            dungeon_only = set()
            queue = []
            for qid in dungeon["quest_ids"]:
                if qid in self.quests:
                    queue.extend(self.quests[qid]["prereq_groups"])
            seen = set()
            flat = []
            for group in queue:
                flat.extend(group)
            queue = sorted(set(flat))
            while queue:
                current = queue.pop(0)
                if current in seen or current not in self.quests:
                    continue
                seen.add(current)
                if current in self.overworld_valuable:
                    shared.add(current)
                else:
                    dungeon_only.add(current)
                # Traverse ancestors behind shared quests too: a
                # transitive prerequisite behind a shared quest is
                # still a dungeon prerequisite, classified on its own
                # overworld value.
                parent = self.quests[current]
                nxt = []
                for group in parent["prereq_groups"]:
                    nxt.extend(group)
                for item in nxt:
                    if item not in seen:
                        queue.append(item)
                queue.sort()
            dungeon["prerequisite_ids"] = sorted(shared)
            dungeon["shared_prerequisite_ids"] = sorted(shared)
            dungeon["dungeon_only_prerequisite_ids"] = sorted(dungeon_only)

    def mark_band_boundary(self):
        for quest in self.quests.values():
            quest["in_band"] = quest["level"] <= self.band_max_level
            if not quest["in_band"]:
                self.retained_ids.append(quest["quest_id"])
        self.retained_ids.sort()

    def apply_capture_overrides(self):
        """Apply calibrated objective and travel medians from capture_patch.json."""
        patch = self.capture_patch
        if not isinstance(patch, dict):
            return
        quest_secs = patch.get("quest_completion_seconds", {})
        if isinstance(quest_secs, dict):
            for qid_raw, entry in quest_secs.items():
                try:
                    qid = int(qid_raw)
                except (TypeError, ValueError):
                    self.coercion_skips[
                        "capture_patch_malformed_quest_keys"] += 1
                    continue
                if qid in self.quests and isinstance(entry, dict):
                    med = entry.get("median_seconds")
                    if isinstance(med, (int, float)) and med >= 0:
                        # Fix pass 7 Wave D (flagged cross-boundary
                        # change; the non-travel sections of this
                        # file belong to Wave E): the capture median
                        # is an accept-to-ready span. It calibrates
                        # objective_seconds, and completion_seconds
                        # is recomputed from its definition (travel
                        # plus objective plus turnin, Step 5). The
                        # span is never written into
                        # completion_seconds directly.
                        quest = self.quests[qid]
                        quest["objective_seconds"] = round4(med)
                        quest["objective_seconds_is_estimate"] = False
                        if quest.get("travel_seconds") is None:
                            quest["completion_seconds"] = None
                        else:
                            quest["completion_seconds"] = round4(
                                quest["objective_seconds"]
                                + quest["turnin_seconds"]
                                + quest["travel_seconds"])
        edge_secs = patch.get("travel_edge_seconds", {})
        if isinstance(edge_secs, dict):
            for edge in self.travel_edges:
                key = "%s->%s" % (edge.get("from_node_id"), edge.get("to_node_id"))
                entry = edge_secs.get(key)
                if isinstance(entry, dict):
                    med = entry.get("median_seconds")
                    n = entry.get("n", 0)
                    if isinstance(med, (int, float)) and med >= 0:
                        edge["cost_seconds"] = round4(med)
                        edge["source"] = "capture median (n=%d)" % int(n)
        # Fix pass 7 Wave E: edge medians change the price of travel
        # legs that compute_objective_seconds already derived travel
        # from, and quest medians change objective_seconds, so every
        # quest's travel_seconds and completion_seconds are refreshed
        # from the calibrated inputs here. run() applies overrides
        # before compute_bridge_values, so bridge_value and
        # bridge_time_seconds derive from calibrated values too
        # (data-ingest F10: derived fields were left stale).
        for quest in self.quests.values():
            travel = self.travel_seconds_for_quest(quest)
            quest["travel_seconds"] = \
                round4(travel) if travel is not None else None
            quest["travel_unavailable"] = travel is None
            if travel is None:
                quest["completion_seconds"] = None
            else:
                quest["completion_seconds"] = round4(
                    quest["objective_seconds"]
                    + quest["turnin_seconds"]
                    + quest["travel_seconds"])

    # -- Step 6: apply RouteHints -------------------------------------------
    def apply_hints(self):
        chain_ids = set()
        zone_ids = set()
        for quest in self.quests.values():
            if quest["chain_id"] is not None:
                chain_ids.add(quest["chain_id"])
            zone_ids.add(quest["zone_id"])
        for hint in self.hints:
            self.apply_hint(hint, chain_ids, zone_ids)
        self.fail_if_errors()

    def apply_hint(self, hint, chain_ids, zone_ids):
        if not isinstance(hint, dict):
            self.error("malformed_hints", "each hint must be a mapping")
            return
        hint_id = hint.get("hint_id")
        if not isinstance(hint_id, str) or not hint_id:
            self.error("malformed_hints",
                       "each hint needs a string hint_id")
            return
        for field in ("reason", "author", "date"):
            if not isinstance(hint.get(field), str) or not hint.get(field):
                self.error("malformed_hints",
                           "hint %s lacks a %s" % (hint_id, field))
                return
        scope_type = hint.get("scope_type")
        scope_id = hint.get("scope_id")
        action = hint.get("action")
        if scope_type not in ("quest", "chain", "zone", "dungeon"):
            self.error("malformed_hints",
                       "hint %s: scope_type must be quest, chain, zone, or "
                       "dungeon" % hint_id)
            return
        if action not in ("include", "exclude", "prefer", "avoid"):
            self.error("malformed_hints",
                       "hint %s: action must be include, exclude, prefer, "
                       "or avoid" % hint_id)
            return
        if action in ("include", "exclude") and \
                hint.get("weight_adjust") is not None:
            self.error("malformed_hints",
                       "hint %s: weight_adjust is only for prefer or avoid"
                       % hint_id)
            return
        if scope_type == "quest":
            if isinstance(scope_id, bool) or not isinstance(scope_id, int) \
                    or scope_id not in self.quests:
                self.error("hint_unknown_scope",
                           "hint %s references quest %r, which does not "
                           "exist" % (hint_id, scope_id))
                return
            targets = [scope_id]
        elif scope_type == "chain":
            if scope_id not in chain_ids:
                self.error("hint_unknown_scope",
                           "hint %s references chain %r, which does not "
                           "exist" % (hint_id, scope_id))
                return
            targets = [q["quest_id"] for q in self.quests.values()
                       if q["chain_id"] == scope_id]
        elif scope_type == "zone":
            if isinstance(scope_id, bool) or not isinstance(scope_id, int) \
                    or scope_id not in zone_ids:
                self.error("hint_unknown_scope",
                           "hint %s references zone %r, which does not "
                           "exist" % (hint_id, scope_id))
                return
            targets = [q["quest_id"] for q in self.quests.values()
                       if q["zone_id"] == scope_id]
        else:
            if scope_id not in self.dungeons:
                self.error("hint_unknown_scope",
                           "hint %s references dungeon %r, which does not "
                           "exist" % (hint_id, scope_id))
                return
            # A dungeon hint touches the dungeon outcome quests plus
            # their prerequisites, so it has an observable target list
            # instead of recording itself as applied with no targets.
            dungeon = self.dungeons[scope_id]
            targets = sorted(set(dungeon["quest_ids"])
                             | set(dungeon.get("prerequisite_ids", []))
                             | set(dungeon.get(
                                 "dungeon_only_prerequisite_ids", [])))
        self.applied_hints.append({
            "hint_id": hint_id,
            "scope_type": scope_type,
            "scope_id": scope_id,
            "action": action,
            "weight_adjust": hint.get("weight_adjust"),
            "reason": hint["reason"],
            "author": hint["author"],
            "date": hint["date"],
            "expires": hint.get("expires"),
        })
        for qid in targets:
            quest = self.quests[qid]
            quest.setdefault("hint_ids", []).append(hint_id)
            if action == "exclude":
                quest["excluded_by_hint"] = True
            elif action == "include":
                quest["included_by_hint"] = True
            elif action in ("prefer", "avoid"):
                quest["hint_weight_adjust"] = hint.get("weight_adjust")

    # -- Step 7: emit --------------------------------------------------------
    def quest_lua(self, quest):
        qid = quest["quest_id"]
        table = {
            "name": quest["name"],
            "min_level": quest["min_level"],
            "min_level_known": quest.get("min_level_known", True),
            "level": quest["level"],
            "quest_level": quest["level"],
            "faction": quest["faction"],
            "zone_id": quest["zone_id"],
            "objectives": [objective_lua(obj)
                           for obj in quest["objectives"]],
            "prev_quest_id": quest["prev_quest_id"],
            "prereq_groups": [list(group)
                              for group in quest["prereq_groups"]],
            "downstream_ids": list(quest["downstream_ids"]),
            "is_leaf": quest["is_leaf"],
            "unlock_depth": quest["unlock_depth"],
            "bridge_value": quest["bridge_value"],
            "bridge_time_seconds": quest["bridge_time_seconds"],
            "objective_seconds": quest["objective_seconds"],
            "objective_seconds_is_estimate":
                quest.get("objective_seconds_is_estimate", True),
            "turnin_seconds": quest["turnin_seconds"],
            "travel_seconds": quest["travel_seconds"],
            "completion_seconds": quest["completion_seconds"],
            "eligibility_unknown": qid in self.unknown_ids,
            "excluded_from_planning": quest["excluded_from_planning"],
            "excluded_by_hint": quest.get("excluded_by_hint", False),
            "in_band": quest["in_band"],
            "is_repeatable": quest["is_repeatable"],
            "has_giver_coords": quest["has_giver_coords"],
            "has_objective_coords": quest["has_objective_coords"],
            "xp_known": quest["xp_known"],
            "source_version": quest["source_version"]
            if quest["source_version"] else self.source_version,
        }
        if quest["xp_known"]:
            table["xp"] = quest["xp"]
            table["base_xp"] = quest["xp"]
        if quest["class_id"] is not None:
            table["class_id"] = quest["class_id"]
        if quest.get("class_ids") is not None:
            table["class_ids"] = list(quest["class_ids"])
        if quest["race_id"] is not None:
            table["race_id"] = quest["race_id"]
        if quest.get("race_ids") is not None:
            table["race_ids"] = list(quest["race_ids"])
        if quest["max_useful_level"] is not None:
            table["max_useful_level"] = quest["max_useful_level"]
        if quest.get("required_max_level") is not None:
            table["required_max_level"] = quest["required_max_level"]
        # Fix pass 9 Wave A (F02 data half): source availability
        # fields, emitted only when the ingest carried a real value.
        if quest.get("required_skill") is not None:
            table["required_skill"] = dict(quest["required_skill"])
        if quest.get("required_min_rep") is not None:
            table["required_min_rep"] = dict(quest["required_min_rep"])
        if quest.get("required_max_rep") is not None:
            table["required_max_rep"] = dict(quest["required_max_rep"])
        if quest.get("parent_quest") is not None:
            table["parent_quest"] = quest["parent_quest"]
        if quest.get("required_spell") is not None:
            table["required_spell"] = quest["required_spell"]
        if quest.get("required_specialization") is not None:
            table["required_specialization"] = \
                quest["required_specialization"]
        if quest.get("available_until_completed") is not None:
            table["available_until_completed"] = \
                quest["available_until_completed"]
        if quest.get("available_starting_with") is not None:
            table["available_starting_with"] = \
                quest["available_starting_with"]
        if quest.get("required_ranks"):
            table["required_ranks"] = [dict(r)
                                       for r in quest["required_ranks"]]
        if quest.get("disabled_by_quest") is not None:
            table["disabled_by_quest"] = quest["disabled_by_quest"]
        # Frontier pollution fields (fix pass 10 Wave 2),
        # emitted only when true, like the availability fields
        # above: a plain quest carries neither key.
        if quest.get("is_event"):
            table["is_event"] = True
        if quest.get("bag_delivery") and quest.get("xp_known") and (quest.get("xp") or 0) > 0:
            table["bag_delivery"] = True
        if quest.get("source_unavailable"):
            table["source_unavailable"] = True
        if quest.get("is_group"):
            table["is_group"] = True
        if quest.get("sort_id") is not None:
            table["sort_id"] = quest["sort_id"]
        if quest.get("faction_stops"):
            table["faction_stops"] = quest["faction_stops"]
        if quest["giver_npc_id"] is not None:
            table["giver_npc_id"] = quest["giver_npc_id"]
        if quest.get("giver_npc_name") is not None:
            table["giver_npc_name"] = quest["giver_npc_name"]
        # Fix pass 9 Wave A (F13 data half): the starter entity
        # kind and name, so the runtime has one uniform field for
        # npc, object, and item starters alike.
        if quest.get("giver_kind") is not None:
            table["giver_kind"] = quest["giver_kind"]
        if quest.get("giver_entity_name") is not None:
            table["giver_entity_name"] = quest["giver_entity_name"]
        if quest["giver_x"] is not None:
            table["giver_x"] = quest["giver_x"]
        if quest["giver_y"] is not None:
            table["giver_y"] = quest["giver_y"]
        if quest["giver_zone_id"] is not None:
            table["giver_zone_id"] = quest["giver_zone_id"]
        if quest["turnin_npc_id"] is not None:
            table["turnin_npc_id"] = quest["turnin_npc_id"]
        if quest.get("turnin_npc_name") is not None:
            table["turnin_npc_name"] = quest["turnin_npc_name"]
        if quest["turnin_x"] is not None:
            table["turnin_x"] = quest["turnin_x"]
        if quest["turnin_y"] is not None:
            table["turnin_y"] = quest["turnin_y"]
        if quest["turnin_zone_id"] is not None:
            table["turnin_zone_id"] = quest["turnin_zone_id"]
        if quest["exclusive_group_id"] is not None:
            table["exclusive_group_id"] = quest["exclusive_group_id"]
        if quest["dungeon_id"] is not None:
            table["dungeon_id"] = quest["dungeon_id"]
        if quest["chain_id"] is not None:
            table["chain_id"] = quest["chain_id"]
        if quest.get("cluster_id") is not None:
            table["cluster_id"] = quest["cluster_id"]
        if quest.get("travel_unavailable"):
            table["travel_unavailable"] = True
        if quest.get("hint_ids"):
            table["hint_ids"] = sorted(quest["hint_ids"])
        if quest.get("included_by_hint"):
            table["included_by_hint"] = True
        if quest.get("hint_weight_adjust") is not None:
            table["hint_weight_adjust"] = quest["hint_weight_adjust"]
        if quest["source_raw"]:
            table["source_raw"] = dict(quest["source_raw"])
        return table

    def build_item_sources(self):
        """Item source side table (Council Pass 5 step 4,
        Stage B): the ingest's item source evidence, emitted in
        the slot FG.Data.itemSources outside the five hashed
        tables, like the utility NPC tables. The content is the
        parsed input unchanged in shape: per item, the quests
        the extract proves reward it and one representative drop
        point per zone from its droppers' recorded spawns. The
        derived content joins the data version through the
        side_tables payload key (see emit)."""
        table = {}
        stats = {"entries": 0, "with_reward_quests": 0,
                 "with_drop_points": 0, "points": 0}
        for iid in sorted(self.item_sources):
            entry = self.item_sources[iid]
            out = {}
            if entry.get("reward_quests"):
                out["reward_quests"] = list(entry["reward_quests"])
                stats["with_reward_quests"] += 1
            if entry.get("drop_points"):
                out["drop_points"] = [dict(p)
                                      for p in entry["drop_points"]]
                stats["with_drop_points"] += 1
                stats["points"] += len(entry["drop_points"])
            table[iid] = out
            stats["entries"] += 1
        return table, stats

    def build_inns(self):
        """Compile-time inn table (fix pass 10 Wave 4): maps a bind
        location name, the string GetBindLocation returns, to the
        zone and coordinates of that place's innkeeper, so the
        runtime can resolve a hearth location on a cold start
        instead of waiting for a CONFIRM_BINDER event.

        Innkeepers are identifiable in the world data the compiler
        already consumes: quest giver, turn-in, and objective
        records carry NPC names and spawn coordinates from the
        QuestieDB NPC DB, and innkeepers are the NPCs whose name
        starts with "Innkeeper ". Each innkeeper's spawn is the
        most frequently recorded role-matched position for its
        NPC id (a tie means the spawn is not provable and the
        innkeeper is skipped).

        Fix pass 11 Wave F: the export also carries first class
        innkeeper records (the ingest identifies every NPC in the
        source by the same name prefix or by the npcFlags
        INNKEEPER bit, quest referenced or not, and emits each
        one's real spawn list plus the signals that fired). Those
        records are unioned with the quest role sightings above:
        the same NPC seen both ways is one innkeeper, and each
        listed spawn counts once, exactly like one role sighting.
        A record the ingest identified by flag alone may carry a
        name with no "Innkeeper " prefix; its presence in the
        export list is the identification, so the prefix check
        does not apply to it. A record with no usable spawn at
        all still counts as seen, and as unkeyed for want of a
        spawn. Every other honesty rule below is unchanged.

        A spawn keys the table only when exactly one bind name is
        derivable for it: the zone's area name for a capital inn,
        or the single location alias of a travel node in the same
        zone within INN_ALIAS_RADIUS. A name that ends up claimed
        by two different spawns is ambiguous and is dropped with
        every claimant, so the runtime's exact-match lookup can
        never resolve to the wrong inn. Innkeepers with no
        derivable name (Goldshire's, on this data: no named place
        in the export sits near the spawn) stay out of the table;
        the CONFIRM_BINDER write path remains their resolution.

        Fix pass 19, best effort faction attribution: a keyed
        point also carries faction when every export innkeeper
        record contributing to that point agrees on one mapped
        value (map_friendly_faction on the record's
        friendly_faction). Quest role sightings are not export
        records and contribute no faction evidence; a point whose
        contributors include no export record, or whose records
        disagree, ships with no faction field at all.
        """
        spawns = {}
        seen_without_spawn = set()

        def note_bucket(key, zone_id, x, y):
            bucket = spawns.setdefault(key, {})
            spot = (zone_id, round4(x), round4(y))
            bucket[spot] = bucket.get(spot, 0) + 1

        def note_spawn(npc_id, name, zone_id, x, y):
            if not isinstance(name, str) \
                    or not name.startswith("Innkeeper "):
                return
            if zone_id is None or not _valid_coord_pair(x, y):
                return
            key = npc_id if npc_id is not None else name
            note_bucket(key, zone_id, x, y)

        for quest in self.quests.values():
            note_spawn(quest["giver_npc_id"], quest["giver_npc_name"],
                       quest["giver_zone_id"] or quest["zone_id"],
                       quest["giver_x"], quest["giver_y"])
            note_spawn(quest["turnin_npc_id"],
                       quest["turnin_npc_name"],
                       quest["turnin_zone_id"] or quest["zone_id"],
                       quest["turnin_x"], quest["turnin_y"])
            for objective in quest["objectives"]:
                note_spawn(objective.get("target_npc_id"),
                           objective.get("target_npc_name"),
                           objective.get("zone_id"),
                           objective["x"], objective["y"])

        export_faction_by_key = {}
        for record in self.document.get("innkeepers") or []:
            if not isinstance(record, dict):
                continue
            npc_id = record.get("npc_id")
            name = record.get("name")
            key = npc_id if npc_id is not None else name
            if key is None:
                continue
            export_faction_by_key[key] = map_friendly_faction(
                record.get("friendly_faction"))
            noted = False
            spawn_list = record.get("spawns")
            if isinstance(spawn_list, list):
                for spot in spawn_list:
                    if not isinstance(spot, dict):
                        continue
                    zone_id = spot.get("zone_id")
                    if zone_id is None \
                            or not _valid_coord_pair(spot.get("x"),
                                                     spot.get("y")):
                        continue
                    note_bucket(key, zone_id, spot["x"], spot["y"])
                    noted = True
            if not noted:
                # A record with no spawn list rides on its own
                # first spawn style position, when it has one.
                zone_id = record.get("zone_id")
                if zone_id is not None \
                        and _valid_coord_pair(record.get("x"),
                                              record.get("y")):
                    note_bucket(key, zone_id,
                                record["x"], record["y"])
                    noted = True
            if not noted:
                seen_without_spawn.add(key)

        area_names = {}
        for key, value in self.document.get("area_names", {}).items():
            try:
                area_names[int(key)] = value
            except (TypeError, ValueError):
                self.coercion_skips[
                    "area_names_non_integer_keys"] += 1
                continue
        named_places = []
        for node in self.travel_nodes.values():
            for alias in node.get("location_aliases") or []:
                if node["zone_id"] is not None \
                        and _valid_coord_pair(node["x"], node["y"]):
                    named_places.append((alias, node["zone_id"],
                                         node["x"], node["y"]))

        by_name = {}
        unkeyed_reasons = {
            "no_spawn": 0,
            "tie": 0,
            "no_derivable_name": 0,
            "ambiguous_name": 0,
        }
        unkeyed = 0
        for key in sorted(seen_without_spawn):
            if key not in spawns:
                unkeyed += 1
                unkeyed_reasons["no_spawn"] += 1
        for key in sorted(spawns, key=str):
            bucket = spawns[key]
            ranked = sorted(bucket.items(),
                            key=lambda item: (-item[1], item[0]))
            if len(ranked) > 1 and ranked[0][1] == ranked[1][1]:
                unkeyed += 1
                unkeyed_reasons["tie"] += 1
                continue
            zone_id, x, y = ranked[0][0]
            candidates = set()
            if zone_id in CAPITAL_ZONE_IDS \
                    and zone_id in area_names:
                candidates.add(area_names[zone_id])
            for alias, place_zone, place_x, place_y in named_places:
                if place_zone == zone_id:
                    dx = place_x - x
                    dy = place_y - y
                    if dx * dx + dy * dy \
                            <= INN_ALIAS_RADIUS * INN_ALIAS_RADIUS:
                        candidates.add(alias)
            if len(candidates) != 1:
                unkeyed += 1
                unkeyed_reasons["no_derivable_name"] += 1
                continue
            by_name.setdefault(candidates.pop(), []).append(
                (zone_id, x, y, key))

        table = {}
        ambiguous = []
        for name in sorted(by_name):
            spots = sorted(set(
                (zone_id, x, y)
                for zone_id, x, y, _key in by_name[name]))
            if len(spots) > 1:
                ambiguous.append(name)
                unkeyed_reasons["ambiguous_name"] += len(spots)
                continue
            zone_id, x, y = spots[0]
            point = {"zone_id": zone_id, "x": x, "y": y}
            # Fix pass 19: attribute a faction only when every
            # export innkeeper record contributing to this point
            # agrees on one mapped value; disagreement or no
            # contributing record ships no faction.
            factions = {
                export_faction_by_key[key]
                for spot_zone, spot_x, spot_y, key in by_name[name]
                if (spot_zone, spot_x, spot_y) == spots[0]
                and key in export_faction_by_key}
            if len(factions) == 1:
                point["faction"] = factions.pop()
            table[name] = point
        stats = {
            "entries": len(table),
            "innkeepers_seen": len(spawns) + unkeyed_reasons["no_spawn"],
            "unkeyed": unkeyed,
            "unkeyed_reasons": unkeyed_reasons,
            "ambiguous_names": ambiguous,
        }
        return table, stats

    def build_utility_npcs(self):
        """Compile-time utility NPC tables (fix pass 12): repair
        NPCs, spirit healers, stable masters, class trainers, and vendors that
        sell ammunition, keyed by NPC id, from the export's first
        class records (tools/questiedb_ingest.py identifies them
        there by the signals recorded on each record: the
        npcFlags bits, the subName class word, and the item
        goods lists).

        Like the inn table, this is derived from the export
        alone and no planner input reads it; fix pass 51 hashes
        its derived content into the data version (the
        side_tables payload key). An entry ships only when the record carries
        at least one valid spawn (the (-1, -1) sentinel compiles
        out under the same _valid_coord_pair rule as quest
        coordinates); a record with no usable spawn is counted
        in the stats as no_spawn and ships nothing, because a
        location table entry with no location would be an
        invented one. The entry's position is the record's own
        first spawn pick; the full spawn list rides along so a
        later surfacing pass can choose per spawn. Class
        trainers carry their class word exactly as the source
        subName states it; ammo vendors carry the projectile
        item ids that prove the goods signal. Fix pass 19: every
        entry also carries faction, mapped from the export
        record's friendly_faction by map_friendly_faction, so
        the runtime can filter out NPCs hostile to the player.
        """
        classes = (
            ("repair", "repair_npcs"),
            ("spirit_healers", "spirit_healers"),
            ("stable_masters", "stable_masters"),
            ("class_trainers", "class_trainers"),
            ("ammo_vendors", "ammo_vendors"),
        )
        table = {}
        stats = {}
        for slot, key in classes:
            entries = {}
            seen = 0
            no_spawn = 0
            for record in self.document.get(key) or []:
                if not isinstance(record, dict):
                    continue
                npc_id = record.get("npc_id")
                if not isinstance(npc_id, int):
                    continue
                seen += 1
                spawns = []
                spawn_list = record.get("spawns")
                if isinstance(spawn_list, list):
                    for spot in spawn_list:
                        if not isinstance(spot, dict):
                            continue
                        zone_id = spot.get("zone_id")
                        if zone_id is None or not _valid_coord_pair(
                                spot.get("x"), spot.get("y")):
                            continue
                        spawns.append({
                            "zone_id": zone_id,
                            "x": round4(spot["x"]),
                            "y": round4(spot["y"]),
                        })
                if not spawns:
                    no_spawn += 1
                    continue
                zone_id = record.get("zone_id")
                if zone_id is None or not _valid_coord_pair(
                        record.get("x"), record.get("y")):
                    zone_id = spawns[0]["zone_id"]
                    pos_x, pos_y = spawns[0]["x"], spawns[0]["y"]
                else:
                    pos_x, pos_y = round4(record["x"]), \
                        round4(record["y"])
                entry = {
                    "name": record.get("name"),
                    "zone_id": zone_id,
                    "x": pos_x,
                    "y": pos_y,
                    "spawns": spawns,
                    "signals": list(record.get("signals") or []),
                    # Fix pass 19: every shipped entry carries
                    # its faction, mapped from the export's
                    # friendly_faction (see map_friendly_faction);
                    # absence maps to "Hostile".
                    "faction": map_friendly_faction(
                        record.get("friendly_faction")),
                }
                if record.get("subname") is not None:
                    entry["subname"] = record["subname"]
                if record.get("class") is not None:
                    entry["class"] = record["class"]
                if record.get("projectile_item_ids"):
                    entry["projectile_item_ids"] = list(
                        record["projectile_item_ids"])
                entries[npc_id] = entry
            # Older fixtures do not carry healer evidence. Preserve
            # their original payload and data version.
            if slot != "spirit_healers" or key in self.document:
                table[slot] = entries
            stats[slot] = {
                "seen": seen,
                "shipped": len(entries),
                "no_spawn": no_spawn,
            }
        return table, stats

    def build_pets(self):
        """Compile-time hunter pet tables (fix pass 14): tame-taught
        skills with their ranks and teacher beasts, pet families,
        and the teacher beasts themselves, mirroring
        build_utility_npcs. The three scraped CSVs
        (tools/inputs/pet_skills.csv, pet_families.csv,
        pet_beasts.csv, loaded by the load_pet_* functions) join
        against the export's first class pet_beasts records by NPC
        id only.

        Fix pass 18 (F-D2) mixed the content hashes of the
        three source CSVs into the data version, and fix pass 51
        hashes the derived Pets table content itself as well, so
        a pet-data change moves the version either way. A beast ships
        only with at least one valid spawn (the same
        _valid_coord_pair sentinel purge as utility NPCs); a
        wanted beast with no export record is counted unjoined,
        and one whose spawns all purge is counted no_spawn, and
        neither ships. The family that ships is always the
        Petopia family from pet_beasts.csv; when the warcraftdb
        cross-check family is present and differs, the conflict
        is recorded in the stats, never resolved silently. A
        skill rank's teachers are its CSV teacher ids restricted
        to shipped beasts, ascending; teaches on each beast is
        the inverse of those shipped lists, so a teacherless pair
        ships with an empty teacher list and is counted
        uncovered.
        """
        skills_csv = self.pet_skills or []
        families_csv = self.pet_families or {}
        beasts_csv = self.pet_beasts_csv or {}

        export_by_id = {}
        for record in self.document.get("pet_beasts") or []:
            if not isinstance(record, dict):
                continue
            npc_id = record.get("npc_id")
            if isinstance(npc_id, int) and not isinstance(
                    npc_id, bool):
                export_by_id[npc_id] = record

        beasts = {}
        unjoined = 0
        no_spawn = 0
        conflicts = []
        conflicts_pre_purge = 0
        provenance_split = {}
        for npc_id in sorted(beasts_csv):
            csv_row = beasts_csv[npc_id]
            record = export_by_id.get(npc_id)
            if record is None:
                unjoined += 1
                continue
            family_conflict = bool(
                csv_row["family_warcraftdb"]
                and csv_row["family_warcraftdb"]
                != csv_row["family_petopia"])
            if family_conflict:
                conflicts_pre_purge += 1
            spawns = []
            spawn_list = record.get("spawns")
            if isinstance(spawn_list, list):
                for spot in spawn_list:
                    if not isinstance(spot, dict):
                        continue
                    zone_id = spot.get("zone_id")
                    if zone_id is None or not _valid_coord_pair(
                            spot.get("x"), spot.get("y")):
                        continue
                    spawns.append({
                        "zone_id": zone_id,
                        "x": round4(spot["x"]),
                        "y": round4(spot["y"]),
                    })
            if not spawns:
                no_spawn += 1
                continue
            # Fix pass 18, F-D3: family conflicts are counted only
            # for beasts that actually ship (after the spawn purge
            # above); the pre-purge count is kept separately.
            if family_conflict:
                conflicts.append({
                    "npc_id": npc_id,
                    "petopia": csv_row["family_petopia"],
                    "warcraftdb": csv_row["family_warcraftdb"],
                })
            zone_id = record.get("zone_id")
            if zone_id is None or not _valid_coord_pair(
                    record.get("x"), record.get("y")):
                zone_id = spawns[0]["zone_id"]
                pos_x, pos_y = spawns[0]["x"], spawns[0]["y"]
            else:
                pos_x, pos_y = round4(record["x"]), \
                    round4(record["y"])
            entry = {
                "name": record.get("name"),
                "family": csv_row["family_petopia"],
                "zone_id": zone_id,
                "x": pos_x,
                "y": pos_y,
                "spawns": spawns,
                "provenance": csv_row["provenance"],
                "teaches": [],
            }
            if isinstance(record.get("min_level"), int):
                entry["min_level"] = record["min_level"]
            if isinstance(record.get("max_level"), int):
                entry["max_level"] = record["max_level"]
            if csv_row["attack_speed"] is not None:
                entry["attack_speed"] = csv_row["attack_speed"]
            beasts[npc_id] = entry
            provenance_split[csv_row["provenance"]] = \
                provenance_split.get(csv_row["provenance"], 0) + 1

        skills = {}
        pairs_total = 0
        pairs_covered = 0
        uncovered = []
        teachers_listed = 0
        teachers_shipped = 0
        for row in skills_csv:
            pairs_total += 1
            teachers_listed += len(row["teacher_ids"])
            teachers = [tid for tid in row["teacher_ids"]
                        if tid in beasts]
            teachers_shipped += len(teachers)
            if teachers:
                pairs_covered += 1
            else:
                uncovered.append({"skill": row["skill"],
                                  "rank": row["rank"]})
            skill_entry = skills.setdefault(row["skill"], {
                "learnable_families": list(row["learnable_families"]),
                "ranks": {},
            })
            skill_entry["ranks"][row["rank"]] = {
                "pet_level": row["pet_level"],
                "tp_cost": row["tp_cost"],
                "teachers": teachers,
            }
            for tid in teachers:
                beasts[tid]["teaches"].append(
                    {"skill": row["skill"], "rank": row["rank"]})
        for entry in beasts.values():
            entry["teaches"].sort(
                key=lambda t: (t["skill"], t["rank"]))

        families = {}
        for name in sorted(families_csv):
            fam = families_csv[name]
            entry = {
                "damage": fam["damage"],
                "health": fam["health"],
                "armor": fam["armor"],
                "diet": list(fam["diet"]),
            }
            if fam["signature"]:
                entry["signature"] = fam["signature"]
            families[name] = entry

        table = {"skills": skills, "families": families,
                 "beasts": beasts}
        stats = {
            "pairs_total": pairs_total,
            "pairs_covered": pairs_covered,
            "pairs_uncovered": uncovered,
            "teachers_listed": teachers_listed,
            "teachers_shipped": teachers_shipped,
            "beasts_wanted": len(beasts_csv),
            "beasts_shipped": len(beasts),
            "beasts_unjoined": unjoined,
            "beasts_no_spawn": no_spawn,
            "family_conflicts": conflicts,
            "family_conflicts_pre_purge": conflicts_pre_purge,
            "provenance": provenance_split,
        }
        return table, stats

    def build_zones_table(self):
        """The Zones table content, derived from the input
        document's zone blocks. Extracted in fix pass 51 so emit
        can hash the content into the data version before the
        version is computed; the emitted Zones.lua is built from
        exactly this table."""
        zones = {
            "zone_to_uimap": {
                int(k): v for k, v in
                self.document.get("zone_to_uimap", {}).items()
            },
            "subzone_to_parent": {
                int(k): v for k, v in
                self.document.get("subzone_to_parent", {}).items()
            },
            "uimap_to_area": {
                int(k): v for k, v in
                self.document.get("uimap_to_area", {}).items()
            },
            "area_names": {
                int(k): v for k, v in
                self.document.get("area_names", {}).items()
            },
            # Fix pass 9 Wave A (F07 data half): per-zone world
            # dimensions from the export's UiMapAssignment
            # rects, keyed by the same area ids as area_names.
            "zone_dimensions": {
                int(k): {"x_span": v.get("x_span"),
                         "y_span": v.get("y_span")}
                for k, v in
                self.document.get("zone_dimensions", {}).items()
                if isinstance(v, dict)
            },
        }
        if self.band_max_level > BAND_MAX_LEVEL:
            # Zone lethality floor (15th percentile quest level of
            # non-dungeon, non-event, non-repeatable combat quests per
            # zone; capitals are always 1). Used by TravelRouter to
            # avoid overland corpse-runs through high-level zones.
            capitals = set(CAPITAL_ZONE_IDS)
            combat_by_zone = {}
            all_by_zone = {}
            for quest in self.quests.values():
                if quest.get("dungeon_id") or quest.get("is_event") \
                        or quest.get("is_repeatable"):
                    continue
                zid = quest.get("zone_id")
                lvl = quest.get("level")
                if zid is None or lvl is None:
                    continue
                all_by_zone.setdefault(zid, []).append(lvl)
                objs = quest.get("objectives") or []
                if any(o.get("kind") in ("kill", "collect") for o in objs):
                    combat_by_zone.setdefault(zid, []).append(lvl)
            zone_min_levels = {}
            for zid in sorted(set(zones["area_names"]) | set(all_by_zone)):
                if zid in capitals:
                    zone_min_levels[zid] = 1
                    continue
                lvls = sorted(combat_by_zone.get(zid)
                              or all_by_zone.get(zid) or [])
                if lvls:
                    idx = int(0.15 * (len(lvls) - 1))
                    zone_min_levels[zid] = lvls[idx]
            zones["zone_min_levels"] = zone_min_levels

            # Macro-continent mapping derived from overland zone_border
            # and tram/local-ferry connectivity so the planner can
            # distinguish same-continent zone transitions from
            # cross-ocean hops.
            adj = {}
            for edge in self.travel_edges:
                ekind = edge.get("kind")
                fid = edge.get("from_node_id")
                tid = edge.get("to_node_id")
                is_local_link = (
                    ekind == "zone_border"
                    or (isinstance(fid, str) and fid.startswith("tram_"))
                    or {fid, tid} == {"boat_ruttheran", "boat_auberdine"}
                )
                if not is_local_link:
                    continue
                fn = self.travel_nodes.get(fid)
                tn = self.travel_nodes.get(tid)
                if fn is None or tn is None:
                    continue
                za, zb = fn.get("zone_id"), tn.get("zone_id")
                if za is not None and zb is not None:
                    adj.setdefault(za, set()).add(zb)
                    adj.setdefault(zb, set()).add(za)
            seen = set()
            zone_continents = {}
            for z in sorted(adj):
                if z in seen:
                    continue
                comp = []
                queue = [z]
                seen.add(z)
                while queue:
                    cur = queue.pop(0)
                    comp.append(cur)
                    for nb in sorted(adj.get(cur, [])):
                        if nb not in seen:
                            seen.add(nb)
                            queue.append(nb)
                comp_set = set(comp)
                if 1519 in comp_set or 1537 in comp_set:
                    label = "ek"
                elif 148 in comp_set or 1637 in comp_set:
                    label = "kalimdor"
                else:
                    label = "region_%d" % min(comp)
                for cz in comp:
                    zone_continents[cz] = label
            # Mount Hyjal (616) is on Kalimdor; isolated islands
            # (e.g. Zephras Isle 16593, Darkspear Islands 16606) get
            # distinct island labels so crossing to them counts as
            # leaving the current continent.
            if 616 in zones["area_names"] and 616 not in zone_continents:
                zone_continents[616] = "kalimdor"
            for zid in sorted(zones["area_names"]):
                if zid not in zone_continents and zid in zone_min_levels:
                    zone_continents[zid] = "island_%d" % zid
            zones["zone_continents"] = zone_continents
        return zones

    def build_tables(self):
        quests = {qid: self.quest_lua(self.quests[qid])
                  for qid in sorted(self.quests)}
        # Hash the alternate endpoint with its quest. A reader without
        # faction support must never offer the Horde contact to Alliance.
        for group in (self.quest_corrections or {}).get("faction_contacts", []):
            for qid in group["quest_ids"]:
                row = quests.get(qid)
                if row is None:
                    continue
                if row.get("giver_npc_id") != group["horde_npc"] or \
                        row.get("turnin_npc_id") != group["horde_npc"] or \
                        row.get("faction") not in ("Both", "Horde"):
                    raise CompileError([("contact_mismatch",
                                         "unexpected contact for quest %d" % qid)])
                row["alliance_contact"] = group["alliance"]
                row["faction"] = "Horde"
        prereqs = {
            "prereq_groups": {qid: [list(g) for g in
                                    self.quests[qid]["prereq_groups"]]
                              for qid in sorted(self.quests)},
            "prev_quest": {qid: self.quests[qid]["prev_quest_id"]
                           for qid in sorted(self.quests)
                           if self.quests[qid]["prev_quest_id"] is not None},
            "exclusive_groups": {gid: list(members) for gid, members in
                                 sorted(self.exclusive_groups.items())},
            "downstream_ids": {qid: list(self.quests[qid]["downstream_ids"])
                               for qid in sorted(self.quests)},
            "retained_for_value_only": {
                qid: [child for child in
                      self.quests[qid]["downstream_ids"]
                      if child in self.retained_ids]
                for qid in sorted(self.quests)
                if any(child in self.retained_ids for child in
                       self.quests[qid]["downstream_ids"])},
        }
        def _node_lua(node):
            tbl = {
                "kind": node["kind"],
                "zone_id": node["zone_id"],
                "x": node["x"],
                "y": node["y"],
                "cooldown_seconds": node["cooldown_seconds"],
                "requires": list(node["requires"]),
                "source": node["source"],
            }
            if node.get("name") is not None:
                tbl["name"] = node["name"]
            if node.get("npc_name") is not None:
                tbl["npc_name"] = node["npc_name"]
            if node.get("location_aliases"):
                tbl["location_aliases"] = list(node["location_aliases"])
            if node.get("faction") is not None:
                tbl["faction"] = node["faction"]
            return tbl

        travel = {
            "nodes": {node_id: _node_lua(node)
                      for node_id, node in sorted(self.travel_nodes.items())},
            "edges": [travel_edge_lua(edge) for edge in sorted(
                self.travel_edges,
                key=lambda e: (str(e.get("from_node_id")),
                               str(e.get("to_node_id"))))],
            "model": {
                "ground_speed_yps": GROUND_SPEED_YPS,
                "ground_factor_open": GROUND_FACTOR_OPEN,
                "ground_factor_dense": GROUND_FACTOR_DENSE,
                "ground_factor_indoor": GROUND_FACTOR_INDOOR,
                "flight_base_seconds": FLIGHT_BASE_SECONDS,
                "flight_pricing": FLIGHT_PRICING_MODEL,
                "flight_seconds_per_1000_yards":
                    FLIGHT_SECONDS_PER_1000_YARDS,
                "boat_default_seconds": BOAT_DEFAULT_SECONDS,
                "zone_border_penalty_seconds": ZONE_BORDER_PENALTY_SECONDS,
                "hearth_save_threshold_seconds":
                    HEARTH_SAVE_THRESHOLD_SECONDS,
                "status": "UNVERIFIED",
            },
        }
        if self.flight_links_stamp is not None:
            travel["model"]["flight_links"] = self.flight_links_stamp
        if self.wago_stamp is not None:
            travel["model"]["wago"] = self.wago_stamp
        if self.wago_taxi_speed is not None:
            travel["model"]["taxi_speed_yards_per_second"] = \
                self.wago_taxi_speed
        def _dungeon_entry(dungeon):
            entry = {
                "name": dungeon["name"],
                "min_level": dungeon["min_level"],
                "recommended_level": dungeon["recommended_level"],
                "quest_ids": list(dungeon["quest_ids"]),
                "prerequisite_ids": list(dungeon["prerequisite_ids"]),
                "shared_prerequisite_ids":
                    list(dungeon["shared_prerequisite_ids"]),
                "dungeon_only_prerequisite_ids":
                    list(dungeon["dungeon_only_prerequisite_ids"]),
            }
            if dungeon.get("area_id") is not None:
                entry["area_id"] = dungeon["area_id"]
            if dungeon.get("parent_zone") is not None:
                entry["parent_zone"] = dungeon["parent_zone"]
            if dungeon.get("instance_areas"):
                entry["instance_areas"] = {area: True for area in dungeon["instance_areas"]}
            for field in ("entrances", "activity_kind"):
                if field in dungeon:
                    entry[field] = dungeon[field]
            return entry

        dungeons = {
            "dungeons": {dungeon_id: _dungeon_entry(dungeon)
                         for dungeon_id, dungeon in sorted(self.dungeons.items())},
        }
        hints_table = {
            "version": self.hints_version,
            "hints": [hint_lua(hint) for hint in self.applied_hints],
        }
        tables = {
            "quests": quests,
            "prereqs": prereqs,
            "travel": travel,
            "dungeons": dungeons,
            "hints": hints_table,
        }
        counts = {
            "quests": len(self.quests),
            "in_band": sum(1 for q in self.quests.values()
                           if q["in_band"]),
            "retained_for_value_only": len(self.retained_ids),
            "dungeons": len(self.dungeons),
            "travel_nodes": len(self.travel_nodes),
            "travel_edges": len(self.travel_edges),
            "hints_applied": len(self.applied_hints),
            "clusters": len(self.clusters),
        }
        return tables, counts

    def compute_data_version(self, tables, bridge_chains=None,
                             side_tables=None):
        """Content-derived data version, plan Section 2.4 Step 7 and
        Resolution R-A. The contract, decided in fix pass 51: the
        version means "the shipped data content changed". The build
        suffix is the first 12 hex digits of the hash of a payload
        holding the compiler version, the pinned source identity,
        the parsed and derived table content (the five emitted
        tables, the BridgeChains content, and the Zones, Pets,
        Inns, UtilityNpcs, and ItemSources side table content),
        the values of
        the compiler constants that shape shipped output
        (XP_DECAY_TABLE, CAPITAL_ZONE_IDS, INN_ALIAS_RADIUS,
        FRIENDLY_FACTION_MAP), and the CRLF normalised hash of the
        warcraftdb XP corrections file. Emitted file bytes are
        never hashed, so a formatting-only emission change keeps
        the version. The Manifest is built after this hash and
        stays outside the payload by construction, so its stamps
        (including generated_at) cannot move the version. A
        timestamp-only rebuild hashes identically and keeps the
        version. No counter file is kept: a monotonic build number
        would need persistent state that differs across checkouts
        and would break byte-identical builds from different paths.

        Fix pass 18, F-D2: the BridgeChains table content and the
        content hashes of the three pet CSVs were mixed into the
        payload, so a chains or pet-data change moves the version.

        Fix pass 51: the whole-file RouteHints source hash
        (routehints_version) leaves the payload. The parsed hints
        table content stays hashed, so a hints content edit still
        moves the version while a comment or formatting edit to
        the hints source no longer does. The hints table is hashed
        without its embedded version stamp for the same reason:
        the stamp is that whole-file hash, and hashing it would
        keep the churn alive through the tables key. Before this
        pass the four side tables sat outside or in by proxy only,
        and the four named constants and the XP corrections file
        were not hashed at all (deep review 7, E1 and E2): shipped
        output changed with the version frozen."""
        payload_tables = dict(tables)
        if "hints" in payload_tables:
            payload_tables["hints"] = {
                "hints": payload_tables["hints"].get("hints", []),
            }
        output_shaping = {
            "xp_decay_table": XP_DECAY_TABLE,
            "capital_zone_ids": list(CAPITAL_ZONE_IDS),
            "inn_alias_radius": INN_ALIAS_RADIUS,
            "friendly_faction_map": FRIENDLY_FACTION_MAP,
        }
        if self.zone_dimensions:
            output_shaping["cluster_max_diameter_yards"] = \
                CLUSTER_MAX_DIAMETER_YARDS
            output_shaping["cluster_max_level_spread"] = \
                CLUSTER_MAX_LEVEL_SPREAD
        if self.band_max_level > BAND_MAX_LEVEL:
            output_shaping["bridge_max_hops"] = LIVE_BRIDGE_MAX_HOPS
            output_shaping["overworld_valuable_min_xp"] = \
                OVERWORLD_VALUABLE_MIN_XP
            output_shaping["overworld_valuable_min_level"] = \
                OVERWORLD_VALUABLE_MIN_LEVEL
        payload = {
            "compiler_version": COMPILER_VERSION,
            "source_version": self.source_version,
            "source_hash": self.source_hash,
            "tables": payload_tables,
            "output_shaping_constants": output_shaping,
        }
        if side_tables is not None:
            payload["side_tables"] = side_tables
        if bridge_chains is not None:
            payload["bridge_chains"] = bridge_chains
        if self.pet_csv_hashes:
            payload["pet_csv_hashes"] = self.pet_csv_hashes
        if self.xp_corrections_hash is not None:
            payload["xp_corrections_hash"] = self.xp_corrections_hash
        if self.band_label != BAND_LABEL:
            payload["band"] = self.band_label
        if self.capture_hash is not None:
            payload["capture_hash"] = self.capture_hash
        digest = hashlib.sha256(
            json.dumps(payload, sort_keys=True,
                       separators=(",", ":")).encode("utf-8")).hexdigest()
        return "%s+build.%s" % (DATA_VERSION_BASE, digest[:12])

    def emit(self, out_dir):
        tables, counts = self.build_tables()
        # Fix pass 18, F-D2: the side tables are built before the
        # data version is computed so BridgeChains content can be
        # hashed into it (see compute_data_version).
        if self.bridge_chains_table is None:
            raise RuntimeError(
                "bridge chains not computed: compute_bridge_values "
                "must run before emit")
        chains_table = self.bridge_chains_table
        inns_table, inns_stats = self.build_inns()
        self.inns_stats = inns_stats
        counts["inns"] = inns_stats["entries"]
        utility_table, utility_stats = self.build_utility_npcs()
        self.utility_stats = utility_stats
        counts["utility_npcs"] = sum(
            s["shipped"] for s in utility_stats.values())
        pets_table, pets_stats = self.build_pets()
        self.pets_stats = pets_stats
        counts["pets_beasts"] = pets_stats["beasts_shipped"]
        zones_table = self.build_zones_table()
        item_sources_table, item_sources_stats = \
            self.build_item_sources()
        self.item_sources_stats = item_sources_stats
        counts["item_sources"] = item_sources_stats["entries"]
        if self.data_version is None:
            # Fix pass 51: the side tables' derived content joins
            # the version payload (see compute_data_version), so
            # every table built here is hashed by content.
            side_tables = {
                "zones": zones_table,
                "pets": pets_table,
                "inns": inns_table,
                "utility_npcs": utility_table,
                "item_sources": item_sources_table,
            }
            self.data_version = self.compute_data_version(
                tables, bridge_chains=chains_table,
                side_tables=side_tables)
        header = file_header(self.source_version, self.source_hash,
                             self.hints_version, self.data_version)
        # Travel pairs are no longer emitted (fix pass 10, Wave 1):
        # the cached single-source Dijkstra in TravelRouter prices
        # the node-to-node middle segment faster than the table path
        # did under partial flight-path sets, and dropping the
        # table reclaims its 6.2 MB source (about 16 MB heap).
        # SolveRoute already tolerates data.travelPairs == nil.
        if self.live_chunks > 0:
            chains_text = lua_live_file(header, chains_table,
                                        slot_name="bridgeChains")
        else:
            chains_text = lua_file(header, chains_table)
        chains_stats = dict(self.bridge_chains_stats)
        chains_stats["file_bytes"] = len(chains_text.encode("utf-8"))
        counts["bridge_chains"] = chains_stats["entries"]
        self.bridge_chains_stats = chains_stats
        if self.live_chunks > 0:
            inns_text = lua_live_file(header, inns_table,
                                      slot_name="inns")
        else:
            inns_text = lua_file(header, inns_table)
        if self.live_chunks > 0:
            utility_text = lua_live_file(header, utility_table,
                                         slot_name="utilityNpcs")
        else:
            utility_text = lua_file(header, utility_table)
        if self.live_chunks > 0:
            pets_text = lua_live_file(header, pets_table,
                                      slot_name="pets")
        else:
            pets_text = lua_file(header, pets_table)
        if self.live_chunks > 0:
            item_sources_text = lua_live_file(
                header, item_sources_table, slot_name="itemSources")
        else:
            item_sources_text = lua_file(header, item_sources_table)
        os.makedirs(out_dir, exist_ok=True)
        manifest = {
            "compiler_version": COMPILER_VERSION,
            "source_version": self.source_version,
            "source_path": self.source_path,
            "source_hash": self.source_hash,
            "routehints_version": self.hints_version,
            "data_version": self.data_version,
            "band": self.band_label,
            "xp_decay": XP_DECAY_STATUS,
            "xp_decay_table": XP_DECAY_TABLE,
            "questiedb_attribution": (
                "This local build uses QuestieDB Forever data. See the source "
                "license and provenance notices before sharing any data. "
                "XP decay uses the CMaNGOS formula checked against Questie getAdjustedXP."
                if self.live_chunks > 0 else "Synthetic fixtures"),
            "bridge_value_note": "Compiled bridge_value is a "
            "fresh-state reference only; dynamic BridgeValues is "
            "authoritative.",
            "objective_counts_note": OBJECTIVE_COUNTS_NOTE,
            "counts": counts,
            "errors": len(self.errors),
            "warnings": len(self.warnings),
            "excluded_from_planning": sorted(self.excluded_ids),
            "eligibility_unknown": sorted(self.unknown_ids),
            "retained_for_value_only": list(self.retained_ids),
            "applied_hints": [hint["hint_id"]
                              for hint in self.applied_hints],
            "hint_conflicts": list(self.hint_conflicts),
            "build_metadata": {"generated_at": self.generated_at},
        }
        if self.flight_links_stamp is not None:
            manifest["flight_links"] = self.flight_links_stamp
        if self.wago_stamp is not None:
            manifest["wago"] = self.wago_stamp
        if self.wago_taxi_speed is not None:
            manifest["taxi_speed_yards_per_second"] = \
                self.wago_taxi_speed
        if self.capture_hash is not None:
            manifest["capture_hash"] = self.capture_hash
        if self.xp_corrections_stats is not None:
            # XP corrections provenance (warcraftdb cross-check):
            # the source and pull date come from the corrections
            # file's header, the counts from this compile's own
            # application, so the stamp can never claim corrections
            # the build did not make.
            manifest["xp_corrections"] = {
                "source": self.xp_corrections_header.get(
                    "source", "forever.warcraftdb.com"),
                "pulled": self.xp_corrections_header.get(
                    "pulled", "2026-11-23"),
                "corrected_level60":
                    self.xp_corrections_stats["corrected"],
                "filled_missing": self.xp_corrections_stats["filled"],
                "filled_zero":
                    self.xp_corrections_stats["filled_zero"],
                "real_value_changes":
                    self.xp_corrections_stats.get("value_changes", 0),
                "deletions":
                    self.xp_corrections_stats.get("deletions", 0),
            }
        if self.missing_side_files:
            manifest["missing_side_files"] = list(
                self.missing_side_files)
        manifest["coercion_skips"] = dict(self.coercion_skips)
        # Provenance stamps (fix pass 8, data-pipeline F2 to F4).
        # The manifest is built after compute_data_version has
        # hashed the table content, and the manifest itself is
        # not part of the version payload (fix pass 51: it stays
        # outside by construction), so these stamps cannot move
        # the data version.
        zone_border_edges = sum(
            1 for edge in self.travel_edges
            if edge.get("kind") == "zone_border")
        manifest["flight_pricing"] = FLIGHT_PRICING_MODEL
        manifest["flight_pricing_status"] = "UNVERIFIED"
        manifest["zone_border_edges"] = zone_border_edges
        manifest["zone_border_pairs"] = zone_border_edges // 2
        manifest["bridge_chains"] = {
            "sources": chains_stats["sources"],
            "entries": chains_stats["entries"],
            "reverse_size": chains_stats["reverse_size"],
            "closures": chains_stats["closures"],
            "file_bytes": chains_stats["file_bytes"],
            "file": "BridgeChains.lua",
            "slot": "bridgeChains",
            "in_data_version": True,
        }
        manifest["inns"] = {
            "entries": inns_stats["entries"],
            "innkeepers_seen": inns_stats["innkeepers_seen"],
            "unkeyed": inns_stats["unkeyed"],
            "ambiguous_names": list(inns_stats["ambiguous_names"]),
            "file": "Inns.lua",
            "slot": "inns",
            # Fix pass 51: the derived Inns content is hashed
            # into the data version (side_tables payload key).
            "in_data_version": True,
        }
        manifest["utility_npcs"] = {
            "repair": dict(utility_stats["repair"]),
            "stable_masters": dict(utility_stats["stable_masters"]),
            "class_trainers": dict(utility_stats["class_trainers"]),
            "ammo_vendors": dict(utility_stats["ammo_vendors"]),
            "file": "UtilityNpcs.lua",
            "slot": "utilityNpcs",
            # Fix pass 51: the derived UtilityNpcs content is
            # hashed into the data version (side_tables key).
            "in_data_version": True,
        }
        if "spirit_healers" in utility_table:
            manifest["utility_npcs"]["spirit_healers"] = dict(utility_stats["spirit_healers"])
        manifest["pets"] = {
            "pairs_total": pets_stats["pairs_total"],
            "pairs_covered": pets_stats["pairs_covered"],
            "pairs_uncovered": len(pets_stats["pairs_uncovered"]),
            "teachers_listed": pets_stats["teachers_listed"],
            "teachers_shipped": pets_stats["teachers_shipped"],
            "beasts_wanted": pets_stats["beasts_wanted"],
            "beasts_shipped": pets_stats["beasts_shipped"],
            "beasts_unjoined": pets_stats["beasts_unjoined"],
            "beasts_no_spawn": pets_stats["beasts_no_spawn"],
            "family_conflicts": len(pets_stats["family_conflicts"]),
            "family_conflicts_pre_purge":
                pets_stats.get("family_conflicts_pre_purge",
                               len(pets_stats["family_conflicts"])),
            "provenance": dict(pets_stats["provenance"]),
            "file": "Pets.lua",
            "slot": "pets",
            "in_data_version": True,
        }
        manifest["item_sources"] = {
            "entries": item_sources_stats["entries"],
            "with_reward_quests":
                item_sources_stats["with_reward_quests"],
            "with_drop_points":
                item_sources_stats["with_drop_points"],
            "points": item_sources_stats["points"],
            "file": "ItemSources.lua",
            "slot": "itemSources",
            # Council Pass 5 step 4: the derived ItemSources
            # content is hashed into the data version
            # (side_tables payload key).
            "in_data_version": True,
        }
        stops = sorted(qid for qid, row in tables["quests"].items() if row.get("faction_stops"))
        if stops:
            manifest["faction_stops"] = stops
        contacts = sorted(qid for qid, row in tables["quests"].items()
                          if "alliance_contact" in row)
        if contacts:
            manifest["faction_contacts"] = contacts
        purchases = sorted(qid for qid, row in tables["quests"].items()
                           if any("alliance_vendor" in o for o in row["objectives"]))
        if purchases:
            manifest["faction_vendors"] = purchases
        deliveries = sorted(qid for qid, row in tables["quests"].items()
                            if row.get("bag_delivery"))
        if deliveries:
            manifest["bag_deliveries"] = deliveries
        camps = sorted(qid for qid, row in tables["quests"].items()
                       if any(o.get("camp_spawns") for o in row["objectives"]))
        if camps:
            manifest["camp_targets"] = camps
        if self.live_chunks > 0:
            manifest["immutable_data"] = True
            quest_items = sorted(tables["quests"].items(), key=lambda x: x[0])
            chunk_files = []
            outputs = {}
            chunk_size = self.live_chunks
            for idx in range(0, max(1, len(quest_items)), chunk_size):
                chunk_num = (idx // chunk_size) + 1
                fname = "Quests_%d.lua" % chunk_num
                chunk_dict = dict(quest_items[idx:idx + chunk_size])
                outputs[fname] = lua_live_file(
                    header, chunk_dict, slot_name="quests", merge_chunk=True)
                chunk_files.append(fname)
            manifest["quest_chunks"] = chunk_files
            outputs["Zones.lua"] = lua_live_file(header, zones_table, slot_name="zones")
            # Clear any local mesh prices on every rebuild, even with new world inputs.
            outputs["Itinerary.lua"] = "-- No optimized itinerary in this build.\n"
            outputs["Terrain.lua"] = "-- No precomputed terrain walks in this build.\n"
            outputs["Inns.lua"] = inns_text
            outputs["UtilityNpcs.lua"] = utility_text
            outputs["Pets.lua"] = pets_text
            outputs["ItemSources.lua"] = item_sources_text
            outputs["Prereqs.lua"] = lua_live_file(header, tables["prereqs"], slot_name="prereqs")
            outputs["TravelGraph.lua"] = lua_live_file(header, tables["travel"], slot_name="travel")
            outputs["BridgeChains.lua"] = chains_text
            outputs["Dungeons.lua"] = lua_live_file(header, tables["dungeons"], slot_name="dungeons")
            outputs["RouteHints.lua"] = lua_live_file(header, tables["hints"], slot_name="hints")
            outputs["Manifest.lua"] = lua_live_file(header, manifest, slot_name="manifest")
        else:
            outputs = {
                "Quests.lua": lua_file(header, tables["quests"]),
                "Inns.lua": inns_text,
                "UtilityNpcs.lua": utility_text,
                "Pets.lua": pets_text,
                "ItemSources.lua": item_sources_text,
                "Prereqs.lua": lua_file(header, tables["prereqs"]),
                "TravelGraph.lua": lua_file(header, tables["travel"]),
                "BridgeChains.lua": chains_text,
                "Dungeons.lua": lua_file(header, tables["dungeons"]),
                "RouteHints.lua": lua_file(header, tables["hints"]),
                "Manifest.lua": lua_file(header, manifest),
            }
        for name, text in outputs.items():
            with open(os.path.join(out_dir, name), "w",
                      encoding="utf-8", newline="\n") as handle:
                handle.write(text)
        return counts

    # -- Step 8: report ------------------------------------------------------
    def report(self, report_path, counts):
        lines = []
        lines.append("WoW Forever addon: compile report")
        lines.append("Generated: %s (UTC)" % self.generated_at)
        lines.append("Compiler version: %s" % COMPILER_VERSION)
        lines.append("Data version: %s" % self.data_version)
        lines.append("Source path: %s" % self.source_path)
        lines.append("Source version: %s" % self.source_version)
        lines.append("Source hash: %s" % self.source_hash)
        lines.append("RouteHints version: %s" % self.hints_version)
        lines.append("Band: %s" % self.band_label)
        lines.append("XP decay table: %s" % XP_DECAY_STATUS)
        lines.append("XP decay formula: mult = clamp(2 * (questLevel - "
                     "charLevel) + 20, 1, 10); xp = baseXP * mult / 10, "
                     "then cmangos rounding buckets (5/10/25/50). "
                     "Source: Questie QuestieXP.lua getAdjustedXP.")
        # Coverage states what this build actually compiled (fix
        # pass 7 Wave E, data-ingest F11: the report used to claim
        # fixture-only coverage unconditionally, with stale text
        # denying that a live ingest and Capture overrides exist).
        if self.live_chunks > 0:
            lines.append("Coverage: live export input.")
            lines.append("  Input: %d quests compiled from a live "
                         "QuestieDB Forever export in the plan "
                         "Section 2.3 shape (produced by "
                         "tools/questiedb_ingest.py), emitted as "
                         "chunked live tables."
                         % counts.get("quests", 0))
        else:
            lines.append("Coverage: fixture input.")
            lines.append("  Input: %d quests compiled from fixture "
                         "input in the plan Section 2.3 shape "
                         "(synthetic fixtures, or a QuestieDB export "
                         "file fed through the fixture reader)."
                         % counts.get("quests", 0))
        if self.capture_hash is not None:
            lines.append("  Capture overrides: applied from a "
                         "capture patch (tools/ingest_capture.py) "
                         "before derived values were computed.")
        else:
            lines.append("  Capture overrides: none applied to this "
                         "build.")
        if self.xp_corrections_stats is not None:
            lines.append("  XP corrections: applied from %s "
                         "(pulled %s) before normalization: %d "
                         "level-60 values corrected, %d missing "
                         "values filled, %d missing values filled "
                         "with the hosted zero. Real shipped value "
                         "changes: %d, of which %d are deletions "
                         "(quests adopting the hosted zero ship "
                         "with XP unknown). The %d filled-with-zero "
                         "rows are no-ops, not value changes."
                         % (self.xp_corrections_header.get(
                             "source", "forever.warcraftdb.com"),
                            self.xp_corrections_header.get(
                                "pulled", "2026-11-23"),
                            self.xp_corrections_stats["corrected"],
                            self.xp_corrections_stats["filled"],
                            self.xp_corrections_stats["filled_zero"],
                            self.xp_corrections_stats.get(
                                "value_changes", 0),
                            self.xp_corrections_stats.get(
                                "deletions", 0),
                            self.xp_corrections_stats["filled_zero"]))
        else:
            lines.append("  XP corrections: none applied to this "
                         "build.")
        if self.missing_side_files:
            lines.append("  WARNING missing side files: %s were "
                         "absent beside the input and no explicit "
                         "flag was given, so those features are "
                         "OFF for this build (fix pass 18, B2)."
                         % ", ".join(self.missing_side_files))
        lines.append("  Coercion skips (fix pass 18, B6): "
                     "area_names non-integer keys %d, capture "
                     "patch malformed quest keys %d."
                     % (self.coercion_skips[
                            "area_names_non_integer_keys"],
                        self.coercion_skips[
                            "capture_patch_malformed_quest_keys"]))
        lines.append("  Warnings below are itemized in full for "
                     "this build.")
        lines.append("")
        lines.append("Counts:")
        for key in ("quests", "in_band", "retained_for_value_only",
                    "dungeons", "travel_nodes", "travel_edges",
                    "bridge_chains", "hints_applied",
                    "clusters", "utility_npcs", "pets_beasts"):
            lines.append("  %s: %d" % (key, counts.get(key, 0)))
        lines.append("")
        if self.utility_stats is not None:
            lines.append("Utility NPCs (fix pass 12):")
            for slot in ("repair", "spirit_healers", "stable_masters",
                         "class_trainers", "ammo_vendors"):
                entry = self.utility_stats[slot]
                lines.append("  %s: seen %d, shipped %d, no_spawn %d"
                             % (slot, entry["seen"],
                                entry["shipped"], entry["no_spawn"]))
            lines.append("")
        if self.pets_stats is not None:
            stats = self.pets_stats
            lines.append("Hunter pets (fix pass 14):")
            lines.append("  pairs: total %d, covered %d, uncovered %d"
                         % (stats["pairs_total"],
                            stats["pairs_covered"],
                            len(stats["pairs_uncovered"])))
            for pair in stats["pairs_uncovered"]:
                lines.append("  uncovered pair: %s rank %d (no "
                             "shipped teacher)"
                             % (pair["skill"], pair["rank"]))
            lines.append("  teachers: listed %d, shipped %d"
                         % (stats["teachers_listed"],
                            stats["teachers_shipped"]))
            lines.append("  beasts: wanted %d, shipped %d, "
                         "unjoined %d, no_spawn %d"
                         % (stats["beasts_wanted"],
                            stats["beasts_shipped"],
                            stats["beasts_unjoined"],
                            stats["beasts_no_spawn"]))
            lines.append("  family conflicts: shipped %d, "
                         "pre-purge %d (fix pass 18, F-D3)"
                         % (len(stats["family_conflicts"]),
                            stats.get("family_conflicts_pre_purge",
                                      len(stats["family_conflicts"]))))
            for conflict in stats["family_conflicts"]:
                lines.append("  family conflict: npc %d, Petopia "
                             "family %s is the value that ships "
                             "(warcraftdb says %s)"
                             % (conflict["npc_id"],
                                conflict["petopia"],
                                conflict["warcraftdb"]))
            lines.append("  provenance of shipped beasts: %s"
                         % ", ".join("%s %d" % (name, count)
                                     for name, count in sorted(
                                         stats["provenance"].items())))
            lines.append("")
        if self.bridge_chains_stats is not None:
            lines.append("Bridge chains: %d entries across %d sources, "
                         "reverse index %d quests, %d source closures, "
                         "BridgeChains.lua %d bytes "
                         "(FG.Data.bridgeChains, inside the data "
                         "version hash)."
                         % (self.bridge_chains_stats["entries"],
                            self.bridge_chains_stats["sources"],
                            self.bridge_chains_stats["reverse_size"],
                            self.bridge_chains_stats["closures"],
                            self.bridge_chains_stats["file_bytes"]))
            lines.append("")
        lines.append("Errors: %d" % len(self.errors))
        for code, message in self.errors:
            lines.append("  ERROR [%s] %s" % (code, message))
        lines.append("")
        lines.append("Warnings: %d" % len(self.warnings))
        for code, qid, message in self.warnings:
            lines.append("  WARN [%s] %s" % (code, message))
        lines.append("")
        lines.append("Unknown eligibility flags: %s"
                     % (", ".join(str(q) for q in sorted(self.unknown_ids))
                        or "none"))
        lines.append("Excluded from planning: %s"
                     % (", ".join(str(q) for q in sorted(self.excluded_ids))
                        or "none"))
        lines.append("Retained for value only (above band %s): %s"
                     % (self.band_label,
                        ", ".join(str(q) for q in self.retained_ids)
                        or "none"))
        lines.append("")
        lines.append("Dungeon shared prerequisites:")
        if not self.dungeons:
            lines.append("  none")
        for dungeon_id in sorted(self.dungeons):
            dungeon = self.dungeons[dungeon_id]
            lines.append("  %s: outcome quests %s, shared prerequisites "
                         "%s, dungeon-only prerequisites %s"
                         % (dungeon_id,
                            ", ".join(str(q) for q in
                                      dungeon["quest_ids"]) or "none",
                            ", ".join(str(q) for q in
                                      dungeon["prerequisite_ids"]) or "none",
                            ", ".join(str(q) for q in
                                      dungeon["dungeon_only_prerequisite_ids"])
                            or "none"))
        lines.append("")
        lines.append("Travel edges used:")
        if not self.travel_edges:
            lines.append("  none")
        for edge in sorted(self.travel_edges,
                           key=lambda e: (str(e.get("from_node_id")),
                                          str(e.get("to_node_id")))):
            cost = edge.get("cost_seconds")
            lines.append("  %s -> %s (%s, cost %s)"
                         % (edge.get("from_node_id"),
                            edge.get("to_node_id"),
                            edge.get("kind"),
                            cost if cost is not None else "unknown"))
        lines.append("")
        lines.append("Clusters:")
        if not self.clusters:
            lines.append("  none")
        for cluster_id in sorted(self.clusters):
            lines.append("  %s: %s"
                         % (cluster_id,
                            ", ".join(str(q) for q in
                                      self.clusters[cluster_id])))
        lines.append("")
        lines.append("Hints applied: %s"
                     % (", ".join(h["hint_id"] for h in self.applied_hints)
                        or "none"))
        lines.append("Hint conflicts: %s"
                     % (", ".join(self.hint_conflicts) or "none"))
        lines.append("")
        lines.append("Notes:")
        lines.append("  Bridge value uses the 0.6, 0.36, 0.216 discount "
                     "schedule, up to 3 hops, per plan Section 2.6 Step 4.")
        lines.append("  A downstream quest counts only when completing the "
                     "chain newly makes it eligible. An OR group already "
                     "satisfied by a completed quest counts zero; the "
                     "compiled values are a fresh-state reference, so no "
                     "quest counts as completed here. A downstream quest "
                     "already completed counts zero at planner time, "
                     "against the live completed set.")
        lines.append("  A downstream quest claimed by two quests keeps its "
                     "full value on each claiming quest here. The shared "
                     "unlock counts once only when the Planner sums a "
                     "cluster score (plan 2.6 Step 4 overlapping-unlock "
                     "rule, applied at runtime, not at compile time).")
        lines.append("  Compiled bridge_value is a fresh-state reference "
                     "only, computed from raw base XP; dynamic "
                     "BridgeValues at runtime is authoritative and "
                     "applies the verified XP decay for the current "
                     "character level.")
        lines.append("  bridge_time_seconds holds the O-19 denominator "
                     "component: downstream completion time discounted by "
                     "the same hop weights. completion_seconds holds "
                     "travel plus objective plus turnin seconds per O-19, "
                     "with travel measured giver to every objective in "
                     "order to turn-in; a cross-zone leg prices through "
                     "the travel graph, and a leg with no transit edge "
                     "has no path, so travel and completion are nil and "
                     "the quest carries travel_unavailable. A downstream "
                     "quest with no path contributes no bridge value or "
                     "bridge time. The planner still adds player-to-giver "
                     "travel at runtime.")
        lines.append("  Dungeon prerequisites are classified from prereq "
                     "groups only: a chain link alone confers no "
                     "overworld value and is not traversed (plan 2.3, "
                     "2.4 Step 5).")
        lines.append("  objective_seconds uses 20s per kill unit, 12s per "
                     "collect unit, 10s per other objective unit, capped "
                     "at 600s per quest. Values are estimates.")
        lines.append("  " + OBJECTIVE_COUNTS_NOTE)
        lines.append("  turnin_seconds is fixed at 15s. No xp_at_level is "
                     "precomputed: it depends on character level and is "
                     "runtime work for the planner.")
        lines.append("  quest_level and base_xp are emitted alongside the "
                     "plan-canonical level and xp fields.")
        lines.append("")
        text = "\n".join(lines) + "\n"
        parent = os.path.dirname(os.path.abspath(report_path))
        os.makedirs(parent, exist_ok=True)
        with open(report_path, "w", encoding="utf-8") as handle:
            handle.write(text)
        return text

    # -- Step 1b: XP corrections -------------------------------------------
    def apply_xp_corrections(self):
        # The warcraftdb corrections land on the raw records
        # before normalization, so every downstream consumer
        # (xp_known, bridge values, warnings, the emitted tables)
        # sees the corrected values through the ordinary paths.
        # With no corrections loaded the outputs are exactly as
        # before.
        if self.xp_corrections is None:
            return
        self.xp_corrections_stats = apply_xp_corrections_to_document(
            self.document, self.xp_corrections)

    def run(self, out_dir, report_path):
        self.pin_source_version()
        self.apply_xp_corrections()
        if self.quest_corrections is not None:
            apply_quest_corrections_to_document(self.document,
                                                self.quest_corrections)
        self.normalize()
        self.build_graph()
        self.validate_graph()
        self.compute_warnings()
        self.compute_overworld_valuable()
        self.compute_clusters()
        self.mark_band_boundary()
        self.compute_unlock_depth()
        self.compute_objective_seconds()
        # Capture overrides land before every remaining derived
        # value (bridge values below), and apply_capture_overrides
        # refreshes travel and completion from the calibrated
        # inputs, so no derived field keeps an uncalibrated value
        # (fix pass 7 Wave E, data-ingest F10).
        self.apply_capture_overrides()
        self.compute_bridge_values()
        self.compute_dungeon_prereqs()
        self.apply_hints()
        counts = self.emit(out_dir)
        self.report(report_path, counts)
        return counts


def objective_lua(obj):
    table = {
        "objective_id": obj["objective_id"],
        "kind": obj["kind"],
        "count": obj["count"],
    }
    for field in ("mob_min_level", "mob_max_level", "drop_pct", "camp_spawns"):
        if field in obj:
            table[field] = obj[field]
    if obj.get("target_npc_id") is not None:
        table["target_npc_id"] = obj["target_npc_id"]
    if obj.get("target_npc_name") is not None:
        table["target_npc_name"] = obj["target_npc_name"]
    if obj.get("target_item_id") is not None:
        table["target_item_id"] = obj["target_item_id"]
    if obj.get("x") is not None:
        table["x"] = obj["x"]
    if obj.get("y") is not None:
        table["y"] = obj["y"]
    if obj.get("zone_id") is not None:
        table["zone_id"] = obj["zone_id"]
    if obj.get("notes") is not None:
        table["notes"] = obj["notes"]
    if obj.get("verb") is not None:
        table["verb"] = obj["verb"]
    if obj.get("instruction"):
        table["instruction"] = obj["instruction"]
    if obj.get("use_item_id") is not None:
        table["use_item_id"] = obj["use_item_id"]
        table["use_item_name"] = obj.get("use_item_name")
    if "alliance_vendor" in obj:
        table["alliance_vendor"] = obj["alliance_vendor"]
    return table


def travel_edge_lua(edge):
    table = {
        "from_node_id": edge.get("from_node_id"),
        "to_node_id": edge.get("to_node_id"),
        "kind": edge.get("kind"),
        "requires": list(edge.get("requires", [])),
        "source": edge.get("source", "v1 estimate"),
    }
    if edge.get("cost_seconds") is not None:
        table["cost_seconds"] = edge["cost_seconds"]
    if edge.get("faction") is not None:
        table["faction"] = edge["faction"]
    return table


def hint_lua(hint):
    table = {
        "hint_id": hint["hint_id"],
        "scope_type": hint["scope_type"],
        "scope_id": hint["scope_id"],
        "action": hint["action"],
        "reason": hint["reason"],
        "author": hint["author"],
        "date": hint["date"],
    }
    if hint.get("weight_adjust") is not None:
        table["weight_adjust"] = hint["weight_adjust"]
    if hint.get("expires") is not None:
        table["expires"] = hint["expires"]
    return table


def default_paths():
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    return {
        "input": os.path.join(root, "tools", "fixtures", "quests.json"),
        "hints": os.path.join(root, "tools", "RouteHints.yaml"),
        "out_dir": os.path.join(root, "Addon", "Data"),
        "report": os.path.join(root, "tools", "compile_report.txt"),
    }


def main(argv=None):
    defaults = default_paths()
    parser = argparse.ArgumentParser(
        description="Compile WoW Forever quest data to Addon/Data Lua "
                    "tables (Milestone 1.3; fixture or QuestieDB "
                    "export input).")
    parser.add_argument("--input", default=defaults["input"],
                        help="input JSON document (default: %(default)s)")
    parser.add_argument("--hints", default=defaults["hints"],
                        help="RouteHints.yaml (default: %(default)s)")
    parser.add_argument("--out-dir", default=defaults["out_dir"],
                        help="output directory for Data Lua files "
                             "(default: %(default)s)")
    parser.add_argument("--report", default=defaults["report"],
                        help="validation report path "
                             "(default: %(default)s)")
    parser.add_argument("--band", default=BAND_LABEL,
                        choices=("1-10", "1-60"),
                        help="level band (default: %(default)s)")
    parser.add_argument("--live-chunks", type=int, default=0,
                        help="emit chunked Addon/Data/Live Lua files "
                             "with N quests per chunk (0=single M1 mode)")
    parser.add_argument("--capture", default=None,
                        help="optional Phase 3 capture_patch.json overrides")
    parser.add_argument("--xp-corrections", default=None,
                        help="warcraftdb XP corrections CSV (default: "
                             "warcraftdb_xp.csv beside the input file "
                             "when present; pass an empty value to "
                             "disable corrections)")
    parser.add_argument("--quest-corrections", default=None,
                        help="quest metadata corrections JSON (default: "
                             "quest_corrections.json beside the input file "
                             "when present; pass an empty value to disable)")
    parser.add_argument("--pet-skills", default=None,
                        help="pet_skills.csv for the fix pass 14 pet "
                             "build (default: pet_skills.csv beside "
                             "the input file when present; pass an "
                             "empty value to disable the pet build)")
    parser.add_argument("--pet-families", default=None,
                        help="pet_families.csv for the fix pass 14 "
                             "pet build (default: pet_families.csv "
                             "beside the input file when present; "
                             "pass an empty value to disable)")
    parser.add_argument("--pet-beasts-csv", default=None,
                        help="pet_beasts.csv for the fix pass 14 pet "
                             "build (default: pet_beasts.csv beside "
                             "the input file when present; pass an "
                             "empty value to disable)")
    parser.add_argument("--wago-quest-xp", default=None,
                        help="optional Wago QuestXP CSV export to fill "
                             "missing quest XP alongside --wago-quest-v2")
    parser.add_argument("--wago-quest-v2", default=None,
                        help="optional Wago QuestV2 CSV export to fill "
                             "missing quest XP alongside --wago-quest-xp")
    args = parser.parse_args(argv)
    try:
        if not os.path.isfile(args.input):
            raise CompileError([("input_not_found",
                                 "input file not found: %s" % args.input)])
        if not os.path.isfile(args.hints):
            raise CompileError([("hints_not_found",
                                 "RouteHints file not found: %s"
                                 % args.hints)])
        capture_patch = None
        capture_hash = None
        if args.capture:
            if not os.path.isfile(args.capture):
                raise CompileError([("capture_not_found",
                                     "capture patch not found: %s"
                                     % args.capture)])
            raw_cap = read_normalized_bytes(args.capture)
            capture_hash = hashlib.sha256(raw_cap).hexdigest()
            capture_patch = json.loads(raw_cap.decode("utf-8"))
        missing_side_files = []
        xp_corrections = None
        xp_corrections_header = None
        xp_corrections_hash = None
        corrections_path = args.xp_corrections
        if corrections_path is None:
            candidate = os.path.join(
                os.path.dirname(os.path.abspath(args.input)),
                "warcraftdb_xp.csv")
            if os.path.isfile(candidate):
                corrections_path = candidate
            else:
                missing_side_files.append("warcraftdb_xp.csv")
        if corrections_path:
            if not os.path.isfile(corrections_path):
                raise CompileError([("xp_corrections_not_found",
                                     "XP corrections file not found: %s"
                                     % corrections_path)])
            # Fix pass 51: the corrections file joins the data
            # version payload as a CRLF normalised hash (the same
            # normalisation discipline as fix pass 49, E3), so any
            # edit to it, header included, moves the version.
            xp_corrections_hash = hashlib.sha256(
                read_normalized_bytes(corrections_path)).hexdigest()
            try:
                xp_corrections, xp_corrections_header = \
                    load_xp_corrections(corrections_path)
            except (OSError, ValueError) as exc:
                raise CompileError([("xp_corrections_invalid",
                                     "XP corrections file %s is "
                                     "invalid: %s"
                                     % (corrections_path, exc))])
        quest_corrections = None
        qcorr_path = args.quest_corrections
        if qcorr_path is None:
            candidate = os.path.join(
                os.path.dirname(os.path.abspath(args.input)),
                "quest_corrections.json")
            if os.path.isfile(candidate):
                qcorr_path = candidate
        if qcorr_path:
            if not os.path.isfile(qcorr_path):
                raise CompileError([("quest_corrections_not_found",
                                     "quest corrections file not found: %s"
                                     % qcorr_path)])
            try:
                quest_corrections = json.loads(read_normalized_bytes(
                    qcorr_path).decode("utf-8"))
            except (OSError, ValueError) as exc:
                raise CompileError([("quest_corrections_invalid",
                                     "quest corrections file %s is "
                                     "invalid: %s"
                                     % (qcorr_path, exc))])
        # Optional Wago QuestXP + QuestV2 DB2 fallback (fix pass 56):
        # auto-discovered inside <input_dir>/wago/ when dropped in.
        wago_qxp = args.wago_quest_xp
        wago_qv2 = args.wago_quest_v2
        if wago_qxp is None and wago_qv2 is None:
            wago_dir = os.path.join(
                os.path.dirname(os.path.abspath(args.input)), "wago")
            if os.path.isdir(wago_dir):
                qxp_matches = sorted(
                    f for f in os.listdir(wago_dir)
                    if f.startswith("QuestXP") and f.endswith(".csv"))
                qv2_matches = sorted(
                    f for f in os.listdir(wago_dir)
                    if f.startswith("QuestV2") and f.endswith(".csv"))
                if qxp_matches and qv2_matches:
                    wago_qxp = os.path.join(wago_dir, qxp_matches[-1])
                    wago_qv2 = os.path.join(wago_dir, qv2_matches[-1])
        if wago_qxp and wago_qv2 and os.path.isfile(wago_qxp) \
                and os.path.isfile(wago_qv2):
            wago_xp_map = load_wago_quest_xp(wago_qxp, wago_qv2)
            if wago_xp_map:
                if xp_corrections is None:
                    xp_corrections = {}
                for qid, xp_val in wago_xp_map.items():
                    if qid not in xp_corrections:
                        xp_corrections[qid] = xp_val
                wago_xp_hash = hashlib.sha256(
                    read_normalized_bytes(wago_qxp)
                    + read_normalized_bytes(wago_qv2)).hexdigest()
                xp_corrections_hash = hashlib.sha256(
                    (str(xp_corrections_hash or "")
                     + ":" + wago_xp_hash).encode("utf-8")).hexdigest()
        pet_skills = None
        pet_families = None
        pet_beasts = None
        pet_loaders = (
            ("pet_skills", args.pet_skills, "pet_skills.csv",
             load_pet_skills),
            ("pet_families", args.pet_families, "pet_families.csv",
             load_pet_families),
            ("pet_beasts", args.pet_beasts_csv, "pet_beasts.csv",
             load_pet_beasts_csv),
        )
        pet_loaded = {}
        pet_csv_hashes = {}
        for label, given, beside_name, loader in pet_loaders:
            pet_path = given
            if pet_path is None:
                candidate = os.path.join(
                    os.path.dirname(os.path.abspath(args.input)),
                    beside_name)
                if os.path.isfile(candidate):
                    pet_path = candidate
                else:
                    missing_side_files.append(beside_name)
            if pet_path:
                if not os.path.isfile(pet_path):
                    raise CompileError([("pet_csv_not_found",
                                         "pet CSV file not found: %s"
                                         % pet_path)])
                # Fix pass 49 (E3): hash the CRLF normalised bytes,
                # the same form FixtureReader and load_hints hash, so
                # a line ending flip on a pet CSV cannot churn the
                # data version.
                pet_csv_hashes[beside_name] = hashlib.sha256(
                    read_normalized_bytes(pet_path)).hexdigest()
                try:
                    pet_loaded[label], _header = loader(pet_path)
                except (OSError, ValueError) as exc:
                    raise CompileError([("pet_csv_invalid",
                                         "pet CSV file %s is "
                                         "invalid: %s"
                                         % (pet_path, exc))])
        pet_skills = pet_loaded.get("pet_skills")
        pet_families = pet_loaded.get("pet_families")
        pet_beasts = pet_loaded.get("pet_beasts")
        if missing_side_files:
            print("WARNING: missing side files beside the input "
                  "(%s): those features are OFF for this build "
                  "(fix pass 18, B2)."
                  % ", ".join(missing_side_files), file=sys.stderr)
        document, source_hash = FixtureReader().read(args.input)
        hints, hints_hash, hints_version = load_hints(args.hints)
        compiler = Compiler(document, source_hash, args.input, hints,
                            hints_hash, hints_version,
                            band_label=args.band,
                            live_chunks=args.live_chunks,
                            capture_patch=capture_patch,
                            capture_hash=capture_hash,
                            xp_corrections=xp_corrections,
                            xp_corrections_header=xp_corrections_header,
                            xp_corrections_hash=xp_corrections_hash,
                            pet_skills=pet_skills,
                            pet_families=pet_families,
                            pet_beasts=pet_beasts,
                            pet_csv_hashes=pet_csv_hashes or None,
                            missing_side_files=missing_side_files,
                            quest_corrections=quest_corrections)
        counts = compiler.run(args.out_dir, args.report)
    except CompileError as exc:
        report_text = None
        try:
            lines = ["WoW Forever addon: compile report",
                     "Generated: %s (UTC)"
                     % datetime.now(timezone.utc).strftime(
                         "%Y-%m-%dT%H:%M:%SZ"),
                     "Compiler version: %s" % COMPILER_VERSION,
                     "Source path: %s" % args.input,
                     "",
                     "Errors: %d" % len(exc.errors)]
            for code, message in exc.errors:
                lines.append("  ERROR [%s] %s" % (code, message))
            lines.append("")
            lines.append("No Lua tables were emitted.")
            lines.append("")
            report_text = "\n".join(lines) + "\n"
            parent = os.path.dirname(os.path.abspath(args.report))
            os.makedirs(parent, exist_ok=True)
            with open(args.report, "w", encoding="utf-8") as handle:
                handle.write(report_text)
        except OSError:
            report_text = None
        for code, message in exc.errors:
            print("ERROR [%s] %s" % (code, message), file=sys.stderr)
        print("Compile failed: %d error(s), no Lua tables emitted."
              % len(exc.errors), file=sys.stderr)
        return 1
    print("Compiled %d quests (%d in band %s, %d retained for value "
          "only), %d dungeons, %d travel edges, %d hints applied."
          % (counts["quests"], counts["in_band"], compiler.band_label,
             counts["retained_for_value_only"], counts["dungeons"],
             counts["travel_edges"], counts["hints_applied"]))
    print("Errors: 0. Warnings: %d (see %s)."
          % (len(compiler.warnings), args.report))
    print("Data version: %s. Output: %s."
          % (compiler.data_version, args.out_dir))
    return 0


if __name__ == "__main__":
    sys.exit(main())
