"""Offline bootstrap lifecycle diagnostics for #21. No cleanup operations.

Run with python3 -I -B -m unittest discover -s tools/meditejo -p 'test_bootstrap_refs.py'
"""
from datetime import datetime, timedelta, timezone
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

import github_run


SHA = 'a' * 40
BRANCH = f'apk/build/dev/release/{SHA}'
REPO = github_run.REPO
STAMP = 1730000000000000000


def run_info(number=12, branch=BRANCH, **updates):
    return dict({
        'id': number, 'run_attempt': 1, 'head_branch': branch, 'head_sha': SHA,
        'head_repository': {'full_name': REPO}, 'event': 'push', 'path': github_run.WORKFLOW,
        'status': 'completed', 'conclusion': 'success',
        'created_at': datetime.now(timezone.utc).isoformat(),
        'html_url': f'https://example.invalid/{number}',
    }, **updates)


def review(creation, refs, runs, watched, *, retries_finished=False, artifact_checked=False):
    """Read-only proposal for a single dev/release invocation, never a branch sweep.

    creation is the fake server's proof of a new ref. runs is a fresh, complete
    snapshot of runs sharing the ref. Unknown state holds the ref for review.
    """
    if not creation:
        return 'no creation proof'
    repo, branch, sha = creation
    if repo != REPO or sha != SHA or not re.fullmatch(rf'{BRANCH}(?:-[0-9]+)?', branch):
        return 'wrong ref'
    if (repo, branch) not in refs:
        return 'absent'
    if refs[repo, branch] != sha:
        return 'moved'
    if not runs or not watched:
        return 'unconfirmed run'
    if any(run.get('status') != 'completed' for run in runs):
        return 'active or unknown'
    if len(runs) != 1:
        return 'ambiguous ownership'
    run = runs[0]
    observed = (run.get('id'), run.get('run_attempt'))
    # Missing fields can compare equal. Python also treats True as 1.
    if observed != watched or any(type(n) is not int or n <= 0 for n in observed + watched):
        return 'unconfirmed attempt'
    if (run.get('event') != 'push' or run.get('path') != github_run.WORKFLOW or
            (run.get('head_repository') or {}).get('full_name') != repo or
            run.get('head_branch') != branch or run.get('head_sha') != sha):
        return 'wrong run'
    if not retries_finished:
        return 'retry undecided'
    if run.get('conclusion') == 'success' and not artifact_checked:
        return 'artifact unverified'
    if run.get('conclusion') not in ('success', 'failure', 'cancelled'):
        return 'unknown outcome'
    return 'review candidate'


class BootstrapLifecycle(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.dest = Path(temp.name)
        self.refs = {}
        self.creation = None
        self.watches = []
        self.retry_ids = []
        self.artifact = {'name': f'meditejo-dev-release-{SHA[:8]}', 'expired': False}
        self.failed_watch = False

    def test_incomplete_or_invalid_attempt_is_never_evidence(self):
        creation = REPO, BRANCH, SHA
        refs = {(REPO, BRANCH): SHA}
        for pair in ((12, None), (None, None), (0, 0), (-1, 1),
                     (12, True), ('12', 1), (12, 1.0)):
            with self.subTest(pair=pair):
                run = run_info(pair[0], run_attempt=pair[1])
                if pair[1] is None:
                    del run['run_attempt']
                for observed, watched in [(run, pair), (run_info(), pair), (run, (12, 1))]:
                    self.assertEqual(review(creation, refs, [observed], watched,
                                            retries_finished=True, artifact_checked=True),
                                     'unconfirmed attempt')

    def command(self, *args, capture=True):
        if args[:2] == ('git', 'rev-parse'):
            return SHA
        if args[:2] == ('git', 'cat-file'):
            return
        if args[:2] == ('git', 'push'):
            self.assertEqual(args[2], f'https://github.com/{REPO}.git')
            self.assertEqual(len(args), 4)
            self.assertRegex(args[3], rf'^{SHA}:refs/heads/{BRANCH}(?:-[0-9]+)?$')
            branch = args[3].split('refs/heads/')[1]
            # An up-to-date push also exits successfully. Only the fake server
            # knows whether this request created a branch.
            if (REPO, branch) not in self.refs:
                self.refs[REPO, branch] = SHA
                self.creation = (REPO, branch, SHA)
            return
        if args[:3] == ('gh', 'run', 'watch'):
            self.watches.append(int(args[3]))
            if self.failed_watch:
                raise subprocess.CalledProcessError(1, args)
            return
        if args[:3] == ('gh', 'run', 'rerun'):
            self.retry_ids.append(int(args[3]))
            return
        if args[:3] == ('gh', 'run', 'download'):
            self.assertEqual(int(args[3]), self.watches[-1])
            data = b'test only'
            (self.dest / 'unsigned.apk').write_bytes(data)
            (self.dest / 'build.json').write_text(json.dumps(dict(
                flavor='dev', mode='release', sha=SHA, bytes=len(data),
                sha256=hashlib.sha256(data).hexdigest(),
            )))
            return
        self.fail(f'Unexpected command {args}')

    def execute(self, *responses, clock=(0, 1)):
        argv = ['github_run.py', SHA, 'dev', 'release', str(self.dest)]
        with mock.patch.object(sys, 'argv', argv), \
                mock.patch.object(github_run, 'command', side_effect=self.command), \
                mock.patch.object(github_run, 'api', side_effect=responses), \
                mock.patch.object(github_run, 'time') as time, \
                mock.patch.object(subprocess, 'run', side_effect=AssertionError('external command')):
            time.time_ns.return_value = STAMP
            time.monotonic.side_effect = clock
            github_run.main()

    def assess(self, run, watched_attempt=1, **flags):
        return review(self.creation, self.refs, [run], (self.watches[-1], watched_attempt),
                      artifact_checked=(self.dest / 'result.json').is_file(), **flags)

    def test_success_waits_for_verified_download(self):
        run = run_info()
        self.execute({'workflow_runs': []}, {'workflow_runs': [run]}, {'artifacts': [self.artifact]})
        self.assertEqual(self.assess(run, retries_finished=True), 'review candidate')
        self.assertEqual(review(self.creation, self.refs, [run], (12, 1), retries_finished=True),
                         'artifact unverified')

    def test_failed_or_cancelled_after_registration_needs_retry_decision(self):
        # A queued run can fail during watch on both develop and the recovery branch.
        for outcome in ('failure', 'cancelled'):
            with self.subTest(outcome=outcome):
                self.refs.clear()
                self.creation = None
                self.failed_watch = True
                queued = run_info(status='queued', conclusion=None)
                with self.assertRaises(subprocess.CalledProcessError):
                    self.execute({'workflow_runs': []}, {'workflow_runs': [queued]})
                final = run_info(conclusion=outcome)
                self.assertEqual(self.assess(final), 'retry undecided')
                self.assertEqual(self.assess(final, retries_finished=True), 'review candidate')

    def test_recent_expired_artifact_retries_existing_run_without_ownership(self):
        run = run_info()
        self.refs[REPO, BRANCH] = SHA
        second = dict(run, run_attempt=2)
        self.execute({'workflow_runs': [run]}, {'artifacts': [dict(self.artifact, expired=True)]},
                     run, second)
        self.assertEqual(self.retry_ids, [12])
        self.assertEqual(self.watches, [12, 12])
        self.assertEqual(self.assess(second, watched_attempt=2, retries_finished=True), 'no creation proof')

    def test_old_expired_artifact_creates_only_a_timestamped_replacement(self):
        old = run_info(created_at=(datetime.now(timezone.utc) - timedelta(days=31)).isoformat())
        self.refs[REPO, BRANCH] = SHA
        fresh = run_info(13, f'{BRANCH}-{STAMP}')
        self.execute({'workflow_runs': [old]}, {'artifacts': [dict(self.artifact, expired=True)]},
                     {'workflow_runs': [fresh, old]})
        self.assertEqual(self.watches, [12, 13])
        self.assertEqual(self.creation, (REPO, fresh['head_branch'], SHA))
        self.assertEqual(self.assess(fresh, retries_finished=True), 'review candidate')
        self.assertEqual(self.refs[REPO, BRANCH], SHA)

    def test_registration_timeout_supplies_no_run_proof(self):
        with self.assertRaisesRegex(SystemExit, 'No new workflow'):
            self.execute({'workflow_runs': []}, clock=(0, 121))
        self.assertEqual(self.watches, [])
        self.assertEqual(review(self.creation, self.refs, [], None), 'unconfirmed run')

    def test_up_to_date_push_does_not_confer_ownership(self):
        self.refs[REPO, BRANCH] = SHA
        run = run_info()
        self.execute({'workflow_runs': []}, {'workflow_runs': [run]}, {'artifacts': [self.artifact]})
        self.assertEqual(self.assess(run, retries_finished=True), 'no creation proof')

    def test_matching_dispatch_can_win_lookup_but_cannot_confirm_a_push(self):
        other = run_info(13, 'develop', event='workflow_dispatch', display_title='APK dev release test')
        self.execute({'workflow_runs': []}, {'workflow_runs': [other]}, {'artifacts': [self.artifact]})
        self.assertEqual(self.watches, [13])
        self.assertEqual(self.assess(other, retries_finished=True), 'wrong run')

    def test_hold_on_missing_active_moved_or_ambiguous_state(self):
        ref = (REPO, BRANCH)
        creation = (*ref, SHA)
        refs = {ref: SHA}
        run = run_info()
        for reason, proof, live, runs in (
            ('absent', creation, {}, [run]),
            ('moved', creation, {ref: 'b' * 40}, [run]),
            ('unconfirmed run', creation, refs, None),
            ('active or unknown', creation, refs, [run, run_info(13, status='in_progress')]),
            ('ambiguous ownership', creation, refs, [run, run_info(13)]),
            ('unconfirmed attempt', creation, refs, [run_info(run_attempt=2)]),
            ('wrong ref', ('another/repo', BRANCH, SHA), refs, [run]),
            ('wrong ref', (REPO, f'{BRANCH}-manual', SHA), refs, [run]),
            ('wrong ref', (REPO, BRANCH.replace('dev', 'prod'), SHA), refs, [run]),
            ('wrong run', creation, refs, [run_info(head_repository={'full_name': 'another/repo'})]),
            ('wrong run', creation, refs, [run_info(head_sha='b' * 40)]),
            ('wrong run', creation, refs, [run_info(branch=f'{BRANCH}-123')]),
            ('wrong run', creation, refs, [run_info(path='different.yml')]),
            ('unknown outcome', creation, refs, [run_info(conclusion=None)]),
        ):
            with self.subTest(reason=reason, proof=proof, runs=runs):
                self.assertEqual(review(proof, live, runs, (12, 1), retries_finished=True,
                                        artifact_checked=True), reason)
