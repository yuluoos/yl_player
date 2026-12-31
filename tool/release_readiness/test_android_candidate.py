"""Negative controls for the Android delta review, without replaying media."""
import unittest
from unittest.mock import patch

from tool.release_readiness import android_candidate as candidate


class AndroidCandidateTest(unittest.TestCase):
    def setUp(self):
        root = candidate.ROOT
        self.review = candidate.verified_json(
            root, candidate.EVIDENCE + 'source-review.json', candidate.REVIEW)
        self.manifest = candidate.verified_json(
            root, candidate.MANIFEST, self.review['inventorySha256'])
        self.increments = [candidate.verified_json(root, path, sha)
                           for path, sha in self.review['incremental'].items()]

    def test_missing_intermediate_change(self):
        with self.assertRaisesRegex(ValueError, 'Unreviewed Android'):
            candidate.check_delta(self.manifest['source']['files'], self.review, self.increments[1:])

    def test_missing_group_or_substituted_receipt(self):
        groups = self.review['groups']
        groups['REG-VIEW']['acceptance'] = groups['REG-DEC']['acceptance']
        with self.assertRaisesRegex(ValueError, 'Wrong prior receipt'):
            candidate.review_groups(self.manifest, groups)
        del groups['REG-VIEW']
        with self.assertRaisesRegex(ValueError, 'Incomplete'):
            candidate.review_groups(self.manifest, groups)

    def test_partial_evidence_cannot_close_external_group(self):
        row = next(r for r in self.manifest['rows']
                   if r['requirement'] == 'CAP-DRM' and r['platform'] == 'android')
        row['verification'] = 'passed'
        with self.assertRaisesRegex(ValueError, 'Review required'):
            candidate.review_groups(self.manifest, self.review['groups'])

    def test_different_source_rejected(self):
        result = dict(sourceHash=self.review['previousSource'], currentSourceHash='0' * 64)
        with patch.object(candidate.gate, 'check', return_value=result):
            with self.assertRaisesRegex(ValueError, 'Working source changed'):
                candidate.verify(candidate.ROOT)
