import sys
from contextlib import chdir
import tempfile
import unittest
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "bin"))
import suno_guide as audio


class ScoreGuideTest(unittest.TestCase):
    def setUp(self):
        folder = self.enterContext(tempfile.TemporaryDirectory())
        self.enterContext(chdir(folder))

    def test_reference_has_rests(self):
        r = audio.RATE
        music = audio.backing({"duration": 8, "notes": [[0, .75, 1, 60, 86], [5, 1, 0, 62, 72]]})
        self.assertEqual(len(music), 8*r)
        self.assertFalse(music[r:5*r].any())
        audio.encode(music, "guide.mp3")
        self.assertGreater(Path("guide.mp3").stat().st_size, 2000)

    def test_guide_plays_written_lengths_and_matching_rests(self):
        for length in (2, 1, .5, .25, .125, 1.5, .75):
            samples = audio.backing({"duration": 2*length, "notes": [[0, length, 1, 69, 86]]})
            end = audio.frame(length)
            self.assertGreater(samples[end-2205:end].std(), .15)
            self.assertFalse(samples[end:].any())

    def test_guide_dynamics_and_pulse(self):
        notes = [[i, 1, 1, 69, 86] for i in range(4)]
        levels = [[0,1,"pp","pp"], [1,2,"ff","ff"], [2,3,"pp","ff"], [3,4,"ff","pp"]]
        samples = audio.backing({"duration": 4, "notes": notes, "levels": levels})
        def level(sec):
            return 20*np.log10(samples[audio.frame(sec):audio.frame(sec+.1)].std())
        self.assertAlmostEqual(level(1.3)-level(.3), 17, delta=.01)
        self.assertGreater(level(2.85)-level(2.05), 10)
        self.assertGreater(level(3.05)-level(3.85), 10)
        pulses = [[t, .5, 9, 37, v] for t,v in zip([0,.5,1,1.5,2], [92,36,36,92,36])]
        beats = audio.backing({"duration": 2.5, "notes": pulses}).reshape(5,-1)
        np.testing.assert_array_equal(np.flatnonzero(beats.max(axis=1) > .5), [0,3])

    def test_silent_guide_is_rejected(self):
        with self.assertRaises(ValueError):
            audio.backing({"duration": 1, "notes": []})


if __name__ == "__main__":
    unittest.main()
