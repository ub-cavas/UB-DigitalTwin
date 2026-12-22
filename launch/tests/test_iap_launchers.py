"""Launcher lifecycle checks using fake gcloud, SSH, Docker and Unity processes."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
MOCK_COMMAND = r'''
import json
import os
from pathlib import Path
import signal
import sys
name = Path(sys.argv[0]).name
with open(os.environ['MOCK_EVENTS'], 'a') as stream:
    stream.write(json.dumps({'name': name, 'args': sys.argv[1:]}) + '\n')
if name == 'docker' and sys.argv[1] == 'ps':
    probe_marker = Path(os.environ['MOCK_EVENTS']).with_suffix('.player-probed')
    if os.environ.get('MOCK_START_PLAYER') and not probe_marker.exists():
        probe_marker.touch()
    else:
        print('ub-mr-container')
if name == 'docker' and sys.argv[1] == 'wait' and os.environ.get('MOCK_INTERRUPT'):
    os.kill(os.getppid(), signal.SIGINT)
    sys.exit(130)
if name in ('launch_autoware_carla.sh', 'Unity') and os.environ.get('MOCK_INTERRUPT'):
    os.kill(os.getppid(), signal.SIGINT)
    sys.exit(130)
if name == 'ssh' and '-O' in sys.argv and sys.argv[sys.argv.index('-O') + 1] == 'exit':
    sys.exit(0)
sys.exit(int(os.environ.get('MOCK_STATUS_' + name, '0')))
'''


class IapLauncherTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.events = self.root / 'events.jsonl'
        for directory in ('launch/lib', 'UB-MR/Builds/test', 'CARLA', 'bin',
                          'UB-MR/Scripts', 'UB-MR/ProjectSettings'):
            (self.root / directory).mkdir(parents=True)
        for path in ('launch/launch_ub_mr.sh', 'launch/launch_ub_mr_dev.sh', 'launch/lib/iap_tunnel.sh'):
            shutil.copyfile(ROOT / path, self.root / path)
        for path in ('bin/gcloud', 'bin/ssh', 'bin/docker', 'bin/Unity',
                     'launch/launch_autoware_carla.sh', 'CARLA/start_autoware_carla.sh',
                     'UB-MR/run_ub_mr.sh'):
            file = self.root / path
            file.write_text(f'#!{sys.executable}\n' + MOCK_COMMAND)
            file.chmod(0o755)
        (self.root / 'UB-MR/Builds/test/UB-MR.x86_64').touch()
        (self.root / 'UB-MR/ProjectSettings/ProjectVersion.txt').write_text('m_EditorVersion: test\n')
        (self.root / 'UB-MR/Scripts/host_ros2_env.bash').write_text('# Mock ROS environment\n')
        self.env = {key: value for key, value in os.environ.items()
                    if not key.startswith(('UB_', 'MOCK_', 'UNITY_', 'AUTOWARE_'))}
        self.env.update(
            PATH=f'{self.root / "bin"}:{os.environ["PATH"]}',
            MOCK_EVENTS=str(self.events), UB_MR_BUILD_FOLDER='test',
            UNITY_EDITOR=str(self.root / 'bin/Unity'),
        )

    def launch(self, *args, editor=False, **env):
        self.events.unlink(missing_ok=True)
        self.events.with_suffix('.player-probed').unlink(missing_ok=True)
        script = 'launch_ub_mr_dev.sh' if editor else 'launch_ub_mr.sh'
        result = subprocess.run(
            ['bash', str(self.root / 'launch' / script), *args],
            env={**self.env, **env}, capture_output=True, text=True,
            timeout=10, start_new_session=True,
        )
        events = [json.loads(line) for line in self.events.read_text().splitlines()] if self.events.exists() else []
        return result, events

    def assert_closed(self, events):
        close = events[-1]
        self.assertEqual(close['name'], 'ssh')
        self.assertEqual(close['args'][2:4], ['-O', 'exit'])
        self.assertFalse(Path(close['args'][1]).parent.exists())

    def test_player_tunnels_only_redis_and_cleans_up(self):
        result, events = self.launch('--iap')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(events[0]['name'], 'gcloud')
        arguments = events[0]['args']
        self.assertEqual(arguments.count('-L'), 1)
        self.assertIn('127.0.0.1:16390:127.0.0.1:6390', arguments)
        self.assertIn('127.0.0.1:16390', result.stdout)
        self.assertEqual([event['args'] for event in events if event['name'] == 'docker'], [
            ['ps', '--format', '{{.Names}}'],
            ['wait', 'ub-mr-container'],
        ])
        self.assertFalse(any(event['name'] == 'launch_autoware_carla.sh' for event in events))
        self.assert_closed(events)

    def test_player_launches_with_no_local_stack_files(self):
        (self.root / 'launch/launch_autoware_carla.sh').unlink()
        shutil.rmtree(self.root / 'CARLA')
        result, events = self.launch('--iap', '--dry-run')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(events, [])
        self.assertIn('Redis: 127.0.0.1:16390', result.stdout)
        self.assertNotIn('launch_autoware_carla.sh', result.stdout)

        result, events = self.launch('--iap', MOCK_START_PLAYER='1', **{'MOCK_STATUS_run_ub_mr.sh': '42'})
        self.assertEqual(result.returncode, 42, result.stdout + result.stderr)
        player = next(event for event in events if event['name'] == 'run_ub_mr.sh')
        self.assertEqual(player['args'], ['test', '/app/ub-mr.sh'])
        self.assertNotIn('Starting UB-MR CARLA localization bridge', result.stdout)
        self.assert_closed(events)

    def test_player_interrupt_cleans_up_tunnel_and_leaves_reused_container(self):
        result, events = self.launch('--iap', MOCK_INTERRUPT='1')
        self.assertEqual(result.returncode, 130, result.stderr)
        self.assertFalse(any(event['name'] == 'docker' and event['args'][0] == 'rm' for event in events))
        self.assert_closed(events)

    def test_explicit_local_stack_keeps_localization_and_autoware(self):
        result, events = self.launch('--iap', '--local-stack')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('Starting UB-MR CARLA localization bridge.', result.stdout)
        self.assertTrue(any(event['name'] == 'launch_autoware_carla.sh' for event in events))
        self.assert_closed(events)

    def test_player_tunnel_overrides(self):
        result, events = self.launch(
            '--iap', UB_IAP_LOCAL_REDIS_PORT='16391', UB_IAP_REDIS_HOST='10.128.0.2',
            UB_IAP_REDIS_PORT='6380', UB_IAP_INSTANCE='other', UB_IAP_PROJECT='project',
            UB_IAP_ZONE='zone',
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        for arg in ('other', '--project=project', '--zone=zone', '127.0.0.1:16391:10.128.0.2:6380'):
            self.assertIn(arg, events[0]['args'])
        self.assert_closed(events)

    def test_dry_run_and_normal_launch_never_open_tunnel(self):
        for args in (('--iap', '--dry-run'), (), ('--help',)):
            with self.subTest(args=args):
                result, events = self.launch(*args)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertFalse(any(event['name'] in ('gcloud', 'ssh') for event in events))
                if '--dry-run' in args:
                    self.assertIn('Redis: 127.0.0.1:16390', result.stdout)
                    self.assertEqual(events, [])
                if not args:
                    self.assertTrue(any(event['name'] == 'launch_autoware_carla.sh' for event in events))

    def test_tunnel_failure_prevents_start_and_preserves_exit_code(self):
        result, events = self.launch('--iap', MOCK_STATUS_gcloud='17')
        self.assertEqual(result.returncode, 17, result.stderr)
        self.assertFalse(any(event['name'] in ('docker', 'launch_autoware_carla.sh') for event in events))
        self.assert_closed(events)

    def test_autoware_failure_and_interrupt_both_close_tunnel(self):
        for env, code in [({'MOCK_STATUS_launch_autoware_carla.sh': '42'}, 42),
                          ({'MOCK_INTERRUPT': '1'}, 130)]:
            with self.subTest(env=env):
                result, events = self.launch('--iap', '--local-stack', **env)
                self.assertEqual(result.returncode, code, result.stderr)
                self.assert_closed(events)

    @unittest.skipUnless(Path('/opt/ros/humble/setup.bash').is_file(), 'Editor launcher requires ROS Humble')
    def test_editor_tunnel_lifecycle_and_unity_arguments(self):
        for args, env, code in [
            (('--iap', '--', '-batchmode'), {}, 0),
            (('--iap',), {'MOCK_INTERRUPT': '1'}, 130),
            (('--iap',), {'MOCK_STATUS_Unity': '42'}, 42),
        ]:
            with self.subTest(args=args, env=env):
                result, events = self.launch(*args, editor=True, **env)
                self.assertEqual(result.returncode, code, result.stderr)
                self.assertEqual(events[0]['name'], 'gcloud')
                unity = next(event for event in events if event['name'] == 'Unity')
                self.assertEqual(unity['args'][:2], ['-projectPath', str(self.root / 'UB-MR')])
                self.assertNotIn('--iap', unity['args'])
                self.assertEqual(unity['args'][2:4], ['-logFile', str(self.root / 'Client-Logs/ub-mr/unity-editor.log')])
                self.assertEqual(unity['args'][4:], ['-batchmode'] if '--' in args else [])
                self.assert_closed(events)
        result, events = self.launch('--iap', '--dry-run', editor=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(events, [])
        self.assertIn('Redis: 127.0.0.1:16390', result.stdout)


if __name__ == '__main__':
    unittest.main()
