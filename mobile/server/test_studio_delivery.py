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
