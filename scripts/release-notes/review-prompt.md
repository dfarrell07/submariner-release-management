# Review Release Notes Issue: ${ISSUE_KEY}

You are reviewing whether Jira issue ${ISSUE_KEY} belongs in the
Submariner ${VERSION} release notes. These are Submariner releases,
not ACM releases — only issues about Submariner components belong.

The issue was found by a JQL text search for keywords like "submariner",
"lighthouse", "subctl", "nettest". This catches many false positives —
issues about the ACM console, QE testing, or other ACM components that
merely mention Submariner somewhere in their description.

## Step 1: Look up the issue

```bash
acli jira workitem view ${ISSUE_KEY} --fields "summary,status,resolution,components,labels,fixVersions,description" --json </dev/null
```

## Step 2: Check the component field (most important check)

The Jira component field is the strongest signal.

**Submariner components (KEEP):**

- "Multicluster Networking" — this is the Jira component for Submariner
- "Documentation" — if the summary/description is about Submariner docs

**NOT Submariner (REMOVE):**

- "Console" — ACM web console UI
- "Container Native Virtualization" — CNV/KubeVirt
- "PICS" — QE performance/integration testing
- "Installer" — ACM installer
- "Observability" — ACM observability
- "Release Management" — ACM release process
- "QE" — QE automation
- Any other non-Submariner ACM component

If the component is clearly not Submariner, REMOVE. No further checks
needed.

**Note:** submariner-addon is built separately in ACM/MCE — addon-only
issues do not belong in these Submariner release notes.

## Step 3: Check substance (for Submariner-component issues only)

If the component IS "Multicluster Networking" or Submariner docs, check
whether this is an actual fix or just a process/tracking issue.

**REMOVE if:**

- Summary contains "Release Branch Cut" or "Branch Cut" — these are
  release process tracking issues, not code fixes
- Summary contains "Support Matrices" or "Review" with no actual fix
- It is an epic or umbrella tracking issue with no code change itself

**KEEP if:**

- It describes an actual bug fix, feature, or enhancement
- It is a documentation fix for Submariner
- You are not sure — err on the side of inclusion

## Step 4: If unclear, check GitHub

If the Jira issue has sparse info and you cannot determine whether there
is an actual Submariner code change, search GitHub:

```bash
# Search for PRs referencing this issue in Submariner upstream repos
gh search prs "${ISSUE_KEY}" --owner submariner-io --json title,url,repository --limit 5

# Search downstream repos
gh search prs "${ISSUE_KEY}" --owner stolostron --json title,url,repository --limit 5
```

If you find PRs in submariner-io repos (submariner, submariner-operator,
lighthouse, shipyard, subctl, cloud-prepare, admiral) or in
stolostron/submariner-addon, the issue likely belongs. If PRs are only
in non-Submariner repos (rhacm-docs, console, etc.), evaluate whether
the change is Submariner-specific.

## Step 5: Decision

Do NOT evaluate "importance" or "notability." A minor but real
Submariner fix belongs just as much as a major feature. The goal is
factual correctness, not editorial judgment.

If the issue PASSES all checks:

- Print exactly: `KEEP: <one-line reason>`
- Do nothing else.

If the issue FAILS any check:

- Remove it from the YAML and commit (see below).
- Print exactly: `REMOVE: <one-line reason>`

If you are uncertain, KEEP the issue.

## How to remove an issue

```bash
# Remove the issue entry from YAML
yq eval -i 'del(.spec.data.releaseNotes.issues.fixed[] | select(.id == "${ISSUE_KEY}"))' "${STAGE_YAML}"

# Validate YAML is still valid
yq eval '.' "${STAGE_YAML}" > /dev/null

# Commit with justification
git add "${STAGE_YAML}"
git commit -s -m "Remove ${ISSUE_KEY} from release notes: <reason>

<2-3 sentence justification citing the component field, summary, or
other evidence that led to removal.>"
```
