import sys
import tempfile
import unittest
from pathlib import Path
from time import monotonic

from bench_runner import grade_workspace, run_child
from filesystem_cases import CASES as filesystem
from office_cases import CASES as office
from os_cases import CASES as inventory


class WorkspaceTests(unittest.TestCase):
    def test_fixtures_require_work_and_accept_helpers(self):
        for cases in (filesystem, office, inventory):
            for name, (_, before, expected) in cases.items():
                with self.subTest(name=name), tempfile.TemporaryDirectory() as tmp:
                    work = Path(tmp)
                    for files, passed in ((before, False), (expected, True)):
                        for obsolete in before.keys() - files.keys():
                            (work / obsolete).unlink()
                        for rel, text in files.items():
                            path = work / rel
                            path.parent.mkdir(parents=True, exist_ok=True)
                            path.write_bytes(text.encode())
                        (work / '.infinity').mkdir(exist_ok=True)
                        (work / '.infinity/agent-helper.lisp').touch()
                        checks, _ = grade_workspace(work, before, expected, True)
                        self.assertEqual(all(checks.values()), passed)

    def test_leftover_and_link_are_not_solutions(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            (work / 'old').write_text('same')
            (work / 'new').symlink_to(work / 'old')
            checks, _ = grade_workspace(work, {'old': 'same'}, {'new': 'same'}, True)
            self.assertFalse(checks['old'])
            self.assertFalse(checks['new'])

    def test_child_deadline_does_not_wait_for_inherited_output(self):
        script = "import os, time; os.fork(); time.sleep(3)"
        started = monotonic()
        with self.assertRaisesRegex(TimeoutError, "timed out"):
            run_child([sys.executable, "-c", script], timeout=0.2)
        self.assertLess(monotonic() - started, 2)


if __name__ == '__main__':
    unittest.main()
