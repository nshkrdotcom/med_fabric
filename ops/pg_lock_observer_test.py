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

    def test_psql_env_parses_tcp_socket_and_credentials_without_cli_argv(self):
        self.assertNotIn('--dbname',module.psql_command())
        base={'PGHOST':'stale','PGHOSTADDR':'192.0.2.1','PGSERVICE':'stale',
              'PGPORT':'9999','PGDATABASE':'stale',
              'DATABASE_URL':'postgresql://alice:s%3Aecret@127.0.0.1:54321/med_dev?sslmode=disable'}
        env=module.psql_env(base,'app','opts')
        self.assertEqual(env['PGHOST'],'127.0.0.1')
        self.assertNotIn('PGHOSTADDR',env)
        self.assertNotIn('PGSERVICE',env)
        self.assertEqual(env['PGPORT'],'54321')
        self.assertEqual(env['PGUSER'],'alice')
        self.assertEqual(env['PGPASSWORD'],'s:ecret')
        self.assertEqual(env['PGDATABASE'],'med_dev')
        self.assertEqual(env['PGSSLMODE'],'disable')
        sock=module.psql_env({'DATABASE_URL':'postgresql:///med_sock?host=/tmp/pg'},'app','opts')
        self.assertEqual(sock['PGHOST'],'/tmp/pg')
        self.assertEqual(sock['PGDATABASE'],'med_sock')
        with self.assertRaises(ValueError):
            module.psql_env({'DATABASE_URL':'http://127.0.0.1/med'},'app','opts')

if __name__=='__main__':unittest.main()
