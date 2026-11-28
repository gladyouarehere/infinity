"""Exercise the current source tree in a disposable copy and two SBCL processes."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as tmp:
    work = Path(tmp)
    shutil.copytree(root / "src", work / "src")
    (work / ".infinity").mkdir()
    (work / "example.txt").write_text("first\n")
    results = {}
    for phase in ("live", "cold"):
        log = subprocess.check_output(["sbcl", "--script", root / "evaluation/editor-probe.lisp"],
                                      cwd=work, env=os.environ | {"INFINITY_PROBE_PHASE": phase}, text=True)
        results[phase] = json.loads(log.splitlines()[-1])["updated_editor_used"]
    print(json.dumps(results))
    raise SystemExit(0 if all(results.values()) else 1)
