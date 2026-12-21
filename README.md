# ForeverGuide

ForeverGuide is an adaptive leveling addon for the WoW Forever client (interface 16001). Its planner uses your quest log, position, hearthstone, known flight paths and quest eligibility to choose the next stop. You can play solo throughout. Partner sync is optional.

## Build and install

This repository contains source code. The game needs the generated quest and travel tables too. Build them locally before installing.

1. Install Python 3.10 or newer. Open a terminal in the project root.
2. Run `python3 tools/build.py`. On Windows use `py -3 tools/build.py`. The script downloads the [QuestieDB Forever 1.1.14 release](https://github.com/Questie/QuestieDB/releases/tag/v1.1.14) from its publisher, verifies the pinned SHA-256, builds the tables and checks the resulting ZIP. To use an existing copy offline, run `python3 tools/build.py --zip /path/to/QuestieDB-1.1.14-Forever.zip`.
3. Extract `build/ForeverGuide.zip` into the client's `Interface/AddOns` folder. Check that `Interface/AddOns/ForeverGuide/ForeverGuide.toc` exists, then restart the client or reload the UI.
4. Use `/fg show` to open the guide and `/fg settings` to configure it. Use `/fg why <quest>` to inspect a routing decision. To pair, use `/fg sync <name>`. Use `/fg solo` to return to solo mode.

The first build uses only the Python standard library and the verified data archive. Read [data and licensing notes](LICENSE.md) before using or sharing generated files.

## What the data covers

The base build compiles 6,113 quest records and 39 dungeons. It has 30 travel edges. It omits unverified flights and lacks supplemental border geometry, XP corrections and pet tables. This changes some route choices, especially across zones. The compile report in `build/compile-report.txt` lists missing inputs, unresolved prerequisites, missing objective coordinates and unknown rewards.

The builder recognizes these optional local inputs under `tools/inputs/`. Supply only compatible data that you are entitled to use.

| Input | Use |
| --- | --- |
| `forever_flight_links.json` | Flight network in the format read by `build_flight_edges_from_links` in `tools/questiedb_ingest.py` |
| `wago/` | Build 1.60.1.71037 CSV exports of TaxiNodes, TaxiPath, TaxiPathNode and UiMapAssignment for map geometry, borders and flight durations |
| `polestar_crossings.json` | Optional border cross-check with map geometry |
| `warcraftdb_xp.csv`, `quest_corrections.json` | Reward and quest corrections |
| `pet_beasts.csv`, `pet_skills.csv`, `pet_families.csv` | Hunter pet guidance |

## Verify a build

From the project root, run these commands after building. The second requires Lua 5.1.

```sh
python3 tools/build_pack.py --check build/ForeverGuide.zip
lua tools/test_smoke.lua
```

The smoke test runs solo Night Elf and Orc Hunters to level 5. The journey simulator supports longer runs, for example `lua tools/sim_progression.lua --journey build/journey.json strict 5`. Simulated time is an estimate.

The fixed checkpoints in `tools/sim_progression.lua` and the scenarios in `tools/test_field_sweep.lua`, `tools/test_local_returns.lua` and `tools/test_trip_gaps.lua` target the extended dataset with 498 travel edges. All 234 checks passed with the extended inputs. With only the pinned archive, 197 passed and 37 failed. The missing inputs affect the expected quest order and trip costs. The extended datasets are excluded from this repository.

## Sharing diagnostics

Keep SavedVariables, gameplay recordings, account paths and generated packages local. For a routing report, describe the character's class, level, zone, quest IDs and expected next stop. Remove character names and other personal details from any excerpts.
