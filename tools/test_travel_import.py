"""Run with python3 -m unittest discover -s tools."""
import unittest
from types import SimpleNamespace

import taxi_data


class TravelImport(unittest.TestCase):
    def test_directed_ordinary_flights(self):
        rect = taxi_data.Rect(dict(AreaID=1, UiMapID=1, MapID=0, Region_0=0,
                                   Region_1=0, Region_3=1000, Region_4=1000))
        a = dict(kind="flight", node_id="a", zone_id=1, x=10, y=10, faction="Alliance")
        b = dict(a, node_id="b", x=50, faction="Both")
        wrong = dict(a, node_id="enemy", faction="Horde")
        unknown = dict(a, node_id="far", x=99)
        tax = lambda x, flag: dict(pos=(900, x, 0), continent_id=0,
                                  flags=flag, point_name=str(x), name_lang=str(x))
        db = SimpleNamespace(
            zone_rects=lambda: {1: rect},
            taxi_nodes={1: tax(900, 1025), 2: tax(500, 1027),
                        3: tax(100, 1025), 4: tax(900, 1024)},
            public_pairs={(1, 2), (2, 3), (4, 2)},
            duration_between_taxi_nodes=lambda x, y: 53.6)
        edges = taxi_data.public_flights(db, [a, b, wrong, unknown])
        self.assertEqual(edges, [dict(from_node_id="a", to_node_id="b",
                                      kind="flight", faction="Alliance",
                                      requires=[], cost_seconds=54)])
        self.assertIn("900", a["location_aliases"])
        db.duration_between_taxi_nodes = lambda x, y: None
        self.assertEqual(taxi_data.public_flights(db, [a, b]), [])

class ImportIntegrity(unittest.TestCase):
    def test_atomic_verified_download(self):
        import hashlib
        import io
        import tempfile
        from pathlib import Path
        from unittest.mock import patch

        import travel_inputs as inputs

        expected = {k: hashlib.sha256(k.encode()).hexdigest() for k in inputs.DIGESTS}
        with tempfile.TemporaryDirectory() as d, patch.object(inputs, "DIGESTS", expected):
            dest = Path(d) / "wago"
            with patch("urllib.request.urlopen", side_effect=[io.BytesIO(b"TaxiNodes"), io.BytesIO(b"x")]):
                with self.assertRaises(ValueError):
                    inputs.acquire(dest)
            self.assertFalse(dest.exists())
            with patch("urllib.request.urlopen", side_effect=[io.BytesIO(k.encode()) for k in expected]):
                inputs.acquire(dest)
            self.assertEqual(len(list(dest.glob("*.csv"))), 4)
            inputs.acquire(dest)
            with self.assertRaises(ValueError):
                inputs.acquire(dest, dest)

    def test_verified_crossings(self):
        import hashlib
        import io
        from pathlib import Path
        import tempfile
        from unittest.mock import patch
        import travel_inputs as inputs

        with tempfile.TemporaryDirectory() as root:
            dest = Path(root) / "inputs" / "polestar_crossings.json"
            source = Path(root) / "crossings.json"
            source.write_bytes(b"local")
            with self.assertRaises(ValueError):
                inputs.acquire_crossings(dest, source)
            self.assertFalse(dest.exists())
            with patch.object(inputs, "CROSSINGS_SHA256", hashlib.sha256(b"verified").hexdigest()):
                with patch("urllib.request.urlopen", return_value=io.BytesIO(b"verified")) as get:
                    inputs.acquire_crossings(dest)
                    inputs.acquire_crossings(dest)
                    self.assertEqual(get.call_count, 1)
                self.assertEqual(dest.read_bytes(), b"verified")
                with self.assertRaises(ValueError):
                    inputs.acquire_crossings(dest, source)

    def test_only_reciprocal_free_flights(self):
        from unittest.mock import patch

        names = ("TaxiNodes", "TaxiPath", "TaxiPathNode", "UiMapAssignment")
        rows = {k: [] for k in names}
        for pid, (a, b, price) in enumerate([(1, 2, 0), (2, 1, 0), (2, 3, 0), (4, 5, 1)], 1):
            rows["TaxiPath"].append(dict(ID=pid, FromTaxiNode=a, ToTaxiNode=b, Cost=price))
            for index in (0, 1):
                rows["TaxiPathNode"].append(dict(ID=pid*2+index, PathID=pid, NodeIndex=index,
                                                 Loc_0=index*500, Loc_1=0, Loc_2=0, Delay="0"))
        with patch.object(taxi_data, "wago_exports", return_value=({k:k for k in names}, "test")), \
                patch.object(taxi_data, "read_csv_rows", side_effect=rows.get):
            graph = taxi_data.TaxiData("test")
        self.assertEqual(graph.paid_pairs, {(4, 5)})
        self.assertEqual(graph.public_pairs, {(1, 2), (2, 1), (4, 5)})

    def test_missing_master_flag_requires_corroboration(self):
        rect = taxi_data.Rect(dict(AreaID=1, UiMapID=1, MapID=0, Region_0=0,
                                   Region_1=0, Region_3=1000, Region_4=1000))
        origin = dict(kind="flight", node_id="a", zone_id=1, x=10, y=10, faction="Alliance")
        stop = dict(origin, node_id="b", x=50, requires=[7])
        def point(x):
            return dict(pos=(900,x,0), continent_id=0, flags=1025,
                        point_name=str(x), name_lang=str(x))
        graph = SimpleNamespace(zone_rects=lambda: {1:rect},
                                taxi_nodes={1:point(900), 2:point(500)},
                                paid_pairs={(1, 2)}, public_pairs={(1, 2), (2, 1)},
                                duration_between_taxi_nodes=lambda a,b: 80)
        nodes = [origin]
        self.assertEqual(taxi_data.public_flights(graph, nodes, [stop]), [])
        graph.paid_pairs.add((2, 1))
        self.assertEqual(taxi_data.public_flights(graph, nodes, [dict(stop,x=54)]), [])
        self.assertEqual(taxi_data.public_flights(graph, nodes, [stop,dict(stop,node_id="c")]), [])
        self.assertEqual(nodes, [origin])
        self.assertEqual(len(taxi_data.public_flights(graph, nodes, [stop])), 2)
        self.assertEqual(nodes[1]["requires"], [7])


class CampImportTests(unittest.TestCase):
    def test_local_density(self):
        from questiedb_ingest import camp_inputs
        points = [(1, n, 50) for n in (48, 49, 50, 51, 52)]
        size = {1: {"x_span": 10000, "y_span": 10000}}
        def count(spawns, friendly=None, **change):
            objective = dict(kind="kill", mob_max_level=50, target_npc_id=7, count=6,
                             zone_id=1, x=50, y=50)
            objective.update(change)
            mob = {"friendly_faction": friendly, "spawns_raw": spawns}
            camp_inputs([{"objectives": [objective]}], {7: mob}, size, {1})
            return objective.get("camp_spawns")
        self.assertEqual(count(points), 5)
        self.assertIsNone(count(points, "A"))
        self.assertIsNone(count(points, "H"))
        self.assertIsNone(count(points, "AH"))
        self.assertIsNone(count(points, kind="collect"))
        self.assertIsNone(count(points, count=1))
        self.assertEqual(count(points, mob_max_level=10), 5)
        self.assertIsNone(count(points, mob_max_level=0))
        self.assertIsNone(count(points[:-1] + [(2, 50, 50), (1, 47, 50), points[0]]))
