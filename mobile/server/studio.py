"""Local vocal and bass enhancement with Torchaudio Hybrid Demucs."""
import math
import os
import shutil
from pathlib import Path
import subprocess
import tempfile

RATE = 44100
BLOCK = RATE * 8
OVERLAP = RATE


def separate(mix, weights, cancel, progress):
    import numpy as np
    import torch
    from torchaudio.models import hdemucs_high

    torch.set_num_threads(min(6, os.cpu_count() or 1))
    model = hdemucs_high(sources=["drums", "bass", "other", "vocals"])
    model.load_state_dict(torch.load(weights, map_location="cpu", weights_only=True))
    model.eval()
    fade = np.linspace(0, 1, OVERLAP, dtype=np.float32)
    previous = None
    with torch.inference_mode():
        for start in range(0, len(mix), BLOCK - OVERLAP):
            if cancel.is_set():
                raise RuntimeError("Cancelled")
            progress(f"Separating vocals and bass · {100 * start // len(mix)}%")
            block = mix[start:start + BLOCK]
            tensor = torch.from_numpy(block.T.copy())
            mono = tensor.mean(0)
            scale = mono.std(unbiased=False).clamp_min(1e-6)
            centered = (tensor - mono.mean()) / scale
            padded = torch.nn.functional.pad(centered, (0, BLOCK - len(block)))
            stems = model(padded[None])[0, [1, 3], :, :len(block)].numpy() * scale.item()
            if previous is not None:
                stems[:, :, :OVERLAP] *= fade
                stems[:, :, :OVERLAP] += previous * (1 - fade)
            if start + BLOCK >= len(mix):
                yield start, stems
                break
            previous = stems[:, :, -OVERLAP:].copy()
            yield start, stems[:, :, :-OVERLAP]


def tonal_profile(audio, cancel):
    """Robust band levels relative to the body of the mix, independent of gain."""
    import numpy as np
    from scipy.signal import welch

    powers = []
    for start in range(0, len(audio), RATE):
        if cancel.is_set():
            raise RuntimeError("Cancelled")
        block = audio[start:start + RATE]
        if len(block) < RATE // 2:
            continue
        freq, spectrum = welch(block.T, RATE, nperseg=4096)
        edges = np.searchsorted(freq, [30, 120, 2000, 5000, 14000])
        powers.append([spectrum[:, a:b].sum() for a, b in zip(edges, edges[1:])])
    if not powers:
        raise ValueError("Native tonal analysis needs at least half a second of audio")
    power = np.asarray(powers)
    body = power[:, 1]
    if not np.isfinite(power).all() or body.max() < 1e-14:
        raise ValueError("Insufficient midrange for reference matching")
    # Exclude fades, breaks and silence. Avoid treating an absent band as recoverable.
    active = power[body >= max(np.percentile(body, 95) * 0.1, body.max() * 0.001)]
    relative = active[:, [0, 2, 3]] / active[:, 1:2]
    return 10 * np.log10(np.maximum(np.median(relative, axis=0), 1e-10))


def tonal_adjustments(source, reference):
    import numpy as np

    # Attenuate excess sub energy before the limiter. Cap boosts on lossy material.
    difference = np.where(np.minimum(source, reference) > -40, reference - source, 0)
    return np.clip(difference * [0.65, 0.5, 0.55], [-3, -1.5, -2], [1, 1.5, 2.5])


def decode_audio(source, raw):
    import numpy as np

    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-protocol_whitelist", "file",
                    "-i", source, "-vn", "-ar", str(RATE), "-ac", "2",
                    "-f", "f32le", raw], check=True)
    return np.memmap(raw, dtype="<f4", mode="r", shape=(raw.stat().st_size // 8, 2))


def render(source, output, settings, cancel, progress, reference=None):
    from pedalboard import HighShelfFilter, LowShelfFilter
    import numpy as np
    from pedalboard import Compressor, HighpassFilter, LowpassFilter, PeakFilter, Pedalboard, Reverb

    for key, low, high in (("bass", 0, 5), ("presence", 0, 4), ("space", 0, 25),
                           ("target", -24, -5)):
        if type(settings.get(key)) not in (int, float) or not low <= settings[key] <= high:
            raise ValueError("Invalid Studio setting: " + key)
    codec = {16: "pcm_s16le", 24: "pcm_s24le", 32: "pcm_f32le"}[settings["depth"]]
    weights = Path(__file__).with_name("hdemucs.pt")
    if not weights.is_file():
        raise RuntimeError("Install the Studio DMG with bundled Demucs weights.")
    with tempfile.TemporaryDirectory() as tmp:
        raw = Path(tmp) / "source.f32"
        mixed = Path(tmp) / "mixed.f32"
        audio = decode_audio(source, raw)
        bass_db = settings["bass"]
        presence_db = settings["presence"]
        tone = None
        if reference:
            progress("Comparing active sections with reference")
            ref = decode_audio(reference, Path(tmp) / "reference.f32")
            low, presence, air = tonal_adjustments(
                tonal_profile(audio, cancel), tonal_profile(ref, cancel))
            # A stem boost alone cannot correct bass already dominant in the mix.
            # Reduce the added stem and shape the full mix before peak limiting.
            bass_db = min(5, max(0, bass_db + low))
            presence_db = min(4, max(0, presence_db + presence))
            tone = Pedalboard([
                LowShelfFilter(cutoff_frequency_hz=110, gain_db=min(0, low), q=0.707),
                PeakFilter(cutoff_frequency_hz=3200, gain_db=presence, q=0.85),
                HighShelfFilter(cutoff_frequency_hz=5600, gain_db=air, q=0.707),
            ])
            progress(f"Reference adjustments · bass {low:+.1f}, presence {presence:+.1f}, highs {air:+.1f} dB")
        vocal = Pedalboard([HighpassFilter(cutoff_frequency_hz=100),
                            Compressor(threshold_db=-20, ratio=2.5, attack_ms=15, release_ms=110),
                            PeakFilter(cutoff_frequency_hz=3200, gain_db=2, q=0.8)])
        room = Pedalboard([HighpassFilter(cutoff_frequency_hz=230), LowpassFilter(cutoff_frequency_hz=7600),
                           Reverb(room_size=0.42, damping=0.65, wet_level=1, dry_level=0, width=1)])
        bass_gain = math.pow(10, bass_db / 20) - 1
        vocal_gain = math.pow(10, presence_db / 20) - 1
        # Add only the requested changes to the original mix to limit separation artifacts.
        with mixed.open("wb") as stream:
            for offset, (bass, voice) in separate(audio, weights, cancel, progress):
                dry = audio[offset:offset + voice.shape[1]].T
                lead = vocal(voice, RATE, reset=False)
                wet = room(lead, RATE, reset=False)
                result = dry + bass_gain * np.tanh(1.4 * bass) / 1.4
                result += vocal_gain * lead + (settings["space"] / 100) * wet
                if tone is not None:
                    result = tone(result, RATE, reset=False)
                if not np.isfinite(result).all():
                    raise RuntimeError("Invalid mix samples")
                result.T.astype("<f4").tofile(stream)
        progress("Setting loudness and limiting peaks")
        finish_mix(mixed, output, settings["target"], codec, cancel, progress)


def measure(path):
    import json
    result = subprocess.run(["ffmpeg", "-nostdin", "-hide_banner", "-nostats", "-i", path,
                             "-af", "loudnorm=print_format=json", "-f", "null", "-"],
                            capture_output=True, text=True, check=True)
    report = json.loads(result.stderr[result.stderr.rindex("{"):result.stderr.rindex("}") + 1])
    return float(report["input_i"]), float(report["input_tp"])


def finish_mix(mixed, output, target, codec, cancel, progress):
    """Keep section levels intact by measuring the mix before applying whole-track gain."""
    first = mixed.with_name("premaster.wav")
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "f32le", "-ar", str(RATE),
                    "-ac", "2", "-i", mixed, "-c:a", "copy", first], check=True)
    correct_delivery(first, output, target, codec, cancel, progress)


def correct_delivery(first, output, target, codec, cancel, progress):
    import numpy as np
    import soundfile as sf
    from scipy.ndimage import maximum_filter1d, uniform_filter1d
    from scipy.signal import resample_poly

    loudness, peak = measure(first)
    if not math.isfinite(loudness) or not math.isfinite(peak):
        raise ValueError("Studio could not measure loudness. Check the source for silence.")
    progress(f"Checking Studio loudness · {loudness:.1f} LUFS")
    subtype = {"pcm_s16le": "PCM_16", "pcm_s24le": "PCM_24", "pcm_f32le": "FLOAT"}[codec]
    # Use a fixed gain across the track. Cap the extra gain used to recover loudness
    # lost to limiting, and recompute from the same float mix on each try.
    drive = target - loudness
    max_drive = drive + 3.0
    ceiling = -1.25
    best_error = math.inf
    candidate = first.with_name("candidate.wav")
    for _ in range(3):
        if cancel.is_set():
            raise RuntimeError("Cancelled")
        gain = 10 ** (drive / 20)
        limit = 10 ** (ceiling / 20)
        with sf.SoundFile(first) as source, sf.SoundFile(
                candidate, "w", RATE, 2, subtype=subtype) as dest:
            for start in range(0, len(source), BLOCK):
                if cancel.is_set():
                    raise RuntimeError("Cancelled")
                # Overlap covers interpolation, lookahead and envelope smoothing.
                pad = RATE // 10
                left = min(start, pad)
                source.seek(start - left)
                audio = source.read(left + BLOCK + pad, dtype="float32") * gain
                if peak + drive > ceiling:
                    oversampled = resample_poly(audio, 4, 1, axis=0)
                    peaks = np.abs(oversampled).reshape(-1, 8).max(axis=1)
                    # Link channels. Smooth inside the peak window to avoid clipping.
                    window = RATE // 100
                    envelope = maximum_filter1d(peaks, 2 * window + 1)
                    reduction = limit / np.maximum(limit, envelope)
                    audio *= uniform_filter1d(reduction, window)[:, None]
                dest.write(audio[left:left + BLOCK])
        actual, tp = measure(candidate)
        if not math.isfinite(actual) or not math.isfinite(tp):
            raise ValueError("Cannot verify Studio output")
        error = target - actual
        if tp > -1.0:
            ceiling -= tp + 1.1
            continue
        if abs(error) < best_error:
            shutil.copyfile(candidate, output)
            best_error = abs(error)
            progress(f"Studio delivery · {actual:.2f} LUFS · {tp:.2f} dBTP")
        if abs(error) <= 0.25 or (drive >= max_drive and error > 0):
            break
        drive = min(max_drive, drive + 1.5 * error)
    if not math.isfinite(best_error):
        raise ValueError("Studio could not enforce the true-peak ceiling")
