# Reviewing temporary APK branches

Issue #21 concerns the branches created by `tools/meditejo/github_run.py`.
The helper currently leaves generated refs in place. This offline diagnostic
models potential cleanup candidates and makes no changes to GitHub.

Run from the repository root with Python 3.

```sh
python3 -I -B -m unittest discover -s tools/meditejo -p 'test_bootstrap_refs.py' -v
```

The test calls the real run selector and artifact verifier with fake commands,
synthetic API replies and temporary files. Its simulated server can tell
whether the push actually created a branch. The current helper does not
collect that evidence. A successful push can mean the branch was already
up to date. A successful download can also come from a different branch or
manual dispatch for the same commit, flavor and mode.

## Proposed checks before considering cleanup

1. Record proof that this invocation created the exact ref in the intended
   repository. Keep its full commit ID, flavor, mode and optional numeric
   replacement suffix. Skip existing refs, including those reused by a rerun.
   A matching name or a successful push alone is insufficient.
2. Confirm a push run for that exact branch, repository, workflow and commit.
   Record the run ID and attempt. A timeout or a watch error leaves the result
   unknown until a fresh query confirms a terminal outcome.
3. Let retry and replacement decisions finish. For success, wait for the
   requested artifact's metadata, size and SHA-256 checks to pass. A confirmed
   failure or cancellation is a candidate only once no retry is pending.
   Each newly created replacement needs its own proof.
4. Check the complete, current set of runs for that ref. Hold on a missing or
   ambiguous response, another active user, or a changed attempt. The
   helper's first page of runs by commit cannot establish exclusive use.
5. An absent ref needs no action. Leave a changed ref alone. A future
   implementation would also need a server-side condition on the expected
   tip at the moment of any change and coordination with concurrent users.
   A read followed by an unconditional change would leave a race. Even the
   same commit can reappear after a branch is recreated.

The fixture models one dev/release invocation. Its review label grants no
permission to remove refs. Existing branches lack creation receipts and
require separate investigation. The simulation makes no claim about how
GitHub handles a later rerun after a branch is gone.
