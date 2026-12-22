---
name: foreverguide-research
description: Study public WoW Forever planners, travel data and competing guides before changing ForeverGuide. Use for evidence gathering, attribution and redistribution checks.
---

# Study an idea independently

1. Start with a loss in our own strict journey. Record the build, observation profile, first decision, available work, current log and the cost of returning. Ask which information the player actually had at departure.
2. For each outside source record URL, revision, material type and permissions. Read design notes first. Describe a hypothesis in game terms and write a small fictional counterexample before implementing it. Leave the source out of the implementation workspace.
3. Work from ForeverGuide's eligibility, pricing and publication interfaces. Derive a different solution against the counterexample. Use original tests, scoring rules and thresholds measured on our own inputs. Avoid translations of upstream functions, guide sequences, comments, artwork, fixtures and route tables. Give design credit even where no code is reused.
4. Reconcile claims about game mechanics with the Forever client and our observations. Conflicting evidence stays a hypothesis. In particular check log capacity, graveyard selection, water, quest prerequisites, enemy faction and directed elevation changes. Never infer a safe logout spot from video alone.
5. Read LICENSE.md before publishing. Inspect the staged file list and diff, including ignored artifacts if building locally. Keep personal captures, generated worlds and commercial routes outside Git. Use local copies only where permitted. Preserve licenses and source obligations of any separately built navigation dependency.

## Reading list and questions

- [Polestar Forge assessment](https://github.com/Polestar-Guides/polestar/blob/709fbc1109aa3d224e16b5b5cb9da224eff385e3/docs/forge/judge.md) and [routing](https://github.com/Polestar-Guides/polestar/blob/709fbc1109aa3d224e16b5b5cb9da224eff385e3/docs/forge/routes.md) inspired the questions about missed opportunities and feasibility. Can an earlier visit absorb work that later required its own journey? Check the [separate component rights](https://github.com/Polestar-Guides/polestar/blob/709fbc1109aa3d224e16b5b5cb9da224eff385e3/THIRD_PARTY.md).
- [ChronoRoute](https://github.com/kreptafire/ChronoRoute) suggests studying small local permutations separately from regional planning. Treat its source as reference only. Test our own search with a forced exit and prerequisite constraints.
- [ForeverQuestPath](https://github.com/sebmak/ForeverQuestPath) and [SafePassage](https://github.com/Billyhaine/SafePassage-forever) raise questions about walkability, hostility and transport waits. Test both directions with our own endpoints. [FlightDataRecorder](https://github.com/bizzal70/FlightDataRecorder) suggests checking ride duration separately from boarding and approach.
- Use [Questie Forever fixes](https://github.com/xelblch/questie-forever-fixes) to identify records worth verifying independently. Trace data back to a permitted input before editing the importer.
- For offline algorithms use [OR-Tools CP-SAT](https://developers.google.com/optimization/cp/cp_solver), integer costs and explicit solver statuses. A local Lua 5.1 replay is the final execution check. An MCP connection or a character upload is unnecessary.
