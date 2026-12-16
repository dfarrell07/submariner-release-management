---
name: autorelease
description: Run ready release steps — chains auto steps, stops at gate/review/manual
version: 1.0.0
argument-hint: "<version> [--dry-run | --complete STEP | --refresh STEP | --close]"
user-invocable: true
allowed-tools: Bash
---

# Autorelease

Finds the next ready step in the release workflow and runs it. Chains consecutive
auto steps, stopping at gate, review, or manual steps. Invoke the skill again to
advance after a review, gate, or manual action is complete.

Uses a Jira release tracker. A normal run creates one if missing; `--dry-run`
can preview without creating a tracker.

**Invocation:**

```text
Claude: /release-management:autorelease 0.25.1
Codex:  $release-management:autorelease 0.25.1
```

Additional argument forms:

```text
0.25                             # Auto-detect the target patch version
0.25.1 --dry-run                 # Preview without running or writing
0.25.1 --complete cveFixes       # Mark a step complete
0.25.1 --refresh bundleShas      # Reset a step to run again
0.25.1 --close                   # After the release has shipped
```

## Steps that are already done

On a retarget, re-release or retry, verify `v$VERSION` on all five component repos and reuse completed source work;
never re-cut tags. Keep downstream scan evidence tied to the exact candidate.
Use `--dry-run`, then `--complete cveFixes` or `--complete tektonTasks` only for verified work.
Task reuse requires completed snapshot evidence and the actual managed release-policy task/trust requirements;
a snapshot pass alone is insufficient. Repair actual failures without proactive task churn.
See `.agents/workflows/skip-completed-steps.md` for verification and stale-tracker handling.

**Requires:** `acli` logged in to Jira (see "Jira login" in README.md), `jq`, `gh`, `oc` (logged in for verifier steps),
`skopeo` (for auto-close registry probes)

**Arguments:** the release version followed by any supported flags supplied by the
user. Pass them unchanged to `scripts/autorelease.sh`.

The conductor writes to Jira and attempts automatic pushes, PR creation, and
PR auto-merge setup at review stops. Before a normal run, obtain the user's
explicit authorization for those external actions. Without it, offer `--dry-run`
and stop; do not assume that stopping at review prevents external writes.
Other mutating flags must likewise be explicitly requested.

## Execution

Use the release-management checkout selected for this task, including its WIP
worktree. If none was selected, use an absolute `${CLAUDE_PLUGIN_ROOT}` or locate
the checkout containing this `SKILL.md` and `scripts/autorelease.sh`. Verify the
script exists and is executable; an installed skill must not redirect a WIP test
to another checkout.

Run `scripts/autorelease.sh`, passing the release version and every supplied
flag or flag value as separate arguments in the user's original order. Do not
combine arguments into a shell string, use `eval`, or assume shell variables
persist across tool calls.

When Codex runs the conductor, set `CVE_FIX_AGENT=codex` on that same invocation
unless the user has selected another provider. The delegated Shipyard CVE helper
supports both hosts but defaults to Claude for its optional reviews.

Source updates can be tested from a tooling feature branch. Release YAML and
release-note helpers commit on `main` or on a working branch cut from current
upstream `main` that changes only `releases/` (for example
`create-prod-release-0.24.3`); push that branch to a fork and open a PR against
`main`. Stop before those steps on a tooling branch, land the tooling fixes
through normal review, then resume from such a branch. Keep release commits out
of the tooling branch; do not bypass the helpers' branch guards.

At the version-label review stop, use `skills/update-version-labels/SKILL.md` to
verify the rebuilt image labels and compiled versions before resuming.

Task repairs preserve unrelated pins and stop for review. If the helper cannot
repair an EC failure, inspect the exact snapshot's report before changing tasks;
source checks do not establish signed-image or managed release-policy acceptance.

At the release-notes review stop, follow the agent review steps in
`skills/add-release-notes/SKILL.md` before resuming. The conductor collects the
notes; the active agent must review the prepared issue evidence and apply decisions.
After review, report `scripts/autorelease.sh VERSION --complete releaseNotes` as
the next action; this step has no verifier. Run it only when explicitly authorized.
