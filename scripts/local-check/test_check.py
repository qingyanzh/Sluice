"""Network-free regressions for the offline check runner."""
import importlib.util
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import MagicMock, patch


class CheckTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.work = Path(self.directory.name)
        environment = {
            'SLUICE_LOCAL_CHECK_ROOT': str(self.work),
            'SLUICE_LOCAL_CHECK_FIXTURES': str(self.work),
            'SLUICE_LOCAL_CHECK_BINARY': '/unused/sluice',
            'CHECK_WORK': str(self.work),
        }
        with patch.dict(os.environ, environment):
            spec = importlib.util.spec_from_file_location('local_check', Path(__file__).with_name('check.py'))
            self.check = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(self.check)

    def test_every_mutation_sends_the_spawned_cores_bearer_token(self):
        for method, endpoint in [('POST', '/v1/reload'), ('PUT', '/v1/policies/P?select=REJECT'), ('DELETE', '/v1/connections')]:
            with self.subTest(method=method), patch.object(self.check.http.client, 'HTTPConnection') as factory:
                connection = factory.return_value
                connection.getresponse.return_value.status = 200
                connection.getresponse.return_value.read.return_value = b'{}'
                self.check.api_call(1234, method, endpoint, 'private-token')
                connection.request.assert_called_once_with(method, endpoint, headers={'Authorization': 'Bearer private-token'})
                connection.close.assert_called_once()

    def test_explicit_unauthenticated_negative_case_has_no_authorization(self):
        with patch.object(self.check.http.client, 'HTTPConnection') as factory:
            response = factory.return_value.getresponse.return_value
            response.status = 401
            response.read.return_value = b'{"error":"unauthorized"}'
            self.check.api_call(1234, 'POST', '/v1/dns/flush', expected=401)
            factory.return_value.request.assert_called_once_with('POST', '/v1/dns/flush', headers={})

    def test_spawn_overrides_inherited_token_directory_and_leaves_other_tokens_untouched(self):
        unrelated = self.work / 'unrelated'
        unrelated.mkdir()
        other_token = unrelated / 'api-token-9999'
        other_token.write_text('keep-me')
        with patch.dict(os.environ, {'SLUICE_API_TOKEN_DIR': str(unrelated)}), \
                patch.object(self.check, 'cli', side_effect=['', '{"nodes": [1, 2]}']), \
                patch.object(self.check.socket, 'socket') as socket, \
                patch.object(self.check.signal, 'signal'), \
                patch.object(self.check.subprocess, 'Popen') as spawn:
            socket.return_value.getsockname.return_value = ('127.0.0.1', 1234)
            spawn.return_value.poll.return_value = 1  # Stop before any live HTTP calls.
            with self.assertRaises(AssertionError), patch('sys.stdout', new=io.StringIO()):
                self.check.smoke()
            environment = spawn.call_args.kwargs['env']
            directory = Path(environment['SLUICE_API_TOKEN_DIR'])
            self.assertNotEqual(directory, unrelated)
            self.assertEqual(directory.parent, self.work)
            self.assertTrue(directory.is_dir())
            (directory / 'api-token-1234').write_text('isolated')
            self.assertEqual(other_token.read_text(), 'keep-me')
            self.assertEqual(list(unrelated.iterdir()), [other_token])
        self.assertNotEqual(self.check.smoke_environment()['SLUICE_API_TOKEN_DIR'], str(directory))

    def generate_files(self, names):
        directory = self.work / 'generated'
        directory.mkdir(exist_ok=True)
        for name in names:
            (directory / (name + '.conf')).write_text('[Rule]\nFINAL,REJECT\n')
        return directory

    def test_all_eight_generated_configs_are_validated(self):
        names = {'starter', 'select', 'url-test', 'fallback', 'load-balance', 'smart', 'subnet', 'relay'}
        directory = self.generate_files(names)
        with patch.dict(os.environ, {'SLUICE_GENERATED_CONFIG_DIR': str(directory)}), patch.object(self.check, 'cli') as cli:
            self.check.generated()
            self.assertEqual({call.args[1].stem for call in cli.call_args_list}, names)
            self.assertTrue(all(call.args[0] == 'check' for call in cli.call_args_list))
            self.assertEqual(cli.call_count, 8)

    def test_missing_generated_config_is_rejected(self):
        directory = self.generate_files({'starter', 'select', 'url-test', 'fallback', 'load-balance', 'smart', 'subnet'})
        with patch.dict(os.environ, {'SLUICE_GENERATED_CONFIG_DIR': str(directory)}), patch.object(self.check, 'cli') as cli:
            with self.assertRaises(AssertionError):
                self.check.generated()
            cli.assert_not_called()


if __name__ == '__main__':
    unittest.main()
