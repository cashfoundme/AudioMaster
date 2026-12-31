from importlib.util import find_spec
import shutil
import tempfile
import threading
import unittest
from pathlib import Path

import studio


@unittest.skipUnless(all(find_spec(m) for m in ("numpy", "scipy", "soundfile")), "needs Studio audio dependencies")
@unittest.skipUnless(shutil.which("ffmpeg"), "needs ffmpeg")
class StudioDeliveryTest(unittest.TestCase):
    def test_native_controls_are_validated_and_scoped(self):
        import server

        controls = dict(bass=1, presence=2, space=3)
        spec = dict(tracks=["a.wav"], mode="batch", backend="native", native_mix=controls)
        self.assertEqual(server.validate(spec)["native_mix"], controls)
        self.assertIsNone(server.validate(dict(spec, backend="matchering", reference="ref.wav"))["native_mix"])
        with self.assertRaises(server.APIError):
            server.validate(dict(spec, native_mix=dict(controls, space=26)))

    def test_tonal_matching_ignores_level_and_limits_corrections(self):
        import numpy as np

        t = np.arange(studio.RATE * 3) / studio.RATE
        signal = sum(np.sin(2 * np.pi * f * t) for f in (60, 500, 3100, 9000))
        stereo = np.column_stack([signal, signal]) * 0.1
        cancel = threading.Event()
        source = studio.tonal_profile(stereo, cancel)
        reference = studio.tonal_profile(stereo * 0.2, cancel)
        np.testing.assert_allclose(studio.tonal_adjustments(source, reference), 0, atol=1e-5)
        np.testing.assert_allclose(studio.tonal_adjustments(source, source + [-10, 10, 10]),
                                   [-3, 1.5, 2.5])
        reference[2] = -90
        self.assertEqual(studio.tonal_adjustments(source, reference)[2], 0)

    def test_master_preserves_loudness_lift_when_beat_enters(self):
        import numpy as np
        import soundfile as sf

        rate = studio.RATE
        t = np.arange(rate * 24) / rate
        intro = 0.16 * np.sin(2 * np.pi * 330 * t)
        kick = 0.70 * np.sin(2 * np.pi * 47 * t) * np.exp(-22 * (t % 0.5)) * (t >= 8)
        body = 0.06 * np.sin(2 * np.pi * 170 * t) * (t >= 8)
        mix = np.column_stack((intro + kick + body, 0.9 * intro + kick - body))

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            raw = root / "mix.f32"
            output = root / "out.wav"
            mix.astype("<f4").tofile(raw)
            studio.finish_mix(raw, output, -10, "pcm_s24le", threading.Event(), lambda _: None)
            master, _ = sf.read(output)

            def section_lift(audio):
                excerpt = root / "excerpt.wav"
                sf.write(excerpt, audio[3 * rate:8 * rate], rate, subtype="FLOAT")
                before, _ = studio.measure(excerpt)
                sf.write(excerpt, audio[11 * rate:21 * rate], rate, subtype="FLOAT")
                after, _ = studio.measure(excerpt)
                return after - before

            master_lift = section_lift(master)
            self.assertGreater(master_lift, 0.5)
            self.assertLess(abs(master_lift - section_lift(mix)), 1.25)
            loudness, peak = studio.measure(output)
            self.assertLessEqual(abs(loudness + 10), 0.5)
            self.assertLessEqual(peak, -1.0)

    def test_bass_heavy_master_closes_gap_without_clipping(self):
        import numpy as np
        import soundfile as sf

        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "source.wav"
            output = Path(tmp) / "out.wav"
            t = np.arange(studio.RATE * 10) / studio.RATE
            bass = 0.6 * np.sin(2 * np.pi * 50 * t)
            lead = 0.12 * np.sin(2 * np.pi * 880 * t)
            audio = np.column_stack([bass + lead, bass - lead])
            sf.write(source, audio, studio.RATE, subtype="FLOAT")
            initial, _ = studio.measure(source)
            studio.correct_delivery(source, output, initial + 2, "pcm_s24le",
                                    threading.Event(), lambda _: None)
            delivered, peak = studio.measure(output)
            self.assertGreater(delivered, initial + 0.5)
            self.assertLessEqual(peak, -1)
            self.assertEqual(sf.info(output).frames, len(t))
            self.assertEqual(sf.info(output).subtype, "PCM_24")


if __name__ == "__main__":
    unittest.main()
