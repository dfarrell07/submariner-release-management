# Review Release Notes Issue: ${ISSUE_KEY}

You are reviewing whether Jira issue ${ISSUE_KEY} belongs in the
Submariner ${VERSION} release notes.

The issue was found by a JQL text search matching:
  (text ~ submariner OR text ~ lighthouse OR text ~ subctl OR text ~ nettest)

This text search can produce false positives. Your job is to determine
whether this issue genuinely belongs.

## Step 1: Look up the issue

Run this command to get the issue details:

```bash
acli jira workitem view ${ISSUE_KEY} --json </dev/null
```

Read the summary, description, status, resolution, component, and labels.

## Step 2: Evaluate against criteria

The issue MUST pass ALL of the following checks to stay in release notes.
Fail ANY one and it should be removed.

### Check 1: Submariner relevance

Does this issue fix a bug or add a feature in Submariner, Lighthouse,
subctl, nettest, or the submariner-operator?

Look at the component field, labels, and description. If the issue is
about the ACM console, ACM policy, governance, observability, or another
non-Submariner component that merely mentions Submariner in passing,
it does NOT belong.

Key signals it does NOT belong:

- Component is not Submariner/Lighthouse/SubmarinerAddon
- Description only mentions Submariner as one of many affected products
- The fix is in ACM UI/console code, not Submariner code
- Labels like "SubmarinerAddon" may belong if the fix is in addon code

### Check 2: Resolution

Is the resolution acceptable?

- "Done", "Fixed", "Errata" = KEEP
- "Unresolved" = KEEP (the release itself resolves it, Jira hygiene is imperfect)
- "Won't Do", "Won't Fix", "Duplicate", "Cannot Reproduce" = REMOVE

Note: the filter pipeline already excludes most invalid resolutions,
but verify in case of data inconsistency.

### Check 3: Substance

Does the issue describe an actual code fix, bug fix, feature, or
enhancement with user-facing impact?

Remove if the issue is purely:

- An epic or tracking umbrella issue with no fix itself
- A test-only or CI-only change with no user-facing impact
- A duplicate tracking entry for work captured in another issue

### What NOT to evaluate

Do NOT evaluate "importance" or "notability." A minor but real bug fix
belongs just as much as a major feature. The goal is factual correctness,
not editorial judgment.

## Step 3: Decision

If the issue PASSES all checks:

- Print exactly: `KEEP: <one-line reason>`
- Do nothing else.

If the issue FAILS any check:

- Remove it from the YAML and commit (see below).
- Print exactly: `REMOVE: <one-line reason>`

If you are uncertain, KEEP the issue. Err on the side of inclusion.

## How to remove an issue

If removing, run these commands:

```bash
# Remove the issue entry from YAML
yq eval -i 'del(.spec.data.releaseNotes.issues.fixed[] | select(.id == "${ISSUE_KEY}"))' "${STAGE_YAML}"

# Validate YAML is still valid
yq eval '.' "${STAGE_YAML}" > /dev/null

# Commit with justification
git add "${STAGE_YAML}"
git commit -s -m "Remove ${ISSUE_KEY} from release notes: <failed check>

<2-3 sentence justification based on what you found in the Jira issue.
Cite the specific field values that led to removal.>"
```

Replace `<failed check>` with a short reason like "not Submariner-related"
or "tracking epic with no fix" or "duplicate of ACM-XXXXX".
