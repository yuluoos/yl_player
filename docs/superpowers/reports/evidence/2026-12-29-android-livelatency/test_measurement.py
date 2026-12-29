"""Synthetic controls for the offline display-time join. These are not device trials."""
import gzip
import hashlib
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from compositor import measure, PROTOCOL


class PresentationTest(unittest.TestCase):
    def setUp(self):
        # model phone clock 4.5 s ahead and observation 1.2 s after generation.
        self.directory=TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.path=Path(self.directory.name)/'case.json.gz'
        rows=[dict(case='flv-smooth'),dict(session='a')]
        screen=[]
        frames=[]
        for i in range(100):
            host=1200000+100000*i
            present=1000*(host+4500000)
            frames.append([present-12000000,present,present-5000000])
            rows.append(dict(mark=[i,present+10000000,present+13000000],a=host+9000,b=host+14000,
                             start=1200000,session='a',mode='smoothPlayback',wait=0))
            if i%5==0: screen.append([host+3000,host+70000,i])
        rows.extend([dict(stopped=True),dict(passed=True)])
        env=dict(thermal=0,powered=True,batteryDeciC=300,unlocked=True)
        self.data=dict(case='flv-smooth',plan=hashlib.sha256(PROTOCOL).hexdigest(),records=rows,
                       screen=screen,layers=[[8333333,frames]],start=env,end=env,
                       source=dict(protocol='flv',phases=dict(steady=1200000),withheld=0,
                                   sourceUs=[100000*i for i in range(120)]))

    def result(self):
        self.path.write_bytes(gzip.compress(json.dumps(self.data).encode()))
        return measure(self.path)

    def test_known_time_and_repeated_fences(self):
        self.data['layers']*=2
        result=self.result()
        self.assertEqual(result['failed'],[])
        self.assertEqual(result['fences'],100)
        self.assertTrue(1200<=result['steadyP50']<=1202)

    def test_stale_image_does_not_match(self):
        for row in self.data['screen']:
            row[2]=max(0,row[2]-3)
        self.assertIn('composition',self.result()['failed'])

    def test_ambiguous_only_counts_in_frozen_analysis_window(self):
        for i in (4,36):
            row=self.data['records'][i].copy()
            row['mark']=[row['mark'][0]+1,*row['mark'][1:]]
            self.data['records'].insert(-2,row)
            result=self.result()
            self.assertEqual(result['warmupAmbiguous'],1)
            self.assertEqual('ambiguous' in result['failed'],i==36)

    def test_unknown_present_time_cannot_qualify(self):
        for triple in self.data['layers'][0][1]:
            triple[1]=2**63-1
        self.assertIn('presentation',self.result()['failed'])

    def test_no_join_on_conflicting_clocks(self):
        self.data['records'][50]['mark'][1]+=600000000
        self.data['records'][50]['mark'][2]+=600000000
        with self.assertRaisesRegex(ValueError,'clocks disagree'):
            self.result()

    def test_change_of_session_rejected(self):
        self.data['records'][70]['session']='stale'
        with self.assertRaises(AssertionError):
            self.result()

    def test_no_acceptance_after_source_stall(self):
        for i in range(72,120):
            self.data['source']['sourceUs'][i]+=150001
        self.assertIn('sourceGap',self.result()['failed'])


if __name__=='__main__':
    unittest.main()
