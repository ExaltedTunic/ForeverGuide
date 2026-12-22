---
name: foreverguide-benchmarks
description: Run reproducible speed, grinding, travel and regression checks for a ForeverGuide planner change or tuning experiment.
---

# Evaluate a release candidate

1. Read BENCHMARKS.md. Save the previous revision, data fingerprints, character, target, combat assumptions, observations and terrain version. Use separate working directories and immutable inputs. Keep reports in build/.
2. Run Lua 5.1 syntax checks, the relevant tools/test_*.lua scripts, lua tools/sim_progression.lua and python3 -m unittest discover -s tools. Navigation packaging needs the separately obtained inputs. Test the addon without them as well.
3. Run strict 1–41 solo without camps and strict 1–60 with the same declared camp pace on each side. Verify the target was earned with zero recoveries and zero coverage fill. Check alternate world inputs or another character as a holdout. Record stalls explicitly.
4. Select parameters on training runs only. Reject slower times to target or increased camp kills and seconds. Check travel, quest kills, turn-ins, zone changes, reversals, terrain coverage and compute cost separately. Inspect adverse tradeoffs and the first divergent step. Repeat the winner from a fresh start without tracing.
5. For a reference comparison use tools/compare_trips.lua locally. Freeze the common quest set across all contenders, reprice on the same travel graph and disclose overlap, excluded work, assumptions and unmatched portions. A matched ordering comparison cannot establish a live race result.
6. Publish aggregate numbers, test commands and remaining uncertainty. Review git diff --cached and keep private data, solver traces, recordings, licensed tables and reference orders out of the public source tree.

## Automate the comparison

Use `python3 tools/route_trials.py --help` for grid search and holdout syntax. Select the baseline with `--control-root`, keep both source trees unchanged while trials run and use a new output directory. The world hash includes directed walks. Inspect each run’s unrounded clock, visits, camp counts and validation status. If a faster training result loses on a holdout, retain the control and report the failed case. Never optimize on another guide’s private order. Use shared work for final evaluation only.
