"""Offline verification of the two independent iPhone experiments."""
from pathlib import Path
import json
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[4] / 'tool' / 'playback_network'))
from aggregate_live import summarize_experiment


def load(path):
    return json.loads(path.read_text())


def verify():
    conditions = None
    for name in ('ios1', 'ios2'):
        root = HERE / name
        planned = load(root / 'plan.json')
        actual = load(root / 'experiment.json')
        without_results = [dict(trial, exitCode=None, artifacts=None)
                           for trial in actual['trials']]
        if planned != dict(actual, trials=without_results):
            raise ValueError('Plan changed')
        if conditions is not None and conditions != planned['conditions']:
            raise ValueError('Conditions changed')
        conditions = planned['conditions']
        result = summarize_experiment(actual, root)
        if not result['matrixComplete'] or result != load(root / 'summary.json'):
            raise ValueError('Raw archive does not reproduce all trials')
        for trial in result['trials']:
            s = trial['summary']
            print(name, trial['protocol'], trial['baselineMode'],
                  s['firstFrameUs'], s['rebufferCountDelta'], s['rebufferDurationUsDelta'],
                  s['reconnectCountDelta'], s['finalLiveOffsetUs'])


if __name__ == '__main__':
    verify()
