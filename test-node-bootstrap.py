import contextlib, io, os, pathlib, select, socket, subprocess, sys, tempfile, types, unittest
from unittest.mock import patch
SOURCE = pathlib.Path(__file__).with_name('m-ui-node-bootstrap.sh').read_text()
ENGINE = SOURCE.split("<<'HARDEN_PY'\n", 1)[1].split('\nHARDEN_PY\n', 1)[0]
MODULE = types.ModuleType('repair_under_test')
exec(compile(ENGINE, '<embedded repair>', 'exec'), MODULE.__dict__)
SSHD = '/usr/sbin/sshd'

class RepairTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='zephyr-ssh-test-')
        self.root = pathlib.Path(self.temp.name)
        self.host = self.root / 'host'
        subprocess.run(['ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-f', str(self.host)], check=True)
        self.main = self.root / 'sshd_config'
        self.target = self.root / 'authorized_keys'
        self.target.write_text('')
        self.base = f'HostKey {self.host}\nPidFile {self.root}/pid\nPort 22222\nListenAddress 127.0.0.1\nUsePAM no\n'
        self.reloads = 0
    def tearDown(self):
        self.temp.cleanup()
    def reload(self):
        self.reloads += 1
    def repair(self, callback=None):
        MODULE.repair(SSHD, self.main, 'root', '203.0.113.7', self.target,
                      self.root / ('backup-' + str(self.reloads)), callback or self.reload)
    def config(self, user='root', addr='203.0.113.7'):
        return MODULE.effective(SSHD, self.main, user, addr)
    def test_disabled_global_and_rerun(self):
        self.main.write_text(self.base + 'PubkeyAuthentication no\nPermitRootLogin no\nPasswordAuthentication yes\n')
        before_other = self.config('nobody')
        self.repair()
        after = self.config()
        self.assertEqual(after['pubkeyauthentication'], 'yes')
        self.assertEqual(after['permitrootlogin'], 'without-password')
        self.assertEqual(after['passwordauthentication'], 'no')
        self.assertEqual(after['port'], '22222')
        self.assertEqual(self.config('nobody'), before_other)
        data = self.main.read_bytes()
        self.repair()
        self.assertEqual(self.main.read_bytes(), data)
        self.assertEqual(self.reloads, 2)
    def test_cloud_include_and_first_match(self):
        cloud = self.root / '50-cloud.conf'
        cloud.write_text('PubkeyAuthentication no\nPermitRootLogin yes\nMatch Address 203.0.113.0/24\n    PubkeyAuthentication no\n    AuthenticationMethods password\n')
        self.main.write_text(self.base + f'Include {cloud}\nMatch User nobody\n    PubkeyAuthentication no\n')
        other_before = self.config('nobody')
        self.repair()
        self.assertEqual(self.config()['pubkeyauthentication'], 'yes')
        self.assertEqual(self.config()['permitrootlogin'], 'without-password')
        self.assertEqual(self.config()['authenticationmethods'], 'publickey')
        self.assertEqual(self.config(addr='198.51.100.20')['pubkeyauthentication'], 'yes')
        self.assertEqual(self.config('nobody'), other_before)
        self.assertIn(MODULE.BEGIN, cloud.read_text())
    def test_reload_failure_restores_original(self):
        self.main.write_text(self.base + 'PubkeyAuthentication no\n')
        original = self.main.read_bytes()
        calls = []
        def fail_once():
            calls.append(1)
            if len(calls) == 1:
                raise RuntimeError('simulated reload failure')
        with self.assertRaisesRegex(RuntimeError, 'simulated'):
            self.repair(fail_once)
        self.assertEqual(self.main.read_bytes(), original)
        self.assertEqual(len(calls), 2)
        self.assertTrue((self.root / 'backup-0/restore.sh').exists())
    def test_config_validation_failure_restores_original(self):
        self.main.write_text(self.base + 'PubkeyAuthentication no\n')
        original = self.main.read_bytes()
        old_verify = MODULE.verify
        def fail(*args):
            raise RuntimeError('simulated effective policy failure')
        MODULE.verify = fail
        try:
            with self.assertRaisesRegex(RuntimeError, 'simulated'):
                self.repair()
        finally:
            MODULE.verify = old_verify
        self.assertEqual(self.main.read_bytes(), original)
    def test_restricted_key_algorithm(self):
        self.main.write_text(self.base + 'PubkeyAcceptedAlgorithms rsa-sha2-512\n')
        self.repair()
        self.assertIn('ssh-ed25519', self.config()['pubkeyacceptedalgorithms'].split(','))
    def test_replaces_legacy_owned_match_block(self):
        self.main.write_text(self.base + '''PasswordAuthentication yes
# BEGIN ZEPHYR NODE 004 KEY ACCESS
Match User root
    PubkeyAuthentication yes
    AuthenticationMethods any
    PermitRootLogin yes
# END ZEPHYR NODE 004 KEY ACCESS
Match all
''')
        self.repair()
        self.assertNotIn('AuthenticationMethods any', self.main.read_text())
        self.assertNotIn('# BEGIN ZEPHYR NODE 004 KEY ACCESS', self.main.read_text())
        self.assertEqual(self.config()['authenticationmethods'], 'publickey')
        self.assertEqual(self.config()['passwordauthentication'], 'no')
    def test_real_separate_key_login(self):
        client = self.root / 'client'
        subprocess.run(['ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-f', str(client)], check=True)
        self.target.write_bytes(client.with_suffix('.pub').read_bytes())
        with socket.socket() as sock:
            sock.bind(('127.0.0.1', 0))
            port = sock.getsockname()[1]
        self.main.write_text(self.base.replace('Port 22222', 'Port ' + str(port)).replace('UsePAM no', 'UsePAM yes') +
                             'StrictModes no\nPubkeyAuthentication no\nPermitRootLogin no\n')
        self.repair()
        kind, public, *_ = self.host.with_suffix('.pub').read_text().split()
        known = self.root / 'known_hosts'
        known.write_text(f'[127.0.0.1]:{port} {kind} {public}\n')
        daemon = subprocess.Popen([SSHD, '-D', '-e', '-f', str(self.main)], stderr=subprocess.PIPE, text=True)
        try:
            self.assertTrue(select.select([daemon.stderr], [], [], 5)[0], 'SSH test listener did not start')
            self.assertIn('Server listening', daemon.stderr.readline())
            result = subprocess.run(['ssh', '-F', '/dev/null', '-p', str(port), '-i', str(client),
                '-o', 'IdentitiesOnly=yes', '-o', 'BatchMode=yes', '-o', 'PreferredAuthentications=publickey',
                '-o', 'StrictHostKeyChecking=yes', '-o', 'UserKnownHostsFile=' + str(known),
                '-o', 'ConnectTimeout=5', 'root@127.0.0.1', 'printf KEY_LOGIN_VERIFIED'],
                capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, 'KEY_LOGIN_VERIFIED')
        finally:
            daemon.terminate()
            daemon.wait(timeout=5)
            daemon.stderr.close()

if __name__ == '__main__':
    unittest.main(verbosity=2)
