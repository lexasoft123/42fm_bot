import sys
import subprocess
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

    def test_reference_has_rests(self):
        r = audio.RATE
        music = audio.backing({"duration": 8, "notes": [[0, .75, 1, 60, 86], [5, 1, 0, 62, 72]]})
        self.assertEqual(len(music), 8*r)
        self.assertFalse(music[r:5*r].any())
        audio.encode(music, "guide.mp3")
        self.assertGreater(Path("guide.mp3").stat().st_size, 2000)

    def test_late_markers_do_not_cut_words_or_insert_gaps(self):
        r = audio.RATE
        cues = [[.1, 1.14, 0], [1.29, 1.8, 3], [2, 2.45, 4], [2.78, 3, 5]]
        points = audio.time_map(cues, 3*r)
        self.assertEqual(points[0], (0, 0))
        self.assertEqual(points[-1], (3*r, 3*r))
        for dx, dy in np.diff(points, axis=0):
            self.assertTrue(.879 <= dy/dx <= 1.141)

    def test_broken_timing_or_silent_audio_fails_closed(self):
        for cues in [[[.5, 3, 0]], [[.5, .8, 0], [.6, 1, 1]], [[0, .5, 1], [.6, 1, 1]]]:
            with self.assertRaises(ValueError):
                audio.time_map(cues, audio.RATE)
        audio.encode(np.zeros(audio.RATE), "silent.mp3")
        with self.assertRaises(ValueError):
            audio.adjust("silent.mp3", "mix.mp3", [[0, 1, 0]])

    def test_stereo_pitch_short_words_and_outro_survive(self):
        r = audio.RATE
        t = np.arange(6*r) / r
        # Simulate a continuous band in one channel and short vocal bursts
        # around a long rest in the other, including a late first timestamp.
        left = .2 * np.sin(t * (2*np.pi*440))
        right = .2 * np.sin(t * (2*np.pi*660)) * ((t < .25) | (t > 5.7) | ((t > 2) & (t < 2.25)))
        subprocess.run(["ffmpeg", "-v", "error", "-f", "f32le", "-ar", str(r), "-ac", "2",
                        "-i", "pipe:0", "-b:a", "256k", "take.mp3"],
                       input=np.column_stack([left, right]).astype("<f4").tobytes(), check=True)
        audio.adjust("take.mp3", "mix.mp3", [[.1, .25, 0], [2, 2.25, 2.24], [5.7, 6, 5.7]])
        raw = subprocess.check_output(["ffmpeg", "-v", "error", "-i", "mix.mp3", "-f", "f32le", "-"])
        band, words = np.frombuffer(raw, "<f4").reshape(-1, 2).T
        self.assertAlmostEqual(len(band)/r, 6, delta=.1)
        self.assertAlmostEqual(np.argmax(abs(np.fft.rfft(band))) * r/len(band), 440, delta=3)
        for i in range(6):
            self.assertGreater(np.std(band[i*r:(i+1)*r]), .07)
        for start in [0, 2.28, 5.8]:
            self.assertGreater(np.std(words[audio.frame(start):audio.frame(start+.15)]), .06)
        self.assertLess(np.std(words[3*r:5*r]), .01)
        self.assertLess(np.std(words[audio.frame(2.01):audio.frame(2.14)]), .03)
        audio.adjust("take.mp3", "same.mp3", [[2, 2.25, 2]])
        self.assertEqual(Path("take.mp3").read_bytes(), Path("same.mp3").read_bytes())


if __name__ == "__main__":
    unittest.main()
