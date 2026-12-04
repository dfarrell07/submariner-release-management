---
name: bundle-image-update
description: Update bundle component image SHAs from Konflux snapshots - automates SHA extraction, config file updates, bundle regeneration, and verification
version: 1.0.0
argument-hint: "[X.Y|X.Y.Z] [--snapshot name]"
user-invocable: true
allowed-tools: Bash
---

# Bundle Image Update

Update bundle component image SHAs from Konflux snapshots.

**What this skill does:** Queries Konflux for latest passing snapshot, extracts 7 component SHAs,
updates config files, regenerates the bundle with make bundle, updates bundle Dockerfile labels on
both version bumps and SHA-only runs once bundle setup has added the Dockerfile,
verifies all SHAs match, and creates a single commit.

**Invocation:**

```text
Claude: /release-management:bundle-image-update 0.21.2
Codex:  $release-management:bundle-image-update 0.21.2
```

Additional argument forms:

```text
(none)                                      # Latest snapshot, SHA-only
--snapshot submariner-0-21-xxxxx            # Specific snapshot
make bundle-image-update VERSION=0.21.2
```

**Requirements:** `~/go/src/submariner-io/submariner-operator` must exist on a release branch.
Must be logged into Konflux cluster. Bash 4.0+.

**Upstream tag:** the script stops unless `v$VERSION` is on all five component repos. Set
`ALLOW_PRE_TAG_CANDIDATE=true` for the initial pre-tag update in Y-stream setup (Step 3b), or when
the user explicitly asks for a pre-tag candidate. It isn't needed once the tag exists. Otherwise,
if the script stops for a missing tag, report that and stop. The override warns. A failed GitHub
check always stops: retry it.

**Rebuilt operands:** the selected snapshot (automatic or `--snapshot`) has its seven pinned operand
digests compared with the newest branch build, whatever its test status. Changed operands stop a
new update. If origin already matches and the selected snapshot is newer than the recorded source
with a different bundle digest, a later operand rebuild only warns. If the selected bundle still
has the source digest, rerun after the bundle rebuild to record the shipping snapshot.
An unreadable operand comparison stops. `ALLOW_REBUILT_OPERANDS=true` deliberately
overrides either stop and warns; prefer waiting for a passing snapshot with the current operands, then retrying without `--snapshot`.

## Inputs and execution

The version is optional and may be `X.Y` or `X.Y.Z`. The optional snapshot form
is `--snapshot <name>`. Preserve the user's argument order and allow the backing
script to perform documented auto-detection; do not invent a version or
snapshot.

Resolve the release-management root before running the operation. If
`${CLAUDE_PLUGIN_ROOT}` has been expanded to an absolute path, use that plugin
root. Otherwise, locate the checkout containing this `SKILL.md` and
`scripts/bundle-image-update.sh`. Verify the script exists and is executable.

Run `scripts/bundle-image-update.sh`, passing each supplied value as a separate
argument. Run it with no arguments when the user requests the auto-detected
form. Do not combine arguments into a shell string or use `eval`.
