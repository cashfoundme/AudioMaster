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

    def test_partial_listing_rechecks_files(self):
        path = self.audio("*Kankan_-_Go_prod._example.wav", self.original)
        self.catalogue.scan()
        self.assertEqual(self.catalogue.snapshot()["tracks"][0]["title"], "Go")
        def denied(root, **kwargs):
            kwargs["onerror"](PermissionError())
            return []
        with patch("catalogue.os.walk", denied):
            self.catalogue.scan()
            self.assertTrue(self.catalogue.snapshot()["tracks"][0]["available"])
            path.unlink()
            self.catalogue.scan()
            self.assertFalse(self.catalogue.snapshot()["tracks"][0]["available"])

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

    def test_title_before_credits(self):
        self.audio("*kankan_-_wherever_yonko__ucondrew_jj.aholics.wav", self.original)
        self.audio("wherever_mastered.wav", self.mastered)
        self.scan()
        self.assertEqual(self.original_row()["status"], "mastered")
        self.audio("Wherever_other_credits.wav", self.original)
        self.scan()
        self.assertEqual(self.original_row()["status"], "review")

    def test_inline_marker(self):
        self.audio("Wherever.wav", self.original)
        self.audio("MASTERED_Wherever.wav", self.original)
        self.scan()
        self.assertEqual(self.original_row()["status"], "mastered")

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

    def test_inline_create_and_save(self):
        self.audio("Track.wav", self.original)
        self.scan()
        track = self.original_row()["id"]
        self.edit("create_and_save", id=track, title="New EP", kind="ep", project_ids=[])
        first = self.catalogue.snapshot()["releases"][0]
        self.assertEqual(first["track_ids"], [track])
        self.edit("create_and_save", id=track, title="Album", kind="album", project_ids=[first["id"]])
        before = self.catalogue.snapshot()["releases"]
        self.assertEqual([r["track_ids"] for r in before], [[track],[track]])
        with self.assertRaises(CatalogueError):
            self.edit("create_and_save", id=track, title=" ", kind="ep", project_ids=[])
        self.assertEqual(self.catalogue.snapshot()["releases"], before)

    def test_project_membership_atomic_and_preserves_order(self):
        for name in ("a.wav", "b.wav", "c.wav"):
            self.audio(name, self.original)
        self.scan()
        ids = [t["id"] for t in self.catalogue.snapshot()["tracks"]]
        a, b, c = ids
        for name, kind in (("EP", "ep"), ("Album", "album"), ("Folder", "folder")):
            self.edit("create", title=name, kind=kind)
        ep, album, folder = [r["id"] for r in self.catalogue.snapshot()["releases"]]
        self.edit("tracks", id=ep, track_ids=[b, a, c])
        self.edit("tracks", id=album, track_ids=[c, b])
        self.edit("set_projects", id=a, project_ids=[album])
        releases = {r["id"]: r["track_ids"] for r in self.catalogue.snapshot()["releases"]}
        self.assertEqual(releases, {ep: [b, c], album: [c, b, a], folder: []})
        revision = self.catalogue.snapshot()["revision"]
        for invalid in ([folder], [album, album], ["missing"], [None]):
            with self.assertRaises(CatalogueError):
                self.edit("set_projects", id=a, project_ids=invalid)
        self.assertEqual(self.catalogue.snapshot()["revision"], revision)
        with self.assertRaises(CatalogueError):
            self.catalogue.edit(dict(action="set_projects", revision=revision-1, id=a, project_ids=[]))
        restored = Catalogue(self.original, self.mastered, self.state)
        self.assertEqual({r["id"]: r["track_ids"] for r in restored.snapshot()["releases"]}, releases)
        self.edit("set_projects", id=a, project_ids=[])
        self.assertEqual(self.catalogue.snapshot()["releases"][1]["track_ids"], [c, b])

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

    def test_download_names_and_fuzzy_matching(self):
        self.audio("Uploader - Artist - Night Drive (prod. X)_from_m4a.wav", self.original, 4)
        self.audio("night drive_mastered.wav", self.mastered, 4)
        self.audio("Ocean Breez.wav", self.original, 5)
        self.audio("Ocean Breeze_mastered.wav", self.mastered, 5)
        self.audio("Track v1.wav", self.original, 6)
        self.audio("Track v2_mastered.wav", self.mastered, 6)
        self.audio("Same Title.wav", self.original, 7)
        self.audio("Same Title_mastered.wav", self.mastered, 12)
        self.audio(".temp_mastered.wav", self.original)
        self.scan()
        rows = {t["name"]: t for t in self.catalogue.snapshot()["tracks"]}
        self.assertEqual(rows["Uploader - Artist - Night Drive (prod. X)_from_m4a.wav"]["status"], "mastered")
        self.assertEqual(rows["Ocean Breez.wav"]["status"], "mastered")
        self.assertEqual(rows["Track v1.wav"]["status"], "review")  # Different version: suggested for review, never confirmed
        self.assertEqual(rows["Same Title.wav"]["status"], "review")
        self.assertNotIn(".temp_mastered.wav", rows)

    def test_release_import_and_track_metadata(self):
        self.audio("A Long Song_from_m4a.wav", self.original)
        self.audio("Another Track.wav", self.original)
        self.scan()
        result = self.edit("import_releases", imports=[dict(title="EP", kind="ep", tracks=["Another Track", "A Long Song", "Missing"])])
        release = result["releases"][0]
        by_id = {r["id"]: r for r in result["tracks"]}
        self.assertEqual([by_id[i]["name"] for i in release["track_ids"]], ["Another Track.wav", "A Long Song_from_m4a.wav"])
        self.assertEqual(release["unresolved_titles"], ["Missing"])
        key = release["track_ids"][0]
        self.edit("rename_track", id=key, title="New display title")
        self.edit("track_notes", id=key, notes="My notes")
        restored = Catalogue(self.original, self.mastered, self.state).snapshot()
        row = next(r for r in restored["tracks"] if r["id"] == key)
        self.assertEqual(row["title"], "New display title")
        self.assertEqual(row["notes"], "My notes")
        self.assertTrue((self.original / "Another Track.wav").exists())
        self.edit("import_releases", imports=[dict(title="EP", kind="ep", tracks=["Another Track", "A Long Song", "Missing"])])
        self.assertEqual(len(self.catalogue.snapshot()["releases"]), 1)

    def test_underscore_download_and_explicit_conversion_aliases(self):
        self.audio("*Artist_-_Fakkannickk_prod._Someone.m4a", self.original, 12)
        self.audio("*Artist_-_Fakkannickk_prod._Someone_from_m4a.wav", self.original, 12)
        self.audio("Fakkannickk_mastered.wav", self.mastered, 12)
        self.audio("Other_-_Under_Pressure_prod._Someone_extended.wav", self.original, 13)
        self.audio("Under Pressure Snippet_mastered.wav", self.mastered, 13)
        self.scan()
        rows = {r["name"]: r for r in self.catalogue.snapshot()["tracks"]}
        originals = [r for r in rows.values() if "Fakkannickk" in r["name"] and r["kind"] == "original"]
        self.assertEqual(len(originals), 2)
        self.assertTrue(all(r["status"] == "mastered" for r in originals), originals)
        self.assertEqual(len({r["master_id"] for r in originals}), 1)
        self.assertEqual(rows["Other_-_Under_Pressure_prod._Someone_extended.wav"]["status"], "review")

    def test_distinct_same_name_sources_do_not_share_master(self):
        for folder in ("a", "b"):
            sub = self.original / folder
            sub.mkdir()
            self.audio("Same Song.wav", sub, 9)
        self.audio("Same Song_mastered.wav", self.mastered, 9)
        self.scan()
        self.assertTrue(all(r["status"] == "review" for r in self.catalogue.snapshot()["tracks"] if r["kind"] == "original"))

    def test_auto_match_request_and_unavailable_root(self):
        self.audio("Song.wav", self.original, 5)
        self.audio("Song_mastered.wav", self.mastered, 5)
        self.scan()
        initial = self.catalogue.snapshot()
        self.assertEqual(initial["root_status"], {"original":"complete","mastered":"complete"})
        requested = self.catalogue.request_scan(match=True)
        self.assertTrue(requested["matching"])
        self.assertTrue(requested["scanning"])
        self.scan()
        self.assertFalse(self.catalogue.snapshot()["matching"])
        self.assertGreater(self.catalogue.snapshot()["match_run"], 0)
        self.mastered.rename(self.root / "offline")
        self.scan()
        state = self.catalogue.snapshot()
        self.assertEqual(state["root_status"]["mastered"], "unavailable")
        self.assertEqual(self.original_row()["status"], "review")
        missing = next(r for r in state["tracks"] if r["kind"] == "mastered")
        self.assertFalse(missing["available"])
        self.assertIn("incomplete", missing["unavailable_reason"])

    def test_cloud_placeholder_detected_without_probe(self):
        (self.original / ".Song.wav.icloud").write_bytes(b"placeholder")
        self.assertEqual(self.scan(), 0)
        row = self.original_row()
        self.assertEqual(row["status"], "unavailable")
        self.assertEqual(row["unavailable_reason"], "iCloud file not downloaded")
        (self.original / ".Song.wav.icloud").unlink()
        self.audio("Song.wav", self.original)
        self.scan()
        self.assertEqual(len(self.catalogue.snapshot()["tracks"]), 1)

    def test_manual_match_survives_auto_match(self):
        self.audio("Song.wav", self.original, 3)
        self.audio("Other_mastered.wav", self.mastered, 3)
        self.scan()
        original = self.original_row()
        master = next(r for r in self.catalogue.snapshot()["tracks"] if r["kind"] == "mastered")
        self.edit("match", original=original["id"], master=master["id"])
        self.catalogue.request_scan(match=True)
        self.scan()
        self.assertEqual(self.original_row()["master_id"], master["id"])

    def test_shared_manual_master_and_metadata(self):
        for name in ("A - Song.wav", "B - Song.wav"):
            self.audio(name, self.original)
        self.audio("Song_mastered.wav", self.mastered)
        self.scan()
        rows = self.catalogue.snapshot()["tracks"]
        ids = [r["id"] for r in rows if r["kind"] == "original"]
        master = next(r["id"] for r in rows if r["kind"] == "mastered")
        for key in ids:
            self.edit("match", original=key, master=master)
        self.edit("lyrics", id=ids[0], lyrics="[00:02.00]Test")
        self.edit("rename_track", id=ids[0], title="Alias")
        self.scan()
        rows = {r["id"]: r for r in self.catalogue.snapshot()["tracks"]}
        self.assertEqual([rows[k]["master_id"] for k in ids], [master, master])
        self.assertEqual(rows[ids[0]]["lyrics"], "[00:02.00]Test")
        self.assertEqual(rows[ids[0]]["title"], "Alias")
        self.assertTrue((self.original / rows[ids[0]]["name"]).exists())
        self.edit("match", original=ids[0], master=None)
        self.assertEqual(self.catalogue.state["matches"], {ids[1]: master})

    def test_cloud_import_without_hard_links(self):
        import errno
        release = self.edit("create", title="EP", kind="ep")["releases"][0]["id"]
        source = self.audio("upload", self.root)
        with patch("catalogue.os.link", side_effect=OSError(errno.ENOTSUP, "Unsupported")), patch("catalogue.probe", return_value=dict(title="upload", artist="", duration=2)):
            self.catalogue.import_audio(source, "Track.wav", release)
            self.assertEqual((self.original / "Track.wav").read_bytes(), source.read_bytes())

    def test_files_import(self):
        release = self.edit("create", title="EP", kind="ep")["releases"][0]["id"]
        self.audio("source.wav", self.root)
        with patch("catalogue.probe", return_value=dict(title="source", artist="", duration=2)):
            result = self.catalogue.import_audio(self.root/"source.wav", "Song.wav", release)
            again = self.catalogue.import_audio(self.root/"source.wav", "Song.wav", release)
            self.assertEqual(again["releases"], result["releases"])
            self.audio("source.wav", self.root, seconds=3)
            for name in ("Song.wav", "../Song.wav", ".hidden.wav"):
                with self.assertRaises(CatalogueError):
                    self.catalogue.import_audio(self.root/"source.wav", name, release)
        self.scan()
        self.assertEqual(result["releases"][0]["track_ids"], [self.original_row()["id"]])
