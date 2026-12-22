"""Build-time regression gates for the published itinerary."""

import copy
import unittest

import itinerary


def report():
    return dict(profile="strict", level=41, targetLevel=41, targetSeconds=300,
                dataVersion="test", tuningVersion="test", observations={},
                terrain=dict(version="walks", control=False),
                combat=dict(fights=3),
                actions=[dict(questId=1, kind="Accept", objectiveIndex=0),
                         dict(questId=1, kind="TurnIn", objectiveIndex=0)])


class ItineraryTests(unittest.TestCase):
    def setUp(self):
        self.base = report()
        self.trial = copy.deepcopy(self.base)
        self.trial["targetSeconds"] -= 1
        self.trial["itinerary"] = dict(actions=2, repairs=0, binds=[dict(index=1)])
        self.order = [(1, 0), (0, -1), (1, 9)]

    def check(self):
        itinerary.validate(self.base, self.trial, self.order)

    def test_verified_order(self):
        self.check()

    def test_reject_drift(self):
        for field, value in (("combat", dict(fights=4)), ("targetSeconds", 300),
                             ("profile", "recover"), ("recoveries", [1]), ("stall", "stop"),
                             ("coverage", {"seconds": 1}), ("dataVersion", "new"),
                             ("observations", {"character": "alternate"}),
                             ("terrain", dict(version="old", control=False))):
            with self.subTest(field=field):
                original = self.trial[field] if field in self.trial else None
                self.trial[field] = value
                with self.assertRaises(ValueError):
                    self.check()
                self.trial[field] = original

    def test_reject_lost_work(self):
        self.order.pop()
        with self.assertRaisesRegex(ValueError, "different quest work"):
            self.check()

    def test_reject_changed_sequence(self):
        self.trial["actions"].reverse()
        with self.assertRaisesRegex(ValueError, "diverged"):
            self.check()

    def test_reject_failed_bind(self):
        self.trial["itinerary"]["binds"] = []
        with self.assertRaisesRegex(ValueError, "bind"):
            self.check()

    def test_missing_prefix(self):
        full = copy.deepcopy(self.trial)
        full["milestones"] = {"41": self.trial["targetSeconds"]}
        itinerary.validate_continuation(self.base, self.trial, full)
        full["actions"].reverse()
        with self.assertRaisesRegex(ValueError, "prefix"):
            itinerary.validate_continuation(self.base, self.trial, full)

    def test_continuation_budget(self):
        self.order = None
        self.base["camps"] = dict(fights=20)
        self.trial["camps"] = dict(fights=21)
        with self.assertRaisesRegex(ValueError, "camp fights"):
            self.check()
        self.trial["camps"]["fights"] = 19
        self.check()
