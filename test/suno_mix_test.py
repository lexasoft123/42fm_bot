import sys
from contextlib import chdir
import tempfile
import unittest
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "bin"))
import suno_mix as audio


class ScoreMixTest(unittest.TestCase):
    def setUp(self):
        folder = self.enterContext(tempfile.TemporaryDirectory())
        self.enterContext(chdir(folder))

    def test_phrase_edits_keep_score_and_rest(self):
        r = audio.RATE
        music = audio.backing({"duration": 8, "notes": [[0, .75, 1, 60, 86], [5, 1, 0, 62, 72]]})
        self.assertEqual(len(music), 8*r)
        self.assertFalse(music[r:5*r].any())
        voice = np.zeros(10*r, np.float32)
        voice[2*r:3*r] = .25
        voice[6*r:7*r] = -.25
        # The provider extends the first syllable through a three-second rest.
        result = audio.align(voice, [[2, 6, 0], [6, 7, 5]], len(music))
        self.assertGreater(result[r//2], .2)
        self.assertLess(result[5*r+r//2], -.2)
        self.assertFalse(result[2*r:4*r].any())
        combined = audio.mix(music, result)
        self.assertEqual(len(music), len(combined))
        self.assertLess(np.max(np.abs(combined)), 1)
        self.assertFalse(combined[2*r:4*r].any())

    def test_short_word_on_both_sides_of_rest_survives(self):
        r = audio.RATE
        voice = np.zeros(3*r)
        voice[r//10:r//3] = .2
        voice[r:2*r] = -.2
        voice[int(2.7*r):int(2.95*r)] = .3
        result = audio.align(voice, [[.1, 2.95, 0]], 2*r)
        self.assertGreater(result[r//6], .1)
        self.assertGreater(result[-r//5:].max(), .2)
        self.assertLess(result.min(), -.1)

    def test_late_marker_does_not_detach_first_syllable(self):
        r = audio.RATE
        voice = np.zeros(5*r)
        voice[0:r] = .2
        voice[2*r:3*r] = -.2
        placed = audio.align(voice, [[0, 2.45, 0], [2.78, 3, 4]], 6*r)
        self.assertFalse(placed[r:4*r].any())
        self.assertLess(placed[4*r+r//2], -.1)

    def test_short_breath_before_late_timestamp(self):
        r = audio.RATE
        voice = np.full(3*r, .25)
        voice[round(1.08*r):round(1.14*r)] = 0
        voice[round(1.14*r):] = -.25
        first, second = audio.boundaries(voice, [[0, 1.2, 0], [1.29, 3, 2]])
        self.assertLessEqual(first[1], 1.14)
        self.assertLessEqual(second[0], 1.14)

    def test_broken_timing_or_silent_stem_fails_closed(self):
        voice = np.zeros(44100)
        with self.assertRaises(ValueError):
            audio.align(voice, [[0, 1, 0]], len(voice))
        with self.assertRaises(ValueError):
            audio.align(voice, [[.5, 3, 0]], len(voice))
        with self.assertRaises(ValueError):
            audio.stretch(voice, .3)

    def test_encoder_and_pitch_preserving_stretch(self):
        r = audio.RATE
        tone = np.sin(np.arange(r) * (2*np.pi*440/r)) * .2
        output = audio.stretch(tone, .8)
        self.assertAlmostEqual(len(output)/r, .8, places=2)
        hz = np.argmax(abs(np.fft.rfft(output))) * r/len(output)
        self.assertAlmostEqual(hz, 440, delta=3)
        audio.encode(output, "example.mp3")
        self.assertGreater(Path("example.mp3").stat().st_size, 2000)


if __name__ == "__main__":
    unittest.main()
