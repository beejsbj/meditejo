"""Offline tests for GitHub APK run reuse and recovery."""
from datetime import datetime, timedelta, timezone
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

import github_run


SHA = 'a' * 40


class RunRecovery(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.dest = Path(temp.name)
        self.run_info = dict(
            id=12, head_sha=SHA, event='workflow_dispatch', display_title='APK dev release test',
            path=github_run.WORKFLOW, status='completed', conclusion='failure',
            created_at=datetime.now(timezone.utc).isoformat(), html_url='https://example.org/12',
            run_attempt=1,
        )
        self.artifact = dict(name=f'meditejo-dev-release-{SHA[:8]}', expired=False)
        self.commands = []

    def command(self, *args, capture=True):
        self.commands.append(args)
        if args[:2] == ('git', 'rev-parse'):
            return SHA
        if args[:3] == ('gh', 'run', 'download'):
            data = b'offline test'
            (self.dest / 'unsigned.apk').write_bytes(data)
            (self.dest / 'build.json').write_text(json.dumps(dict(
                flavor='dev', mode='release', sha=SHA, bytes=len(data),
                sha256=hashlib.sha256(data).hexdigest(),
            )))

    def execute(self, *responses):
        with mock.patch.object(sys, 'argv', ['github_run.py', SHA, 'dev', 'release', str(self.dest)]), \
                mock.patch.object(github_run, 'command', side_effect=self.command), \
                mock.patch.object(github_run, 'api', side_effect=responses):
            github_run.main()
        return json.loads((self.dest / 'result.json').read_text())

    def actions(self):
        return [cmd[2:4] for cmd in self.commands if cmd[:2] == ('gh', 'run')]

    def test_failed_match_reruns_once_before_download(self):
        other = dict(self.run_info, id=13, display_title='APK prod release other')
        result = self.execute({'workflow_runs': [other, self.run_info]}, self.run_info,
                              dict(self.run_info, run_attempt=2, conclusion='success'))
        self.assertEqual(self.actions(), [('rerun', '12'), ('watch', '12'), ('download', '12')])
        self.assertEqual(result['run_id'], '12')

    def test_cancelled_old_run_replaced(self):
        old = dict(self.run_info, conclusion='cancelled',
                   created_at=(datetime.now(timezone.utc) - timedelta(days=31)).isoformat())
        new = dict(self.run_info, id=14, status='queued', conclusion=None)
        self.execute({'workflow_runs': [old]}, {'workflow_runs': [new, old]})
        pushes = [cmd for cmd in self.commands if cmd[:2] == ('git', 'push')]
        self.assertEqual(len(pushes), 1)
        self.assertTrue(pushes[0][-1].startswith(f'{SHA}:refs/heads/apk/build/dev/release/{SHA}-'))
        self.assertEqual(self.actions(), [('watch', '14'), ('download', '14')])

    def test_reuse_success(self):
        self.execute({'workflow_runs': [dict(self.run_info, conclusion='success')]},
                     {'artifacts': [self.artifact]})
        self.assertEqual(self.actions(), [('watch', '12'), ('download', '12')])

    def test_replacement_failure_stops(self):
        original = self.command

        def fail_watch(*args, **kwargs):
            result = original(*args, **kwargs)
            if args[:3] == ('gh', 'run', 'watch'):
                raise subprocess.CalledProcessError(1, args)
            return result

        self.command = fail_watch
        with self.assertRaises(subprocess.CalledProcessError):
            self.execute({'workflow_runs': [self.run_info]}, self.run_info,
                         dict(self.run_info, run_attempt=2))
        self.assertEqual(self.actions(), [('rerun', '12'), ('watch', '12')])
