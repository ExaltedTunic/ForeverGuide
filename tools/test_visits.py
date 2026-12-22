import importlib.util
import itertools
import json
from pathlib import Path
import tempfile
import unittest

from route_trials import candidates, fingerprint, passes, select, summarize
from visit_review import load, review
from visit_solver import solve, windows


def journal():
    actions = [
        dict(questId=1, kind="TurnIn", zoneId=10, x=90,y=40),
        dict(questId=2, kind="Accept", zoneId=10, x=10,y=40),
        dict(questId=2, kind="Kill", zoneId=10, x=95,y=40),
    ]
    rows = [dict(zone=10,x=x,y=40,dx=1000,dy=1000,slots=n,level=10,
                 unlocks=0,camps=0,near=[],offers=[2],ready=[],held=held,
                 ordinary=True,walk=True,edges={"1":1,"2":2,"3":3})
            for x,n,held in [(10,1,[1]),(90,0,[]),(10,1,[2])]]
    rows[0].update(near=[2,3],ready=[1])
    return dict(actions=actions, audit=dict(rows=rows,width=10,capacity=3,reserve=1,radius=100),
                profile="strict",level=10,targetLevel=10,targetSeconds=60)


class VisitTests(unittest.TestCase):
    def test_missed_pickup_and_return(self):
        findings = review(journal())
        self.assertEqual(findings["missedPickups"],[dict(quest=2,departure=1,pickup=2)])
        self.assertEqual(findings["unusedOffers"],[dict(quest=3,departure=1)])
        self.assertEqual(len(findings["wastedTripCandidates"]),1)

    def test_return_with_services_or_level_change(self):
        for field in ["unlocks","camps","level"]:
            data = journal()
            for row in data["audit"]["rows"][1:]:
                row[field] += 1
            self.assertFalse(review(data)["wastedTripCandidates"])
            self.assertFalse(list(windows(data)))

    def test_late_unlock_and_full_log(self):
        for edit in [dict(offers=[],near=[]),dict(slots=2)]:
            data = journal()
            data["audit"]["rows"][0].update(edit)
            result = review(data)
            self.assertFalse(result["wastedTripCandidates"])
            self.assertFalse(result["missedPickups"])

    def test_reward_requires_intervening_work(self):
        data = journal()
        data["actions"][1].update(kind="TurnIn",questId=1)
        data["actions"][0].update(kind="Kill")
        data["audit"]["rows"][0]["ready"] = []
        self.assertFalse(review(data)["wastedTripCandidates"])

    def test_window_preserves_job_order(self):
        data = journal()
        self.assertEqual(list(windows(data))[0][2:], ([(2,3)],[-1,1,0],1,2))
        data["audit"]["rows"][0]["offers"] = []
        self.assertFalse(list(windows(data)))

    def test_invalid_journeys_are_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)/"trace"
            for bad in [dict(stall={"reason":"missing"}),dict(profile="recover"),
                        dict(recoveries=[1]),dict(audit={}),dict(coverage={"xp":2})]:
                path.write_text(json.dumps(dict(journal(),**bad)))
                with self.assertRaises(ValueError):
                    load(path)


@unittest.skipUnless(importlib.util.find_spec("ortools"),"install tools/requirements-solver.txt")
class SolverTests(unittest.TestCase):
    def test_directed_path_matches_exhaustive_search(self):
        matrix = [[30,12,13,4],[0,19,17,8],[7,0,6,9],[2,3,0,11]]
        for capacity in (1,2):
            orders = []
            for path in itertools.permutations((1,2,3)):
                if path.index(2)>path.index(3) or (capacity==1 and path[0]!=1):
                    continue
                orders.append(sum(matrix[i][j-1] for i,j in zip((0,)+path,path+(4,))))
            result = solve(matrix,[(2,3)],[-1,1,0,-1],1,capacity)
            self.assertEqual(result["status"],"OPTIMAL")
            self.assertEqual(result["costMs"],min(orders))
            self.assertEqual(result["order"][-1],4)

    def test_infeasible_and_isolated_actions(self):
        self.assertEqual(solve([[1]],[],[1],1,1)["status"],"INFEASIBLE")
        matrix = [[-1,2,3],[-1,-1,-1],[-1,-1,1]]
        self.assertEqual(solve(matrix,[],[0]*3,0,3)["status"],"INFEASIBLE")


class TrialTests(unittest.TestCase):
    def test_compare(self):
        base = summarize(journal(),10)
        for bad in [dict(seconds=61),dict(campKills=1),dict(campSeconds=1),dict(valid=False)]:
            self.assertFalse(passes(base,dict(base,**bad)))
        control = [base,base]
        trials = [dict(id=0,runs=[dict(base,seconds=10),dict(base,campKills=2)]),
                  dict(id=1,runs=[base,dict(base,seconds=55)])]
        self.assertEqual(select(control,trials)["id"],1)
        self.assertIsNone(select(control,trials[:1]))
        self.assertFalse(summarize(dict(journal(),recoveries=[1]),10)["valid"])

    def test_grid_bounds_and_world(self):
        self.assertEqual(len(candidates(["a=1,2","b=1,2,3"])),6)
        with self.assertRaises(ValueError):
            candidates(["a=nan"])
        with self.assertRaises(ValueError):
            candidates(["a=1,2","a=3"])
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            live = root/"Addon/Data/Live"
            live.mkdir(parents=True)
            (live/"Terrain.lua").write_text("x")
            original = fingerprint(root)
            (live/"Terrain.lua").write_text("y")
            self.assertNotEqual(original,fingerprint(root))
