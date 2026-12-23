# Reproducing a leveling run

See the [current solo campaign and RestedXP comparison](#early-camps-and-full-route-comparison-in-065). The older 14.55% gap measures an intersection of 428 quests. It cannot estimate the difference in time to 60.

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

## ForeverGuide 0.4.2 sequencing results

The simulated solo Night Elf Hunter reached 41 **2h 07m 48s sooner on extended inputs** and **3m 14s sooner on public inputs**. The extended build uses supplemental quest, reward and flight data. Both replays to 41 ran without camps. The new route used five fewer quest fights on extended inputs and the same number on public inputs. The RestedXP order still leads the shared-quest test by 4h 17m 04s.

### Where the original gap came from

Replaying 0.4.1 on its original 295 complete shared quests and 948 actions reproduced 29:47:40 against 23:03:15, a 29.24% gap. On the unrounded clocks, 6:44:24 separated the orders. Of that, 3:42:14 came from travel inside zones, 2:47:31 from crossing zones and 0:14:40 from quest work. Travel accounted for 96.4% of the difference. Work can differ because the set of active objectives determines which fights count for multiple quests.

Each crossing is charged once to the destination. The three largest excesses were Stranglethorn Vale (58m 59s), Duskwood (57m 12s) and Wetlands (40m 24s). A zone can inherit an expensive approach from a poor decision several stops earlier. The shared-order comparison removes unmatched actions, which can create direct legs the player never actually travels.

### What changed in the live planner

* At level 12 in Darkshore, the extended run picked up Buzzbox 323 on the way to The Cliffspring River, finished the collection near its reward and took the nearby turtle delivery back to Auberdine. The public run instead combined two beached-creature deliveries to the same recipient. The comparison checks directed travel and the age of a waiting reward. NPC pickups stay with the regular hub scheduler.
* At level 17 in Redridge the extended character had an empty log and needed 5,046 XP. The selected Loch Modan cluster spread a long approach over several offers. Its first pickup was Thelsamar Blood Sausages. The planner now compares that departure with a ready Hearthstone and nearby pickups. The character reached the giver of Fruit of the Sea about 14 minutes sooner than the original first stop. It also offered more quest XP. Reaching Darkshore earlier changed which zones were worthwhile for several levels. The public character needed 6,949 XP and kept the original departure. Nearby rewards alone must cover the next level within the pickup limit.
* At level 57 in Hyjal, the extended run picked up Belle’s Ring before using the Hearthstone. The planner compares complete itineraries to the first reward, each with one available cast. The delivery to Elwynn paid as much as the competing Silithus quest and led onward to the Plaguelands. The extended run visited Silithus later.

These decisions use live quest, capacity, travel and hearth facts. They issue one action before replanning. They apply to solo Hunter planning with priced visits. No route IDs, rewards, flight prices, terrain files, camp settings or duo rules changed.

### Same quests through 41

| Order | Within zones | Between zones | Quest work | Total | Behind reference | Quest-zone changes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| RestedXP | 9:06:04 | 3:19:47 | 9:54:43 | 22:20:34 | — | 37 |
| ForeverGuide 0.4.1 | 12:42:12 | 6:08:07 | 10:01:03 | 28:51:22 | 29.15% | 51 |
| ForeverGuide 0.4.2 | 12:06:21 | 4:30:14 | 10:01:03 | 26:37:38 | 19.18% | 42 |

Changing the route changed the overlap. All three orders above use the **same 287 quests and 921 actions** with identical objective indices and coordinates. The control gap on this set was 29.15%. The new gap is **19.18%**. The order recovered 34.2% of the gap, saving 2h 13m 45s, including 1h 37m 54s between zones and 35m 51s inside zones. Compare these two ForeverGuide rows directly. Subtracting times across different sets of quests would overstate the gain.

Prices use the frozen evaluation table `4684a75631d34c03`, level 40, all compatible flights, no hearth and no risk surcharge. The order reflects decisions made with live simulated access during leveling. The timing test then uses equal access to isolate sequencing. This is a modeled comparison through 41. There is no matched live race or RestedXP time to 60.

### Destination breakdown

A negative gap means ForeverGuide was faster in that zone. Negative savings mean it got slower. All durations are rounded independently from seconds.

| Destination | Original gap on 295 | Old gap on shared set | New gap on shared set | Time saved on shared set |
| --- | ---: | ---: | ---: | ---: |
| Stranglethorn Vale | 0:58:59 | 0:58:59 | 0:51:08 | 0:07:51 |
| Duskwood | 0:57:12 | 1:03:31 | 0:18:52 | 0:44:39 |
| Wetlands | 0:40:24 | 0:40:24 | 0:45:30 | −0:05:05 |
| Riverglades | 0:36:39 | 0:36:39 | 0:36:58 | −0:00:20 |
| Redridge Mountains | 0:34:28 | 0:21:39 | 0:04:18 | 0:17:21 |
| Hillsbrad Foothills | 0:33:30 | 0:33:30 | 0:07:37 | 0:25:53 |
| Darkshore | 0:32:22 | 0:32:22 | 0:24:34 | 0:07:48 |
| Desolace | 0:20:30 | 0:20:30 | 0:32:14 | −0:11:44 |
| Teldrassil | 0:20:23 | 0:20:23 | 0:20:23 | 0:00:00 |
| Dustwallow Marsh | 0:19:07 | 0:19:07 | 0:06:06 | 0:13:01 |
| Arathi Highlands | 0:18:44 | 0:18:44 | 0:11:30 | 0:07:14 |
| Loch Modan | 0:12:14 | 0:05:08 | −0:05:25 | 0:10:33 |
| Thousand Needles | 0:10:14 | 0:10:14 | 0:00:41 | 0:09:32 |
| Stormwind City | 0:05:48 | 0:05:48 | 0:01:28 | 0:04:20 |
| Ironforge | 0:02:55 | 0:02:55 | 0:04:13 | −0:01:18 |
| Swamp of Sorrows | 0:02:08 | 0:02:08 | −0:01:52 | 0:04:00 |
| Alterac Mountains | 0:02:01 | 0:02:01 | 0:02:01 | 0:00:00 |
| Westfall | −0:01:21 | −0:01:21 | −0:01:21 | 0:00:00 |
| Darnassus | −0:01:53 | −0:01:53 | −0:01:53 | 0:00:00 |

The largest savings came from Duskwood, Hillsbrad and Redridge. Stranglethorn still cost 51m 08s more than the reference. Wetlands and Desolace got slower by 5m 05s and 11m 44s, respectively.

### Terrain sensitivity check

| Order | Within zones | Between zones | Quest work | Total | Behind reference | Quest-zone changes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| RestedXP | 9:06:11 | 3:19:45 | 9:54:43 | 22:20:40 | — | 37 |
| ForeverGuide 0.4.1 | 12:42:09 | 6:07:49 | 10:01:03 | 28:51:02 | 29.12% | 51 |
| ForeverGuide 0.4.2 | 11:58:37 | 4:29:43 | 10:01:03 | 26:29:23 | 18.55% | 42 |

A second evaluation requested directed walks for all three orders, including the walks to and from transport nodes. Table `22027182b4efd725` measured 1,693 of 1,896 requested walks. Missing legs retained the ordinary estimates. This test uses the same quests as the frozen comparison. Evaluation tables and reference actions stay outside the distributed addon and repository.

### Full solo route to 41

| Inputs and version | Total | Travel | Quest-zone changes | All transitions | A → B → A | Turn-ins | Quest fights | Camp kills | Priced walks |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Extended 0.4.1 | 55:40:27 | 36:05:34 | 93 | 178 | 24 | 535 | 2,596 | 0 | 1,282 / 1,462 |
| Extended 0.4.2 | 53:32:39 | 34:03:32 | 83 | 140 | 22 | 537 | 2,591 | 0 | 1,035 / 1,422 |
| Public 0.4.1 | 57:17:53 | 37:51:30 | 99 | 168 | 28 | 549 | 2,559 | 0 | 1,229 / 1,496 |
| Public 0.4.2 | 57:14:39 | 37:48:16 | 99 | 168 | 28 | 549 | 2,559 | 0 | 1,227 / 1,495 |

### Full solo route to 60

| Inputs and version | Total | Travel | Quest-zone changes | All transitions | A → B → A | Turn-ins | Quest fights | Camp kills | Priced walks |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Extended 0.4.1 | 151:29:10 | 78:35:06 | 236 | 546 | 53 | 958 | 4,246 | 2,357 | 2,251 / 2,767 |
| Extended 0.4.2 | 150:45:53 | 80:06:35 | 237 | 557 | 58 | 982 | 4,270 | 2,205 | 1,992 / 2,790 |
| Public 0.4.1 | 155:46:08 | 82:23:47 | 241 | 556 | 66 | 965 | 4,192 | 2,398 | 2,213 / 2,808 |
| Public 0.4.2 | 155:42:54 | 82:20:33 | 241 | 556 | 66 | 965 | 4,192 | 2,398 | 2,211 / 2,807 |

Through 41 the extended route saved 2h 02m 02s of travel and 5m 46s of quest work. Mean log size rose from 2.17 to 2.40. The full 1–60 gain was 43m 17s on extended inputs and 3m 14s on public inputs. The extended route used 152 fewer camp kills and 24 more quest fights. It spent 1h 31m 29s more traveling and added one quest-zone change. The largest temporary delay was 31m 58s at level 26. The route pulled ahead again by 29. The public camp count was unchanged. The small public gain is within the uncertainty of the model.

Quest-zone changes count consecutive visits in different zones. All transitions also include intermediate travel zones. A → B → A counts an immediate return. Priced walks show terrain hits over requests. Coverage fell on the extended route. Missing paths, drop variation, other players and execution can change the result.

### Reproduction

Use control commit `11eb9fa` and the same 0.4.0 terrain files in both builds. Use `5815248b1e7af19d` for extended inputs or `88b51b6c1c32baa9` for public inputs. Save `{"character":"NightElfHunter","combat":"classic"}` as `build/solo.json`. The full run uses the same file with `"campSeconds":60` added in `build/camps.json`. Both use 1× XP, no rested bonus and no riding.

```sh
lua tools/test_trip_gaps.lua
lua tools/sim_progression.lua --journey build/solo-41.json strict 41 build/solo.json
lua tools/sim_progression.lua --journey build/solo-60.json strict 60 build/camps.json
```

With a local reference projection and the chosen evaluation terrain installed, run `lua tools/compare_trips.lua reference.json control-60.json new-60.json`. The tool intersects completed work through 41 and now includes per-destination totals in `byZone`. The public solo runs use only public inputs.

## Offline route analysis

Use the strict solo profile above without camps for the first run. Run from the repository root on a locally built world. Detailed reports contain quest IDs, coordinates and any observations you supply. Keep them local.

```sh
lua tools/sim_progression.lua --audit-journey build/audit.json strict 41 build/hunter.json
python3 tools/visit_review.py build/audit.json > build/review.json
python3 -m pip install -r tools/requirements-solver.txt
python3 tools/visit_solver.py build/audit.json > build/solutions.json
```

Only the last command needs OR-Tools. Ordinary journeys skip the audit instrumentation. The two analysis commands use one-based indices into the original action list.

### Earlier pickups and returns

Before each quest action the audit records the trusted log, current level, actual flight unlock count, camp visits and nearby confirmed NPC offers from the live frontier. It looks for an excursion of at least two town sweep radii, or a zone change, followed by a return within one radius. The default radius is 280 yards. Consecutive nearby actions form one return.

- `missedPickups` identifies later accepts which were ready at departure with a slot available throughout the interval after preserving the tight-log reserve. Each opportunity is checked individually.
- `wastedTripCandidates` requires an entire return of potentially movable actions. It rejects new levels, intervening progress on those quests, newly earned turn-ins, camp visits, new flight unlocks, insufficient joint headroom and non-walking returns. Held objectives can have further dependencies. Review their order and any value in the onward trip.
- `unusedOffers` lists nearby quests never picked up in the observed run. Skipping a low-value quest can be the fastest choice.

These are investigation leads. Proximity alone cannot establish time saved. The simulator has no independent record of stops for personal errands.

### Offline visit solver

The solver partitions the audited route into nonoverlapping windows of three to ten actions. It fixes the actual origin and final action. It excludes non-ground legs, changing levels, camp or flight unlock boundaries, unsupported quests and pickups unavailable at the start. The Lua adapter computes directed prices with the original character, current level and riding skills. No hearth or learned taxi is assumed for alternate walks.

CP-SAT selects one path through every action, preserves per-quest order and propagates log occupancy with reserved slots. Unavailable arcs are forbidden. Times are integer milliseconds. The default budget is 0.4 seconds per window with one worker. Use `--seconds` to change it. `OPTIMAL` certifies the minimum for that matrix and constraints. `FEASIBLE` is an incumbent with a separate bound. Infeasible or unfinished windows receive no savings credit.

The total potential estimates walking time only. Reordered kills may share credit differently, inventory may change, cooldowns may shift and the live planner may choose different quests. Test the first changed action in the full simulator before claiming an improvement. No solution file is loaded into the addon.

### Trial selection and regression checks

Start from a clean build. For a code comparison, pass a previous checkout with the **same** generated Live files via `--control-root`. Only the build timestamp is ignored when hashing the world. Without a control directory the baseline uses the current defaults. Give each run a fresh output directory.

```sh
python3 tools/route_trials.py --case 25 build/hunter.json --grid visitBeamWidth=4,8,12 --workers 2 --out build/train
python3 tools/route_trials.py --control-root ../previous --case 41 build/hunter.json --holdout 60 build/camps.json --workers 2 --out build/regression
```

For `build/camps.json` use the same character and combat model with `"campSeconds":60` added. Keep any extra observations identical on both sides. Multiple `--grid` flags search their Cartesian product, capped at 64 configurations. Use `visitBeamWidth`, `visitBeamSavings`, `zoneVisitSavings`, `visitBatchBonusFraction`, `liveZoneStayBonusFraction` or `outingFieldMinSavingsSeconds`. The Lua runner validates bounds. A fresh process applies each configuration in memory.

The runner rejects stalls, recovery or coverage runs, slower times to target and increases in camp kills or camp work seconds on any training case. It minimizes the sum of time ratios with deterministic ties. Only the winner is checked against any holdout cases. A failed holdout or an empty feasible set returns a nonzero exit code. Inspect `results.json`, the logs and the raw reports for tradeoffs in travel, transitions, quest fights and computation time. Settings never write themselves into the addon.

## ForeverGuide 0.4.3 visit search

The release compares two changes separately. Expanded terrain gives the planner more directed walks. Quest sequencing changes which of those walks the player takes. The terrain control uses the 0.4.2 planner at `6847adc` with the expanded walks. Compare that row with 0.4.3 to isolate sequencing. Compare the two package rows for the end-to-end change.

The strict runs start from a fresh Night Elf Hunter with Classic combat, 1× XP, no rested bonus, no professions, no assumed quest starters and no riding. All runs use the published 1–60 benchmark XP curve. Runs to level 41 disable camps. Runs to level 60 allow camps at 60 seconds per kill. Level-up times are measured on the action clock, excluding any work after reaching the requested level. For each input, all actions through level 41 matched the start of the run to level 60. All completed without recovery or coverage fill. The extended world includes additional local inputs that remain outside this repository.

### Terrain and live choices

The pinned engine, quest and map revisions are unchanged. Each terrain table uses two strict Alliance Hunter seed journeys from its own world, including 0.4.2. The default six-area selection and four-stop search retained every old query. Actual measured coverage depends on the chosen route. A missing surface or endpoint still uses the ordinary estimate.

| World | Previous directed walks | Expanded directed walks | Expanded terrain ID |
| --- | ---: | ---: | --- |
| Extended | 9,957 / 11,642 | 17,004 / 19,108 | `389fb0b45fc8e6ae` |
| Public | 10,022 / 11,690 | 15,770 / 17,736 | `d416850fbd81891f` |

Previously, the local search gave up when it found a fourth job. For four to six jobs the new search keeps up to eight candidate sequences at each stop, with a hard limit of six jobs and sixteen actions. It compares the default first action with a different first action using the same final location. Waiting rewards, pins, partner planning and current commitments retain their existing protections. A projected route contributes only its first executable action. The beam can miss a better ordering.

When preparing for a long trip with a trusted empty log, the solo Alliance Hunter profile can compare up to eight complete quests from twelve offers, including up to four future offers. It checks both ends of the approach, preserves a destination chain opener and pays the cost of continuing to the original giver. The forecast uses the observed first XP bar. For up to three levels ahead it scales later bars by the squared ratio of consecutive levels. It counts estimated objective work, combat XP and decayed hand-in XP. The model cannot guarantee that a projected offer will become available. It does not assume that an unearned prerequisite has been completed. Both journey builds use live quest eligibility at each new step.

During testing the unrestricted arrival comparison delayed Encroaching Wildlife in the Swamp of Sorrows. Its follow-up then missed the earlier field trip. Reserving the chain opener avoids that ordering. A separate Riverglades case split multi-objective work for an estimated 46 seconds. The protected comparison now requires the full field-trip margin when advancing a job with multiple unfinished stops before its reward.

### Parameter search

On a development revision the public training run to level 25 took 78,947.82 seconds with a 45-second minimum saving and 78,443.54 with a 60-second minimum. The runner selected 60. The independent run to level 41 took 211,744.70 seconds against the control's 205,866.30. The gate returned failure. The release retains the 45-second default with the separate multi-objective safeguard above. The short training result alone would have selected the slower policy.

### Reading the results

All times are modeled hours, minutes and seconds. Zone changes count consecutive quest visits in different zones. Transitions include intermediate travel zones. A → B → A counts immediate returns between quest visits. Turn-ins count completed quests. Priced walks count terrain hits over requests. The extended data version is `0.1.0+build.d1eecbb675f9` and the public one is `0.1.0+build.8fb6256c2e6f`. Use the two strict profiles in the reproduction instructions above with the same XP rules.

### Level 1 to 41

| Profile | To target | Travel | Zone changes | Transitions | A → B → A | Turn-ins | Quest kills | Camp kills | Priced walks |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Extended 0.4.2 | 53:32:39 | 34:03:32 | 83 | 140 | 22 | 537 | 2591 | 0 | 1035 / 1422 |
| Extended control | 54:54:02 | 35:51:29 | 93 | 181 | 29 | 525 | 2517 | 0 | 1233 / 1428 |
| Extended 0.4.3 | 53:31:43 | 33:47:44 | 84 | 141 | 22 | 533 | 2624 | 0 | 1256 / 1431 |
| Public 0.4.2 | 57:14:39 | 37:48:16 | 99 | 168 | 28 | 549 | 2559 | 0 | 1227 / 1495 |
| Public control | 57:11:06 | 37:44:43 | 99 | 166 | 28 | 549 | 2559 | 0 | 1347 / 1487 |
| Public 0.4.3 | 55:48:51 | 37:13:33 | 94 | 181 | 26 | 522 | 2466 | 0 | 1152 / 1437 |

Extended time saved against the previous package was 0:00:56. On the same expanded terrain the planner saved 1:22:19.
Public time saved against the previous package was 1:25:48. On the same expanded terrain the planner saved 1:22:15.

The extended route saved 15m 48s of travel. Added quest work consumed 14m 52s, including 33 more quest fights. The 56-second net change is smaller than the model uncertainty. Mean log occupancy fell from 2.40 to 2.31. In one Duskwood visit, the new order finished both kill objectives of 81731 before turning in 81737. The previous order returned 81737 first.

Public mean log occupancy rose from 1.86 to 1.94. Quest-zone changes fell by five. Counting intermediate zones, total transitions rose by 13. The new public route reached level 10 around 24 minutes later and pulled ahead by level 15.

### Level 1 to 60

| Profile | To target | Travel | Zone changes | Transitions | A → B → A | Turn-ins | Quest kills | Camp kills | Priced walks |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Extended 0.4.2 | 150:45:53 | 80:06:35 | 237 | 557 | 58 | 982 | 4270 | 2205 | 1992 / 2790 |
| Extended control | 154:25:29 | 81:27:17 | 248 | 592 | 63 | 952 | 4158 | 2398 | 2312 / 2773 |
| Extended 0.4.3 | 150:25:13 | 79:31:03 | 238 | 552 | 58 | 978 | 4303 | 2205 | 2360 / 2805 |
| Public 0.4.2 | 155:42:54 | 82:20:33 | 241 | 556 | 66 | 965 | 4192 | 2398 | 2211 / 2807 |
| Public control | 155:50:10 | 82:27:49 | 241 | 555 | 66 | 965 | 4192 | 2398 | 2428 / 2793 |
| Public 0.4.3 | 151:16:26 | 79:41:55 | 235 | 545 | 59 | 951 | 4105 | 2331 | 2149 / 2725 |

Extended time saved against the previous package was 0:20:40. On the same expanded terrain the planner saved 4:00:17.
Public time saved against the previous package was 4:26:28. On the same expanded terrain the planner saved 4:33:44.

Through level 60, camp kills stayed constant on extended inputs and fell by 67 on public inputs. Compared with 0.4.2 the extended route had one more quest-zone change and five fewer total transitions. The public route had six fewer quest-zone changes and eleven fewer transitions.

### Matched quest ordering through level 41

These numbers isolate ordering on **303 complete quests and 973 actions** shared by RestedXP and both ForeverGuide versions. The 0.4.2 report used a different set of 287 quests. Compare each pair within a row. Unmatched work is excluded. The simulator reprices all orders with the same level-40 access, all compatible flights, no hearth, no risk surcharge and a common quest work model. This test cannot establish time to level or a live speed advantage.

| Model | Complete quests | Reference | 0.4.2 | 0.4.3 | Gap before | Gap after | Saved |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Frozen | 303 | 24:13:34 | 29:05:54 | 28:48:10 | 20.11% | 18.89% | 0:17:44 |
| Extended coverage | 303 | 24:12:53 | 28:53:04 | 28:38:21 | 19.28% | 18.27% | 0:14:43 |

Frozen evaluation table `4684a75631d34c03` shows 11m 52s saved within zones and 5m 52s between zones, leaving a 4h 34m 36s deficit. Matched quest-zone changes were 43 for the reference, 48 for 0.4.2 and 49 for 0.4.3. Wetlands gained 6m 43s. Stranglethorn Vale remained 51m 08s behind the reference. The second evaluation measured 1,652 of 1,850 requested walks across all three orders on table `d63b5bc2f59ab850`. The remaining legs use ordinary estimates. Neither evaluation table is used for live planning.

### Inspection of the extended level 41 journeys

| Version | Prior pickup opportunities | Suspect returns | Unused offers | Windows | Shorter orders | Walking potential |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 0.4.2 | 55 | 5 | 72 | 249 | 88 | 1:03:43 |
| Expanded terrain control | 53 | 3 | 67 | 238 | 89 | 1:21:35 |
| 0.4.3 | 54 | 4 | 70 | 240 | 92 | 0:53:07 |

The controls use recorded departure snapshots with the pickup level and profession filters applied after collection. The candidate records them directly. A prior pickup opportunity indicates a later accept that was available earlier with room in the log. A suspect return is a lead for review. Neither count proves the trip was avoidable.

OR-Tools 9.14.6206 found an optimum in each of the 240 candidate windows under the local constraints. The 53m 07s is potential walking time in 92 windows. Each window preserves the endpoint, quest action precedence and slot limits. Reordering can change the subsequent live frontier, so these savings cannot be added to the measured gains.

### Verification

The release passed 149 progression checks, 75 trip checks, 27 field checks, 32 local-return checks and 21 Python tests including CP-SAT. Camp, faction, observation, navigation, terrain, audit, smoke and package checks also passed. Both install archives were checked against the simulated files, ignoring generated timestamps and excluding the test adapter. There is no equivalent duo replay or live timing sample.

## ForeverGuide 0.4.4 local trip results

The control is 0.4.3 at `65505e5`. Both versions used the same world revisions and directed walk tables in each pair. Extended inputs used `389fb0b45fc8e6ae`. Public inputs used `d416850fbd81891f`. Each strict replay starts a solo Night Elf Hunter with Classic combat, 1× XP, the benchmark XP curve, no rested bonus, no riding and no assumed starters. The level 41 runs have camps disabled. The level 60 runs allow the existing camps at 60 seconds per kill. The new level 60 runs reproduced every action of the corresponding quest-only journey through 41. All runs reached their targets without recovery or coverage fill.

### Complete journeys

| Inputs | Version | Time to 41 | Travel | Quest-zone changes | All transitions | A → B → A | Turn-ins | Quest fights | Camp kills | Priced walks |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Extended | 0.4.3 | 53:31:43 | 33:47:44 | 84 | 141 | 22 | 533 | 2624 | 0 | 1256 / 1431 |
| Extended | 0.4.4 | 53:11:20 | 33:27:21 | 84 | 137 | 22 | 533 | 2624 | 0 | 1255 / 1428 |
| Public | 0.4.3 | 55:48:51 | 37:13:33 | 94 | 181 | 26 | 522 | 2466 | 0 | 1152 / 1437 |
| Public | 0.4.4 | 55:42:30 | 37:07:12 | 94 | 181 | 26 | 522 | 2466 | 0 | 1152 / 1438 |

| Inputs | Version | Time to 60 | Travel | Quest-zone changes | All transitions | A → B → A | Turn-ins | Quest fights | Camp kills | Priced walks |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Extended | 0.4.3 | 150:25:13 | 79:31:03 | 238 | 552 | 58 | 978 | 4303 | 2205 | 2360 / 2805 |
| Extended | 0.4.4 | 150:04:49 | 79:10:39 | 238 | 548 | 58 | 978 | 4303 | 2205 | 2359 / 2802 |
| Public | 0.4.3 | 151:16:26 | 79:41:55 | 235 | 545 | 59 | 951 | 4105 | 2331 | 2149 / 2725 |
| Public | 0.4.4 | 151:10:05 | 79:35:34 | 235 | 545 | 59 | 951 | 4105 | 2331 | 2149 / 2726 |

Quest-zone changes count successive visits to different quest zones. All transitions include intermediate zones. A → B → A counts immediate returns. Priced walks show directed terrain hits divided by requests. Changes in total time are measured from unrounded target clocks. The solo 1–41 gains were 20m 23s on extended inputs and 6m 21s on public inputs. The same gains held through level 60. Each pair had identical counts for every quest, action kind, objective index and map position. The extended run used one fewer flight and four fewer transitions. All measured savings came from travel. The new order changed the level of a few fights, reducing extended kill XP by 12. Camp work and quest fight counts were unchanged.

### Decisions behind the savings

- In Stranglethorn at level 34, a return to Booty Bay for several rewards used to leave an interaction a few seconds away unfinished. The planner now finishes nearby hand-offs before departure. When a held delivery ends near the distant rewards, it can compare two complete collection loops now against returning from town for both. It charges the old rewards' age credit, includes the exit and checks the next action against the live log. Quests 330 and 331 finished locally, followed by 188 and 97420 before the trip south. The extended run saved 14m 40.5s and rejoined the old route after action 1304.
- In Wetlands at level 21, picking up 276 before collecting for 484 removed the trip from the field to the giver and back. The extended run saved 3m 35.7s. At level 25 in the public run, collecting 464 and 98072 on one outing saved 6m 20.9s by level 27. Earlier pickup checks require headroom, eligible objectives and a priced detour. A wider test also advanced a Desolace pickup before another delivery displaced its field work. That cost about 205 seconds. The release limits these insertions to the selected terrain route or a single held field job with a local message.
- In Duskwood at level 24, repeated rewards at the same point consumed search slots. The planner can now price that endpoint once and compare finishing the remaining fields with visiting town first. The extended run saved 2m 07.0s by level 26. Individual rewards still require real quest completion. The common endpoint search excludes level-earning hand-ins.

The new pickup and two-loop comparisons use the existing solo Alliance Hunter pricing profile through level 40. The nearby hand-off and shared reward checks also run only when solo planning is active. No quest IDs or route orders from the evaluation are used to select live actions. The planner keeps the original eligibility, pin and partner rules. Directional caches are partial, and cost estimates can differ from travel in the client.

### Matched ordering through level 41

| Shared set | Pricing | RestedXP | 0.4.3 | 0.4.4 | Gap before | Gap after | Saved |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Previous 303 quests | Frozen | 24:13:34 | 28:48:10 | 28:35:48 | 18.89% | 18.04% | 0:12:22 |
| Current 305 quests | Frozen | 24:25:44 | 29:00:43 | 28:48:21 | 18.76% | 17.92% | 0:12:22 |
| Current 305 quests | Expanded evaluation | 24:25:29 | 28:51:18 | 28:37:09 | 18.14% | 17.17% | 0:14:09 |

The previous set also requires matching 0.4.2. The current intersection has 980 actions. The frozen evaluation uses `4684a75631d34c03`, identical level-40 access to all compatible flights, no hearth, no risk surcharge and the same quest work model. The expanded evaluation uses `4f8a972303333aa5`, covering 1,587 of the 1,778 requested matched walks. Both include only common completed quests. Neither measures a live race or RestedXP's time to level 60.

On the current frozen set the remaining deficit is 4h 22m 38s. Stranglethorn recovered 9m 48s and Wetlands recovered 1m 30s by destination. The remaining gaps in those zones are 41m 20s and 39m 41s. Matched quest-zone changes stayed at 49 against the reference's 43.

### Solver follow-up

| Inputs | Version | Prior pickup opportunities | Suspect returns | Windows | Shorter orders | Estimated walking potential |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Extended | 0.4.3 | 54 | 4 | 240 | 92 | 0:53:07 |
| Extended | 0.4.4 | 54 | 4 | 242 | 90 | 0:44:26 |
| Public | 0.4.3 | 58 | 6 | 248 | 84 | 0:55:59 |
| Public | 0.4.4 | 57 | 6 | 248 | 84 | 0:50:01 |

All windows reached CP-SAT optimality under their local constraints. Window boundaries change with the sequence and exclude flights. The solver can miss an entire flight detour and can suggest an order that loses time in the next visit. The potential is useful for prioritizing investigation. It cannot be added to the measured gains.

Use the strict solo, camp and audit commands in the earlier reproduction sections with these terrain versions. Run `tools/compare_trips.lua` with matching quest-only reports and the local reference projection. Include the 0.4.2 report first to reproduce the previous set. Tests passed across 149 progression, 85 trip, 27 field, 32 local-return and 21 Python checks, plus the other Lua suites and both install packages.

## 0.4.5 visit sequencing

Against 0.4.4 (`6d36e31`), the solo Night Elf Hunter reached level 41 **21m 22s earlier on extended inputs** and **8m 00s earlier on public inputs**. Both gains held to 60. Travel accounts for the entire improvement. The number of quest-zone changes, intermediate transitions, flights, hearth uses, quest fights and camp kills stayed the same in each pair.

### Strict journeys

| Inputs | Version | Time to 41 | Travel | Quest-zone changes | All transitions | A → B → A | Turn-ins | Quest fights | Camp kills | Priced walks |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Extended | 0.4.4 | 53:11:20 | 33:27:21 | 84 | 137 | 22 | 533 | 2624 | 0 | 1255 / 1428 |
| Extended | 0.4.5 | 52:49:58 | 33:05:59 | 84 | 137 | 22 | 533 | 2624 | 0 | 1244 / 1426 |
| Public | 0.4.4 | 55:42:30 | 37:07:12 | 94 | 181 | 26 | 522 | 2466 | 0 | 1152 / 1438 |
| Public | 0.4.5 | 55:34:30 | 36:59:12 | 94 | 181 | 26 | 522 | 2466 | 0 | 1150 / 1437 |

| Inputs | Version | Time to 60 | Travel | Quest-zone changes | All transitions | A → B → A | Turn-ins | Quest fights | Camp kills | Priced walks |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Extended | 0.4.4 | 150:04:49 | 79:10:39 | 238 | 548 | 58 | 978 | 4303 | 2205 | 2359 / 2802 |
| Extended | 0.4.5 | 149:43:28 | 78:49:18 | 238 | 548 | 58 | 978 | 4303 | 2205 | 2348 / 2800 |
| Public | 0.4.4 | 151:10:05 | 79:35:34 | 235 | 545 | 59 | 951 | 4105 | 2331 | 2149 / 2726 |
| Public | 0.4.5 | 151:02:05 | 79:27:34 | 235 | 545 | 59 | 951 | 4105 | 2331 | 2147 / 2725 |

Time is hours, minutes and seconds. Deltas use the unrounded clocks. All transitions include transit zones. A → B → A counts immediate quest-zone returns. The last column shows terrain hits over requested walks. Ordinary estimates fill gaps in the directed walking table.

Both builds used the same world data as their controls. Terrain versions were `389fb0b45fc8e6ae` for extended and `d416850fbd81891f` for public. Each run used Classic combat, 1× XP, no rested bonus, no mount and no assumed item starters. Camps were disabled through 41 in the audit and allowed at 60 seconds per solo kill in the full runs. The full runs reproduced the corresponding audit actions through 41 exactly. All four reached their targets with zero recoveries and no coverage fill.

Every pair had identical action counts by quest, action kind, objective index and position. Earlier or later combat changed modeled kill and drop XP by a combined −10 XP through 41 on extended inputs. The final order differences were at action 1442 for extended and 1049 for public.

### Where the time went

| Visit | Change in the live planner | Extended saving | Public saving |
| --- | --- | ---: | ---: |
| Teldrassil, level 7 | Take a message before using the hearth when the recipient lies between two confirmed rewards. The public run had only one. | 6m 01.6s | 0 |
| Darkshore, levels 10–11 | Price both hand-ins through the next giver. Pick up two village jobs before leaving on a round trip when they share the return. | 4m 08.0s | 5m 27.1s |
| Desolace, levels 30–31 | Keep the local delivery and field work together. Finish a collection before heading to a reward when an eligible follow-up returns to that same point. | 5m 40.4s | 2m 33.0s |
| Desolace, level 36 | Reverse the two hand-ins when the directed approach and onward pickup favor the farther one first. | 5m 31.6s | 0 |

The first version of the Desolace check started the field trip before a neighboring collection that already returned to town. The full extended replay lost 3m 39s against the final order there. The added guard leaves competing local returns to the ordinary planner. The decisions use quest facts and travel prices without a zone or quest ID list. They apply to the existing solo Alliance Hunter pricing profile through level 40 with terrain data. The planner commits one action and checks the log again. Partner routing and camp policy are unchanged.

### Shared quest comparison through 41

The local RestedXP projection and both ForeverGuide orders share 305 complete quests and 980 actions. The comparison uses a level 40 travel snapshot, all compatible flights, no hearth, no risk surcharge and the same quest work model. It measures ordering on shared work. It cannot establish live leveling speed or a level 60 result against RestedXP.

| Pricing | RestedXP | 0.4.4 | 0.4.5 | Gap before | Gap after | Saved |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Frozen | 24:25:44 | 28:48:21 | 28:39:37 | 17.92% | 17.32% | 8m 45s |
| Expanded evaluation | 24:25:29 | 28:37:09 | 28:27:51 | 17.17% | 16.54% | 9m 18s |

The frozen comparison uses `4684a75631d34c03`. The expanded evaluation uses `f867d260de918a50` and prices 1,590 of 1,783 requested walks from terrain. Matched quest-zone changes stayed at 49 against 43 for the reference. All matched gains came from travel within zones. The remaining frozen difference is 4h 13m 53s. The three largest deficits by destination are Stranglethorn Vale (41m 20s), Wetlands (39m 41s) and Riverglades (36m 58s).

### Visit review and regression checks

| Inputs | Version | Earlier pickup opportunities | Suspect returns | Windows | Shorter orders | Estimated walking potential |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Extended | 0.4.4 | 54 | 4 | 242 | 90 | 44m 26s |
| Extended | 0.4.5 | 51 | 2 | 241 | 89 | 34m 29s |
| Public | 0.4.4 | 57 | 6 | 248 | 84 | 50m 01s |
| Public | 0.4.5 | 55 | 5 | 248 | 84 | 44m 39s |

CP-SAT solved each bounded window to optimality under its local constraints. The windows exclude flights, can shift with the route and cannot predict downstream costs. These estimates are separate from measured savings. For example, changing the order around an escort looked cheaper locally but slowed the longer replay.

Use the strict solo, camp and audit commands in the reproduction sections above. Run `tools/compare_trips.lua` with the local reference projection and the two extended quest-only reports. All Lua suites passed, including 104 trip checks and 149 progression checks. The 21 Python tests passed. Both installation archives were verified against the replay inputs.

## 0.4.6 shared field trips

The solo Night Elf Hunter reached level 41 **30m 18s sooner on extended inputs** and **16m 18s sooner on public inputs** than in 0.4.5 (`2cb5db0`). Both gains held through level 60. The planner saved all of that time on travel. Quest actions, combat XP, quest fights, camp kills and camp time matched each control.

### Strict journeys

| Inputs | Version | Time to 41 | Travel | Quest-zone changes | All transitions | A → B → A | Turn-ins | Quest fights | Camp kills | Priced walks |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Extended | 0.4.5 | 52:49:58 | 33:05:59 | 84 | 137 | 22 | 533 | 2624 | 0 | 1244 / 1426 |
| Extended | 0.4.6 | 52:19:40 | 32:35:41 | 84 | 139 | 22 | 533 | 2624 | 0 | 1230 / 1424 |
| Public | 0.4.5 | 55:34:30 | 36:59:12 | 94 | 181 | 26 | 522 | 2466 | 0 | 1150 / 1437 |
| Public | 0.4.6 | 55:18:12 | 36:42:54 | 94 | 181 | 26 | 522 | 2466 | 0 | 1146 / 1433 |

| Inputs | Version | Time to 60 | Travel | Quest-zone changes | All transitions | A → B → A | Turn-ins | Quest fights | Camp kills | Priced walks |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Extended | 0.4.5 | 149:43:28 | 78:49:18 | 238 | 548 | 58 | 978 | 4303 | 2205 | 2348 / 2800 |
| Extended | 0.4.6 | 149:13:10 | 78:19:00 | 238 | 550 | 58 | 978 | 4303 | 2205 | 2334 / 2798 |
| Public | 0.4.5 | 151:02:05 | 79:27:34 | 235 | 545 | 59 | 951 | 4105 | 2331 | 2147 / 2725 |
| Public | 0.4.6 | 150:45:47 | 79:11:16 | 235 | 545 | 59 | 951 | 4105 | 2331 | 2143 / 2721 |

Times use hours, minutes and seconds. Savings use the unrounded clocks. All transitions include transit zones. A → B → A counts immediate quest-zone returns. Priced walks show terrain hits over requested walks. Missing walks use ordinary estimates.

The extended route took one additional flight leg (44 to 45 through level 41) and made two more transit crossings. Hearth uses, quest-zone changes and immediate returns stayed flat in both pairs. The public route used the same number of flights as before.

The builds used frozen terrain versions `389fb0b45fc8e6ae` for extended and `d416850fbd81891f` for public. Inputs were Classic combat, 1× XP, no rested bonus, no mount, no assumed professions or item starters. Camps were off in the level 41 audits. The level 60 runs used the existing 60 seconds per camp kill and reproduced the corresponding audit actions through 41. Each pair matched on counts by quest, action, objective and position. The last reordered action was 1721 on extended and 1555 on public. All runs reached the target without stalls, recoveries or coverage fill. The late XP curve remains provisional.

### What changed in the live planner

| Visit | Decision | Extended saving | Public saving |
| --- | --- | ---: | ---: |
| Wetlands, level 22 | Take the hunt on the approach to two nearby rewards to avoid returning for it. | 1m 55.3s | 0 |
| Wetlands, level 27 | Collect both jobs at the same giver before the delivery. Finish the short hand-off and visit the northern field before returning to town. | 5m 07.4s | 0 |
| Riverglades, level 37 | Take the faction-specific hunt before visiting a remote field. Finish scattered collections on the way. | 6m 49.7s | 6m 49.7s |
| Riverglades, levels 38–39 | Turn in a reward and finish a nearby conversation that opens another collection on the next outing. | 4m 13.5s | 4m 19.7s |
| Stranglethorn Vale, level 40 extended and 35 public | Take the hunts before reaching the first target. Include the next collection when pricing a long delivery that would split the current chain. | 12m 12.2s | 5m 09.0s |

Savings are changes between level milestones. Public inputs followed a different Wetlands route. One alternative Wetlands order looked faster locally but slowed the extended journey through 41, so it was discarded.

The new comparisons use the existing solo Alliance Hunter profile through level 40 with terrain data. They use the current log and travel prices without hardcoded zones or quests. For a faction-specific pair, the opposite version must belong exclusively to the other faction. A forecast can protect the next field trip only if the follow-up passes eligibility checks. The live planner chooses one executable action, then reevaluates. Duo routing and camp policy are unchanged.

### Shared quest comparison through 41

The local RestedXP projection and both extended orders share 305 complete quests and 980 actions. This excludes 18 of the reference's 323 quests and 228 of ForeverGuide's 533. All orders use a level 40 travel snapshot, every compatible flight, no hearth, no risk surcharge and the same quest work model. These are simulated ordering costs on shared work. Live leveling times and a level 60 comparison against RestedXP remain unknown.

| Pricing | RestedXP | 0.4.5 | 0.4.6 | Gap before | Gap after | Saved |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Frozen | 24:25:44 | 28:39:37 | 28:27:35 | 17.32% | 16.50% | 12m 02s |
| Expanded evaluation | 24:25:29 | 28:27:51 | 28:14:18 | 16.54% | 15.61% | 13m 33s |

The frozen comparison uses `4684a75631d34c03`. The expanded evaluation uses `59dfbbe02836a8a8` and prices 1,602 of 1,797 requested walks from terrain. The frozen gap remains **4h 01m 51s**. Matched quest-zone changes stayed at 49 against 43 for the reference. Travel within zones fell by 12m 22s while the cost of crossing between zones rose by 20s.

| Destination | Frozen deficit before | Frozen deficit after | Frozen saving | Expanded saving |
| --- | ---: | ---: | ---: | ---: |
| Stranglethorn Vale | 41m 20s | 41m 01s | 19s | 1m 57s |
| Wetlands | 39m 41s | 33m 55s | 5m 46s | 5m 21s |
| Riverglades | 36m 58s | 31m 02s | 5m 56s | 6m 15s |

Stranglethorn shows why the clocks differ. The shared comparison omits quests 574, 196 and 205. In the complete journey those quests make the northern field and the return from the distant delivery cheaper to combine. With those stops removed, the comparison prices a long direct return to the remaining reward. Stranglethorn is still the largest deficit.

### Visit review and regression checks

| Inputs | Version | Earlier pickup opportunities | Suspect returns | Windows | Shorter orders | Estimated walking potential |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Extended | 0.4.5 | 51 | 2 | 241 | 89 | 34m 29s |
| Extended | 0.4.6 | 48 | 2 | 240 | 88 | 29m 38s |
| Public | 0.4.5 | 55 | 5 | 248 | 84 | 44m 39s |
| Public | 0.4.6 | 55 | 5 | 246 | 82 | 44m 25s |

CP-SAT solved every bounded window to optimality under the local constraints. These windows exclude flights and can shift with the route. The estimates do not include downstream effects and are separate from the replay savings.

The six reduced scenarios in `tools/test_trip_gaps.lua` selected different first actions between versions. In a local Lua 5.1 timing sample, the two chain checks raised median planning CPU time from 13.6 to 18.2 ms and 10.8 to 17.5 ms. Each measurement used 40 calls to `Planner.Plan` with a fresh snapshot copy and prebuilt frontier after one warm-up. These are synthetic cases outside the client.

Use the strict solo, camp and audit commands in the reproduction sections above. Run `tools/compare_trips.lua` with the local reference projection and the two extended quest-only reports. All Lua suites passed, including 121 trip checks on both sets of inputs and 149 progression checks. All 21 Python tests passed. Both installation archives were verified against the replay inputs.

## 0.5.0 solo itinerary

The fastest validated extended order saved **7h 35m 47s through 41** and **11h 14m 59s through 60** against 0.4.6 (`8f65203`). All runs here are simulations. The reference comparison covers only shared quest work through 41.

### How the runs differ

The optimizer takes the control's exact quest actions through 41, searches for better trips, then tests inn changes against the remaining route. It cannot introduce quests or grinding. The addon selects a single verified step from the advice, prices the current route and commits through Init. When the expected step is blocked, the planner can inspect up to 24 rows and price up to four alternatives. A failed repair returns control to the regular planner. The live addon never runs the C++ search.

The extended release uses the best saved order from the review experiments. The repeatable build uses 65,000 iterations and seed 9 with the same extended data. They are different candidates. The public build uses the repeatable search on its own quest and terrain data. The reference order is excluded from all three searches.

### Solo Night Elf Hunter through 41

Classic combat, no camps, no recovery and no coverage XP. All three accepted orders reproduced every proposed quest action through the live planner and published travel route, with zero repairs. For every suggested bind the model travels to the inn and charges five seconds. It learns nearby flight paths within 200 yards and pays for that movement. In-game players can decline a bind or miss a flight. Unconfirmed NPC requirements remain manual checks. The simulation assumes the pickups succeed.

| Inputs and order | Elapsed | Travel | Quest zone changes | Travel transitions | Turn-ins | Quest fights | Mean log | Peak | Binds | Hearths |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Extended 0.4.6 | 52:19:40 | 32:35:41 | 84 | 139 | 533 | 2,624 | 2.41 | 12 | 0 | 7 |
| Extended release | 44:43:53 | 24:59:19 | 81 | 127 | 533 | 2,623 | 7.55 | 17 | 11 | 19 |
| Extended repeatable | 45:24:08 | 25:39:34 | 77 | 127 | 533 | 2,624 | 7.18 | 17 | 7 | 18 |
| Public 0.4.6 | 55:18:12 | 36:42:54 | 94 | 181 | 522 | 2,466 | 1.98 | 9 | 0 | 9 |
| Public repeatable | 45:34:48 | 26:58:50 | 89 | 146 | 522 | 2,466 | 7.15 | 17 | 8 | 24 |

### Continuation to 60

From 41 the ordinary planner takes over with the accumulated XP, bindings, cooldown, position and learned flights. With camps disabled the extended release **stalled at level 48**, at 42,355 / 135,100 XP after 885 turn-ins. The log was empty. Of 40 offers, 18 exceeded the pickup bound, 13 lacked coordinates and nine were optional or unconfirmed library work. The following separate comparisons use the existing optional 60 seconds per camp fight on both sides. This setting stays off by default in the game.

| Inputs and order | Elapsed | Travel | Quest zone changes | Travel transitions | Turn-ins | Quest fights | Camp fights | Camp visits |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Extended 0.4.6 | 149:13:10 | 78:19:00 | 238 | 550 | 978 | 4,303 | 2,205 | 6 |
| Extended release | 137:58:11 | 67:27:34 | 242 | 537 | 958 | 4,469 | 2,140 | 7 |
| Extended repeatable | 138:34:15 | 67:56:38 | 237 | 536 | 958 | 4,470 | 2,147 | 7 |
| Public 0.4.6 | 150:45:47 | 79:11:16 | 235 | 545 | 951 | 4,105 | 2,331 | 6 |
| Public repeatable | 139:34:30 | 70:02:15 | 236 | 552 | 941 | 4,235 | 2,174 | 7 |

The fastest extended run had four more changes between consecutive quest zones and 13 fewer travel transitions. It used 65 fewer camp fights across one more camp visit. Different later quests added 166 quest fights, increasing total fights by 101. An earlier public order reached 41 in 44:56:59 but required 2,362 camp fights by 60, so it failed the release gate.

### Matched RestedXP comparison

The extended comparison prices 980 actions on 305 shared complete quests at level 40 with all compatible flights, no hearth and no risk premium. It excludes the time saved by hearth changes. The same frozen terrain table as 0.4.6 gives the historical comparison. A second table covers more of the candidate walks. The public comparison uses its own matching world and a smaller intersection.

| Evaluation | RestedXP | 0.4.6 | 0.5.0 | Gap before | Gap after |
| --- | ---: | ---: | ---: | ---: | ---: |
| Frozen, extended release | 24:25:44 | 28:27:35 | 26:49:50 | 16.50% | 9.83% |
| Wider, extended release | 24:27:50 | 28:17:03 | 26:50:32 | 15.62% | 9.72% |
| Frozen, extended repeatable | 24:25:44 | 28:27:35 | 26:57:17 | 16.50% | 10.34% |
| Public repeatable, 298 quests and 957 actions | 23:53:29 | 30:16:54 | 27:39:56 | 26.75% | 15.80% |

On frozen shared work, the release still costs 2h 24m 06s more than RestedXP and changes quest zones 55 times versus 43. Removing unshared actions changes which locations are adjacent. Those counts cannot be compared directly to the full journeys. No matched live or level 60 RestedXP result is available.

### Reproduction and checks

Use the [solo build instructions](README.md#build-a-solo-itinerary). The extended and public walking tables are `389fb0b45fc8e6ae` and `d416850fbd81891f`. For the comparison, run `tools/compare_trips.lua` on locally held reference, control and candidate reports in a matching world. The frozen and wider evaluation tables are `4684a75631d34c03` and `df959578520cedcd`. Only aggregates are published.

The router retains three graph signatures. On the unchanged extended control through 41, the matched post-collection Lua heap fell from 224.1 to 72.6 MiB with identical journey output. Peak memory in the game remains unmeasured. With Hunter advice loaded, the Night Elf Druid and Orc Hunter fallback reports matched 0.4.6 exactly through 15. A separate Druid search through 15 passed the build checks and improved 7:49:54 to 6:09:04 on 99 turn-ins. No duo time was inferred from these runs.

## 0.6.0 quest-only campaign

The new solo Night Elf Hunter route finished at **112:35:55** in the extended simulation. The previous quest-only route stalled at 48. With its optional camps enabled at 60 seconds per fight, the previous route finished at 137:58:11. The new run saved **25:22:16 (18.39%)** against that completed run. No matched 1–60 RestedXP run or live client time is available.

### Why 48 changed

The 0.5.0 order ended at 41. Its quest-only continuation reached 48 with 42,355 of 135,100 XP, 885 turn-ins and no selectable next step. Waiting to change the route there left too little available XP. The new search changes which quests the player takes much earlier. It builds a pool using the solo frontier, projected kill and drop XP, and declining rewards. It keeps the normal level gates. The pool builder cannot introduce a new quest estimated above 60 fights. The largest new objective on this run required 50 modeled fights.

The optimizer moves individual actions and whole visits, then prices inn changes with downstream hearth cooldowns. It defers a low-XP pickup when the live frontier requires another prerequisite for bridge credit. The release replay used all 4,343 quest actions and 20 binds in order, with zero repairs, camp fights, recoveries or injected XP. The run reached 48 after 908 rewards and 49 after 932. That level took 2:55:44.

A separate restart check removed the saved cursor 24 steps into levels 48 and 59. With 10 and 16 held quests respectively, the live selector resumed in the current zone on quests 1120 and 5281. It needs a matching held action to join mid-run. This does not establish that a character already out of quests can recover at 48.

### Full solo replay

All clocks use hours, minutes and seconds. Changes count consecutive quest zones. Transitions include intermediate travel zones. Quest fights include modeled kills for drops.

| Build | Level 41 | Level 60 | Travel | Changes | Transitions | Rewards | Quest fights | Camp fights |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Extended 0.5.0 | 44:43:53 | 137:58:11 | 67:27:34 | 242 | 537 | 958 | 4,469 | 2,140 |
| Extended 0.6.0 | 56:30:25 | 112:35:55 | 70:48:58 | 338 | 611 | 1,337 | 5,134 | 0 |
| Public inputs 0.5.0 | 45:34:48 | 139:34:30 | 70:02:15 | 236 | 552 | 941 | 4,235 | 2,174 |
| Public inputs 0.6.0 | 57:04:29 | 115:59:13 | 74:21:43 | 364 | 675 | 1,356 | 5,069 | 0 |

The extended campaign took 11:46:32 longer to reach 41. It overtook the completed control by 50. It carried 13.18 quests on average, up from 4.89, with the same peak of 17. It took 665 more quest fights and 1,475 fewer fights overall. The old run spent 35:40:00 at camps. Savings depend on that rate. Holding every other cost fixed, the old clock would tie at roughly 17.3 seconds per camp fight. Replanning with a different rate could also change the order.

Travel increased by 3:21:24. Measured walking connections covered 1,802 of 3,256 attempted lookups, down from 2,054 of 2,658. Risk penalties, excluded from elapsed time, increased from 2,040 to 11,880 seconds. Actual deaths, availability of quest givers and respawns are unmeasured. The last reward cleared 60 by just 72 modeled XP. Lower actual XP, skipped quests or a different class can change the result.

The public-input campaign saved 23:35:18 (16.90%) over its paid control. The first quest pool fell 4,898 XP short at 59. Starting the search at level 10 with batches of four and a seven-level lookback yielded a complete pool. The replay executed all 4,398 actions with 20 binds, zero repairs and 66 XP to spare.

### Shared work through 41

The reference is used only after search. The same comparison program reprices complete shared quests at level 40, with compatible flights known, no hearth and no risk premium. Removing unshared actions changes which locations are adjacent. These clocks measure sequencing on the specified intersection. They cannot establish a 1–60 lead.

| Evaluation | Quests | Actions | RestedXP | 0.5.0 | 0.6.0 short | 0.6.0 campaign |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Frozen, all orders | 262 | 844 | 22:39:15 | 25:09:31 (+11.06%) | 24:11:30 (+6.79%) | 28:15:22 (+24.73%) |
| Wider, all orders | 262 | 844 | 22:42:31 | 25:07:25 (+10.63%) | 24:12:57 (+6.64%) | 28:15:35 (+24.44%) |
| Frozen, short routes | 305 | 980 | 24:25:44 | 26:49:50 (+9.83%) | 25:55:01 (+6.09%) | — |
| Wider, short routes | 305 | 980 | 24:27:50 | 26:50:32 (+9.72%) | 25:59:41 (+6.26%) | — |

On the 262-quest comparison the campaign made 74 changes versus 42 for RestedXP and 55 for the old order. The early sequencing regression persists on both terrain tables. The separate short route reached 41 in 43:19:53 with 533 rewards, 80 changes and the same 2,623 quest fights. It finished the legacy camp-enabled continuation in 136:34:11 with 2,140 camp fights. Its 6.09% gap applies only to the short route on the earlier 305-quest sample.

On the public inputs, the separate 260-quest, 836-action comparison gave RestedXP 22:17:01, the previous public order 26:06:47 (+17.19%) and the new campaign 28:37:05 (+28.43%). This comparison used the public terrain table and the three respective orders.

### Reproduction

Use the [solo build instructions](README.md#build-a-solo-itinerary) with a matching terrain build. The release benchmarks use NightElfHunter, classic combat, no partner and no profession or XP overrides. The level 60 control is the corresponding strict 0.5.0 report with a 60-second camp price. The new run omits the camp setting altogether. The simulator uses the actual addon publication path. The search estimate and the initial quest selection clock are excluded.

To search with the same opening, use `python3 tools/itinerary.py --target 60 --baseline prior60.json`. Add `--order validated.order` to check the saved order directly. The initial search ran 37,000 iterations with seed 9, then a visit pass, a 31,500-iteration pass with seed 21 and two passes of 26,000 and 33,000 iterations with seeds 3 and 39. The last two add 170 seconds per quest-zone change and half the time to 41 to the search score. These terms do not enter the reported clocks. A new local baseline can yield a different pool and finish.

The extended and public walking tables were `389fb0b45fc8e6ae` and `d416850fbd81891f`. For the short result we refined the 0.5.0 extended release order without binds for 24,000 iterations with seed 21 and searched binds again. Revalidate with `--target 41 --order PATH`. Run `tools/compare_trips.lua` with locally held reference, control, short and campaign reports in that order. The frozen and wider comparison tables were `4684a75631d34c03` and `df959578520cedcd`. Only aggregate comparison results are published.

## 0.6.1 fewer return trips

The full solo Night Elf Hunter simulation reached level 60 in **109:31:41**, saving **3:04:14** against 0.6.0. All of the saving came from travel. Both versions completed the same 4,343 quest actions, including 1,337 rewards, with 5,134 quest fights, zero camp kills, zero recoveries and no injected XP. The new order reached 41 **37:37 sooner**. These are simulated times.

### Where the 338 changes came from

A change counts consecutive quest actions in different zones. The earlier 242-change run on 0.5.0 did 1,204 fewer actions and used 2,140 camp fights. The quest-only campaign kept more work spread across levels. Its optimizer also tended to leave a pickup or reward behind when moving a whole visit would have broken a prerequisite or filled the 17-slot search budget. The 338 changes connected 339 visits, including 81 visits of just one or two actions. Only 28 changes closed an immediate A to B to A return.

The new search moves dependent actions with the visit, carrying at most 19 quests during final refinement. It keeps the observed flight graph, XP, log, prerequisite and combat checks in the proposal evaluator. It also reorders windows of 7 to 11 actions between fixed endpoints, charges the onward leg and revisits hearth choices. The addon still checks the actual log and prices each live instruction. One free slot gives less room for extra player pickups than the previous three. Partner play remains optional.

For example, 0.6.0 went from Stonetalon to Stormwind just to turn in quest 97237 and later stopped in Stormwind solely to pick up 344. Both are now part of one 17-action Stormwind visit. A two-reward visit to Ashenvale for 5321 and 5713 now fits in a 28-action visit. Stormwind visits fell from 25 to 19, Stranglethorn from 18 to 12 and Duskwood from 13 to 8.

### Same-work campaign results

| Metric | Extended 0.6.0 | Extended 0.6.1 |
| --- | ---: | ---: |
| Level 41 | 56:30:25 | 55:52:48 |
| Level 48 | 77:14:43 | 75:15:20 |
| Level 49 | 80:10:27 | 78:07:25 |
| Level 60 | 112:35:55 | 109:31:41 |
| Travel | 70:48:58 | 67:44:44 |
| Quest-zone changes | 338 | 279 |
| All modeled travel transitions | 611 | 541 |
| Visits with one or two actions | 81 | 56 |
| Visits for one quest only | 66 | 39 |
| Immediate returns | 28 | 22 |
| Mean / peak log | 13.18 / 17 | 14.78 / 19 |
| Hearth uses / binds | 61 / 20 | 65 / 20 |
| Measured walk hits / attempts | 1,802 / 3,256 | 1,746 / 3,208 |
| Risk penalties excluded from clock | 11,880 s | 12,480 s |

The release replay followed every action and bind with zero repairs. The last reward cleared level 60 by 172 modeled XP. XP and travel remain estimates. A player who skips work or earns less XP can diverge. The higher risk penalty and slightly lower share of measured walks are reasons to verify the result in game.

### Comparison across all 40 guide chapters

The old comparison tool stopped replay at 41 and used an early quest sample. The local archive contains later chapters. We followed the solo Alliance Night Elf Hunter 1x branch through the final 59–60 chapter. The primary result below uses only explicitly ordered pickups, objectives and rewards common to all three orders, with identical work and coordinates. Each of the 40 chapters supplied at least one matched reward. No reference actions entered search or the addon.

| Comparison | RestedXP | 0.6.0 | 0.6.1 | Gap before | Gap after |
| --- | ---: | ---: | ---: | ---: | ---: |
| 428 quests, 1,462 actions, release terrain | 59:29:56 | 71:53:48 | 68:28:08 | 20.84% | 15.08% |
| Same work, wider terrain | 59:19:35 | 72:03:20 | 68:36:17 | 21.46% | 15.64% |
| Historical through 41, 262 quests, 844 actions, frozen | 22:39:15 | 28:15:22 | 27:42:36 | 24.73% | 22.32% |
| Same early work, wider terrain | 22:42:31 | 28:15:35 | 27:39:48 | 24.44% | 21.82% |

On the 428-quest sample the change count fell from 185 to 157 versus 114 for the reference. Legs between different quest zones still cost about 9:31:23 more than the reference, offset by 51:51 less travel within zones. Quest work took 18:40 longer. This leaves **8:58:12** on this sample. Removing unmatched actions changes adjacency, so these counts cannot be compared directly with 279 on the complete run or 66 on an earlier partial sample.

**Why a complete RestedXP finish time is still unknown.** The archive contains instructions and conditional branches. The text reader followed 1,007 apparent turn-ins and reached 43 simultaneous open quests before matching, an impossible live log. It cannot resolve every condition, optional pickup, skipped quest, inventory check or travel choice. The matched subset fits 20 slots but excludes 579 apparent reference rewards and 909 ForeverGuide rewards. Both orders use fixed level-40 travel, all compatible flights, no hearth or risk surcharge, and the same combat model. This measures ordering only. A total elapsed comparison requires a complete observed or validated executable reference run with XP sources, off-quest work, transport, deviations and a matched start.

### Public-input check

With the same settings on the separate public build, the strict 60 clock fell from 115:59:13 to 109:59:19. Travel fell by 5:59:54. Quest-zone changes dropped from 364 to 287, modeled travel transitions from 675 to 550 and immediate returns from 40 to 14. Both runs completed 1,356 rewards with 5,069 quest fights and zero camp kills. The new replay executed 4,398 actions and 20 binds with zero repairs. It finished with 96 XP to spare.

The public terrain table `d416850fbd81891f` gave a separate 425-quest comparison across the same 40 chapters. Those 1,453 actions took 59:24:31 in the reference order, 74:20:43 in 0.6.0 and 69:52:25 in 0.6.1. The gap fell from 25.14% to 17.62%.

### Reproduce the results

Use a matching local terrain build, the previous validated 60 order and the same 0.5.0 comparison that supplied the initial pool. Run the optimizer with `python3 tools/itinerary.py --target 60 --baseline prior60.json --start-order previous.order`. A fresh search without `--start-order` first builds and verifies the initial route. Each proposed improvement must finish sooner in a strict replay, reduce travel and quest-zone changes, and avoid extra fights, slower leveling to 41 or extra travel transitions. A stalled or divergent proposal cannot replace the validated control.

The default search runs 155,000 visit moves at the old slot limit, then 160,000 and 260,000 proposals with the wider limit. It tests 20,000 local orderings, then 160,000 lower-temperature proposals, 16,000 more windows and up to ten inn changes. The per-stage seeds are 33, 5, 113, 40 and 22. The live addon loads the verified result and performs no native search. Both input sets used this schedule.

For the full-span order comparison, supply a locally authorized guide archive. Select the non-dungeon Alliance Forever group from the first Night Elf chapter through the last 59–60 chapter. The archive used here links to a 43–44 Riverglades entry that is registered as 42–44 Riverglades. We supplied that one explicit title alias. A broken link or a missing final chapter fails the comparison. The parser reads text and filters simple character tags, selected quest guards and includes. It omits explicit profession and dungeon steps, discards unfinished and abandoned work and requires matching objective indices. It never executes the guide or writes its order to the addon.

```sh
python3 tools/reference_order.py "$ARCHIVE" control60.json trial60.json --group "$GROUP" --start "$FIRST" --end "$LAST" --alias "$LINK=$CHAPTER"
```

The 428-quest release comparison used table `389fb0b45fc8e6ae`. The wider sensitivity test used `df959578520cedcd`. The historical 41 comparison retained the earlier sample, the 0.5.0 and short orders, and frozen table `4684a75631d34c03`. Reference inputs, local route orders and generated data stay outside this repository.

## Cross-zone travel in 0.6.2

The 9:31:23 figure comes from a comparison of **428 common quests**, covering 1,462 actions across 40 chapters. Keeping the original 0.6.1 prices and the same quests, the new order cuts that excess to **8:53:27**. That recovers 37:56, or 6.64% of the excess. It costs an extra 6:21 inside zones, for a net saving of 31:35. The strict solo campaign and the common-quest comparison answer different questions.

### Full solo campaign

Night Elf Hunter, Classic combat, unrested, 1x, no camps, no partner, terrain `389fb0b45fc8e6ae`. All three runs executed the same 4,343 quest actions for 1,337 rewards with 5,134 quest fights. The middle column replays the old quest order and binds with the new router to isolate the effect of travel selection. Clocks are hours, minutes and seconds. Differences use unrounded measurements.

| Measure | 0.6.1 | Old order with new router | 0.6.2 |
| --- | ---: | ---: | ---: |
| Level 41 | 55:52:48 | 54:34:29 | 53:32:12 |
| Level 48 | 75:15:20 | 73:57:01 | 72:57:50 |
| Level 49 | 78:07:25 | 76:49:06 | 75:42:12 |
| Level 60 | 109:31:41 | 108:13:22 | 107:01:20 |
| Travel | 67:44:44 | 66:26:25 | 65:14:28 |
| Quest-zone changes | 279 | 279 | 278 |
| All modeled travel transitions | 541 | 534 | 514 |
| Immediate returns | 22 | 22 | 26 |
| Visits with one or two actions | 56 | 56 | 59 |
| Mean / peak log | 14.78 / 19 | 14.78 / 19 | 14.60 / 19 |
| Hearth uses / binds | 65 / 20 | 65 / 20 | 62 / 19 |
| Risk penalties excluded from clock | 12,480 s | 17,520 s | 17,760 s |

The release finished **2:30:21 sooner**, a 2.29% reduction. Both installs matched the rebuilt quest and bind orders exactly and finished with zero live itinerary repairs, recoveries or camp kills. The modeled XP surplus was just 105 on the extended build and 23 on public inputs. A missed reward or lower kill XP can still leave a player short.

The router saves 1:18:19 on the unchanged route. The new order and binds save another 1:12:01. Travel accounts for all but five seconds of the improvement. Most of the gain comes from cheaper connections. The campaign eliminates only one change between quest zones, and immediate A to B to A returns increase by four.

A long final walk from a boat, zeppelin, flight or portal used to avoid the risk cost charged on direct border entry. The router now charges that cost on a cross-zone landing with more than 200 modeled yards left to walk. Transfers and nearby hand-ins stay exempt. Border entry already pays on arrival. On the level 20 Westfall to northern Stranglethorn trip for quest 93928, the old route spent about 2,856 seconds going via Kalimdor and Booty Bay. The corrected route took about 246 seconds by road and preserved the hearth. The risk charge influences the choice but is excluded from elapsed time. The higher risk total partly reflects newly counted exposure. Actual deaths, recovery time and road safety have not been measured.

The offline search now moves adjacent visits together, prices entry and exit in both directions of a move, and scores the travel between combat quests even when delivery stops intervene. It can exchange an inn when all 20 planned binds are allocated. The search can briefly consider an order short of level 60 by less than 3,000 XP to escape a local minimum. Only a complete result can leave that pass. The final Lua replay must reach 60 through quest work with no extra fights, repairs or missed binds. A blocked low-XP joint prerequisite now moves with any of its objectives and reward that would precede the required sibling hand-in. This keeps Secure the Mountain behind Frostmane Hold in the measured run.

### RestedXP order comparison

All three orders below use level 40 travel, all compatible flights, no hearth and identical terrain. Risk affects route choice but contributes zero seconds to the clock. Each column uses the same prices for every order.

| Measure | 0.6.1 router | 0.6.2 router |
| --- | ---: | ---: |
| RestedXP cross-zone travel, 114 changes | 12:49:19 | 12:12:06 |
| Old order cross-zone travel, 157 changes | 22:20:42 | 21:55:43 |
| New order cross-zone travel, 153 changes | 21:42:46 | 21:18:31 |
| Old cross-zone excess | 9:31:23 | 9:43:36 |
| New cross-zone excess | 8:53:27 | 9:06:25 |
| RestedXP total | 59:29:56 | 58:52:43 |
| Old order total | 68:28:08 | 68:03:08 |
| New order total | 67:56:33 | 67:32:18 |
| Old total gap | 15.08% | 15.58% |
| New total gap | 14.19% | 14.71% |

On the new prices the largest remaining excesses by arrival zone are Wetlands (47:33), Western Plaguelands (39:46) and Swamp of Sorrows (39:18). A leg is assigned to its destination. These differences include the effect of the previous stop and cannot be assumed independently recoverable.

**The complete RestedXP time to 60 remains unknown.** The archive's 1,007 apparent hand-ins produce a peak log of 43 before matching, above the 20-slot limit. The 428-quest comparison isolates ordering on shared work. It does not establish a playable 1–60 reference run. The full campaign is a simulation with provisional late XP, estimated travel and combat, and no observed live timing.

### Other inputs and repeatability

On the public build with terrain `d416850fbd81891f`, the strict run improved from 109:59:19 to 107:41:07, with 108:50:48 on the unchanged order under the new router. Travel dropped from 68:21:49 to 66:03:37. Quest-zone changes fell from 287 to 278 and all travel transitions from 550 to 512. Both orders completed 1,356 quests in 4,398 actions with 5,069 quest fights. The 425-quest, 1,453-action comparison under the new router improved from 69:23:05 to 67:45:08 against 58:47:04 for RestedXP. The gap fell from 18.03% to 15.26%.

On the historical 262-quest comparison through 41 the gap fell from 22.32% to 20.55% with 59 changes versus 42 for the reference. On the wider historical terrain table the 428-quest comparison through 60 moved from 15.64% to 14.77%.

To start with a validated 0.6.1 order on matching inputs, use the same 0.5.0 baseline that supplied its quest pool.

```sh
python3 tools/itinerary.py --target 60 --baseline prior60.json --start-order previous.order --transfers-only
```

The transfer pass runs 135,000 proposals with seed 43 and 8,000 local windows. The connections pass runs 90,000 proposals with seed 84, then 16,000 windows and up to ten inn changes. A fresh campaign also runs the original compaction stages first. Repeat the reference command above on the old and new router versions with the same reports, reference archive and terrain to separate pricing changes from sequencing.

## Three-zone routing in 0.6.3

The solo Night Elf Hunter reached 60 in **106:46:08**, saving **15:12** on 0.6.2. All of the saving came from travel. The planner now tries placing a group of actions inside an existing visit. When a pickup needs a higher level or a free slot, it can move after the next reward in that zone, before its own objectives. Each attempt goes through the full order checks. The search gives extra weight to entering and leaving the three target zones. Travel prices, quest rewards and combat rules stayed fixed.

### Full solo campaign

The strict replay used Classic combat at 1x, unrested, without a partner or dungeon runs. Each column uses the same inputs as the preceding release for that build. Clocks use hours, minutes and seconds. Deltas use unrounded values.

| Measure | Extended 0.6.2 | Extended 0.6.3 | Public inputs 0.6.2 | Public inputs 0.6.3 |
| --- | ---: | ---: | ---: | ---: |
| Level 41 | 53:32:12 | 53:27:06 | 53:17:48 | 53:17:20 |
| Level 48 | 72:57:50 | 72:55:22 | 72:57:39 | 72:18:20 |
| Level 49 | 75:42:12 | 75:37:09 | 75:06:53 | 74:27:34 |
| Level 60 | 107:01:20 | **106:46:08** | 107:41:07 | **107:05:33** |
| Travel | 65:14:28 | 64:59:16 | 66:03:37 | 65:28:03 |
| Quest-zone changes | 278 | 276 | 278 | 277 |
| All travel transitions | 514 | 507 | 512 | 504 |
| Immediate returns | 26 | 25 | 14 | 14 |
| Mean / peak log | 14.60 / 19 | 14.77 / 19 | 14.47 / 19 | 14.47 / 19 |
| Quest actions / rewards | 4,343 / 1,337 | 4,343 / 1,337 | 4,398 / 1,356 | 4,398 / 1,356 |
| Quest fights | 5,134 | 5,134 | 5,069 | 5,069 |
| Extra grind fights | 0 | 0 | 0 | 0 |
| Hearth uses / binds | 62 / 19 | 61 / 19 | 59 / 20 | 55 / 20 |

Both new orders finished with no itinerary repairs or recoveries. The public-input build saved **35:34**. The extended terrain version is `389fb0b45fc8e6ae` and the public-input version is `d416850fbd81891f`. As before, the risk penalties of 17,760 and 14,640 seconds respectively affect route selection and are excluded from elapsed times. The final XP margins are only 15 and 9 XP. Missing even a single kill credit in game can change the finish.

### Where the trips changed

The figures below count consecutive quest actions in one zone as one visit. Arrival time is the modeled leg into the first quest action of each visit in the full order. Flight unlocks, inn stops and travel out of a zone can shift costs elsewhere. Only the end-to-end clock measures net savings.

| Zone | Extended visits | Extended arrival seconds | Public visits | Public arrival seconds |
| --- | ---: | ---: | ---: | ---: |
| Wetlands | 8 → 8 | 2,613 → 2,169 | 7 → 7 | 1,387 → 1,153 |
| Western Plaguelands | 6 → 5 | 2,621 → 2,063 | 7 → 7 | 2,984 → 2,613 |
| Swamp of Sorrows | 7 → 7 | 1,856 → 1,693 | 8 → 8 | 3,989 → 3,204 |

* In Wetlands, more of the level 36 work happens before the Arathi leg. The extended route still comes back for quest 633.
* In Western Plaguelands, the extended order folds quest 4984 into the level 52 visit and removes a dedicated level 51 trip.
* In Swamp of Sorrows, the extended order approaches quest 49 from Duskwood instead of Westfall, cutting that leg from 462 to 299 seconds. The one-action visit remains.

### RestedXP comparison

The reference spans all 40 chapters from 1 to 60. Only 428 shared quests and 1,462 matched actions enter the extended comparison. Each order gets the same level 40 travel model, every flight path and no hearth. The raw reference reaches 43 open quests before matching. This measures sequencing on common work. It cannot establish a live race time or a complete RestedXP 1–60 time.

| Same 428 quests | RestedXP | 0.6.2 | 0.6.3 |
| --- | ---: | ---: | ---: |
| Total | 58:52:43 | 67:32:18 | **67:26:42** |
| Gap | — | 14.71% | **14.55%** |
| Zone changes | 114 | 153 | 152 |
| Cross-zone travel | 12:12:06 | 21:18:31 | 21:14:00 |
| Within-zone travel | 21:40:19 | 20:54:48 | 20:53:44 |
| Work | 25:00:18 | 25:18:58 | 25:18:58 |
| Wetlands arrivals | 0:24:32 | 1:12:05 | 1:05:50 |
| Western Plaguelands arrivals | 0:17:53 | 0:57:39 | 0:48:21 |
| Swamp of Sorrows arrivals | 0:14:50 | 0:54:08 | 0:54:08 |

The shared route saved **5:36** overall. The extra cross-zone time fell from 9:06:25 to **9:01:54**. The Swamp gain in the full campaign disappears when unmatched work is removed. On the separate 425-quest public-input comparison, total time improved from 67:45:08 to 67:30:29 against 58:47:04, shrinking the gap from 15.26% to 14.84%. Swamp arrivals there got 6:30 slower. The historical 262-quest comparison through 41 improved from 20.55% to 20.13% behind. The wider terrain table puts the 428-quest gap at 14.66%, down from 14.77%.

### Reproduction and optional guidance

Use the matching 0.5.0 campaign baseline and the validated 0.6.2 order for each set of inputs.

```sh
python3 tools/itinerary.py --target 60 --baseline prior60.json --start-order previous.order --revisit
```

The three passes run 95,000, 80,000 and 96,000 proposals with seeds 113, 34 and 67. The reference order is used only after the routes have been selected. Both searches reproduced their final orders byte for byte.

Camps are optional. Both builds reproduced the full strict report on a second run. Enabling camps at 60 seconds per kill on each build produced identical actions, travel, milestones and finish times with zero camps. The budget allows one second per 19 seconds away from camp, up to ten minutes per level including travel. The historical 60-second camp control for reconstructing the old quest pool is isolated in the simulator. A separate level 59 test with 720 XP left and no eligible quests paid 86 seconds of travel and three 60-second kills to reach 60. The same offer was rejected with one second less than its full cost available. The dungeon test checks a Scholomance pickup, saved mode and quest directions. Dungeon clearing time, group formation and dungeon XP remain unmeasured.

## Optional quest replacements in 0.6.4

### What the nine hours measure

The older **9:01:54** excess is the difference in cross-zone time for a filtered, fixed-level order of 428 common quests. All flights are available and hearths are disabled. At 152 zone changes versus 114, the extra 38 changes account for 4:04:02 at the reference average. The remaining 4:57:52 reflects longer mean prices, about 8:23 per crossing versus 6:25. This accounting depends on which average is used.

Repricing only shared actions can turn a whole series of stops into a single direct leg. The comparator now counts crossings with one or more omitted quest actions between endpoints. For the reference, positions come from the parsed stream of completed quests before intersection. For ForeverGuide, they come from the full quest action list. These positions do not include every instruction, flight or bind.

| Origin of matched crossing | RestedXP | ForeverGuide 0.6.3 | Time difference |
| --- | ---: | ---: | ---: |
| Consecutive quest actions | 24 in 2:08:36 | 19 in 1:49:25 | −0:19:10 |
| Intervening quest actions removed | 90 in 10:03:30 | 133 in 19:24:35 | +9:21:04 |
| All | 114 in 12:12:06 | 152 in 21:14:00 | +9:01:54 |

The gap is concentrated in legs created by filtering. The intervening trips still cost time and can earn XP or unlock later work. Neither row establishes a live speed advantage. Removing a quest changes the comparison set, so we keep this diagnostic on the original workload and measure replacements by elapsed time to 60.

### Full campaign and kill pace

Strict solo Night Elf Hunter, 1x, unrested, Classic quest combat and extended terrain `389fb0b45fc8e6ae`. The timed runs include walking to the camp. The only new combat is the listed optional kills. All original quest fights retain their model price of 20 seconds each. The 30- and 60-second prices test slower **extra** kills including respawns and recovery. They do not change character-wide combat speed. The reference archive was excluded from optimization.

| Extra kill pace | Extra kills | Camp time | Share | Level 60 | Saved | Quest-zone changes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Off | 0 | 0:00:00 | 0% | 106:46:08 | — | 276 |
| 20 s | 58 | 0:20:30 | 0.322% | **106:01:26** | **0:44:43** | 271 |
| 30 s | 23 | 0:12:40 | 0.199% | 106:15:06 | 0:31:02 | 273 |
| 60 s | 10 | 0:11:10 | 0.175% | 106:21:59 | 0:24:09 | 273 |

Times are rounded independently. At 20 seconds, travel falls from 64:59:16 to 63:58:21. The first quest leg of each new zone totals 27:29:41, down from 28:09:06. Physical transitions fall from 507 to 498. The guide turns in 1,330 quests with 5,133 quest fights versus 1,337 with 5,134. The optional kills pay for actual XP, including the combat XP lost with omitted objectives. No reward, completion, item, flight unlock or quest progress is credited for a camp.

The 30-second strict run repeated the same quest actions and clock. The 60-second strict trial included an eighth offer that was already too expensive at that pace. The final seven-offer router replay reproduced its time and action counts. A further strict run with camps disabled checks that the original route still works. On the public-input terrain `d416850fbd81891f`, the 30-second run used three camps, 25 fights and 12:58 including approaches. It saved **18:11**, finishing at 106:47:22 with 274 quest-zone changes and 501 transitions. The same rules found different eligible trips on that build.

### Where the payoff flattens

These additional runs replay the order with the simulator and router at 20 seconds per kill. A separate absolute budget rejects a camp if it would no longer fit. The ordinary 5% and ten-minute limits always apply. This is a sensitivity test of the selected offers. It does not exhaust all possible combinations.

| Extra budget | Time actually used | Kills | Saved through 60 |
| --- | ---: | ---: | ---: |
| 5 minutes | 4:30 | 10 | 30:49 |
| 10 minutes | 8:50 | 23 | 34:52 |
| 15 minutes | 14:10 | 39 | 39:21 |
| Session limits only | 20:30 | 58 | 44:43 |

The first 4:30 captured about 69% of the best measured saving. At level 50, four Skeletal Flayers in Western Plaguelands cover 1,050 XP from An Orphan Looking for a Home. That one change in isolation saved 15:42 at 20 seconds. A level 59 alternative replacing quest 6024 passed an isolated test but raised the combined time from 106:01:26 to 106:10:31. The search now checks marginal savings after earlier trades and drops that offer. At 30 seconds, a ten-minute ceiling performed worse than a five-minute ceiling because it spent the budget before a more valuable trip.

### How to reproduce

Start from the matching 0.6.3 validated order and prior campaign baseline. The normal optimizer retains all original quest actions. The optional step tests independent, unaccepted quests against nearby outdoor camps. It excludes required prerequisites and shared unfinished kill or drop objectives, and tests whole-trip savings through 60. The replay keeps at most one offer per level. The live quote requires at least 60 seconds of projected savings and 25% of the camp cost in savings. The guide uses real XP and a deadline for each offer.

```sh
python3 tools/itinerary.py --target 60 --baseline prior60.json --order validated.order --camp-pace 30
lua tools/itinerary_camps.lua build/itinerary/NightElfHunter/60/quest-only.json --sweep 20/0 20/300 20/600 20/900 20/19200 25/19200 30/19200 60/19200
```

Each sweep input gives seconds per kill and the total additional budget in seconds. The sweep checks the model and travel consequences. Only the separate strict runs exercise the full addon. The two builds use the same rules and separate local game data. The camp list has limited coverage and the search starts at 41. These results do not establish a universal optimum, a live finish time or a new RestedXP margin. Crowding, XP sharing, rested bonuses and incomplete kills can change the result.

## Early camps and full route comparison in 0.6.5

The fastest strict solo Night Elf Hunter run reached level 60 in **105:41:13**. It spent **43:59** on camp approaches and kills, or **0.694%** of the run. It saved **1:04:55** against the same itinerary with camps disabled. Six new exchanges before level 41 account for **20:12** of that saving. This is a simulated time. The licensed reference does not yield a valid finish under the same camp budget, so there is no measured head-to-head winner.

### Strict 1–60 results

All times use hours, minutes and seconds. Each pace changes only the cost of extra camp kills. The solo, unrested, 1x Classic model charges quest combat at its normal pace. Each run includes travel, binds and cooldowns. Quest-zone changes count consecutive quest actions in different zones. Transitions also count travel legs through other zones.

| Camp pace | Level 41 | Level 60 | Faster than 0.6.4 at same pace | Camp visits | Extra kills | Charged time | Share | Quest-zone changes | Transitions |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Off | 53:27:06 | 106:46:08 | 0:00:00 | 0 | 0 | 0:00:00 | 0% | 276 | 507 |
| 20 s | 53:06:54 | 105:41:13 | 0:20:12 | 13 | 115 | 0:43:59 | 0.694% | 270 | 497 |
| 30 s | 53:21:59 | 106:09:58 | 0:05:08 | 7 | 26 | 0:16:18 | 0.256% | 272 | 502 |
| 60 s | 53:23:29 | 106:18:22 | 0:03:38 | 6 | 13 | 0:16:18 | 0.256% | 272 | 502 |

Differences use the unrounded clocks. At 20 seconds, travel fell from 64:59:16 to 63:39:00 and quest fights fell from 5,134 to 5,101. The route kept 1,324 of the original 1,337 turn-ins. Each trial kept the 19 hearth binds, used at most 19 log slots and needed zero repairs or recoveries. No partner, dungeon, supplemental XP or changed quest rewards were used.

| New camp at 20 s | Level | Kills | Quest replaced |
| --- | ---: | ---: | ---: |
| Defias Highwayman | 20 | 1 | 1097 |
| Skeletal Horror | 23 | 16 | 245 |
| Foulweald Totemic | 25 | 13 | 98197 |
| Bloodfury Slayer | 27 | 1 | 98459 |
| Lashtail Raptor | 35 | 24 | 577 |
| Undead Ravager | 38 | 2 | 95059 |

The 30 and 60 second runs used only the level 27 and 38 exchanges from this table. At level 20 the Westfall exchange has an estimated gross value of 83 seconds. One 20-second kill clears the 60-second savings threshold. At 30 seconds the same kill would save only 53 seconds and the guide keeps the quest.

The reimport added density evidence to 176 lower-level kill objectives on each build. The search checks all levels with a preceding stop, tests each substitution through 60, then keeps improvements that still pay together. The guide requires observed XP before omitting a pickup. The player can stop early and resume questing. Camp time includes the approach and a session clock charges downtime. Quotes reserve one second below the 5% limit and allow at most ten minutes per level. Actual time spent outside the advice is up to the player. The separate empty-log fallback still starts at 41.

The extended build uses world `5f0b50842f1d` and terrain `389fb0b45fc8e6ae`. The public-input build uses world `c38faec1fc0f` and terrain `d416850fbd81891f`. With public inputs the default took 107:05:33. At 30 seconds, four exchanges including one at level 26 took 20:14 for 35 kills and approaches (0.316%). The route reached 60 in 106:44:13 with 274 quest-zone changes and 501 transitions. That saved 21:20 against its default and 3:09 against 0.6.4 at the same pace.

### What the RestedXP comparison can establish

The previous 14.55% and 9:01:54 figures describe 428 shared quests at a fixed level with all flights and no hearth. Removing intervening stops created 133 of 152 ForeverGuide crossings and 90 of 114 reference crossings. The new comparison leaves each route's own quest set intact through pricing. It parses all 40 chapters in the local guide archive as text. It uses the same starting character, XP curve, travel router, terrain, learned flights, one-hour hearth cooldown, quest rewards and combat model. It charges movement between successive stops independently for each route.

* After filtering group steps, there are 992 completed quest records. On extended data, 41 have group flags, six require a dungeon, one requires a profession, 19 lack locations and 69 have an unsatisfied prerequisite. The remaining **856** can be priced. The projected log peaks at 29. Moving 16 unstarted pickups to their first use keeps it at or below 20 and charges the changed travel. This is one possible repair to an approximate parse.
* The replay uses 637 explicit objectives and fills 441 omitted objectives from the game data before turn-in. Three commands have no matching objective. Four rewards are unknown and contribute zero XP. Each of 29 item starts costs one assumed 20-second fight with no XP. The replay matches 28 bind stops and 31 flight stops. Four services lack a compatible nearby node. Neutral inns now qualify in both the search and the comparison. This reduced the 20-second reference estimate by **30:46**. Recompiling both saved ForeverGuide orders preserved their original inn selections.
* The diagnostic that ignores pickup level gates ends at level 54, **1,107,556 XP short**. It attempts 147 under-level pickups. Enforcing minimum pickup levels and the rolling grind cap stops the reconstruction at level 2, 221 XP short of the next required pickup at 20 seconds per kill. This is a limitation of the reconstruction. The actual guide can earn XP from work the parser misses.
* The parser handles simple character conditions and explicit XP targets. It cannot resolve all optional branches, overlapping objectives, dropped quests, incidental combat, exploration, item acquisition or death skips. It uses the shared router between stops instead of executing every travel instruction in the guide. Repaired pickups can add detours. The simulator uses provisional XP thresholds and cannot measure downtime or live play.

### How much the missing XP matters

For sensitivity only, the comparator prices extra XP as equal-level kills at the 27 recognized XP goals, mandatory pickup levels and finish. The 20-second case needs **1,230,265 XP** beyond modeled quest work. Of 4,646 extra kills, 3,167 cover explicit goals, 702 cover level gates and 777 cover the remaining 263,226 XP after the route ends at 58. Raising the character's level also changes combat XP and reward decay. These scenarios exceed the grind budget and are excluded from the strict results. They never enter the addon.

| Assumed marginal time per missing kill equivalent | Reconstructed reference to 60 | Share spent filling missing XP | ForeverGuide at 20 s versus estimate |
| --- | ---: | ---: | ---: |
| 15 s | 100:26:10 | 19.27% | 5:15:03 slower (5.23%) |
| 20 s | 106:53:20 | 24.15% | 1:12:07 faster (1.12%) |
| 20 s, minimum pickup levels and finish only | 105:55:22 | 23.37% | 0:14:08 faster |

The 15-second price tests whether incidental XP comes cheaply while traveling. The addon accepts camp paces of 20–600 seconds. Holding the 20-second reference path fixed, the result changes sign at **19.07 seconds** per extra kill equivalent. Each second shifts the result by 1:17:26. At 20 seconds the reference reaches 41 in 47:43:30 and spends 49:49:26 on travel across the whole run. ForeverGuide spends 13:49:34 more on travel while turning in 468 more quests. A large part of the final comparison therefore depends on pricing the XP gap. With public inputs, 853 reference quests and 4,699 assumed extra kills at 20 seconds yield 107:01:19. Matching live runs would be needed to resolve the margin.

### Reproduction

Use the matching freshly imported world, terrain, saved order and strict quest-only report. The control must reproduce before the new offers can be installed. For the other tested paces replace 20 with 30 or 60.

```sh
python3 tools/itinerary.py --target 60 --order validated.order --quest-control quest-only.json --camp-pace 20
lua tools/itinerary_camps.lua quest-only.json --sweep 20/19000 25/19000 30/19000 35/19000 40/19000 45/19000 50/19000 55/19000 60/19000
```

The sweep is a quick replay. The strict run exercises the addon. To compare local strict reports, use a licensed archive and its matching chapter names. The source archive and its step sequence stay local. The output contains aggregate statistics. The older `reference_order.py` remains available for historical common-work diagnostics.

```sh
python3 tools/reference_campaign.py "$GUIDE_ARCHIVE" quest-only.json 20s.json 30s.json 60s.json \
  --group 'RestedXP Forever Guide (A)' --start '1-6 Shadowglen' \
  --alias '43-44 Riverglades=42-44 Riverglades' --end '59-60 Winterspring/Silithus part 2' > comparison.json
```
