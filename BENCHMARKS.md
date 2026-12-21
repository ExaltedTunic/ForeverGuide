# Reproducing a leveling run

Build the addon first using the [local import instructions](README.md#local-import). Save the following as `build/hunter.json`.

```json
{"character":"NightElfHunter","combat":"classic"}
```

Run the strict simulator with Lua 5.1.

```sh
lua tools/sim_progression.lua --journey build/level41.json strict 41 build/hunter.json
lua tools/sim_progression.lua --journey build/level60.json strict 60 build/hunter.json
```

Use `NightElfDruid` or `OrcHunter` to check another starting profile. Strict runs stop when no executable step remains. They never insert grinding XP or force a replan to get through a stall. Partner play is optional. Duo scenarios have separate regression checks.

## Optional observations

Use only observations you can support. Omitted inputs retain the original simulation assumptions. These overrides affect the local journey process. They do not change the installed addon's data or settings.

| JSON key | Meaning |
| --- | --- |
| `ridingLevel`, `epicRidingLevel` | First level with each riding skill. Use integers from 1 to 60. Without either entry the simulator assumes no learned riding skill. |
| `inventory` | Initial stack counts keyed by item ID as a string. The simulator allocates items once at pickup. Only unfinished quantities incur work or award combat XP. |
| `dropPct` | Measured percentage for a specific `questID:objectiveIndex` with a known NPC and level range. In Classic combat mode, 50 means two expected fights per item. |
| `alternateSources` | One-based index in the compiled item's outdoor `drop_points`, keyed by `questID:objectiveIndex`. This substitutes a location, clearing the original mob and its XP assumptions. |
| `rideSeconds` | Directed ride durations keyed by `from_node_id>to_node_id` from the generated travel graph. Use actual flight, boat or zeppelin ride time excluding walks and boarding waits. A changed boat or zeppelin duration also changes the expected wait on its route. |
| `objectiveSeconds`, `killXp`, `dropXp` | Measured totals keyed by `questID:objectiveIndex:level`. Measured totals take priority over modeled work or XP. |
| `starterSeconds` | Observed time to acquire an item starter, keyed by quest ID. Supplying this map excludes unobserved item starters. |

Objective indices begin at 1. The simulator treats each measured collection as a separate observation. A replacement location does not establish a new drop rate. Never publish raw logs, personal profiles or generated game tables.

## Reading results

A quest-zone change means consecutive quest actions occur in different zones. The report's `zoneTransitions` also counts intermediate travel. A longer log can include work with no value on the current trip. Evaluate elapsed time first.

These are solo, unrested, 1x simulations. The clock includes modeled movement, collection and combat work and hand-ins. Real terrain, player execution, crowding, deaths, drops and respawns can change the result. The XP curve through 40 retains the historical benchmark anchors. Levels 41 through 59 use a provisional Classic curve. Keep the world inputs, character and observation profile fixed when comparing revisions.

## Measured routes

All comparisons below use strict solo simulation with Classic combat, no supplied inventory, no measured overrides and no learned riding. Times are rounded to the nearest second and shown as hours, minutes and seconds. Each row counts changes of quest-action zone. The number of intermediate travel transitions is higher.

### Effect of the local inputs

| Night Elf Hunter inputs | Time to 41 | Changes to 41 | Level-60 run |
| --- | ---: | ---: | --- |
| Original archive-only build, 30 links | Stalled at 14 | — | No route to 41 |
| Map exports and Polestar crossings | 59:42:11 | 125 | Stalled at 49, 15,345 XP short of 50 |
| Same inputs with reward corrections | 55:33:12 | 95 | Stalled at 49, 728 XP short of 50 |
| Same inputs with reward and quest metadata corrections | 50:49:46 | 71 | Reached 60 in 154:39:55 |
| Extended comparison inputs | 50:49:46 | 71 | Reached 60 in 154:39:59 |

The four map exports and the [Polestar crossing records](README.md#local-import) yield 498 directed links. Every tested build in the table except the archive-only control had the same number of links. The extended comparison also uses a separate local flight list and pet data. Its travel graph covers the same directed zone pairs as the graph derived from the public inputs.

The optional reward file supplied 402 missing positive rewards across the dataset. The separate `tools/inputs/quest_corrections.json` used here contains 21 quest patches and one contact rule. The compiler reads it automatically when present. None of these external inputs ship with the source. The differences between these runs include changes in the selected quests, earned combat XP and later travel.

With both correction files, the new flight importer produced the same 1,174 turn-ins, quest action order and 435 quest-zone changes as the extended comparison. Modeled travel differed by four seconds.

The run without corrections completed 974 quests. Seven Duskwood missions with unknown rewards were still in the log when it stopped. With reward corrections the run completed 984 quests and emptied the log. Both runs had 21 offers above the level limit, 17 missing locations, one missing turn-in location and two unconfirmed item starters at the end. The simulation awards no incidental XP. Neither run is evidence of a hard in-game level cap.

### Planner comparison with extended inputs

Both revisions used the same external input files. Rebuilding with the revised compiler changed the generated faction contacts. These results include that fix.

| Character and level | Previous time | New time | Previous changes | New changes |
| --- | ---: | ---: | ---: | ---: |
| Night Elf Hunter 1–41 | 50:59:56 | 50:49:46 | 71 | 71 |
| Night Elf Hunter 1–60 | 167:25:41 | 154:39:59 | 497 | 435 |
| Night Elf Druid 1–41 | 56:32:28 | 56:32:28 | 79 | 79 |
| Orc Hunter 1–41 | 56:47:43 | 56:44:33 | 131 | 131 |

The Hunter's 1–41 run completed the same 526 quests. The new field and hand-in order saved 610 seconds. Average log size increased from 2.724 to 2.729. The route picked up a Hillsbrad delivery before a local loop and kept a Riverglades kill quest with a collection in the same area. A Duskwood regression case checks that one matching enemy cannot justify a detour for scattered collections.

On the 1–60 Hunter run, travel fell from 127:55:42 to 117:10:53. Total turn-ins fell from 1,267 to 1,174. The new route reached level 58 about four minutes later and 59 about 23 minutes earlier. Most of the gain came between 59 and 60, where the route took a different set of quests. Treat the 7.62% overall gain as sensitive to the reward data and the provisional late-level XP curve.

### Checks

All 246 Lua routing checks passed with the map and crossing exports, with added reward corrections, and with the extended comparison inputs. Fixtures cover Wetlands, Desolace, Stranglethorn Vale, Hillsbrad and Riverglades, plus a scattered collection in Duskwood. The additional smoke, faction, simulation-input and Python import tests exercise both factions, repeat runs with no observations, invalid inputs, directed flights and interrupted imports. A passing route fixture does not establish full leveling coverage for a different set of game data.
