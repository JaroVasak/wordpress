#!/usr/bin/env python3
"""Exercise the operator script with isolated fake Docker/curl commands."""
import fcntl
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import unittest


MOCK = r'''#!/usr/bin/env python3
import io,json,os,re,sys,tarfile
from pathlib import Path
p=Path(os.environ['MOCK_STATE']);s=json.loads(p.read_text());a=sys.argv[1:]
kind=Path(sys.argv[0]).name
with open(os.environ['MOCK_LOG'],'a') as f:f.write(json.dumps([kind,*a])+'\n')
def save():p.write_text(json.dumps(s))
def done(text='',code=0):
 if text:print(text)
 sys.exit(code)
if kind=='curl':
 if os.environ.get('MOCK_HTTP_FAIL') and s.get('home')=='https://new.example.com' and not s.get('marker'):
  done(code=22)
 if os.environ.get('MOCK_HTTP_FAIL_ONCE') and s.get('home')=='https://new.example.com' and not s.get('marker') and not s.get('failed'):
  s['failed']=True;save();done(code=22)
 if '-D' in a:
  marker=s.get('marker','')
  if os.environ.get('MOCK_PUBLIC_MISMATCH') and '--resolve' not in a:marker='different-origin'
  Path(a[a.index('-D')+1]).write_text('HTTP/2 200\r\nx-domain-switch: '+marker+'\r\n')
 if '-w' in a:sys.stdout.write('200')
 done()
if a[0]=='inspect':done('sha256:fixture-image' if '{{.Image}}' in a else 'true')
if a[:2]==['image','inspect']:done('sha256:different-image' if os.environ.get('MOCK_IMAGE_CHANGE') else 'sha256:fixture-image')
if a[0]=='cp':done()
if a[0]=='compose':
 if 'config' in a and '--format' in a:done(json.dumps({'services':{'nginx':{'image':'nginx:test'}}}))
 if 'up' in a:
  configs=[a[i+1] for i,x in enumerate(a) if x=='-f']
  s['marker']=''
  stage=[x for x in configs if x.endswith('stage.compose.yml')]
  if stage:
   s['marker']=re.search(r'X-Domain-Switch=([^\x27\n]+)',Path(stage[-1]).read_text()).group(1)
  save()
 done()
if a[0]=='exec':
 if 'mariadb' in a:
  if os.environ.get('MOCK_BACKUP_FAIL'):done(code=7)
  done('-- fake database dump')
 if 'tar' in a:
  with tarfile.open(fileobj=sys.stdout.buffer,mode='w:gz') as t:
   data=b'fake content';m=tarfile.TarInfo('index.php');m.size=len(data);t.addfile(m,io.BytesIO(data))
  done()
 if 'php' not in a:done()
 args=a[a.index('--path=/var/www/html')+1:]
 if args[:2]==['option','get']:
  done({'home':s['home'],'siteurl':s.get('siteurl',s['home']),'blog_public':'0'}[args[2]])
 if args[0]=='eval':
  if 'is_multisite' in args[1]:done('yes' if os.environ.get('MOCK_MULTISITE') else 'no')
  if 'defined(' in args[1]:done('yes' if os.environ.get('MOCK_URL_CONSTANTS') else 'no')
  done('sample_db')
 if args[:2]==['db','prefix']:done('wp_example_')
 if args[:2]==['post','list']:done('84')
 if args[:2]==['cache','flush']:done('Success: The cache was flushed.')
 if args[0]=='search-replace':
  if '--dry-run' in args:
   if not args[1].startswith('https://'):done(os.environ.get('MOCK_VARIANTS','0'))
   done('0' if '--format=count' in args and s['home']==args[2] else 'Success: 2 replacements to be made.')
  s['home']=args[2];save()
  if os.environ.get('MOCK_PARTIAL_FAIL'):done('simulated partial replacement',3)
  done('Success: Made 2 replacements.')
done('Unsupported fake command: '+repr(a),99)
'''


class DomainSwitchTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        source = Path(__file__).resolve().parent
        for name in ('change-site-domain.sh', 'site-compose.sh', 'lib/validation.sh'):
            target = self.root / 'scripts' / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source / name, target)
            target.chmod(0o755)
        # Use an isolated deploy lock and a short route wait; the script has no overrides.
        self.deploy_lock = self.root / 'deploy.lock'
        script = self.root / 'scripts/change-site-domain.sh'
        text = script.read_text()
        for old, new in (('DEPLOY_LOCK_FILE=/run/lock/wordpress-deploy.lock',
                          f'DEPLOY_LOCK_FILE={self.deploy_lock}'),
                         ('ROUTE_RETRY_SECONDS=60', 'ROUTE_RETRY_SECONDS=2')):
            self.assertEqual(text.count(old), 1)
            text = text.replace(old, new)
        script.write_text(text)
        self.site = self.root / 'sites' / 'sample-site'
        self.site.mkdir(parents=True)
        self.original_env = (
            'SITE_NAME=sample-site\nDOMAIN=old.example.com\nDB_NAME=sample_db\n'
            'DB_USER=sample_user\nWORDPRESS_TABLE_PREFIX=wp_example_\n'
            f'EXTRA=$(touch {self.root / "should-not-exist"})\n'
        )
        (self.site / '.env').write_text(self.original_env)
        (self.site / 'docker-compose.yml').write_text('services: {}\n')
        self.state = self.root / 'state.json'
        self.state.write_text(json.dumps({'home': 'https://old.example.com'}))
        self.log = self.root / 'calls.jsonl'
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        for name in ('docker', 'curl'):
            p = self.bin / name
            p.write_text(MOCK)
            p.chmod(0o755)
        self.phar = self.root / 'trusted.phar'
        self.phar.write_text('test fixture only')
        self.env = {
            **os.environ, 'PATH': str(self.bin) + os.pathsep + os.environ['PATH'],
            'MOCK_STATE': str(self.state), 'MOCK_LOG': str(self.log),
            'SAMPLE_SITE_DB_PASSWORD': 'test-secret-123456789',
            # A stale export must not override the site's actual route.
            'DOMAIN': 'unrelated.example.com',
        }

    def run_script(self, *options, extra_env=None, target='new.example.com'):
        return subprocess.run(
            ['bash', str(self.root / 'scripts/change-site-domain.sh'),
             'sample-site', target, '--wp-cli', str(self.phar), *options],
            env={**self.env, **(extra_env or {})}, capture_output=True, text=True,
            timeout=15,
        )

    def calls(self):
        return [json.loads(x) for x in self.log.read_text().splitlines()] if self.log.exists() else []

    def writes(self):
        return [x for x in self.calls() if 'search-replace' in x and '--dry-run' not in x]

    def test_default_dry_run_is_non_mutating(self):
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.writes(), [])
        self.assertFalse(any('up' in x for x in self.calls()))
        self.assertEqual((self.site / '.env').read_text(), self.original_env)
        self.assertFalse((self.root / 'should-not-exist').exists())

    def test_apply_backs_up_preserves_identity_and_secret(self):
        r = self.run_script('--apply', '--origin-ip', '192.0.2.10')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('DOMAIN=new.example.com', (self.site / '.env').read_text())
        self.assertIn('SITE_NAME=sample-site', (self.site / '.env').read_text())
        backups = list((self.root / 'backups').glob('domain-switch-*'))
        self.assertEqual(len(backups), 1)
        backup = backups[0]
        self.assertEqual((backup / 'site.env').read_text(), self.original_env)
        self.assertEqual(backup.stat().st_mode & 0o777, 0o700)
        with tarfile.open(backup / 'wordpress-files.tar.gz') as t:
            self.assertEqual(t.getnames(), ['index.php'])
        self.assertIn('--skip-columns=guid', self.writes()[0])
        calls = self.calls()
        dump = next(i for i, x in enumerate(calls) if 'mariadb' in x)
        write = next(i for i, x in enumerate(calls) if 'search-replace' in x and '--dry-run' not in x)
        self.assertLess(dump, write)
        for x in calls:
            self.assertNotIn('down', x)
            self.assertNotIn('test-secret-123456789', x)
            if 'up' in x:
                self.assertEqual(x[-1], 'nginx')
                self.assertIn('--no-deps', x)
                self.assertIn('--pull', x)
        self.assertNotIn('test-secret-123456789', r.stdout + r.stderr)
        self.assertFalse((self.root / 'should-not-exist').exists())

    def test_mismatched_wordpress_address_stops_before_writes(self):
        self.state.write_text(json.dumps({'home': 'https://unexpected.example.com'}))
        r = self.run_script('--apply', '--origin-ip', '192.0.2.10')
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(self.writes(), [])
        self.assertFalse(any('up' in x for x in self.calls()))

    def test_backup_failure_stops_before_routing_or_database_change(self):
        r = self.run_script('--apply', '--origin-ip', '192.0.2.10', extra_env={'MOCK_BACKUP_FAIL': '1'})
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(self.writes(), [])
        self.assertFalse(any('up' in x for x in self.calls()))

    def test_wrong_public_origin_restores_route_without_url_changes(self):
        r = self.run_script('--apply', '--origin-ip', '192.0.2.10', extra_env={'MOCK_PUBLIC_MISMATCH': '1'})
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(self.writes(), [])
        self.assertEqual((self.site / '.env').read_text(), self.original_env)
        self.assertEqual(json.loads(self.state.read_text())['marker'], '')

    def test_partial_replacement_preserves_recovery_evidence(self):
        r = self.run_script('--apply', '--origin-ip', '192.0.2.10', extra_env={'MOCK_PARTIAL_FAIL': '1'})
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('No database restore was attempted automatically', r.stderr)
        backup = next((self.root / 'backups').glob('domain-switch-*'))
        recovery = (backup / 'recovery.txt').read_text()
        self.assertIn('deploy.sh pause', recovery)
        self.assertIn('deploy.sh resume', recovery)
        self.assertTrue((backup / 'database.sql.gz').exists())
        self.assertTrue(json.loads(self.state.read_text())['marker'])

    def test_failed_final_http_check_reports_recovery(self):
        r = self.run_script('--apply', '--origin-ip', '192.0.2.10', extra_env={'MOCK_HTTP_FAIL': '1'})
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('Recovery commands:', r.stderr)
        self.assertIn('URL migration completed', r.stderr)
        self.assertIn('deploy.sh pause', r.stderr)

    def test_brief_route_gap_after_switch_is_retried(self):
        r = self.run_script('--apply', '--origin-ip', '192.0.2.10', extra_env={'MOCK_HTTP_FAIL_ONCE': '1'})
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue(json.loads(self.state.read_text())['failed'])

    def test_deploy_lock_blocks_apply_but_not_dry_run(self):
        with self.deploy_lock.open('w') as f:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertEqual(self.run_script().returncode, 0)
            r = self.run_script('--apply', '--origin-ip', '192.0.2.10')
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('A deployment is running', r.stderr)
        self.assertEqual(self.writes(), [])
        self.assertFalse(any('up' in x for x in self.calls()))

    def test_lock_path_matches_deploy_script(self):
        source = Path(__file__).resolve().parent
        self.assertIn('\nLOCK_FILE=/run/lock/wordpress-deploy.lock\n', (source / 'deploy.sh').read_text())

    def test_compose_override_is_used_for_checks_and_updates(self):
        (self.site / 'compose.override.yml').write_text('services: {}\n')
        r = self.run_script('--apply', '--origin-ip', '192.0.2.10')
        self.assertEqual(r.returncode, 0, r.stderr)
        compose = [x for x in self.calls() if 'compose' in x and ('config' in x or 'up' in x)]
        self.assertTrue(any('config' in x for x in compose))
        for x in compose:
            self.assertTrue(any(y.endswith('compose.override.yml') for y in x), x)
        backup = next((self.root / 'backups').glob('domain-switch-*'))
        self.assertTrue((backup / 'compose.override.yml').exists())

    def test_other_url_spellings_are_reported_not_changed(self):
        r = self.run_script(extra_env={'MOCK_VARIANTS': '7'})
        self.assertEqual(r.returncode, 0, r.stderr)
        for label in ('http:// links: 7', 'protocol-relative // links: 7', 'JSON-escaped links: 7'):
            self.assertIn(label, r.stdout)
        searches = [x[x.index('search-replace') + 1] for x in self.calls() if 'search-replace' in x]
        self.assertIn('(?<!:)//old\\.example\\.com', searches)
        self.assertIn(':\\/\\/old.example.com', searches)
        self.assertEqual(self.writes(), [])

    def test_rejects_invalid_target_before_docker(self):
        r = self.run_script(target='https://new.example.com/path')
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(self.calls(), [])

    def test_apply_requires_origin_and_secret(self):
        self.assertNotEqual(self.run_script('--apply').returncode, 0)
        self.assertNotEqual(self.run_script('--apply', '--origin-ip', '192.0.2.10',
                                           extra_env={'SAMPLE_SITE_DB_PASSWORD': ''}).returncode, 0)
        self.assertEqual(self.writes(), [])

    def test_multisite_and_hardcoded_urls_are_rejected(self):
        for flag in ('MOCK_MULTISITE', 'MOCK_URL_CONSTANTS'):
            r = self.run_script(extra_env={flag: '1'})
            self.assertNotEqual(r.returncode, 0)
        self.assertEqual(self.writes(), [])

    def test_concurrent_switch_is_rejected(self):
        backup = self.root / 'backups'
        backup.mkdir()
        with (backup / '.domain-switch-sample-site.lock').open('w') as f:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
            r = self.run_script()
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('Another domain switch', r.stderr)
        self.assertEqual(self.writes(), [])

    def test_cached_image_update_is_not_applied_accidentally(self):
        r = self.run_script('--apply', '--origin-ip', '192.0.2.10', extra_env={'MOCK_IMAGE_CHANGE': '1'})
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('change the Nginx image', r.stderr)
        self.assertEqual(self.writes(), [])
        self.assertFalse(any('up' in x for x in self.calls()))


if __name__ == '__main__':
    unittest.main(verbosity=2)
