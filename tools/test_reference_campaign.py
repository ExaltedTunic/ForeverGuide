"""Only synthetic chapters. Real guide files stay local."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from reference_campaign import parse, schedule


class ReferenceCampaignTests(unittest.TestCase):
    def test_controls_keep_position_and_ignore_xp_conditions(self):
        order, stats = parse(["""step
.accept 11
.goto 25/1,-40.1,123,10
.fp
.xp 8-330
.complete 11,1
.xp <9,1
.xp 8.2
.xp 9+300 << Hunter
.xp 10 << Mage
.turnin 11
.home
"""], {"hunter"})
        self.assertEqual([a.get("kind", a.get("k")) for a in order],
                         [0, "fp", "xp", 1, "xp", "xp", -1, "home"])
        self.assertEqual(order[1]["point"], [25, 1, -40.1, 123])
        self.assertEqual([a["offset"] for a in order if "offset" in a],
                         ["-330", ".2", "+300"])
        self.assertEqual(stats["xpGoals"], 3)

    def test_incomplete_abandoned_and_group_work(self):
        events, stats = parse(["""step
.accept 4
.accept 9
.complete 4,1
.abandon 4
step
.group 3
.accept 8
.xp 10
.turnin 8
step
.accept 4
.turnin 4
"""], set())
        self.assertEqual([(a["q"], a["k"]) for a in events], [(4, 0), (4, -1)])
        self.assertEqual(stats["groupStepsExcluded"], 1)
        self.assertEqual(stats["openQuests"], 1)

    def test_repair_preserves_work_and_never_moves_an_active_pickup(self):
        events = [dict(q=1, k=0), dict(q=1, k=1), dict(q=2, k=0), dict(q=3, k=0),
                  dict(q=3, k=-1), dict(kind="home"), dict(q=2, k=1),
                  dict(q=2, k=-1), dict(q=1, k=-1)]
        order, peak, moved = schedule(events, 2)
        self.assertEqual((peak, moved), (3, 1))
        self.assertEqual(order, events[:2] + events[3:6] + events[2:3] + events[6:])
        self.assertEqual(schedule(order, 2), (order, 2, 0))
        with self.assertRaisesRegex(ValueError, "without dropping work"):
            schedule(events, 1)


ROOT = Path(__file__).resolve().parents[1]
LUA = os.environ.get("LUA", "lua")


@unittest.skipUnless(shutil.which(LUA) and (ROOT / "Addon/Data/Live/Terrain.lua").exists(),
                     "requires local game data and terrain")
class ReplayTests(unittest.TestCase):
    def test_reference_is_independent_and_paid(self):
        # The starting quest alone cannot reach 60. Its omitted objectives
        # must still be performed once. The paid estimate is disqualified.
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "stream.json"
            command = [LUA, "tools/reference_campaign.lua", source]
            actions = [dict(q=456, k=0), dict(q=456, k=-1)]
            source.write_text(json.dumps(actions + [dict(q=99999999, k=0)]))
            picked = json.loads(subprocess.check_output(command + ["--filter"], cwd=ROOT))
            self.assertEqual(picked, {"ids": [456], "excluded": {"unknown": 1}})
            source.write_text(json.dumps(actions))
            report = json.loads(subprocess.check_output(command, cwd=ROOT))
            self.assertEqual(report["diagnostic"]["turnIns"], 1)
            self.assertGreater(report["coverage"]["inferred"], 0)
            self.assertEqual(report["diagnostic"]["extraXp"], 0)
            capped = report["capped"]["20"]
            self.assertEqual(capped["stopped"], "finish")
            self.assertLess(capped["extraShare"], 0.05)
            self.assertLess(capped["level"], 60)
            scenario = report["scenario"]["20"]
            self.assertEqual(scenario["level"], 60)
            self.assertFalse(scenario["withinCap"])
            self.assertEqual(scenario["extraSeconds"], 20 * scenario["extraFights"])
            self.assertGreaterEqual(sum(scenario[k] for k in ("killXp", "turnInXp", "dropXp", "extraXp")),
                                    report["requiredXp"])
