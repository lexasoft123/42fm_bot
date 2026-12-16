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


def pulse(audio, bpm):
    # Positive spectral flux, 10 ms hop. Work in blocks even on eight-minute takes.
    hop = RATE // 100
    windows = np.lib.stride_tricks.sliding_window_view(audio.mean(axis=1), 2048)[::hop]
    window = np.hanning(2048)
    flux = []
    for i in range(0, len(windows), 512):
        spec = np.abs(np.fft.rfft(windows[max(i-1, 0):i+512] * window))[:, 1:400]
        flux.extend(np.maximum(np.diff(np.log1p(spec), axis=0), 0).sum(axis=1))
    strength = np.asarray(flux)
    strength -= strength.mean()
    strength /= max(strength.std(), .001)
    # Estimate the quarter pulse near the requested tempo. Reject noise and
    # ambiguous sustained passages instead of imposing an invented clock.
    nominal = 6000 / bpm
    lags = np.arange(max(12, round(nominal*.71)), min(len(strength)//4, round(nominal*1.41)+1))
    if not len(lags):
        return None
    corr = np.array([strength[:-k] @ strength[k:] for k in lags]) / len(strength)
    weights = corr * np.exp(-5*np.log(lags/nominal)**2)
    if weights.max() < .08:
        return None
    step = lags[weights.argmax()]
    # Maximize onset strength with a penalty for changing period. Backtrack
    # a continuous beat sequence even through rests and held notes.
    energy = np.convolve(np.clip(strength, 0, 4), [.25, .5, .25], mode="same")
    offsets = np.arange(round(.82*step), round(1.18*step)+1)
    cost = 95*np.log(offsets/step)**2
    total = np.zeros(len(energy) + offsets[-1])
    previous = np.empty(len(energy), dtype=int)
    for i, value in enumerate(energy):
        candidates = total[i-offsets] - cost
        j = candidates.argmax()
        total[i] = value + candidates[j]
        previous[i] = i-offsets[j]
    i = len(energy) - step + total[len(energy)-step:len(energy)].argmax()
    beats = []
    while i >= 0:
        beats.append(i)
        i = previous[i]
    beats = (np.array(beats[::-1]) + 2.5) / 100
    return beats


def bar_positions(score, cues, beats):
    grid = score["grid"]
    played = set(score.get("written", []))
    anchors = {0: 0}
    for source, _, target in cues:
        bar = np.searchsorted(score["bars"], target)
        anchors[bar] = np.argmin(abs(beats - source))

    # Only resync at phrase boundaries outside a written passage. A pickup
    # inside it must never move a tempo return or collapse a rest.
    meters = [(unit, tuple(groups)) for _, unit, groups in grid]
    common = max(meters, key=meters.count)
    positions = [anchors[0]]
    earliest = 0
    downbeat = positions[0]
    for i, (bpm, unit, groups) in enumerate(grid[:-1]):
        if i and grid[i] != grid[i-1]:
            downbeat = positions[-1]
        width = sum(groups)*4/unit
        finish = positions[-1] + width
        short_bar = i > 0 and meters[i-1] != meters[i] != meters[i+1]
        in_meter = meters[i] != common or short_bar
        if bpm != grid[0][0] or in_meter or i in played:
            earliest = finish
        if i+1 in anchors and bpm == grid[0][0] and i not in played:
            # Leave room for extra pickup bars before the first change.
            if not in_meter or meters[i] == meters[0] and all(m == meters[0] for m in meters[:i]):
                finish = max(earliest, anchors[i+1])
                if i+1 in played and grid[i] == grid[i+1]:
                    # Start written examples on this section's downbeat.
                    bars = max(1, int((finish-downbeat)/width + .5))
                    finish = downbeat + bars*width
                    if finish < earliest:
                        finish += width
        positions.append(finish)
    return np.minimum.accumulate(positions[::-1])[::-1]


def beat_map(score, cues, audio):
    grid = score.get("grid", [])
    if not grid:
        return None
    bpms = np.array([bar[0] for bar in grid])
    if all(bar == grid[0] for bar in grid) and not score.get("written"):
        return None
    beats = pulse(audio, bpms[0])
    if beats is None:
        return None
    starts = bar_positions(score, cues, beats)
    changes = np.flatnonzero(np.diff(bpms)) + 1
    if len(changes) and (np.diff(starts[changes]) <= 0).any():
        return None
    # Fractional quarters (e.g. 7/8) are keyframes too. All parts share
    # the same integration of the tempo map.
    beats[1:-1] = (beats[:-2] + 2*beats[1:-1] + beats[2:]) / 4
    ticks = np.arange(len(beats))
    at = starts[changes]
    ticks = np.union1d(ticks, at[at < len(beats)-1])
    source = np.interp(ticks, np.arange(len(beats)), beats)
    speeds = np.r_[bpms[0],bpms[changes]]
    periods = np.diff(ticks)*60/speeds[np.searchsorted(at,ticks[:-1],side="right")]
    ratios = periods / np.diff(source)
    if ratios.min() < .62 or ratios.max() > 1.65:
        return None
    target = np.r_[beats[0], beats[0] + periods.cumsum()]
    length = len(audio)
    end = length + frame(target[-1]-beats[-1])
    if end > frame(480.5):
        return None
    points = [(0, 0)] + [(frame(x), frame(y)) for x,y in zip(source, target)
                         if .1 < x < length/RATE - .1] + [(length, end)]
    return points, np.interp(starts, ticks, target)


def warp(points):
    Path("map.txt").write_text("".join(f"{x} {y}\n" for x, y in points[1:-1]))
    Path("out.wav").unlink(missing_ok=True)
    length, end = points[-1]
    subprocess.run(["rubberband", "-q", "-3", "--centre-focus", "-t", str(end/length),
                    "-M", "map.txt", "in.wav", "out.wav"], check=True, timeout=240)
    with wave.open("out.wav") as stream:
        if stream.getnchannels() != 2 or abs(stream.getnframes() - end) > frame(.1):
            raise ValueError("incomplete stereo render")
        return read_audio(stream)


def read_audio(stream):
    return np.frombuffer(stream.readframes(stream.getnframes()), "<i2").reshape(-1, 2).astype(np.float32)/32768


def sampler(intro):
    # Take a stable periodic waveform from the instrumental lead-in. Fold
    # several cycles together to attenuate the other simultaneous notes.
    size = 8192
    if len(intro) < size:
        return None
    chunks = np.lib.stride_tricks.sliding_window_view(intro.mean(axis=1), size)[::size//4]
    spectrum = abs(np.fft.rfft(chunks*np.hanning(size)))
    tones = spectrum[:, 35:110]
    strength = tones.max(axis=1)**2 / (spectrum.sum(axis=1)+1e-8)
    i = strength.argmax()
    k = tones[i].argmax()+35
    if tones[i,k-35] < .035 * spectrum[i].sum() or strength[i] < .01:
        return None
    a, b, c = spectrum[i,k-1:k+2]
    if b <= max(a, c):
        return None
    period = size / (k + .5*(a-c)/(a-2*b+c))
    indexes = (np.arange(int(size/period)-1)[:,None] + np.arange(256)/256)*period
    cycle = np.interp(indexes, np.arange(size), chunks[i]).mean(axis=0)
    cycle -= cycle.mean()
    return cycle/max(.001,cycle.std())


def score_notes(job, starts, sample, audio, level):
    if sample is None:
        return
    # Keep one continuous clock across adjacent examples, including rests.
    # Do not let a short sung phrase overlap the previous written note.
    end = 0
    for start, duration, channel, pitch, _ in job["notes"]:
        if channel != 1:
            continue
        bar = np.searchsorted(job["bars"], start, side="right")-1
        left = max(end, frame(starts[bar]+start-job["bars"][bar]))
        end = left + frame(duration)
        if end > len(audio):
            break
        t = np.arange(end-left)/RATE
        freq = 440 * 2**((pitch-69)/12)
        signal = np.interp((t*freq%1)*256, np.arange(257), np.r_[sample,sample[0]])
        edge = np.clip(np.minimum(t/.006,(duration-t)/.018), 0, 1)
        signal *= edge*(.55+.7*np.exp(-4*t))
        audio[left:end] += (signal*level*.75)[:,None]


def accents(job, starts, audio, level):
    grid = job["grid"]
    if len({(unit, tuple(groups)) for _,unit,groups in grid}) < 2:
        return
    # Sample short bass and brush attacks from the stereo performance.
    n = 4096
    patches = np.lib.stride_tricks.sliding_window_view(audio[:RATE*30].mean(axis=1), n)[::n]
    spectra = np.fft.rfft(patches*np.hanning(n))
    frequencies = np.fft.rfftfreq(n,1/RATE)
    def hit(low, high):
        mask = (frequencies >= low) & (frequencies < high)
        energy = np.abs(spectra[:,mask]).sum(axis=1)
        i = np.diff(energy, prepend=0).argmax()
        part = np.fft.irfft(spectra[i]*mask)*np.hanning(n)
        if part.std() < .0001:
            return np.zeros(n)
        return part/part.std()
    kick, brush = hit(42,120), hit(4500,11500)
    rests = [(starts[i]+left,starts[i]+right) for i,left,right in job.get("rests", [])]
    for i, (bpm, unit, groups) in enumerate(grid):
        if i and grid[i] == grid[i-1]:
            continue
        stop = next((starts[j] for j in range(i+1,len(grid)) if grid[j]!=grid[i]), len(audio)/RATE)
        step = 240/bpm/unit
        downbeats = set(np.cumsum([0]+groups[:-1]))
        for beat, t in enumerate(np.arange(starts[i], stop-.01, step)):
            pos = frame(t)
            if pos + n > len(audio):
                break
            if any(left-.001 <= t < right-.001 for left,right in rests):
                continue
            accent = beat % sum(groups) in downbeats
            # Follow the local decay. A bright hit in a breath or after
            # the last chord sounds like a stray metronome.
            local = min(level, audio[pos:pos+n].std())
            pulse = 1.15*kick + .14*brush if accent else .065*brush
            weight = 1 if sum(groups) != 4 else .6
            audio[pos:pos+n] += (pulse*local*weight)[:,None]


def dynamics(audio, levels, points):
    db = {"pp":-13, "p":-8, "mp":-4, "mf":0, "f":2, "ff":4}
    source, target = np.array(points).T
    for left,right,lo,hi in levels:
        start, end = np.rint(np.interp([frame(left),frame(right)],source,target)).astype(int)
        if end <= start:
            continue
        segment = audio[start:end]
        fade = min(frame(.09),len(segment)//4)
        gain = np.linspace(db[lo],db[hi],len(segment),dtype=np.float32)
        if fade:
            gain[:fade] *= np.linspace(0,1,fade)
            gain[-fade:] *= np.linspace(1,0,fade)
        segment *= (10**(gain/20))[:,None]


def finish(job, starts, audio, points, cues, levels):
    if starts is not None:
        level = audio.std()
        intro_end, last_word = np.interp([frame(cues[0][0]), frame(cues[-1][1])], *np.array(points).T)
        sample = sampler(audio[:min(RATE*16, max(0, int(intro_end)-frame(.5)))])
        score_notes(job, starts, sample, audio, level)
        # Do not keep playing sampled percussion over the band's final decay.
        if last_word >= 4096:
            accents(job, starts, audio[:int(last_word)], level)
    dynamics(audio, levels, points)
    audio *= .96 / max(.96, np.max(np.abs(audio)))


def adjust(source, output, cues, score=None, levels=()):
    subprocess.run(["ffmpeg", "-v", "error", "-nostdin", "-y", "-f", "mp3", "-i", source,
                    "-t", "481", "-ar", str(RATE), "-ac", "2", "in.wav"], check=True, timeout=45)
    with wave.open("in.wav") as stream:
        length = stream.getnframes()
        if not 0 < length <= frame(480.5):
            raise ValueError("invalid recording length")
        audio = read_audio(stream)
    if np.max(np.abs(audio)) <= 8/32768:
        raise ValueError("silent recording")
    points = time_map(cues, length)
    starts = None
    plan = beat_map(score, cues, audio) if score else None
    if plan is None and score and score.get("dynamics_primary"):
        points = [(0, 0), (length, length)]
    if plan is not None:
        points, starts = plan
    if any(abs(x-y) >= frame(.02) for x, y in points):
        del audio
        audio = warp(points)
    elif not levels and starts is None:
        Path(output).write_bytes(Path(source).read_bytes())
        return length/RATE
    finish(score, starts, audio, points, cues, levels)
    subprocess.run(["ffmpeg", "-v", "error", "-nostdin", "-f", "f32le", "-ar", str(RATE),
                    "-ac", "2", "-i", "pipe:0", "-codec:a", "libmp3lame", "-b:a", "256k", output],
                   input=audio.tobytes(), check=True, timeout=60)
    return len(audio)/RATE


def main():
    job = json.loads(Path("score.json").read_text())
    if "takes" not in job:
        encode(backing(job), "backing.mp3")
        return
    lengths = []
    for i, cues in enumerate(job["takes"]):
        levels = job["levels"][i]
        lengths.append(adjust(f"source{i}.mp3", f"mix{i}.mp3", cues, job, levels))
    Path("lengths.json").write_text(json.dumps(lengths))


if __name__ == "__main__":
    main()
