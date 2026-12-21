import json
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import patch

import bakuage
import server

OPTIONS = dict(target_loudness_mode="rms", target_loudness=-10.5, ceiling_mode="true_peak",
               ceiling=-1, oversample=2, mastering=True, mastering_matching_level=0.7,
               mastering_algorithm="v1", preset="jazz", sample_rate=48000, bit_depth=24,
               output_format="wav", low_cut_freq=33, high_cut_freq=19000,
               bass_preservation=False, noise_reduction=True)


class BakuageTests(unittest.TestCase):
    def test_validation(self):
        for change in [dict(oversample=True), dict(sample_rate=22050), dict(ceiling=float("nan")),
                       dict(mastering="false"), dict(token="secret"), dict(low_cut_freq=20001)]:
            with self.assertRaises(ValueError):
                bakuage.validate({**OPTIONS, **change})
        with self.assertRaises(server.APIError):
            server.validate(dict(mode="batch", tracks=["a.wav"], backend="bakuage"))
        with self.assertRaises(server.APIError):
            server.validate(dict(tracks=["a.wav","b.wav"], backend="bakuage", mode="album", bakuage=OPTIONS))

    def test_bridge_preserves_render_and_analyzes_only(self):
        with tempfile.TemporaryDirectory() as folder:
            bridge = server.Bridge("cli", Path(folder), "pair")
            job = bridge.create(server.validate(dict(mode="batch", tracks=["a.wav"], reference="ref.wav",
                                                     backend="bakuage", bakuage=OPTIONS)))
            for source in job.inputs:
                source.write_bytes(b"test")
            def api(path, method="GET", fields=None, file=None, destination=None):
                if path == "/audios":
                    self.assertEqual(method, "POST")
                    return dict(id=job.inputs.index(file)+1, status="prepared")
                if path == "/masterings":
                    self.assertEqual(fields, dict(OPTIONS, mode="custom", input_audio_id=1,
                                                  reference_audio_id=2, start_at=0, end_at=-1))
                    return dict(id=3, status="processing")
                if path == "/masterings/3":
                    return dict(status="succeeded", output_audio_id=4)
                self.assertEqual(path, "/audios/4/download")
                destination.write_bytes(b"unaltered render")
            with patch.object(bakuage.Client, "call", side_effect=api), patch.object(job.cancel, "wait"), \
                    patch.object(bridge, "run_cli", return_value=json.dumps(dict(lufs_integrated=-11))) as cli:
                bridge.process_job(job)
            out, name = job.files["0"]
            self.assertEqual(name, "a_mastered.wav")
            self.assertEqual(out.read_bytes(), b"unaltered render")
            self.assertEqual([call.args[1] for call in cli.call_args_list],
                             [["analyze", job.inputs[0], "--json"], ["analyze", out, "--json"]])
            self.assertIsNone(job.results[0]["assigned_target_lufs"])
            self.assertEqual(job.results[0]["delivered"]["lufs_integrated"], -11)

    def test_cancel(self):
        cancel = threading.Event()
        client = bakuage.Client(cancel, 500)
        with patch.object(client, "call", side_effect=[dict(id=1, status="prepared"),
                                                     dict(id=2, status="waiting"), None]) as call:
            with patch.object(cancel, "wait", side_effect=lambda _: cancel.set()):
                with self.assertRaisesRegex(RuntimeError, "Cancelled"):
                    client.render(Path("a.wav"), None, OPTIONS, Path("b.wav"), print)
            call.assert_called_with("/masterings/2/cancel", "PUT")

    def test_no_local_fallback(self):
        with tempfile.TemporaryDirectory() as folder:
            bridge = server.Bridge("cli", Path(folder), "pair")
            job = bridge.create(server.validate(dict(mode="batch", tracks=["a.wav"], backend="bakuage", bakuage=OPTIONS)))
            with patch.object(bakuage.Client, "render", side_effect=RuntimeError("Bakuage failed")), \
                    patch.object(bridge, "run_cli", return_value="{}") as cli:
                bridge.execute(job)
            self.assertEqual(job.state, "failed")
            self.assertFalse(job.files)
            cli.assert_called_once_with(job, ["analyze", job.inputs[0], "--json"])
