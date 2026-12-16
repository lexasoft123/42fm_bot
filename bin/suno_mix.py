"""Deterministic backing and phrase edits. Inputs live in a private job directory."""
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


def isolate(separator, path):
    raw = subprocess.check_output(["ffmpeg", "-v", "error", "-nostdin", "-f", "mp3", "-i", path,
                                   "-t", "481", "-ar", str(RATE), "-ac", "2", "-f", "f32le", "-"],
                                  timeout=45)
    import torch
    data = torch.from_numpy(np.frombuffer(raw, "<f4").reshape(-1, 2).T.copy())
    if not 0 < data.shape[1] <= frame(480.5):
        raise ValueError("invalid recording length")
    _, tracks = separator.separate_tensor(data, RATE)
    return tracks["vocals"].mean(0).numpy()


def stretch(phrase, ratio):
    if abs(ratio - 1) < .02:
        return phrase
    if not .65 <= ratio <= 1.36:
        raise ValueError("phrase cannot fit the requested bars")
    with wave.open("in.wav", "wb") as stream:
        stream.setparams((1, 2, RATE, 0, "NONE", ""))
        stream.writeframes((phrase.clip(-1, 1) * 32767).astype("<i2").tobytes())
    Path("out.wav").unlink(missing_ok=True)
    subprocess.run(["rubberband", "-q", "-3", "-t", str(ratio), "in.wav", "out.wav"],
                   check=True, timeout=45)
    with wave.open("out.wav") as stream:
        return np.frombuffer(stream.readframes(stream.getnframes()), "<i2").astype(np.float32) / 32768


def boundaries(voice, cues):
    # Suno often extends the last syllable into a rest, and the next
    # timestamp can land on the vowel. Cut in the quiet preceding gap.
    hop = RATE // 100
    blocks = voice[:len(voice)//hop*hop].reshape(-1, hop)
    power = np.mean(blocks**2, axis=1)
    cuts = []
    for i, (start, end, target) in enumerate(cues):
        if not 0 <= start < end <= len(voice) / RATE + .1 or (i and start < cues[i-1][1]):
            raise ValueError("invalid lyric timing")
        first = max(0, round(100*start)-125, round(50*(start+cues[i-1][0])) if i else 0)
        last = min(len(power), round(100*start)+3)
        if last <= first:
            raise ValueError("empty lyric interval")
        quiet = power[first:last] < .000025
        runs = np.flatnonzero(np.diff(np.r_[False, quiet, False])).reshape(-1, 2)
        gaps = [(a+b)//2 for a, b in runs if b-a >= 12]
        near = max(first, last-28)
        cut = gaps[-1] if gaps else np.argmin(power[near:last]) + near-first
        cuts.append((first + cut) / 100)
    cuts.append(min(len(voice) / RATE, cues[-1][1] + .55))
    for i, (start, _, target) in enumerate(cues):
        a, b = cuts[i:i+2]
        active = np.flatnonzero(power[round(a*100):round(b*100)] > .00018)
        if not len(active):
            raise ValueError("no singing at lyric cue")
        yield max(a, a+active[0]/100-.03), min(b, a+active[-1]/100+.12), target


def align(voice, cues, length):
    result = np.zeros(length, dtype=np.float32)
    cues = list(boundaries(voice, cues))
    # Each cue is [first sung syllable, last syllable end, score downbeat].
    for i, (start, end, target) in enumerate(cues):
        following = cues[i+1] if i+1 < len(cues) else None
        slot = (following[2] if following else length / RATE) - target
        if not 0 <= start < end <= len(voice) / RATE + .1 or slot <= 0:
            raise ValueError("invalid lyric timing")
        gap = max(0, following[0] - end) if following else 1
        tail = min(.04, gap / 2)
        lead = min(.04, start, target, max(0, start - cues[i-1][1]) / 2 if i else .1)
        # Keep short phrases natural. Fill silence with the score, reserving
        # larger tempo adjustments for legato phrases and tightly spaced cues.
        segment = voice[frame(start-lead):frame(end+tail)]
        if len(segment) > frame(slot + lead):
            # Shorten internal silence before compressing singing. A short
            # sound on either side of a rest can be an entire word.
            hop = RATE // 100
            blocks = segment[:len(segment)//hop*hop].reshape(-1, hop)
            silent = np.mean(blocks**2, axis=1) < .000008
            gaps = np.flatnonzero(np.diff(np.r_[False, silent, False])).reshape(-1, 2)
            for a, b in reversed(gaps):
                trim = min((b-a-24)*hop, len(segment)-frame(slot+lead))
                if trim > 0:
                    cut = (a+12)*hop
                    segment = np.concatenate((segment[:cut], segment[cut+trim:]))
        ratio = min(1.14, frame(slot + lead) / len(segment))
        if ratio > 1 and end - start < slot * .70:
            ratio = 1
        part = stretch(segment, ratio).copy()
        fade = min(frame(.009), len(part)//2)
        if not fade:
            raise ValueError("empty phrase")
        ramp = np.linspace(0, 1, fade)
        part[:fade] *= ramp
        part[-fade:] *= ramp[::-1]
        pos = max(0, frame(target - lead * ratio))
        size = min(len(part), length-pos)
        result[pos:pos+size] += part[:size]
    return result


def mix(music, vocal):
    def level(signal):
        return float(np.sqrt(np.mean(signal**2)))
    if not level(vocal) > .0001:
        raise ValueError("silent vocal")
    combined = vocal + music * (.67 * level(vocal) / level(music))
    if not np.isfinite(combined).all():
        raise ValueError("invalid mix")
    return combined * (.93 / np.max(np.abs(combined)))


def main():
    job = json.loads(Path("score.json").read_text())
    music = backing(job)
    if "takes" not in job:
        encode(music, "backing.mp3")
        return
    import torch
    from demucs.api import Separator
    # The production KVM guest hides AVX. oneDNN loads successfully but
    # cannot create its first convolution there. Parallelize chunks instead.
    portable = torch.backends.cpu.get_cpu_capability() in ("NO AVX", "DEFAULT")
    if portable:
        torch.backends.mkldnn.enabled = False
        torch.backends.nnpack.set_flags(False)
        torch.set_num_threads(1)
    separator = Separator(model="hf://htdemucs", device="cpu", shifts=0, jobs=4 if portable else 0)
    for index, cues in enumerate(job["takes"]):
        voice = isolate(separator, f"source{index}.mp3")
        aligned = align(voice, cues, len(music))
        encode(mix(music, aligned), f"mix{index}.mp3")


if __name__ == "__main__":
    main()
