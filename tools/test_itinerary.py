"""Build-time regression gates for the published itinerary."""

import copy
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock
import subprocess
import tempfile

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


class CampaignTests(unittest.TestCase):
    def setUp(self):
        self.base = report()
        self.base.update(level=60, targetLevel=60,
                         observations=dict(combat="classic", character="NightElfHunter", campSeconds=60),
                         camps=dict(fights=10))
        self.trial = copy.deepcopy(self.base)
        del self.trial["camps"]
        del self.trial["observations"]["campSeconds"]
        self.trial.update(targetSeconds=250, combat=dict(fights=12),
                          itinerary=dict(actions=2, repairs=0, binds=[]))
        for a in self.trial["actions"]:
            a["questId"] = 2
        self.order = [(2, 0), (2, 9)]
        self.seed = dict(combat=dict(fights=14), actions=copy.deepcopy(self.trial["actions"]))

    def check(self):
        itinerary.validate_campaign(self.base, self.seed, self.trial, self.order)

    def test_quests_replace_paid_camps(self):
        self.check()
        self.trial["combat"]["fights"] = 14
        with self.assertRaisesRegex(ValueError, "combat"):
            self.check()

    def test_cannot_add_camps_or_fake_xp(self):
        self.trial["observations"]["campSeconds"] = 60
        with self.assertRaisesRegex(ValueError, "camp"):
            self.check()
        del self.trial["observations"]["campSeconds"]
        self.trial["camps"] = dict(fights=1)
        with self.assertRaisesRegex(ValueError, "camp"):
            self.check()
        del self.trial["camps"]
        self.trial["observations"]["killXp"] = {"1": 100000}
        with self.assertRaisesRegex(ValueError, "observations"):
            self.check()

    def test_stall_and_early_finish_are_rejected(self):
        self.trial["level"] = 48
        with self.assertRaisesRegex(ValueError, "incomplete"):
            self.check()
        self.trial["level"] = 60
        self.trial["actions"].pop()
        with self.assertRaisesRegex(ValueError, "diverged"):
            self.check()

    def test_no_fallback_or_extra_quest_fights(self):
        self.trial["itinerary"]["repairs"] = 1
        with self.assertRaisesRegex(ValueError, "diverged"):
            self.check()
        self.trial["itinerary"]["repairs"] = 0
        self.seed["combat"]["fights"] = 11
        with self.assertRaisesRegex(ValueError, "combat"):
            self.check()

    def test_comparison_cannot_inflate_camp_cost(self):
        self.base["observations"]["campSeconds"] = 600
        with self.assertRaisesRegex(ValueError, "comparison"):
            self.check()


class CompactionTests(unittest.TestCase):
    def setUp(self):
        self.base = report()
        self.base.update(targetLevel=60, level=60, travelSeconds=210, questZoneChanges=9,
                         zoneTransitions=13, milestones={"41": 200})
        self.trial = copy.deepcopy(self.base)
        self.trial.update(targetSeconds=280, travelSeconds=190, questZoneChanges=7,
                          zoneTransitions=10, itinerary=dict(actions=2, repairs=0, binds=[]))

    def check(self):
        itinerary.validate_compaction(self.base, self.trial, [(1, 0), (1, 9)])

    def test_full_campaign(self):
        self.check()

    def test_fewer_changes_alone_are_insufficient(self):
        for key, value in (("travelSeconds", 210), ("questZoneChanges", 9),
                           ("zoneTransitions", 14), ("milestones", {"41": 201}),
                           ("targetSeconds", 301), ("combat", {"fights": 4}),
                           ("camps", {"fights": 1}), ("level", 48)):
            with self.subTest(key=key):
                original = self.trial
                self.trial = dict(original, **{key: value})
                with self.assertRaises(ValueError):
                    self.check()
                self.trial = original

    def test_transfer_passes_preserve_binds_and_feed_each_other(self):
        self.check_passes(False, [("60", "135000", "43", "transfers"),
                                  ("60", "90000", "84", "connections")])

    def test_revisit_passes_preserve_binds_and_feed_each_other(self):
        self.check_passes(True, [("60", "95000", "113", "approaches"),
                                 ("60", "80000", "34", "combine"),
                                 ("60", "96000", "67", "opening")])

    def check_passes(self, revisit, expected):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            saved = root / "previous.order"
            saved.write_text("1 0\n0 -2\n1 9\n")
            world = root / "world"
            world.write_text("GRAPH\nROUTE 1\n2 9\n")
            args = SimpleNamespace(transfers_only=not revisit, revisit=revisit, seed=9,
                                   iterations=None, no_binds=False)
            calls = []

            def run(folder, program, *argv, output=None):
                if output is not None:
                    self.assertEqual(argv[0], "tools/itinerary_bridges.lua")
                    output.write_bytes((folder / "sequence").read_bytes())
                    return
                calls.append(argv)
                self.assertEqual(world.read_text(), "GRAPH\nROUTE 3\n1 0\n0 -%d\n1 9\n"
                                 % (len(calls) + 1))
                (folder / "sequence").write_text("1 0\n0 -%d\n1 9\n" % (len(calls) + 2))

            with mock.patch.object(itinerary, "prepare_search", return_value=("search", world)), \
                    mock.patch.object(itinerary, "run", side_effect=run):
                choices = itinerary.compact(root, args, root / "seed", saved)
            self.assertEqual(calls, expected)
            self.assertEqual([p.stem for p in choices], [c[3] for c in reversed(expected)])
            self.assertEqual(saved.read_text(), "1 0\n0 -2\n1 9\n")

    def test_rejected_proposals_restore_validated_lua(self):
        # Neither an incomplete simulation nor a slower result may replace
        # the verified control, even when the compiler wrote new advice.
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            live = root / itinerary.LIVE
            live.parent.mkdir(parents=True)
            source = root / "seed.json"
            source.write_text("{}")
            start = root / "start.order"
            candidates = [root / "settle.order", root / "windows.order"]
            args = SimpleNamespace(order=None, start_order=start, character="NightElfHunter")

            def compile_file(root, source, order):
                live.write_text(order.name)
                return [(1, 0), (1, 9)]

            stalled = subprocess.CalledProcessError(2, ["lua"])
            slow = dict(self.trial, targetSeconds=310)
            with mock.patch.object(itinerary, "compile_order", side_effect=compile_file), \
                    mock.patch.object(itinerary, "compact", return_value=candidates), \
                    mock.patch.object(itinerary, "validate_campaign"), \
                    mock.patch.object(itinerary, "simulate", side_effect=[self.base, stalled, slow]):
                order, report = itinerary.optimize_campaign(root, root, args, {}, source)
            self.assertEqual(order, start)
            self.assertEqual(report, self.base)
            self.assertEqual(live.read_text(), start.name)


class ExchangeTests(unittest.TestCase):
    def setUp(self):
        self.base = report()
        self.base.update(level=60, targetLevel=60, targetSeconds=2000, completedQuests=2,
                         travelSeconds=1200, questZoneChanges=7, zoneTransitions=10,
                         riskPenaltySeconds=0, milestones={"41": 1000}, peakLog=2,
                         itinerary=dict(binds=[dict(index=2, name="Inn")]))
        self.base["actions"].extend([dict(a, questId=2) for a in self.base["actions"]])
        self.trial = copy.deepcopy(self.base)
        visits = [dict(replaces=1, level=52, xp=300, xpNeeded=550, fights=2,
                       seconds=30, chargedSeconds=70)]
        self.trial.update(targetSeconds=1800, travelSeconds=900, completedQuests=1,
                          observations=dict(campSeconds=30), actions=self.base["actions"][2:],
                          itinerary=dict(binds=[dict(index=0, name="Inn")], repairs=0, actions=2),
                          camps=dict(visits=visits, chargedSeconds=70, fights=2, xp=600, seconds=60))

    def test_paid_exchange(self):
        itinerary.validate_exchanges(self.base, self.trial, 30)
        with self.assertRaisesRegex(ValueError, "more camp fights"):
            itinerary.validate(dict(self.base, observations=self.trial["observations"]), self.trial, None)

    def test_unearned_or_unaffordable(self):
        for key, value in (("replaces", 99), ("replaces", 2), ("chargedSeconds", 59),
                           ("xpNeeded", 601), ("seconds", 20), ("xpNeeded", 300)):
            trial = copy.deepcopy(self.trial)
            trial["camps"]["visits"][0][key] = value
            with self.subTest(field=key), self.assertRaises(ValueError):
                itinerary.validate_exchanges(self.base, trial, 30)
        self.trial["targetSeconds"] = 1400  # Exactly 5% also fails.
        with self.assertRaisesRegex(ValueError, "outside budget"):
            itinerary.validate_exchanges(self.base, self.trial, 30)

    def test_no_regression_or_changed_binds(self):
        for key, value in (("travelSeconds", 1300), ("questZoneChanges", 8), ("zoneTransitions", 11),
                           ("riskPenaltySeconds", 1), ("targetSeconds", 2000), ("level", 59)):
            with self.subTest(field=key), self.assertRaises(ValueError):
                itinerary.validate_exchanges(self.base, dict(self.trial, **{key: value}), 30)
        self.trial["itinerary"]["binds"][0]["index"] = 2
        with self.assertRaisesRegex(ValueError, "bind"):
            itinerary.validate_exchanges(self.base, self.trial, 30)
