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
