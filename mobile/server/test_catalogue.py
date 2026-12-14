"""Regression tests for private catalogue persistence, matching and file access."""
import json
import os
import tempfile
import time
import unittest
import wave
from pathlib import Path
from unittest.mock import patch

from catalogue import Catalogue, CatalogueError, normalized


class CatalogueTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.original = self.root / "Tracks"
        self.mastered = self.root / "Tracks - Mastered"
        self.original.mkdir()
        self.mastered.mkdir()
        self.state = self.root / "catalogue.json"
        self.catalogue = Catalogue(self.original, self.mastered, self.state)

    def tearDown(self):
        self.tmp.cleanup()

    def audio(self, name, folder, seconds=2):
        path = folder / name
        with wave.open(str(path), "wb") as out:
            out.setparams((1, 2, 8000, 0, "NONE", "not compressed"))
            out.writeframes(b"\0\0" * 8000 * seconds)
        os.utime(path, (time.time() - 3, time.time() - 3))
        return path

    def scan(self):
        # No FFprobe dependency in unit tests; real probe is checked separately.
        def metadata(root, relative):
            with wave.open(str(root / relative)) as f:
                duration = f.getnframes() / f.getframerate()
            return dict(duration=duration, title=Path(relative).stem, artist="")
        with patch("catalogue.probe", side_effect=metadata) as probe:
            self.catalogue.scan()
            return probe.call_count

    def edit(self, action, **kwargs):
        return self.catalogue.edit(dict(action=action, revision=self.catalogue.snapshot()["revision"], **kwargs))

    def original_row(self):
        return next(t for t in self.catalogue.snapshot()["tracks"] if t["kind"] == "original")

    def test_matching_rename_and_cache(self):
        first = self.audio("Go Mode!.wav", self.original)
        self.audio("go mode_mastered.wav", self.mastered)
        self.assertEqual(self.scan(), 2)
        row = self.original_row()
        self.assertEqual(row["status"], "mastered")
        self.assertEqual(self.scan(), 0)
        first.rename(self.original / "GO MODE.wav")
        self.assertEqual(self.scan(), 0)
        self.assertEqual(self.original_row()["id"], row["id"])
        self.assertEqual(self.original_row()["status"], "mastered")
        self.audio("Go Mode mastered.wav", self.mastered)
        self.scan()
        row = self.original_row()
        self.assertEqual(row["status"], "review")
        master = next(t for t in self.catalogue.snapshot()["tracks"] if t["kind"] == "mastered")
        self.edit("match", original=row["id"], master=master["id"])
        self.assertEqual(self.original_row()["master_id"], master["id"])
        (self.original / "GO MODE.wav").unlink()
        self.scan()
        self.assertEqual(self.original_row()["status"], "unavailable")

    def test_release_order_and_cycles_survive_restart(self):
        for name in ("a.wav", "b.wav"):
            self.audio(name, self.original)
        self.scan()
        self.edit("create", title="Archive", kind="folder")
        root = self.catalogue.snapshot()["releases"][0]["id"]
        self.edit("create", title="Nested", kind="folder", parent=root)
        nested = self.catalogue.snapshot()["releases"][1]["id"]
        self.edit("create", title="EP", kind="ep", parent=nested)
        ep = self.catalogue.snapshot()["releases"][2]["id"]
        ids = [t["id"] for t in self.catalogue.snapshot()["tracks"]]
        self.edit("tracks", id=ep, track_ids=ids[::-1])
        with self.assertRaises(CatalogueError):
            self.edit("move", id=root, parent=nested)
        with self.assertRaises(CatalogueError):
            self.edit("remove", id=root)
        with self.assertRaises(CatalogueError):
            self.catalogue.edit(dict(action="rename", id=ep, title="stale", revision=0))
        restored = Catalogue(self.original, self.mastered, self.state)
        self.assertEqual(restored.snapshot()["releases"][2]["track_ids"], ids[::-1])
        self.edit("remove", id=ep)
        self.assertEqual(len(list(self.original.glob("*.wav"))), 2)

    def test_symlink_and_changed_file_rejected(self):
        path = self.audio("source.wav", self.original)
        (self.original / "link.wav").symlink_to(path)
        self.scan()
        self.assertEqual(len(self.catalogue.snapshot()["tracks"]), 1)
        track = self.original_row()
        with self.catalogue.open_audio(track["id"]) as f:
            self.assertEqual(f.read(4), b"RIFF")
        path.unlink()
        path.symlink_to(self.root / "catalogue.json")
        with self.assertRaises(CatalogueError):
            self.catalogue.open_audio(track["id"])
        with self.assertRaises(CatalogueError):
            self.catalogue.open_audio("../catalogue.json")

    def test_archive_never_overwrites_and_preserves_measurements(self):
        source = self.audio("a.wav", self.original)
        self.scan()
        result = self.catalogue.archive([(source, "a_mastered.wav", {"lufs": -12.0, "true_peak": -1.0})])
        self.assertEqual(result, {"saved": 1, "skipped": 0})
        destination = self.mastered / "a_mastered.wav"
        before = destination.read_bytes()
        self.assertEqual(self.catalogue.archive([(source, "a_mastered.wav", {"lufs": -9.0})]), {"saved": 0, "skipped": 1})
        self.assertEqual(destination.read_bytes(), before)
        # Preserve the exact signature while bypassing the two-second settling time.
        with patch("catalogue.time.time", return_value=time.time() + 3):
            self.scan()
        self.assertEqual(self.original_row()["measurement"]["lufs"], -12.0)
        self.assertEqual(self.original_row()["status"], "mastered")
