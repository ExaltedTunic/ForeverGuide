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

Use `NightElfDruid` or `OrcHunter` to check another starting profile. Strict runs stop when no executable step remains. The profile above allows quest work only. Explicitly enabling camps adds routed kills charged at the specified pace. Neither mode forces a replan to get through a stall. Partner play is optional. Duo scenarios have separate regression checks.

## Optional observations

Use only observations you can support. A fresh profile now has no professions or item starters unless explicitly supplied. This corrects earlier benchmarks that allowed unverified skills and unpaid item starters. These overrides affect the local journey process. They do not change the installed addon's data or settings.

| JSON key | Meaning |
| --- | --- |
| `ridingLevel`, `epicRidingLevel` | First level with each riding skill. Use integers from 1 to 60. Without either entry the simulator assumes no learned riding skill. |
| `inventory` | Initial stack counts keyed by item ID as a string. The simulator allocates items once at pickup. Only unfinished quantities incur work or award combat XP. |
| `dropPct` | Measured percentage for a specific `questID:objectiveIndex` with a known NPC and level range. In Classic combat mode, 50 means two expected fights per item. |
| `alternateSources` | One-based index in the compiled item's outdoor `drop_points`, keyed by `questID:objectiveIndex`. This substitutes a location, clearing the original mob and its XP assumptions. |
| `rideSeconds` | Directed ride durations keyed by `from_node_id>to_node_id` from the generated travel graph. Use actual flight, boat or zeppelin ride time excluding walks and boarding waits. A changed boat or zeppelin duration also changes the expected wait on its route. |
| `objectiveSeconds`, `killXp`, `dropXp` | Measured totals keyed by `questID:objectiveIndex:level`. Measured totals take priority over modeled work or XP. |
| `professions` | Skill rank keyed by skill ID. Missing skills have rank zero. |
| `starterSeconds` | Time to acquire each item starter keyed by quest ID. Zero explicitly asserts prior possession. Unlisted starters are excluded. |
| `campSeconds` | Optional average seconds per solo kill including downtime, from 20 to 600. Requires Classic combat. |
| `campFallbackOnly` | With a camp pace supplied, restrict camps to an empty route for the control run. |

Objective indices begin at 1. The simulator treats each measured collection as a separate observation. A replacement location does not establish a new drop rate. Never publish raw logs, personal profiles or generated game tables.

## Reading results

A quest-zone change means consecutive quest actions occur in different zones. The report's `questZoneChanges` counts these changes. `zoneTransitions` includes intermediate travel and camp travel. `targetSeconds` records when the final level is earned and is absent on a stall. `modeledSeconds` includes finishing the last action, which can continue beyond the target level. A longer log can include work with no value on the current trip. Evaluate elapsed time first.

These are solo, unrested, 1x simulations. The clock includes modeled movement, collection and combat work and hand-ins. Real terrain, player execution, crowding, deaths, drops and respawns can change the result. The XP curve through 40 retains the historical benchmark anchors. Levels 41 through 59 use a provisional Classic curve. Keep the world inputs, character and observation profile fixed when comparing revisions.

## Reproducing the camp comparison

Build with QuestieDB Forever 1.1.14, the four pinned map exports and the checked Polestar crossings. Use a fresh input directory without optional correction files. Both runs below use the live planner and the same 60-second kill assumption. These JSON profiles apply only to the simulator.

```sh
echo '{"character":"NightElfHunter","combat":"classic","campSeconds":60,"campFallbackOnly":true}' > build/control.json
echo '{"character":"NightElfHunter","combat":"classic","campSeconds":60}' > build/camps.json
lua tools/sim_progression.lua --journey build/fallback.json strict 60 build/control.json
lua tools/sim_progression.lua --journey build/active.json strict 60 build/camps.json
lua tools/sim_progression.lua --compare build/fallback.json build/active.json
```

The control waits for a stall. The active policy can recommend a camp before a low-yield trip. It prices the full quest reward, chain credit and projected fights. The camp must offer more than 25% higher modeled XP per second after travel. Four competitive near-level offers keep the player questing. Each camp uses a normal kill objective with at least five distinct nearby spawn coordinates. The estimate uses the low end of the enemy level range and rounds up to a whole kill. The simulator preserves XP overflow and gives no quest credit for these kills. Live play always follows actual XP changes.

### Public map inputs

The table shows time between level crossings for the same Hunter. Times use hours, minutes and seconds. The runs use no riding skill, added inventory, professions, supplemental XP file or local quest corrections.

| Levels | Camps at exhaustion | Earlier camp choice |
| --- | ---: | ---: |
| 1–41 | 57:26:47 | 57:26:47 |
| 41–47 | 23:12:51 | 21:32:03 |
| 47–48 | 19:40:32 | 6:21:12 |
| 48–50 | 26:55:21 | 14:41:45 |
| 50–58 | 35:09:18 | 32:44:39 |
| 58–59 | 8:20:16 | 10:17:45 |
| 59–60 | 17:54:18 | 9:50:08 |
| 1–60 | 188:39:23 | 152:54:19 |

Earlier camp decisions saved 35:45:04 overall (18.95%). The 47–48 section took 13:19:20 less and 58–59 took 1:57:29 longer. Quest-zone changes fell from 525 to 248 and total transitions fell from 1,263 to 579. The control completed 1,265 quests and fought 811 extra mobs. The active run completed 983 quests and fought 2,039 extra mobs, spending 33:59:00 on those kills. Without camps, the same build stopped at 48 with 96,696 XP remaining to reach 49.

### Extended input check

With local reward, contact, flight and quest supplements, the previous planner with the corrected benchmark and the same exhaustion-only camps reached 60 in 188:57:05. The revised planner with earlier camps took 153:23:47, saving 35:33:18 (18.82%). Levels 48–50 fell from 29:08:30 to 13:08:49 and 59–60 from 14:50:32 to 9:50:08. Levels 50–58 took 53 minutes and 25 seconds longer, though the revised run still reached 58 first. The updated run included 1,812 camp kills at a cost of 30:12:00. The extended files are local inputs and are unnecessary for the public run above.

Before any camps, the extended run reached 41 in 56:40:20, down from 56:57:25 with the same 537 completed quests. Mean useful quests held per sampled action rose from 1.976 to 1.990. In Wetlands the planner took a letter on the way back to its recipient. This delayed reaching levels 25 and 26 by 40 seconds and saved a return trip later. In Stranglethorn it boarded the flight north with a fifth quest whose objective and hand-in were close to work already in the log.

Both corrected quest-only runs on extended data stopped at 48 with 92,081 XP remaining. The revised one reached 48 about 17 minutes earlier. An experiment allowing separate field trips on the way back to town reached 41 faster but lost over two hours by 48. The extended pickup range now applies only to a delivery at the exact reward stop.

### Limits

These are model results. Both sides use the same assumed time per additional kill. A recorded spawn point does not establish respawn speed, access, phasing or actual killability for a specific character. Camps can perform worse in the game. A matched live leveling comparison still requires equivalent starting XP, class, gear, rest and group settings. Earlier journey numbers using implicit skills or starters are unsuitable baselines.

## Terrain benchmarking

Build the public travel package first. To reproduce the price selection, use the [navigation instructions](README.md#terrain-navigation) with a completed 1–60 strict journey generated **before** adding terrain. Preserve that seed for future builds. The build creates separate price tables for different inputs. The same map version, faction and price table must be used within a comparison.

```sh
lua tools/sim_progression.lua --terrain-control build/control.json strict 60 build/hunter.json
lua tools/sim_progression.lua --journey build/terrain.json strict 60 build/hunter.json
lua tools/sim_progression.lua --compare build/control.json build/terrain.json
```

The first run hides the price table during route selection. The clock charges the actual selected legs from the same table in both runs, including the walk after a hearth cast. Cooldowns advance on that clock. A control can therefore make different future choices from an old, flat-clock run. Check `terrain.version`, `terrain.hits`, `terrain.walks` and `terrain.adjustment` on the reports. Coverage counts same-zone ground legs and post-hearth walks of at least ten yards. The adjustment is the correction in seconds applied to the planner's quoted cost. Travel penalties affect route choice only.

The worker calls Polestar's `Path.Find` with the fastest style, faction and directional endpoints converted through the pinned Wago map rectangles. It accepts paths whose endpoints are within 12 yards of the requested locations. It uses reported path yards and swim distance, capped at the total, with swimming at two thirds of base run speed. The assumed starting and ending floors are unknown offline. Mesh misses, search limits and points outside coverage retain the ordinary estimate. The default areas receive quest links, three nearby sites per stop and the nearest transport contact. The rest of the graph receives same-zone transfer pairs and connections from the seed. Ordered pairs, including reverse trips, are searched independently.

Only the active walk uses frame-sliced navigation in the client. Complete local trip comparisons consider up to three eligible quest chains of three stops each, preserve prerequisite order and account for the final reward location. A single pickup can participate alongside held work. The next decision still depends on live log progress. Protected passes, sync and pins retain priority.

After extracting the optional map package, verify both continents with the same Polestar source tree used to build it.

```sh
lua tools/test_navigation_pack.lua /path/to/Interface/AddOns /path/to/polestar
```

### Comparing three orders

`lua tools/compare_trips.lua reference.json build/control.json build/terrain.json` reads a local reference order through 41 and at least two successful strict reports from the same world. The reference is JSON with an `actions` array of anonymous quest records containing `questId`, `kind`, `objectiveIndex`, `zoneId`, `x` and `y`. The comparator never loads executable guide code. Results list the reference first, then each input report in order.

The comparator replays each strict run through 41 and intersects completed quests by identical action sets and locations. It replays the common work in each order under the same combat model. Travel starts at the character's home, holds the character at level 40 for pricing, enables faction-compatible flights and disables the hearthstone. It stops at the last shared action, which may differ between orders. Dropping unmatched actions creates artificial legs. This measures sequencing on a subset. It cannot predict the time difference between two live 1–60 runs.

## ForeverGuide 0.4.0 terrain results

In the solo Hunter simulation, the extended build reached level 60 **4h 15m 48s sooner**. The public build saved **16m 53s**. The matched RestedXP order was still **6h 44m 24s faster** on the common subset through 41.

### Complete solo journeys

The control uses the previous planner's ground estimates for decisions. Both versions pay for their chosen legs on the same terrain clock within each input set. Each run started a Night Elf Hunter at level 1 with Classic combat, 1× XP, no rest or riding and optional camps at 60 seconds per kill. All four strict runs reached 60 without recoveries. Times are hours, minutes and seconds, rounded independently from the raw clocks.

| Inputs and policy | 1–60 | Travel | Quest-zone changes | All transitions | Turn-ins | Camp kills | Priced walks |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Extended control | 156:31:23 | 91:02:05 | 276 | 664 | 982 | 1,838 | 2,444 / 2,742 |
| Extended 0.4.0 | 152:15:35 | 87:05:52 | 279 | 667 | 985 | 1,820 | 2,439 / 2,906 |
| Public control | 156:33:11 | 87:43:40 | 248 | 579 | 983 | 2,039 | 2,468 / 2,704 |
| Public 0.4.0 | 156:16:19 | 89:14:57 | 271 | 651 | 994 | 1,987 | 2,310 / 2,918 |

| Levels | Extended control | Extended 0.4.0 | Public control | Public 0.4.0 |
| --- | ---: | ---: | ---: | ---: |
| 1–41 | 57:49:20 | 56:08:04 | 58:22:28 | 57:26:10 |
| 48–50 | 13:04:52 | 13:02:42 | 14:59:56 | 14:22:58 |
| 59–60 | 9:50:08 | 9:50:08 | 9:50:08 | 9:50:08 |

Extended travel fell by 3h 56m 13s. Public travel **rose by 1h 31m 16s** and more zone changes occurred on both builds. Faster quest and combat progress offset the public travel increase by a narrow margin. The public improvement of 0.18% is too small to establish a live advantage. The extended improvement was 2.72%. One deterministic run per configuration cannot establish a win under different drops, deaths, competition, prices or player execution.

The public build used the pinned quest archive, Wago exports and crossings with no supplemental quest corrections. The extended world includes local reward, flight and quest inputs. The 0.3.3 strict route for each world supplied its own seed. Public table `88b51b6c1c32baa9` priced 10,022 of 11,690 directed requests. Extended table `5815248b1e7af19d` priced 9,957 of 11,642. Missing legs keep the ordinary estimate. Different hit rates can bias the result in either direction. In particular, the seed favors coverage of the control's trips.

The initial experiment using sparse terrain prices for all speculative hub choices added 59 quest-zone changes and 4h 29m 13s on public inputs. It also broke 17 existing batching checks. The selected version uses consistent estimates for speculative hub, bridge and camp bids. Local trip comparisons and actual travel directions use the directed mesh prices where available. A larger local quest bonus proved less consistent across input sets and was excluded.

### RestedXP order through 41

The comparison keeps 295 complete shared quests with 948 matching actions and identical coordinates. Both ForeverGuide orders and the reference use the same evaluation-only table `4684a75631d34c03`. It adds direct local walks and approaches to transport nodes at zone changes from all three orders to the extended table. The evaluation priced 1,591 of 1,783 requested matched connections. Missing connections retain the same fallback for every order. Reference actions and evaluation-only prices stay outside the addon and repository.

| Order | Within zones | Between zones | Quest work | Total | Quest-zone changes |
| --- | ---: | ---: | ---: | ---: | ---: |
| RestedXP reference | 9:25:55 | 3:20:31 | 10:16:49 | 23:03:15 | 37 |
| ForeverGuide control | 13:01:28 | 6:21:18 | 10:31:29 | 29:54:15 | 54 |
| ForeverGuide 0.4.0 | 13:08:09 | 6:08:02 | 10:31:29 | 29:47:40 | 52 |

The matched gap narrowed from 29.71% to **29.24%**, saving 6m 35s. Between-zone travel improved while within-zone travel grew by 6m 41s. Fixed level-40 travel, all compatible flights, no hearthstone and the removal of unmatched steps make this a test of ordering only. No matched live or full 1–60 RestedXP timing is available. The earlier 66-crossing figure used a different set of actions.

## ForeverGuide 0.4.1 sequencing results

The solo Night Elf Hunter simulation reached 60 **46m 24s sooner on extended inputs** and **30m 11s sooner on public inputs**. Quest-zone changes fell from 279 to 236 and from 271 to 241, respectively. The extended route spent 8h 30m 45s less traveling. Much of that time went into extra camp kills.

### Trip decisions

* In Hillsbrad at 27 the extended run finished both objectives of Down the Coast and collected its reward before delivering a message to Wetlands. That removed a flight back to Hillsbrad and another flight out.
* In Dustwallow at 41 the Hunter took Lieutenant Paval Reethe first in both worlds. The competing pickup had a local reward but required collecting an item across the sea. Solo ordering now counts intermediate zones even when pickup and reward coincide. Long return trips compete with other departures when the planner can price a future visit.
* In a separate level 58 test the Hunter held A Reliquary of Purity and Umber, Archivist. The planner collected the item in Silithus before returning to Moonglade for both rewards. The full 0.4.1 routes did not use that pair.

The new comparison uses two active quests already in the log. It prices directed travel, gives the delivery-first order the best possible hearth on each crossing and requires the combined order to win without a hearth. It selects only the next action. It respects pins, commitments, a delivery that earns the next level and partner routing. Run `lua tools/test_trip_gaps.lua` and `lua tools/test_camps.lua` for the reduced tests.

### Strict solo replay

Use the same 0.4.0 terrain files for both versions, with public table `88b51b6c1c32baa9` or extended table `5815248b1e7af19d`. Save `{"character":"NightElfHunter","combat":"classic","campSeconds":60}` as `build/camps.json`. From each build run `lua tools/sim_progression.lua --journey build/run.json strict 60 build/camps.json`. The control is commit `6ef419f`. These runs use Classic combat, 1× XP, no rested bonus or riding and optional camps priced at 60 seconds per kill. All four runs reached 60 without recovery. Times are hours, minutes and seconds rounded from the underlying clocks.

| Build | 1–41 | 1–60 | Travel | Quest-zone changes | All transitions | Immediate returns | Single-quest returns | Flight legs | Turn-ins | Camp kills | Priced walks |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Extended 0.4.0 | 56:08:04 | 152:15:35 | 87:05:52 | 279 | 667 | 72 | 36 | 386 | 985 | 1,820 | 2,439 / 2,906 |
| Extended 0.4.1 | 55:40:27 | 151:29:10 | 78:35:06 | 236 | 546 | 53 | 23 | 304 | 958 | 2,357 | 2,251 / 2,767 |
| Public 0.4.0 | 57:26:10 | 156:16:19 | 89:14:57 | 271 | 651 | 73 | 36 | 362 | 994 | 1,987 | 2,310 / 2,918 |
| Public 0.4.1 | 57:17:53 | 155:46:08 | 82:23:47 | 241 | 556 | 66 | 33 | 303 | 965 | 2,398 | 2,213 / 2,808 |

An immediate return is a sequence of quest visits A → B → A. A single-quest return has only one distinct quest in B. Some returns are required. All transitions include intermediate travel zones.

### What the savings cost

Camps remain optional and solo only. The comparison used to give a quest credit for the XP of its follow-ups without their time. It now takes the better XP rate of the first reward alone and the chain including discounted follow-up time. Quest and kill XP rules, travel prices and the camp pace stayed fixed.

The extended run did 27 fewer quests and 537 more camp kills, adding 8h 57m of camp time. The public run did 29 fewer quests and 411 more camp kills, adding 6h 51m. The different quest mix also reduced time spent on quest objectives. The net gains were 0.51% and 0.32%. The largest temporary delays were 2m 02s at level 17 on extended inputs and 41m 10s at level 48 on public inputs. The public route was ahead again at 49.

A separate public replay with camps disabled reached 41 in 57:17:53, down from 57:26:10, with 99 quest-zone changes instead of 101. No full quest-only run to 60 is claimed. Both the camp pace and the available work affect the result. Missing terrain measurements, drop variance and player execution can outweigh these small time differences.

### RestedXP comparison

The evaluation through 41 kept 295 quests and 948 matching actions on the same evaluation-only terrain table as 0.4.0. Both ForeverGuide orders took **29:47:40** with 52 quest-zone changes. RestedXP took **23:03:15** with 37. The measured gap remains **29.24%**. The comparison excludes unmatched actions and the level 58 trip. No live or full 1–60 RestedXP time was available.
