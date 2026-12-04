import json
from pathlib import Path
import tempfile
import unittest
from qualification_outputs import digest, write_result


class RequiredProofTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.attempt = self.root / 'attempt'; self.attempt.mkdir()
        self.matrix = self.root / 'matrix.json'; self.result = self.root / 'result.json'
        self.gate = 'fabric-open-deadline'
        self.required = ['context.json','command.log','exit-status','source-context-proof.json',
                         'active-mix.lock']
        for name in self.required:
            (self.attempt / name).write_text('0\n' if name == 'exit-status' else '{}\n')
        lock = self.attempt / 'active-mix.lock'
        self.proof = {'schema':'medfabric.focused_source.v1','status':'passed',
                      'inputs':{str(lock):digest(lock)}}
        self.write_inputs()

    def write_inputs(self):
        self.matrix.write_text(json.dumps({'qualification_gates':{'gates':{
            self.gate:{'required_leaf_outputs':self.required}}}}))
        (self.attempt / 'source-context-proof.json').write_text(json.dumps(self.proof))

    def run_leaf(self):
        write_result(self.matrix,self.gate,self.attempt,self.result)

    def test_records_actual_critical_file_bytes(self):
        self.run_leaf()
        value=json.loads(self.result.read_text())
        self.assertEqual(value['outputs'][str(self.attempt/'active-mix.lock')],
                         digest(self.attempt/'active-mix.lock'))
        self.assertEqual(value['status'],'passed')

    def test_missing_critical_file_refuses_pass_despite_logs(self):
        (self.attempt/'active-mix.lock').unlink()
        with self.assertRaises(ValueError):self.run_leaf()
        self.assertFalse(self.result.exists())

    def test_changed_proved_lock_refuses_pass(self):
        (self.attempt/'active-mix.lock').write_text('changed\n')
        with self.assertRaises(ValueError):self.run_leaf()

    def test_link_ancestor_cannot_supply_a_retained_proof(self):
        outside=self.root/'outside';outside.mkdir();(outside/'proof').write_text('outside')
        (self.attempt/'link').symlink_to(outside,target_is_directory=True)
        self.required.append('link/proof');self.write_inputs()
        with self.assertRaises(ValueError):self.run_leaf()

    def test_failed_command_never_publishes_a_result(self):
        (self.attempt/'exit-status').write_text('77\n')
        with self.assertRaises(ValueError):self.run_leaf()


if __name__ == '__main__':unittest.main()
