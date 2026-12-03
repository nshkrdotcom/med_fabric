import importlib.util
from pathlib import Path
import unittest
spec=importlib.util.spec_from_file_location('observer',Path(__file__).with_name('pg_lock_observer.py'))
module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)

class ObserverPolicyTest(unittest.TestCase):
    def test_wait_start_is_real_lock_start_and_no_query_text_is_selected(self):
        self.assertIn('l.waitstart',module.QUERY)
        self.assertNotIn('query_start',module.QUERY)
        self.assertNotIn('a.query',module.QUERY)
        self.assertIn('pg_blocking_pids(a.pid)',module.QUERY)
    def test_bounded_result_and_explicit_queue_semantics(self):
        sample={'sample_at_ms':1,'observer_pid':22,'waiters':[{'pid':23,'transaction':'4',
            'wait_event_type':'Lock','wait_event':'transactionid','blockers':[24],'locks':[]}]}
        result=module.validate(sample)
        self.assertEqual(result['waiters'][0]['blocker_semantics'],'postgres_hard_and_queue_blockers')
        sample['waiters']*=129
        with self.assertRaises(ValueError):module.validate(sample)
    def test_unexpected_columns_fail_closed(self):
        with self.assertRaises(ValueError):module.validate({'query':'secret'})

if __name__=='__main__':unittest.main()
