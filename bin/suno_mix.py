"""Score reference and continuous stereo timing adjustment. Inputs live in a private job directory."""
import json
import subprocess
import wave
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
            tone *= (.33 if channel == 0 else .7) * np.exp(-1.65 * t)
        window += tone * np.minimum(1, t * 280) * np.clip((duration - t) * 55, 0, 1) * (velocity / 100)
    peak = np.max(np.abs(audio))
    if not peak > 0:
        raise ValueError("silent score")
    return audio * (.86 / peak)


def encode(samples, path):
    subprocess.run(["ffmpeg", "-v", "error", "-f", "f32le", "-ar", str(RATE), "-ac", "1",
                    "-i", "pipe:0", "-codec:a", "libmp3lame", "-b:a", "160k", path],
                   input=samples.astype("<f4").tobytes(), check=True, timeout=40)


def time_map(cues, length):
    # Constrain both the next phrase and the remaining music. Keep the
    # original intro, outro and total length even when a cue is far off.
    points = [(0, 0)]
    previous_end = previous_target = -1
    for start, end, target in cues:
        if not (0 <= start < end <= length / RATE + .1 and start >= previous_end
                and 0 <= target <= 480.001 and target > previous_target):
            raise ValueError("invalid lyric timing")
        previous_end, previous_target = end, target
        source = frame(start)
        x, y = points[-1]
        if min(source - x, length - source) < frame(.25):
            continue
        low = max(y + .88 * (source - x), length - 1.14 * (length - source))
        high = min(y + 1.14 * (source - x), length - .88 * (length - source))
        points.append((source, round(np.clip(frame(target), low, high))))
    return points + [(length, length)]


def adjust(source, output, cues):
    subprocess.run(["ffmpeg", "-v", "error", "-nostdin", "-y", "-f", "mp3", "-i", source,
                    "-t", "481", "-ar", str(RATE), "-ac", "2", "in.wav"], check=True, timeout=45)
    with wave.open("in.wav") as stream:
        length = stream.getnframes()
        if not 0 < length <= frame(480.5):
            raise ValueError("invalid recording length")
        if not any(np.max(np.abs(np.frombuffer(chunk, "<i2"))) > 8
                   for chunk in iter(lambda: stream.readframes(RATE), b"")):
            raise ValueError("silent recording")
    points = time_map(cues, length)
    if all(abs(x-y) < frame(.02) for x, y in points):
        Path(output).write_bytes(Path(source).read_bytes())
        return
    Path("map.txt").write_text("".join(f"{x} {y}\n" for x, y in points[1:-1]))
    Path("out.wav").unlink(missing_ok=True)
    subprocess.run(["rubberband", "-q", "-3", "--centre-focus", "-t", "1",
                    "-M", "map.txt", "in.wav", "out.wav"], check=True, timeout=240)
    with wave.open("out.wav") as stream:
        if stream.getnchannels() != 2 or abs(stream.getnframes() - length) > frame(.1):
            raise ValueError(f"incomplete stereo render {stream.getnframes()} vs {length}")
    subprocess.run(["ffmpeg", "-v", "error", "-nostdin", "-i", "out.wav",
                    "-codec:a", "libmp3lame", "-b:a", "256k", output], check=True, timeout=60)


def main():
    job = json.loads(Path("score.json").read_text())
    if "takes" not in job:
        encode(backing(job), "backing.mp3")
        return
    for index, cues in enumerate(job["takes"]):
        adjust(f"source{index}.mp3", f"mix{index}.mp3", cues)


if __name__ == "__main__":
    main()
