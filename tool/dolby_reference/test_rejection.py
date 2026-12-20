import json
from pathlib import Path
import unittest

from rejection import validate


EVIDENCE = (Path(__file__).resolve().parents[2] /
            'docs/superpowers/reports/evidence/2026-12-20-dolby-rejection')


class RejectionTests(unittest.TestCase):
    def test_recorded_runs_are_complete_and_platform_specific(self):
        for platform in ('android', 'ios', 'macos'):
            log = (EVIDENCE / f'{platform}.log.txt').read_text()
            validate(platform, log)
            for invalid in (log + log, log.replace('YL_DV_COMPLETE', 'YL_DV_ERROR'),
                            log.split('\n', 1)[1]):
                with self.assertRaises(ValueError):
                    validate(platform, invalid)
            with self.assertRaises(ValueError):
                validate('ios' if platform == 'android' else 'android', log)

    def test_misdiagnosis_frame_retry_leak_and_stale_session_are_rejected(self):
        lines = (EVIDENCE / 'ios.log.txt').read_text().splitlines()
        first_id = json.loads(lines[1].split(' ', 1)[1])['id']
        for index, key, value in (
            (1, 'code', 'decoder.video_configuration_invalid'),
            (1, 'frames', 1), (1, 'presented', True), (1, 'retryable', True),
            (1, 'guidance', False), (2, 'id', first_id), (2, 'retries', 1),
            (3, 'code', 'decoder.dolby_vision_unsupported'),
            (3, 'consistent', False), (3, 'redacted', False),
            (4, 'positionMs', 0), (4, 'presented', False),
        ):
            with self.subTest(index=index, key=key):
                changed = lines.copy()
                case = json.loads(changed[index].split(' ', 1)[1])
                case[key] = value
                changed[index] = 'YL_DV_CASE ' + json.dumps(case)
                with self.assertRaises(ValueError):
                    validate('ios', '\n'.join(changed))
