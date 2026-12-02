import fcntl
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from genome import copy_genome, snapshot_workspace


ROOT = Path(__file__).resolve().parents[1]


class SnapshotTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.state = Path(temp.name) / "lab"
        self.destination = Path(temp.name) / "personal"
        self.body = self.state / "archive/g1-a"
        src = self.body / "src"
        src.mkdir(parents=True)
        (src / "load.lisp").write_text("(values)")
        (self.body / ".env").write_text("private")
        (src / ".hidden").write_text("private")
        self.record = {"id": "g1-a", "parent": "seed", "generation": 1, "digest": copy_genome(src)}
        (self.body / "meta.json").write_text(json.dumps(self.record))
        (self.state / "champion.json").write_text(json.dumps(self.record))

    def test_running_lab_can_publish_a_fresh_personal_workspace(self):
        with (self.state / "run.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            subprocess.run([sys.executable, ROOT / "lab/lab.py", "--state-dir", self.state,
                            "snapshot", self.destination], check=True, capture_output=True)
        for path in ["boot.lisp", "gui-socket.sh", "watcher/watcher.py", "web/index.html"]:
            self.assertTrue((self.destination / path).is_file(), path)
        self.assertTrue((self.destination / "start.sh").stat().st_mode & 0o111)
        meta = json.loads((self.destination / "snapshot.json").read_text())
        self.assertEqual(self.record["digest"], meta["digest"])
        self.assertEqual(meta["digest"], copy_genome(self.destination / "src"))
        for path in [".env", ".git", ".lab", ".infinity", "lab", "src/.hidden"]:
            self.assertFalse((self.destination / path).exists(), path)

    def test_rejects_mismatched_pointer_damaged_source_and_existing_destination(self):
        (self.state / "champion.json").write_text(json.dumps({**self.record, "digest": "0" * 64}))
        with self.assertRaisesRegex(ValueError, "champion digest"):
            snapshot_workspace(ROOT, self.state, self.destination)
        (self.state / "champion.json").write_text(json.dumps(self.record))
        (self.body / "src/load.lisp").write_text("different")
        with self.assertRaisesRegex(ValueError, "saved digest"):
            snapshot_workspace(ROOT, self.state, self.destination)
        self.assertFalse(self.destination.exists())
        self.destination.mkdir()
        with self.assertRaises(FileExistsError):
            snapshot_workspace(ROOT, self.state, self.destination)
        self.assertEqual(list(self.destination.iterdir()), [])

    def test_explicit_genome_uses_git_backup_even_without_a_local_lineage(self):
        state = self.state.parent / "missing-state"
        subprocess.run([sys.executable, ROOT / "lab/lab.py", "--state-dir", state, "snapshot",
                        self.destination, "--genome", "g15-a"], check=True, capture_output=True)
        backup = json.loads((ROOT / "lab/genomes/g15-a.json").read_text())
        self.assertEqual(copy_genome(self.destination / "src"), backup["digest"])
        self.assertFalse(state.exists())
        # A local generation ID may denote an unrelated body in another lineage.
        local_id = self.record["id"]
        record = snapshot_workspace(ROOT, self.state, self.state.parent / "second", local_id)
        expected = json.loads((ROOT / f"lab/genomes/{local_id}.json").read_text())
        self.assertEqual(record["digest"], expected["digest"])
        self.assertNotEqual(record["digest"], self.record["digest"])
