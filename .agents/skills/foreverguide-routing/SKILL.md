---
name: foreverguide-routing
description: Diagnose backtracking and implement bounded, terrain-aware quest sequencing in ForeverGuide. Use when changing trip selection, pickups, zone visits or travel costs.
---

# From a detour to a live change

1. Find the first departure where two plans differ. Reconstruct the state immediately before it with tools/journey_runner.lua and tools/journey_model.lua. Separate Accept, field work and TurnIn. An early pickup must fit throughout the interval before its original slot. A later reward may depend on work done during the excursion.
2. Make a tiny test with a crowded log, two pickups, a remote reward and an asymmetric return. Freeze start and end, work, unlocks, XP and transport. Price every arc in the direction traveled. Include the onward leg. Compare a solver result with exhaustive enumeration on small inputs.
3. In Addon/Core/Planner.lua use real frontier facts for the next action. Forecast checks can value a future pickup. They cannot authorize it now. Count a future level only after modeled earnings cover its XP deficit. Recompute after progress, level changes, new travel options and log edits.
4. Keep search deterministic and bounded by state count, candidates, jobs and depth. Cache leg prices within a decision. Incomplete or unreachable comparisons preserve the existing lead. Keep any expensive native navigation, solver and simulation offline.
5. Verify pins, exclusions, active passes, quest windows, chain prerequisites, slot reserves, partner availability and commitment rules. Solo must work alone. Leave SYNC_PROTOCOL 6 and duo pairing semantics intact. Do not add automatic death, logout or grind actions.
6. For terrain, measure directed gaps and competing orders with tools/terrain.py. Keep faction and pinned map versions fixed. Record failed walks, sampling policy, table size and hits on actual ground legs. Run both planner versions on the same table before crediting search with gains.

## Run the local analysis

Use `lua tools/sim_progression.lua --audit-journey build/audit.json strict 41 build/hunter.json` with the profile in BENCHMARKS.md. Run `python3 tools/visit_review.py build/audit.json` and `python3 tools/visit_solver.py build/audit.json`. The solver requires the optional tools/requirements-solver.txt dependency. Match the first changed action by its one-based index. Reconstruct the original decision from that row’s pre-travel log and offers. Validate field order, shared combat targets, time-sensitive rewards and actual service stops before treating solver output as a routing opportunity.

Reproduce the change in tools/test_terrain.lua or a real-driver scenario. Use a counterexample where a pending pickup becomes legal only at the next level. Also test just below the required XP, with a different exit and with an unreachable edge. Confirm the proposed first action comes from the existing frontier.
