"""Offline migration tests. No Docker daemon, packages or sudo required."""
import contextlib
import io
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

SOURCE = Path(__file__).with_name('dante-migrate.sh').read_text().split("<<'PY'\n", 1)[1].rsplit('\nPY', 1)[0]


class Migration(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name) / 'backup'
        self.calls = []
        self.m = {'__name__': 'migration'}
        exec(compile(SOURCE, 'dante-migrate.sh', 'exec'), self.m)
        self.m.update(ROOT=self.root, run=self.record, get=self.get, prepare=Mock(),
                      wait_engine=Mock(), verify=Mock())
        self.names = [n for group in self.m['PROJECTS'].values() for n in group]
        self.net = dict(Name='proxy', Driver='bridge', Ingress=False, EnableIPv6=False,
                        IPAM=dict(Driver='default', Config=[dict(Subnet='172.20.0.0/16',
                                                               Gateway='172.20.0.1')]),
                        Options={'com.docker.network.bridge.enable_icc': 'true'},
                        Internal=False, Attachable=True)
        self.items = {n: dict(Id=n, Name=n, Config={}, HostConfig={}, Image='sha256:'+n) for n in self.names}
        self.fail = None

    def record(self, *args, **kwargs):
        self.calls.append(args)
        if self.fail and self.fail in args:
            raise RuntimeError(self.fail)

    def get(self, *args):
        if 'inspect' in args and args[-1] in self.items:
            return json.dumps([self.items[args[-1]]])
        if 'ps' in args and ('-q' not in args or '--no-trunc' in args) and '-aq' not in args:
            return '\n'.join(self.names)
        if 'list' in args:
            return 'docker disabled'
        if 'LoadState' in args:
            return 'loaded'
        if 'ActiveState' in args:
            return 'inactive'
        if 'info' in args:
            return self.m['NEW']
        return ''

    def migrate(self):
        configs = {p: {'environment': {'PASSWORD': 'abc$$test'}} for p in self.m['PROJECTS']}
        with patch.object(Path, 'exists', return_value=False), contextlib.redirect_stdout(io.StringIO()):
            self.m['migrate']('noble', (self.items, configs, [], self.net, {'Source':'/configdb'}))

    def rollback(self):
        with patch('subprocess.run', return_value=Mock(returncode=0)), contextlib.redirect_stdout(io.StringIO()):
            self.m['rollback']()

    def phase(self):
        return json.loads((self.root/'state.json').read_text())['phase']

    def test_cutover(self):
        self.migrate()
        self.assertEqual(self.phase(), 'active')
        self.assertIn('abc$$test', (self.root/'grafana.json').read_text())
        self.assertEqual(self.root.stat().st_mode & 0o777, 0o700)
        calls = self.calls
        idx = lambda x: next(i for i,a in enumerate(calls) if x in a)
        self.assertLess(idx('save'), idx('stop'))
        self.assertLess(idx('-cpf'), idx('disable'))
        self.assertLess(idx('disable'), idx('install'))
        self.assertLess(idx('load'), idx('up'))
        self.assertLess(idx('-xpf'), idx('up'))
        self.assertIn('172.20.0.0/16',calls[idx('--subnet')])
        ups = [a for a in calls if 'up' in a]
        self.assertEqual(len(ups), 9)
        self.assertTrue(all('--pull' in a and 'never' in a for a in ups))
        self.assertIn('doco-cd',ups[-1])
        self.rollback()
        self.assertEqual(self.phase(), 'rolled-back')
        self.assertLess(idx('docker.socket'),calls.index(('snap','enable','docker')))

    def test_cold_backup_failure(self):
        self.fail = '-cpf'
        with self.assertRaises(RuntimeError):
            self.migrate()
        self.assertEqual(self.phase(),'stopping')
        self.assertNotIn(('snap','disable','docker'),self.calls)
        self.rollback()
        self.assertEqual(self.phase(),'rolled-back')
        self.assertFalse(any('systemctl' in c for c in self.calls))

    def test_failed_compose(self):
        self.fail = 'up'
        with self.assertRaises(RuntimeError):
            self.migrate()
        self.assertEqual(self.phase(),'installing')
        self.rollback()
        self.assertEqual(self.phase(),'rolled-back')

    def test_environment_drift(self):
        c = self.items['traefik']
        with self.assertRaisesRegex(SystemExit,'Environment drift'):
            self.m['validate_created'](c,dict(c,Config={'Env':['SECRET=changed']}))

    def test_reject_unsupported_network(self):
        with self.assertRaises(SystemExit):
            self.m['proxy_args'](dict(self.net, Driver='overlay'))

    def test_verify_rejects_image_drift(self):
        m = {'__name__':'migration'}
        exec(SOURCE, m)
        m['get'] = lambda *args: '[{"Image":"different"}]'
        with self.assertRaisesRegex(SystemExit, 'Image changed'):
            m['verify'](['docker'], {'images':{'traefik':'old'}})


if __name__ == '__main__':
    unittest.main()
