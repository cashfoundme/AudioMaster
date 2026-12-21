"""Local vocal and bass enhancement with Torchaudio Hybrid Demucs."""
import math
import os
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


def render(source, output, settings, cancel, progress):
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
    ffmpeg = ["ffmpeg", "-nostdin", "-v", "error", "-protocol_whitelist", "file"]
    with tempfile.TemporaryDirectory() as tmp:
        raw = Path(tmp) / "source.f32"
        mixed = Path(tmp) / "mixed.f32"
        subprocess.run([*ffmpeg, "-i", source, "-vn", "-ar", str(RATE), "-ac", "2",
                        "-f", "f32le", raw], check=True)
        audio = np.memmap(raw, dtype="<f4", mode="r", shape=(raw.stat().st_size // 8, 2))
        vocal = Pedalboard([HighpassFilter(cutoff_frequency_hz=100),
                            Compressor(threshold_db=-20, ratio=2.5, attack_ms=15, release_ms=110),
                            PeakFilter(cutoff_frequency_hz=3200, gain_db=2, q=0.8)])
        room = Pedalboard([HighpassFilter(cutoff_frequency_hz=230), LowpassFilter(cutoff_frequency_hz=7600),
                           Reverb(room_size=0.42, damping=0.65, wet_level=1, dry_level=0, width=1)])
        bass_gain = math.pow(10, settings["bass"] / 20) - 1
        vocal_gain = math.pow(10, settings["presence"] / 20) - 1
        # Add only the requested changes to the original mix to limit separation artifacts.
        with mixed.open("wb") as stream:
            for offset, (bass, voice) in separate(audio, weights, cancel, progress):
                dry = audio[offset:offset + voice.shape[1]].T
                lead = vocal(voice, RATE, reset=False)
                wet = room(lead, RATE, reset=False)
                result = dry + bass_gain * np.tanh(1.4 * bass) / 1.4
                result += vocal_gain * lead + (settings["space"] / 100) * wet
                if not np.isfinite(result).all():
                    raise RuntimeError("Invalid mix samples")
                result.T.astype("<f4").tofile(stream)
        progress("Setting loudness and limiting peaks")
        subprocess.run([*ffmpeg, "-f", "f32le", "-ar", str(RATE), "-ac", "2", "-i", mixed,
                        "-af", f"loudnorm=I={settings['target']}:TP=-1.2:LRA=11",
                        "-ar", str(RATE), "-c:a", codec, output], check=True)
