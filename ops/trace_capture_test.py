import importlib.util
from pathlib import Path
import unittest
spec=importlib.util.spec_from_file_location('trace',Path(__file__).with_name('trace_capture.py'))
m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m)
class TraceTest(unittest.TestCase):
    def test_counts_bytes_and_latency_include_dirty_threads(self):
        r=m.summarize(['231 1730000000.001 read(0x3, 0x1234, 0x100) = 0x100 <0.000002>',
          '232 1730000000.002 fsync(3) = 0 <0.800000>',
          '232 1730000001.002 write(0x3, 0x1234, 0x400) = -1 ENOSPC <0.000003>'])
        self.assertEqual(r['syscalls']['read']['bytes'],256)
        self.assertEqual(r['syscalls']['fsync']['max_seconds'],0.8)
        self.assertEqual(r['syscalls']['write']['bytes'],0)
        self.assertEqual(r['thread_ids'],[231,232])
    def test_unparsable_traces_are_reported_not_silently_lost(self):
        self.assertEqual(m.summarize(['read(unfinished)'])['unparsed_events'],1)
if __name__=='__main__':unittest.main()
