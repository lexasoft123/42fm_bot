"""Render the score sent to Suno. This script accepts no recording."""
import json
import subprocess
from pathlib import Path

import numpy as np

RATE = 44100


def frame(seconds):
    return round(seconds * RATE)


def backing(score):
    audio = np.zeros(frame(score["duration"]), dtype=np.float32)
    for start, duration, channel, pitch, velocity in score["notes"]:
        i = frame(start)
        window = audio[i:frame(start + duration)]
        t = np.arange(len(window), dtype=np.float32) / RATE
        if channel == 9:
            # Accented downbeat and a shorter, softer subdivision.
            tone = np.sin(2 * np.pi * (68 * t - 1.4 * np.exp(-75 * t))) * np.exp(-26 * t)
            tone += .24 * np.sin(2 * np.pi * 1350 * t) * np.exp(-95 * t)
        else:
            phase = t * (2 * np.pi * 440 * 2 ** ((pitch - 69) / 12))
            tone = np.sin(phase) + .28 * np.sin(2 * phase) + .12 * np.sin(3 * phase)
            # Sustain written notes for their full value. Keep the chords behind them.
            tone *= .33 * np.exp(-1.65*t) if channel == 0 else .48 + .22*np.exp(-4*t)
        window += tone * np.minimum(1, t * 280) * np.clip((duration - t) * 55, 0, 1) * (velocity / 100)
    db = {"pp": -13, "p": -8, "mp": -4, "mf": 0, "f": 2, "ff": 4}
    for left, right, lo, hi in score.get("levels", []):
        phrase = audio[frame(left):frame(right)]
        gain = np.linspace(db[lo], db[hi], len(phrase), dtype=np.float32)
        fade = min(frame(.01), len(phrase)//2)
        if fade:
            gain[:fade] *= np.linspace(0, 1, fade)
            gain[-fade:] *= np.linspace(1, 0, fade)
        phrase *= 10**(gain/20)
    peak = np.max(np.abs(audio))
    if not peak > 0:
        raise ValueError("silent score")
    return audio * (.86 / peak)


def encode(samples, path):
    subprocess.run(["ffmpeg", "-v", "error", "-f", "f32le", "-ar", str(RATE), "-ac", "1",
                    "-i", "pipe:0", "-codec:a", "libmp3lame", "-b:a", "160k", path],
                   input=samples.astype("<f4").tobytes(), check=True, timeout=40)


if __name__ == "__main__":
    encode(backing(json.loads(Path("score.json").read_text())), "backing.mp3")
