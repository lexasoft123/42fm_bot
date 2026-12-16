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

    def test_recorded_pulse_slows_for_four_bars_then_returns(self):
        r = audio.RATE
        samples = np.zeros((16*r, 2), np.float32)
        click = np.hanning(1200)*np.sin(np.arange(1200)*.25)
        for t in np.arange(.2, 16, .5):
            samples[audio.frame(t):audio.frame(t)+len(click)] = click[:,None]
        # The source keeps playing at 120 through the requested ritenuto.
        score = {"bars": [0, 2, 4, 7, 10, 13, 16, 18],
                 "grid": [[120, 4, [4]]]*2 + [[80, 4, [4]]]*4 + [[120, 4, [4]]]*2}
        points, starts = audio.beat_map(score, [[.2, 1, 0], [4.2, 5, 4], [12.2, 13, 16]], samples)
        self.assertAlmostEqual(starts[6]-starts[2], 12, places=4)
        self.assertAlmostEqual(points[-1][1]/r, 20, delta=.06)
        self.assertTrue(np.all(np.diff(points, axis=0)>0))
        self.assertIsNone(audio.beat_map(score, [[.2, 1, 0]], samples*0))
        with audio.wave.open("in.wav", "wb") as stream:
            stream.setparams((2, 2, r, 0, "NONE", ""))
            stream.writeframes((samples*28000).astype("<i2").tobytes())
        result = audio.warp(points)
        # Check actual waveform peaks, not the requested map.
        peaks = abs(result[:(len(result)//441)*441,0]).reshape(-1,441).max(axis=1)
        onsets = np.flatnonzero(peaks>.18)
        seconds = onsets[np.r_[True, np.diff(onsets)>20]]/100
        intervals = np.diff(seconds)
        self.assertEqual(len(seconds), 32)
        np.testing.assert_allclose(intervals[8:24], .75, atol=.05)
        np.testing.assert_allclose(np.r_[intervals[:8],intervals[24:]], .5, atol=.05)

    def test_short_phrases_do_not_collapse_meter_or_note_examples(self):
        beats = np.arange(60)*.5
        score = {"bars": list(range(10)), "written": [0,1,2], "grid":
                 [[120,4,[4]]]*4 + [[120,4,[3]], [120,4,[2]], [120,4,[3]]] + [[120,4,[4]]]*3}
        cues = [[i, i+.5, i] for i in range(10)]
        positions = audio.bar_positions(score, cues, beats)
        np.testing.assert_array_equal(positions[:4], [0,4,8,12])
        np.testing.assert_array_equal(np.diff(positions[4:8]), [3,2,3])
        score["written"] = [1,2]
        score["dynamics_primary"] = True
        positions = audio.bar_positions(score, cues, beats)
        np.testing.assert_array_equal(positions[:4], [0,4,8,12])
        from unittest.mock import patch
        with patch.object(audio, "pulse", return_value=beats.copy()):
            self.assertIsNotNone(audio.beat_map(score, cues, np.zeros((30*audio.RATE,2))))

    def test_fractional_beat_tempo_map_shares_return_with_percussion(self):
        from unittest.mock import patch
        beats = .2 + np.arange(40)*.5
        grid = [[120,4,[4]], [80,8,[3,2,2]], [120,4,[4]], [120,4,[4]]]
        score = {"bars": [0,2,4.625,6.625], "grid":grid}
        with patch.object(audio, "pulse", return_value=beats):
            points, starts = audio.beat_map(score, [[.2,1,0],[2.2,3,2],[8,9,4.625]], np.zeros((20*audio.RATE,2)))
        self.assertAlmostEqual(starts[2]-starts[1], 3.5*.75)
        self.assertIn((audio.frame(3.95), audio.frame(4.825)), points)

    def test_dynamics_only_edits_gain_without_moving_notes(self):
        r = audio.RATE
        tone = .18*np.sin(np.arange(4*r)*(2*np.pi*440/r))
        audio.encode(tone, "input.mp3")
        length = audio.adjust("input.mp3", "level.mp3", [[1,2,0]], {"dynamics_primary":True}, [[1,2,"pp","pp"]])
        self.assertAlmostEqual(length, 4, delta=.04)
        raw = subprocess.check_output(["ffmpeg","-v","error","-i","level.mp3","-f","f32le","-"])
        left = np.frombuffer(raw,"<f4")[::2]
        self.assertLess(left[int(1.2*r):int(1.8*r)].std(), left[:r].std()*.3)
        self.assertAlmostEqual(left[:r].std(),left[2*r:3*r].std(),delta=.005)

    def test_sampler_renders_durations_and_explicit_rests_without_touching_source(self):
        r = audio.RATE
        t = np.arange(r)/r
        intro = np.repeat(np.sin(2*np.pi*330*t)[:,None], 2, axis=1)
        sample = audio.sampler(intro)
        self.assertIsNotNone(sample)
        self.assertIsNone(audio.sampler(intro[:20]))
        self.assertIsNone(audio.sampler(intro*0))
        lengths = [2, 1, .5, .25, .125, 1.5, .75]
        starts = np.arange(7)*3
        notes = [[start, length, 1, 69, 86] for start, length in zip(starts, lengths)]
        source = np.full((21*r,2), .02, dtype=np.float32)
        audio.score_notes({"bars": starts, "notes": notes}, starts, sample, source, .2)
        for start, length in zip(starts, lengths):
            a = source[start*r:(start+3)*r,0]-.02
            active = np.flatnonzero(abs(a)>.001)
            self.assertLess(active[0], 10)
            self.assertAlmostEqual(active[-1]/r, length, delta=.001)
            self.assertFalse(a[audio.frame(length):].any())
            self.assertEqual(np.argmax(abs(np.fft.rfft(a))), 440*3)

    def test_meter_accents_and_phrase_dynamics(self):
        r = audio.RATE
        t = np.arange(r*6)/r
        source = np.repeat((.1*np.sin(2*np.pi*70*t))[:,None], 2, axis=1)
        rendered = source.copy()
        grid = [[120,4,[2]], [120,4,[3]], [120,4,[4]]]
        audio.accents({"grid":grid}, [0,2,3.5], rendered, .1)
        accents = np.flatnonzero((rendered-source).reshape(12,-1).std(axis=1)>.01)
        np.testing.assert_array_equal(accents, [0,2,4,7,11])
        # Last word at 3 s maps to 4.5 s. Preserve the sustained outro.
        mix = source.copy()
        audio.finish({"grid":grid, "notes":[]}, [0,2,3.5], mix, [(0,0),(4*r,6*r)], [[0,3,0]], [])
        self.assertFalse(np.array_equal(mix[7*r//2:4*r],source[7*r//2:4*r]))
        np.testing.assert_array_equal(mix[9*r//2:],source[9*r//2:])
        silent_bar = source.copy()
        audio.accents({"grid":grid, "rests":[[1,0,1.5]]}, [0,2,3.5], silent_bar, .1)
        np.testing.assert_array_equal(silent_bar[2*r:7*r//2],source[2*r:7*r//2])
        audio.dynamics(source, [[0,1,"pp","pp"], [1,2,"ff","ff"], [2,3,"pp","ff"], [3,4,"ff","pp"]],
                       [(0,0), (r*4,r*6)])
        def level(sec):
            return 20*np.log10(source[audio.frame(sec):audio.frame(sec+.1)].std())
        self.assertAlmostEqual(level(2)-level(.5), 17, delta=.01)
        self.assertGreater(level(4.2)-level(3.2), 10)
        self.assertGreater(level(4.7)-level(5.7), 10)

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
