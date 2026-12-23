# ForeverGuide

ForeverGuide is an adaptive leveling addon for the WoW Forever client (interface 16001). Its planner uses your quest log, position, hearthstone, known flight paths and quest eligibility to choose the next stop. You can play solo throughout. Partner sync is optional.

## Build and install

This repository contains source code. The game needs the generated quest and travel tables too. Build them locally before installing.

1. Install Python 3.10 or newer. Open a terminal in the project root.
2. For cross-zone routing, run `python3 tools/build.py --download-travel --download-crossings`. On Windows replace `python3` with `py -3`. The script verifies the [QuestieDB Forever 1.1.14 release](https://github.com/Questie/QuestieDB/releases/tag/v1.1.14) along with four pinned map exports and Polestar crossing records, generates the tables and checks the resulting ZIP. If the provider blocks automated downloads, use the local import below.
3. Extract `build/ForeverGuide.zip` into the client's `Interface/AddOns` folder. Check that `Interface/AddOns/ForeverGuide/ForeverGuide.toc` exists, then restart the client or reload the UI.
4. Use `/fg show` to open the guide and `/fg settings` to configure it. Use `/fg why <quest>` to inspect a routing decision. To pair, use `/fg sync <name>`. Use `/fg solo` to return to solo mode.

### Terrain navigation

ForeverGuide can build a standalone copy of the walking engine and maps from [Polestar Nav 0.5.1](https://github.com/Polestar-Guides/polestar/releases/tag/v0.5.1). You can use it without installing Polestar or playing with a partner. A regular build still works without the mesh.

For the most coverage, first build the ordinary travel package as above, then collect a strict simulated journey. The following example uses a solo Alliance Hunter and a measured pace of 60 seconds per kill at optional camps. Save the following as `build/hunter.json` and substitute your own pace if known.

```json
{"character":"NightElfHunter","combat":"classic","campSeconds":60}
```

Run from the repository root with Git, Python 3.10+ and Lua 5.1 on PATH. The optional lua-zlib module speeds up decompression. Precomputation is CPU intensive. Subsequent builds reuse completed walks under `build/`.

```sh
lua tools/sim_progression.lua --journey build/seed.json strict 60 build/hunter.json
python3 tools/build.py --download-navigation --terrain-journey build/seed.json
```

You can omit the journey flag to build the standard transport and local connections. For an offline build, replace `--download-navigation` with `--navigation-dir PATH` pointing at the unmodified v0.5.1 source checkout. The builder verifies the navigation code, maps, notices and offline decoder before running the worker. Use `--terrain-workers 2` to set the worker count. Use `--terrain-faction Horde` for a Horde price table. The default is Alliance. The default quest areas are Duskwood, Wetlands, Stranglethorn, Darkshore, Desolace and Riverglades. Override them with `--terrain-zones 10,11,33` or `--terrain-zones all`. You can repeat `--terrain-journey` with different successful routes. The builder also measures both directions to the next four stops within each visit. Set `--terrain-depth` from 1 to 8 to change that reach. The live arrow supports both factions on covered maps.

Extract **both** `build/ForeverGuide.zip` and `build/ForeverGuide_Nav.zip` into `Interface/AddOns`. Confirm that `ForeverGuide`, `ForeverGuide_Nav`, `ForeverGuide_Nav_EK` and `ForeverGuide_Nav_Kalimdor` are sibling folders. Enable them at character selection and restart the client. The map packs load on demand. A rebuild without navigation clears the old price table.

The planner compares distant offers on a common estimate so patchy map coverage cannot systematically favor unmeasured hubs. It uses directed terrain prices to compare local quest sequences, camp approaches and the walks connecting transport stops. The arrow follows bends in the current walk and can recalculate after a deviation. It keeps the quest target and committed transport itinerary intact. Missing maps, unreachable points and unknown paths keep the normal estimate or direct arrow. The client never moves your character automatically.

### Build a solo itinerary

The Night Elf Hunter optimizer now searches through 60 by default. It plans enough quest work before 48 to keep leveling without a camp. It takes longer to reach 41 than the short route. See the [measured tradeoffs](BENCHMARKS.md#061-fewer-return-trips). The standard build without `--optimize-route` still uses the adaptive planner.

Use Lua 5.1 and a C++17 compiler locally. Set `LUA` and `CXX` if the executables are outside your path. The optimizer runs several strict simulations and search passes. The game loads only the resulting Lua advice.

```sh
python3 tools/build.py --download-travel --download-crossings --download-navigation --terrain-journey build/seed.json --optimize-route NightElfHunter --route-target 60
```

For an existing terrain build, use the following commands.

```sh
python3 tools/itinerary.py --character NightElfHunter --target 60
python3 tools/build_pack.py --out build/ForeverGuide.zip
```

The first stage reproduces the previous short route and benchmarks its continuation with a simulated camp cost of 60 seconds per fight. The new search draws on eligible solo quests before their rewards decay. It tests changes to pickup order, zone visits and hearth binds. The final strict replay has camps disabled. Installation requires a faster finish with no extra total fights, missing actions, repairs or skipped binds. If no route passes, the optimizer reports failure and leaves the current itinerary file in place. A fresh data build starts with an empty itinerary.

The full campaign groups repeat visits, tests moving several visits together, and checks whether a different inn saves more time over the rest of the trip. These passes may use 19 quest slots, leaving one free. A strict replay must keep the same quest actions, use no more fights, reduce travel and quest-zone changes, finish sooner, reach 41 at least as fast and avoid extra transport transitions. If all proposals fail, the optimizer keeps the validated initial route.

To improve an existing order, use `--target 60 --baseline prior60.json --start-order previous.order` with the original comparison report and matching terrain. For an already compacted 0.6.2 order, add `--revisit` to run the three new passes targeting Wetlands, Western Plaguelands and Swamp of Sorrows. The older `--transfers-only` option still runs the two 0.6.2 passes. See the [zone benchmark](BENCHMARKS.md#three-zone-routing-in-063) for the release comparison and its limits.

* Use `--target 41 --refine` with `tools/itinerary.py` to prioritize early speed. This hands control back to the adaptive planner at 41. It can still run out of quests later.
* Each build carries one profile. `NightElfDruid` and `OrcHunter` default to 41 and require matching faction terrain. Only the solo Night Elf Hunter has a measured quest-only route to 60.
* Reports and successful orders go in `build/itinerary/<character>/<target>/`. To repeat a full search, pass `--baseline PATH` to reuse the matching former strict level 60 report. Add `--order PATH` to revalidate an order with that exact baseline and terrain. For a new search without inn changes, use `--no-binds`. Keep generated files local.

The guide checks each recommendation against live quest state. It can repair a missed stop, skip completed work or hand control back to the adaptive planner. Progress is saved per character. To join mid-run after an update, you need eligible unfinished work matching your current level and zone. An already depleted quest pool at 48 may have no matching work. Pins, partner sync, dungeon plans, other profiles and levels beyond the selected route use the adaptive planner.

Use `/fg itinerary off` or `/fg itinerary on` to switch modes. When the guide recommends an inn, talk to the innkeeper and confirm the change yourself. Use Skip or `/fg itinerary skip` to keep your current home. The guide waits for an observed change and never casts or binds for you. No camp setting is changed.

### Quest sequencing

On terrain builds, the planner compares complete local quest trips. It uses exact ordering for two or three eligible jobs and bounded beam search for four through six. A protected group can only promote unfinished work already in that group. The planner keeps pins, committed leads and level-up hand-ins ahead of this comparison.

For solo Alliance Hunters with an empty log, the planner can also evaluate up to eight complete local quests before a distant pickup. It checks how much XP the trip could earn over three projected levels. The next instruction must already be possible. The planner rechecks the rest when the log or player state changes.

See [offline route analysis](BENCHMARKS.md#offline-route-analysis) for the trip audit, optional solver and regression runner. These tools have no in-game dependency. Project skills for contributors cover [independent research](.agents/skills/foreverguide-research/SKILL.md), [route changes](.agents/skills/foreverguide-routing/SKILL.md) and [benchmarking](.agents/skills/foreverguide-benchmarks/SKILL.md).

### Optional solo camps

Questing remains the default. Type `/fg camps 30` if you average 30 seconds per kill including recovery, respawns and movement between enemies. Use your own measured pace in seconds, from 20 to 600. Disable with `/fg camps off`. The setting ends on logout or UI reload. Leave it off if an area is crowded or unsafe.

* With a rebuilt itinerary, replacements can start before level 41. The first measured offer is at level 20 on the extended solo Hunter route at 20 seconds per kill. The guide can offer a few kills near your current stop in exchange for skipping a later quest trip. It shows the target, location, missing XP and quest name. The pickup stays in the itinerary until your XP increases enough. Stopping early restores the quest route. Once earned, the omission is saved for this itinerary. You can still take the quest yourself. The guide never abandons a quest or marks it completed.
* Outside the itinerary, starting at level 41, the guide can suggest finishing a level at a camp with a trusted empty quest log. An active group, pins or dungeon plans suspend camp suggestions. The guide never performs combat.
* Guidance earns one second for every 19 seconds of elapsed session time away from camps. It keeps one second in reserve. This keeps quoted camp time below 5% of tracked time and at most 10 minutes per level, including approach, fighting and downtime. Toggling preserves the balance. A new session starts at zero. Time you spend fighting on your own is outside this budget.

To build the optional stops locally, add `--camp-pace 30` to the level 60 itinerary command. This runs an additional strict test at that pace before installation. The default quest-only route still works. See [camp benchmarks and limits](BENCHMARKS.md#early-camps-and-full-route-comparison-in-065).

### Optional dungeon quests

When quests run low, the guide can show a group dungeon with a reachable pickup. Type `/fg dungeon` to check at any time. The preview leaves your route alone. To accept, use the command shown for that dungeon, such as `/fg dungeon 2057` for Scholomance. The guide checks eligibility again, enables **Quests Only** for that dungeon, and opens its quest list with the suggested pickup and coordinates first.

This selection persists on your character and switches to adaptive routing. In `/fg dungeons`, select **Run Dungeon** when your group is ready, or **Off** to resume solo routing if eligible. The guide does not form a group or assume a clear. No duo partner is required.

### Local import

The builder uses the Python standard library. Read the [licensing notes](LICENSE.md) before using or sharing generated files. With local copies, the following command runs offline.

```sh
python3 tools/build.py --zip /path/to/QuestieDB-1.1.14-Forever.zip --travel-dir /path/to/exports --crossings /path/to/crossings.json
```

Use [Wago DB2](https://wago.tools/db2) build `1.60.1.71037`. Export TaxiNodes, TaxiPath, TaxiPathNode and UiMapAssignment as CSV, without hotfixes. Use names like `TaxiPath.csv` or `TaxiPath.1.60.1.71037.csv`. The importer checks every SHA-256 before installing the set under `tools/inputs/wago`. Subsequent builds reuse that directory. Move it aside before importing a replacement.

For the five additional border connections, use [the pinned Polestar crossing file](https://github.com/fitzforge/polestar/blob/ddfb4abe8da121bf2ba9745aea4acf49d6320c26/data/crossings.json) with `--crossings`, or replace that flag and its path with `--download-crossings`. This step requires map exports. The builder checks the file hash and corroborates crossing points against the map geometry and nearby spawns. It reuses the verified file on later builds.

### Quest rewards

For a more complete leveling run, add `--xp-corrections /path/to/warcraftdb_xp.csv` to the build command. Use a local CSV with columns `id` and `xp`, one integer quest ID and its nonnegative base quest XP per row. The compiler rejects duplicate IDs. It fills missing rewards and corrects level-60 rewards that differ by more than 5 percent. The flag reads the file in place. Include it on each build, or place the file in `tools/inputs/warcraftdb_xp.csv` for automatic discovery.

Missing rewards can change the route. The solo Hunter simulation with the map exports, Polestar crossings and paid camps reached 60 without supplemental rewards or quest corrections. See [benchmark inputs and limits](BENCHMARKS.md).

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
lua tools/test_itinerary.lua
lua tools/test_itinerary_runtime.lua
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
lua tools/test_camps.lua
lua tools/test_camp_exchanges.lua
lua tools/test_dungeon_option.lua
lua tools/test_terrain.lua
```

See [benchmark results and observation inputs](BENCHMARKS.md) for the tested profiles, assumptions and limitations.

## Sharing diagnostics

Keep SavedVariables, gameplay recordings, account paths and generated packages local. For a routing report, describe the character's class, level, zone, quest IDs and expected next stop. Remove character names and other personal details from any excerpts.
