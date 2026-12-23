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
