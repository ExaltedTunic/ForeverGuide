import tempfile
from pathlib import Path
import unittest
from unittest.mock import patch

import polestar_nav
import terrain


class TerrainBuildTests(unittest.TestCase):
    def test_binary_safe_namespace(self):
        original = b'PolestarPathData[0]={part="Polestar_Nav_EK",blob="\xfe\x00\xf7"}'
        output = polestar_nav.isolate(original)
        self.assertIn(b"ForeverGuidePathData", output)
        self.assertIn(b'part="ForeverGuide_Nav_EK"', output)
        self.assertIn(b'blob="\xfe\x00\xf7"', output)

    def test_reject_source_drift(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in polestar_nav.EXTRA:
                path = root/name
                path.parent.mkdir(exist_ok=True, parents=True)
                path.write_text("not the verified build")
            with self.assertRaises(ValueError):
                polestar_nav.load_order(root)

    def test_distinct_direction_and_missing_surface(self):
        a, b = (11, 3818, 5089), (11, 3326, 5151)
        walks = terrain.parse([terrain.walk_id(a,b)+" 688.626 0", terrain.walk_id(b,a)+" 707.065 0",
                               "1,1,1,1,2 - no safe walking route"])
        self.assertEqual(walks[terrain.walk_id(a,b)], (688.626,0))
        self.assertEqual(walks[terrain.walk_id(b,a)], (707.065,0))
        self.assertIsNone(walks["1,1,1,1,2"])
        self.assertNotEqual(terrain.pack((1,1,0)),terrain.pack((1,0,10000)))

    def test_precompute_both_approaches(self):
        points = "node 11 8000 5000\n42 11 2000 3000\n42 11 3000 3000\n"
        with patch("terrain.subprocess.check_output",return_value=points), \
                patch("terrain.world",side_effect=lambda _,p:p[1:]):
            pairs = terrain.select({11:object()},"Alliance",{11},[])
            self.assertEqual(len(pairs),6)
            self.assertTrue(all((q,p) in pairs for p,q in pairs))


if __name__ == "__main__":
    unittest.main()
