import tempfile
import unittest
from pathlib import Path

from bench_runner import grade_workspace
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


if __name__ == '__main__':
    unittest.main()
