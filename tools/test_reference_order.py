"""Local comparison tests on synthetic instructions."""
import unittest
from reference_order import active, chain, events, match


class ReferenceTests(unittest.TestCase):
    def setUp(self):
        self.tags = {"hunter", "alliance"}
        self.chapters = {
            ("A", "Start"): "#name Start\n#next Old << Hunter\nstep\n.accept 10\n#include Field",
            ("A", "Field"): "step\n.complete 10,1\n.complete 10,1\nstep << !Hunter\n.accept 11",
            ("A", "End"): "#name End\nstep\n.turnin 10\nstep\n.dungeon 1\n.accept 2",
        }

    def test_branch_include_and_broken_link(self):
        with self.assertRaises(ValueError):
            list(chain(self.chapters, ("A", "Start"), self.tags, {}))
        route = chain(self.chapters, ("A", "Start"), self.tags, {"Old": "End"})
        rows, counts = events(route, self.tags)
        self.assertEqual(rows, [(10, 0), (10, 1), (10, -1)])
        self.assertEqual(counts["chapters"], 2)
        self.assertEqual(counts["peakBeforeMatching"], 1)
        self.assertTrue(active("step << Other/Alliance Hunter", self.tags))
        self.assertFalse(active("step << Alliance !Hunter", self.tags))

    def test_cycles_are_rejected(self):
        self.chapters["A", "End"] += "\n#next Start"
        with self.assertRaises(ValueError):
            list(chain(self.chapters, ("A", "Start"), self.tags, {"Old": "End"}))

    def test_abandoned_work_and_missing_objectives(self):
        rows, _ = events(["step\n.accept 3\n.complete 3,1\n.abandon 3\n.accept 3\n.turnin 3"], self.tags)
        report = {"actions": [dict(questId=3, kind=kind, objectiveIndex=index)
                              for kind, index in [("Accept", 0), ("Kill", 1), ("TurnIn", 0)]]}
        self.assertEqual(match(rows, [report]), ([], 0))

    def test_capacity_excludes_whole_quest(self):
        rows = [(q, k) for k in (0, -1) for q in range(1, 22)]
        report = {"actions": [dict(questId=q, kind="Accept" if k == 0 else "TurnIn",
                                   objectiveIndex=0) for q, k in rows]}
        actions, excluded = match(rows, [report])
        self.assertEqual(len(actions), 40)
        self.assertEqual(excluded, 1)
        self.assertEqual(len({a["questId"] for a in actions}), 20)
