"""deploy_gcp_carla_server.sh checks using a fake gcloud."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / 'scripts' / 'deploy_gcp_carla_server.sh'

FAKE_GCLOUD = r'''
import json
import os
import sys
args = sys.argv[1:]
with open(os.environ['MOCK_EVENTS'], 'a') as stream:
    stream.write(json.dumps(args) + '\n')
if ' '.join(args[:3]) in os.environ.get('MOCK_FAIL_CMDS', '').split(','):
    sys.exit(1)
if args[:2] == ['config', 'get-value']:
    print(os.environ.get('MOCK_' + args[2].upper(), ''))
elif args[:2] == ['services', 'list']:
    print('compute.googleapis.com\niap.googleapis.com')
elif args[:3] == ['compute', 'instances', 'list']:
    print(os.environ.get('MOCK_EXISTING_ZONE', ''))
elif args[:3] == ['compute', 'images', 'describe-from-family']:
    image = os.environ.get('MOCK_IMAGE', 'ub-carla-server-v1')
    if not image:
        sys.exit(1)
    print(image)
elif args[:3] == ['compute', 'firewall-rules', 'list']:
    print(os.environ.get('MOCK_FIREWALL', 'allow-iap-ssh'))
elif args[:3] == ['compute', 'accelerator-types', 'list']:
    print(os.environ.get('MOCK_ACCEL_ZONES', 'us-central1-a\nus-east4-c\nasia-east1-a').replace(',', '\n'))
elif args[:3] == ['compute', 'instances', 'create']:
    zone = next(a.split('=', 1)[1] for a in args if a.startswith('--zone='))
    failures = json.loads(os.environ.get('MOCK_CREATE_FAILURES', '{}'))
    if zone in failures:
        sys.stderr.write(failures[zone] + '\n')
        sys.exit(1)
elif args[:3] == ['compute', 'routers', 'describe']:
    sys.exit(0 if os.environ.get('MOCK_ROUTER_EXISTS') else 1)
elif args[:4] == ['compute', 'routers', 'nats', 'describe']:
    sys.exit(0 if os.environ.get('MOCK_NAT_EXISTS') else 1)
'''

READ_ONLY = ('list', 'describe', 'describe-from-family', 'get-value')
EXHAUSTED = "ERROR: code: ZONE_RESOURCE_POOL_EXHAUSTED\nmessage: does not have enough resources"


class DeployGcpCarlaServerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        root = Path(self.temp.name)
        (root / 'bin').mkdir()
        gcloud = root / 'bin' / 'gcloud'
        gcloud.write_text(f'#!{sys.executable}\n' + FAKE_GCLOUD)
        gcloud.chmod(0o755)
        self.events = root / 'events.jsonl'
        self.env = {key: value for key, value in os.environ.items()
                    if not key.startswith(('UB_', 'MOCK_'))}
        self.env.update(PATH=f'{root / "bin"}:{os.environ["PATH"]}',
                        MOCK_EVENTS=str(self.events),
                        MOCK_PROJECT='my-proj', MOCK_ACCOUNT='me@example.com')

    def deploy(self, *args, **env):
        self.events.unlink(missing_ok=True)
        result = subprocess.run(['bash', str(SCRIPT), *args], env={**self.env, **env},
                                capture_output=True, text=True, timeout=30)
        calls = ([json.loads(line) for line in self.events.read_text().splitlines()]
                 if self.events.exists() else [])
        return result, calls

    @staticmethod
    def creates(calls):
        return [c for c in calls if c[:3] == ['compute', 'instances', 'create']]

    def test_help(self):
        result, calls = self.deploy('--help')
        self.assertEqual(result.returncode, 0)
        self.assertIn('--gpu l4|t4', result.stdout)
        self.assertEqual(calls, [])

    def test_invalid_gpu_and_disk_size(self):
        result, _ = self.deploy('--gpu', 'a100')
        self.assertEqual(result.returncode, 2)
        self.assertIn('l4 or t4', result.stderr)
        result, _ = self.deploy('--disk-size', '200GB')
        self.assertEqual(result.returncode, 2)

    def test_dry_run_changes_nothing(self):
        result, calls = self.deploy('--dry-run', MOCK_FIREWALL='')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.creates(calls), [])
        self.assertFalse(any(c[:3] == ['compute', 'firewall-rules', 'create'] for c in calls))
        self.assertIn('[dry-run] gcloud compute instances create carla --zone=us-central1-a', result.stdout)
        self.assertIn('--image=ub-carla-server-v1', result.stdout)
        self.assertIn('[dry-run] gcloud compute firewall-rules create allow-iap-ssh', result.stdout)
        self.assertIn('UB_IAP_PROJECT=my-proj UB_IAP_ZONE=us-central1-a', result.stdout)
        self.assertIn('[dry-run] gcloud compute routers nats create', result.stdout)
        for call in calls:
            verbs = [a for a in call if not a.startswith('-')]
            self.assertTrue(any(v in READ_ONLY for v in verbs), call)
            self.assertFalse({'create', 'enable', 'delete'} & set(verbs), call)

    def test_skips_exhausted_zone_and_creates_nat_in_that_region(self):
        result, calls = self.deploy(
            '--gpu', 't4', MOCK_CREATE_FAILURES=json.dumps({'us-central1-a': EXHAUSTED}))
        self.assertEqual(result.returncode, 0, result.stderr)
        creates = self.creates(calls)
        self.assertEqual([c[4] for c in creates], ['--zone=us-central1-a', '--zone=us-east4-c'])
        self.assertIn('--accelerator=type=nvidia-tesla-t4,count=1', creates[-1])
        self.assertIn('--machine-type=n1-standard-8', creates[-1])
        self.assertNotIn('asia-east1-a', result.stdout)
        self.assertIn(['compute', 'routers', 'create', 'nat-router', '--project=my-proj',
                       '--network=default', '--region=us-east4'], calls)
        self.assertIn('no capacity', result.stdout)
        self.assertIn('UB_IAP_ZONE=us-east4-c', result.stdout)

    def test_existing_router_and_nat_are_reused(self):
        result, calls = self.deploy(MOCK_ROUTER_EXISTS='1', MOCK_NAT_EXISTS='1')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(any(c[:3] == ['compute', 'routers', 'create'] for c in calls))
        self.assertFalse(any(c[:4] == ['compute', 'routers', 'nats', 'create'] for c in calls))

    def test_existing_router_without_nat_gets_nat(self):
        result, calls = self.deploy(MOCK_ROUTER_EXISTS='1')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(any(c[:3] == ['compute', 'routers', 'create'] for c in calls))
        nat = next(c for c in calls if c[:4] == ['compute', 'routers', 'nats', 'create'])
        self.assertIn('--router=nat-router', nat)
        self.assertIn('--region=us-central1', nat)

    def test_nat_failure_only_warns(self):
        result, _ = self.deploy(MOCK_FAIL_CMDS='compute routers create,compute routers nats')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('Warning: could not create router', result.stderr)
        self.assertIn('Warning: could not create Cloud NAT', result.stderr)
        self.assertIn('VM carla is ready in us-central1-a', result.stdout)

    def test_vm_is_private_with_os_login(self):
        result, calls = self.deploy()
        self.assertEqual(result.returncode, 0, result.stderr)
        create = self.creates(calls)[0]
        for flag in ('--no-address', '--no-service-account', '--no-scopes',
                     '--metadata=enable-oslogin=TRUE', '--maintenance-policy=TERMINATE',
                     '--accelerator=type=nvidia-l4,count=1', '--machine-type=g2-standard-8'):
            self.assertIn(flag, create)

    def test_missing_firewall_rule_is_created_for_iap(self):
        result, calls = self.deploy(MOCK_FIREWALL='')
        self.assertEqual(result.returncode, 0, result.stderr)
        rule = next(c for c in calls if c[:3] == ['compute', 'firewall-rules', 'create'])
        self.assertEqual(rule[3], 'allow-iap-ssh')
        self.assertIn('--rules=tcp:22', rule)
        self.assertIn('--source-ranges=35.235.240.0/20', rule)

    def test_permission_error_stops_after_first_zone(self):
        denied = "ERROR: Required 'compute.instances.create' permission for 'projects/my-proj/zones/us-central1-a/instances/carla'"
        result, calls = self.deploy(MOCK_CREATE_FAILURES=json.dumps({'us-central1-a': denied}))
        self.assertEqual(result.returncode, 1)
        self.assertEqual(len(self.creates(calls)), 1)
        self.assertIn('roles/compute.instanceAdmin.v1', result.stderr)

    def test_regional_quota_moves_to_next_zone(self):
        quota = "ERROR: Quota 'NVIDIA_L4_GPUS' exceeded. Limit: 0.0 in region us-central1."
        result, calls = self.deploy(MOCK_CREATE_FAILURES=json.dumps({'us-central1-a': quota}))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.creates(calls)), 2)
        self.assertIn('quota NVIDIA_L4_GPUS', result.stdout)
        self.assertIn('UB_IAP_ZONE=us-east4-c', result.stdout)

    def test_environment_variables_configure_deploy(self):
        result, calls = self.deploy(UB_GCP_PROJECT='env-proj', UB_GCP_INSTANCE='sim1', UB_GCP_GPU='t4',
                                    UB_GCP_ZONES='us-west1-b', UB_GCP_DISK_SIZE='250')
        self.assertEqual(result.returncode, 0, result.stderr)
        create = self.creates(calls)[0]
        self.assertEqual(create[3:5], ['sim1', '--zone=us-west1-b'])
        for flag in ('--project=env-proj', '--boot-disk-size=250GB',
                     '--accelerator=type=nvidia-tesla-t4,count=1'):
            self.assertIn(flag, create)

    def test_missing_project_or_login(self):
        result, calls = self.deploy(MOCK_PROJECT='')
        self.assertEqual(result.returncode, 1)
        self.assertIn('no project set', result.stderr)
        self.assertEqual(self.creates(calls), [])
        result, calls = self.deploy(MOCK_ACCOUNT='')
        self.assertEqual(result.returncode, 1)
        self.assertIn('gcloud auth login', result.stderr)

    def test_empty_zone_prefix_tries_every_region(self):
        result, _ = self.deploy('--dry-run', '--zone-prefix', '')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('Zones:    asia-east1-a us-central1-a us-east4-c', result.stdout)
        result, _ = self.deploy('--dry-run', UB_GCP_ZONE_PREFIX='')
        self.assertIn('asia-east1-a', result.stdout)

    def test_lookups_use_exact_names_and_quiet_empty_vm_list(self):
        _, calls = self.deploy('--dry-run', '--gpu', 't4')
        accel = next(c for c in calls if c[:3] == ['compute', 'accelerator-types', 'list'])
        self.assertIn('--filter=name~^nvidia-tesla-t4$', accel)
        vms = next(c for c in calls if c[:3] == ['compute', 'instances', 'list'])
        self.assertIn('--filter=name~^carla$', vms)
        self.assertIn('--verbosity=error', vms)

    def test_invalid_name_is_rejected_before_gcloud(self):
        result, calls = self.deploy('--name', 'Carla_1')
        self.assertEqual(result.returncode, 2)
        self.assertIn('--name must be a valid resource name', result.stderr)
        self.assertEqual(calls, [])

    def test_global_gpu_quota_stops_early(self):
        quota = 'ERROR: Quota GPUS_ALL_REGIONS exceeded. Limit: 0.0 globally.'
        result, calls = self.deploy(MOCK_CREATE_FAILURES=json.dumps({'us-central1-a': quota}))
        self.assertEqual(result.returncode, 1)
        self.assertEqual(len(self.creates(calls)), 1)
        self.assertIn('GPUS_ALL_REGIONS', result.stderr)

    def test_all_zones_unavailable(self):
        failures = {'us-central1-a': EXHAUSTED,
                    'us-east4-c': "ERROR: Quota 'NVIDIA_L4_GPUS' exceeded. Limit: 0.0 in region us-east4."}
        result, _ = self.deploy(MOCK_CREATE_FAILURES=json.dumps(failures))
        self.assertEqual(result.returncode, 1)
        self.assertIn('us-east4-c: NVIDIA_L4_GPUS', result.stderr)
        self.assertIn('--gpu t4', result.stderr)

    def test_existing_vm_is_not_replaced(self):
        result, calls = self.deploy(MOCK_EXISTING_ZONE='us-east4-c')
        self.assertEqual(result.returncode, 1)
        self.assertIn('already exists in us-east4-c', result.stderr)
        self.assertEqual(self.creates(calls), [])

    def test_missing_image_explains_image_user_role(self):
        result, calls = self.deploy('--image-project', 'lab-proj', MOCK_IMAGE='')
        self.assertEqual(result.returncode, 1)
        self.assertIn("project 'lab-proj'", result.stderr)
        self.assertIn('roles/compute.imageUser', result.stderr)
        self.assertEqual(self.creates(calls), [])

    def test_explicit_zones_and_image_project(self):
        result, calls = self.deploy('--zones', 'us-west1-b', '--image-project', 'lab-proj',
                                    '--name', 'carla2')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(any(c[:3] == ['compute', 'accelerator-types', 'list'] for c in calls))
        create = self.creates(calls)[0]
        self.assertEqual(create[3:5], ['carla2', '--zone=us-west1-b'])
        self.assertIn('--image-project=lab-proj', create)
        self.assertIn('--project=my-proj', create)


if __name__ == '__main__':
    unittest.main()
