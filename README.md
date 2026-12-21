# ForeverGuide

ForeverGuide is an adaptive leveling addon for the WoW Forever client (interface 16001). Its planner uses your quest log, position, hearthstone, known flight paths and quest eligibility to choose the next stop. You can play solo throughout. Partner sync is optional.

## Build and install

This repository contains source code. The game needs the generated quest and travel tables too. Build them locally before installing.

1. Install Python 3.10 or newer. Open a terminal in the project root.
2. For cross-zone routing, run `python3 tools/build.py --download-travel --download-crossings`. On Windows replace `python3` with `py -3`. The script verifies the [QuestieDB Forever 1.1.14 release](https://github.com/Questie/QuestieDB/releases/tag/v1.1.14) along with four pinned map exports and Polestar crossing records, generates the tables and checks the resulting ZIP. If the provider blocks automated downloads, use the local import below.
3. Extract `build/ForeverGuide.zip` into the client's `Interface/AddOns` folder. Check that `Interface/AddOns/ForeverGuide/ForeverGuide.toc` exists, then restart the client or reload the UI.
4. Use `/fg show` to open the guide and `/fg settings` to configure it. Use `/fg why <quest>` to inspect a routing decision. To pair, use `/fg sync <name>`. Use `/fg solo` to return to solo mode.

### Local import

The builder uses the Python standard library. Read the [licensing notes](LICENSE.md) before using or sharing generated files. With local copies, the following command runs offline.

```sh
python3 tools/build.py --zip /path/to/QuestieDB-1.1.14-Forever.zip --travel-dir /path/to/exports --crossings /path/to/crossings.json
```

Use [Wago DB2](https://wago.tools/db2) build `1.60.1.71037`. Export TaxiNodes, TaxiPath, TaxiPathNode and UiMapAssignment as CSV, without hotfixes. Use names like `TaxiPath.csv` or `TaxiPath.1.60.1.71037.csv`. The importer checks every SHA-256 before installing the set under `tools/inputs/wago`. Subsequent builds reuse that directory. Move it aside before importing a replacement.

For the five additional border connections, use [the pinned Polestar crossing file](https://github.com/fitzforge/polestar/blob/ddfb4abe8da121bf2ba9745aea4acf49d6320c26/data/crossings.json) with `--crossings`, or replace that flag and its path with `--download-crossings`. This step requires map exports. The builder checks the file hash and corroborates crossing points against the map geometry and nearby spawns. It reuses the verified file on later builds.

### Quest rewards

For a more complete leveling run, add `--xp-corrections /path/to/warcraftdb_xp.csv` to the build command. Use a local CSV with columns `id` and `xp`, one integer quest ID and its nonnegative base quest XP per row. The compiler rejects duplicate IDs. It fills missing rewards and corrects level-60 rewards that differ by more than 5 percent. The flag reads the file in place. Include it on each build, or place the file in `tools/inputs/warcraftdb_xp.csv` for automatic discovery.

Without a verified reward, a quest can lose priority or remain unfinished. The strict Hunter simulation stopped at 49 with the public map inputs alone and also with added reward corrections. See [the benchmark notes](BENCHMARKS.md) for the additional inputs tested through 60.

## What the data covers

The pinned archive supplies 6,113 quest records and 39 dungeons. The four map exports bring the graph to **488 directed edges**. These include 286 flight paths matched to faction-compatible flight masters, 172 border crossings and 30 other links. Free flights need a reverse path. An NPC missing the flight flag needs a matching title, a unique spawn within 25 yards and a paid connection in both directions. The optional Polestar file brings the total to **498** by adding both directions at five borders, including Winterspring–Hyjal and Tanaris–Un’Goro. The router still requires learned flights. Flight times use path geometry and stop delays. Verify actual availability and durations in game.

Running `python3 tools/build.py` with no installed map files makes a reduced package with only 30 travel edges. It can run out of reachable quests early. Neither build includes supplemental XP corrections or pet tables by default. Check `build/compile-report.txt` for unresolved prerequisites, missing coordinates and unknown rewards.

The builder recognizes these optional local inputs under `tools/inputs/`. Supply only compatible data that you are entitled to use.

| Input | Use |
| --- | --- |
| `forever_flight_links.json` | Flight network in the format read by `build_flight_edges_from_links` in `tools/questiedb_ingest.py` |
| `wago/` | Build 1.60.1.71037 CSV exports of TaxiNodes, TaxiPath, TaxiPathNode and UiMapAssignment for map geometry, borders and flight durations |
| `polestar_crossings.json` | Optional border cross-check with map geometry |
| `warcraftdb_xp.csv`, `quest_corrections.json` | Reward and quest corrections |
| `pet_beasts.csv`, `pet_skills.csv`, `pet_families.csv` | Hunter pet guidance |

## Verify a build

From the project root, run these commands after building. Lua checks require Lua 5.1.

```sh
python3 tools/build_pack.py --check build/ForeverGuide.zip
python3 -m unittest discover -s tools
lua tools/test_smoke.lua
lua tools/test_faction_stops.lua
lua tools/test_journey_inputs.lua
```

The smoke test runs solo Night Elf and Orc Hunters to level 5. The journey simulator supports longer runs, for example `lua tools/sim_progression.lua --journey build/journey.json strict 5`. Simulated time is an estimate.

With travel data installed, also run the planner regression suite.

```sh
lua tools/sim_progression.lua
lua tools/test_field_sweep.lua
lua tools/test_local_returns.lua
lua tools/test_trip_gaps.lua
```

See [benchmark results and observation inputs](BENCHMARKS.md) for the tested profiles, assumptions and limitations.

## Sharing diagnostics

Keep SavedVariables, gameplay recordings, account paths and generated packages local. For a routing report, describe the character's class, level, zone, quest IDs and expected next stop. Remove character names and other personal details from any excerpts.
