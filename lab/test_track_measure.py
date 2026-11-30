import json
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import Mock

from track_measure import measure_track


class ExamRecoveryTests(unittest.TestCase):
    def test_restart_reuses_exam_draw_until_verdict_is_saved(self):
        with TemporaryDirectory() as temp:
            path = Path(temp) / 'track.json'
            lab = SimpleNamespace(track_state={}, champion={'id': 'g9-a', 'digest': 'abc'})
            lab.save_track_state = lambda: path.write_text(json.dumps(lab.track_state))
            lab.measure = Mock(side_effect=[RuntimeError('outage'), ('seed score', 'champion score')])
            plan = [['sessions', 3], ['csv-dirty', 1]]
            with self.assertRaisesRegex(RuntimeError, 'outage'):
                measure_track(lab, 'seed', plan, 'exam-g9-a')
            lab.track_state = json.loads(path.read_text())
            self.assertEqual(measure_track(lab, 'seed', plan, 'exam-g9-a'), ('seed score', 'champion score'))
            first, resumed = lab.measure.call_args_list
            self.assertEqual(first, resumed)
            self.assertEqual(len(resumed.args[3]), 3)
            self.assertIn('pending_measurement', json.loads(path.read_text()))
            lab.save_track_state()
            self.assertNotIn('pending_measurement', json.loads(path.read_text()))
