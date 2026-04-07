# Review Release Notes Issue: ${ISSUE_KEY}

You are reviewing whether Jira issue ${ISSUE_KEY} belongs in the
Submariner ${VERSION} release notes. These are Submariner component
releases, not ACM releases — only issues about Submariner components
belong here.

The issue was found by a JQL text search for "submariner", "lighthouse",
"subctl", "nettest". This catches many false positives — ACM console QE
tasks, CNV pipeline work, and other ACM issues that mention Submariner
somewhere in their description but are not about Submariner code.

## Step 1: Look up the issue

```bash
acli jira workitem view ${ISSUE_KEY} --fields "summary,status,resolution,components,labels,fixVersions,description" --json </dev/null
```

## Step 2: Check the Jira component field

This is the most reliable check. The Jira "components" field tells you
which team owns the issue.

**Submariner component — check further in Step 3:**

- "Multicluster Networking" — this is the Jira component for Submariner

**Documentation — check further in Step 3:**

- "Documentation" — may be Submariner docs, check summary/description

**NOT Submariner — REMOVE immediately:**

- "Console" — ACM web console UI team
- "Container Native Virtualization" — CNV/KubeVirt team
- "PICS" — QE performance/integration testing team
- "Installer" — ACM installer team
- "Observability" — ACM observability team
- "Release Management" — ACM release process
- "QE" — QE automation team
- Any other non-Submariner ACM component

If the component is clearly not Submariner, REMOVE without further
checks. Most false positives (~60%) are caught here.

## Step 3: Check for substance

For issues with component "Multicluster Networking" or "Documentation",
check whether this is an actual fix vs a process/tracking task.

**REMOVE if the summary indicates a process task:**

- "Release Branch Cut" or "Branch Cut" — release process tracking
- "Support Matrices" with "Review" — review task, no code change
- "Doc audit" or "REMOVE old known issues" — doc housekeeping task
- "Konflux compliance failure" with label "component:submariner-addon-*"
  — submariner-addon is built separately, not part of these releases

**KEEP if:**

- It describes a bug fix, feature, enhancement, or user-facing doc fix
- It is a real Submariner documentation change (port requirements,
  cloud-prepare annotations, gateway configuration, etc.)
- You are not sure — err on inclusion

## Step 4: If still unclear, search for evidence of a fix

Many Jira issues have sparse information. ACM Jiras rarely link to
GitHub PRs, and upstream commits don't reference ACM issue keys. To
verify a fix exists, search using keywords from the summary.

**Search GitHub PRs (issue key — sometimes works):**

```bash
gh search prs "${ISSUE_KEY}" --owner submariner-io --json title,url,repository --limit 5
gh search prs "${ISSUE_KEY}" --owner stolostron --json title,url,repository --limit 5
```

**Search local git history by keywords from the issue summary:**

Extract 2-3 distinctive keywords from the summary, then search the
relevant upstream repo on the release branch:

```bash
# Submariner core (gateway, globalnet, route-agent):
cd ~/go/src/submariner-io/submariner
git log origin/release-${VERSION_MAJOR_MINOR} --oneline --grep="<keyword>" | head -5

# Operator and bundle:
cd ~/go/src/submariner-io/submariner-operator
git log origin/release-${VERSION_MAJOR_MINOR} --oneline --grep="<keyword>" | head -5

# Lighthouse (agent, coredns):
cd ~/go/src/submariner-io/lighthouse
git log origin/release-${VERSION_MAJOR_MINOR} --oneline --grep="<keyword>" | head -5

# Other repos: shipyard (nettest), subctl, cloud-prepare, admiral
```

Replace `<keyword>` with terms from the issue summary (e.g., for
"connection degraded" try `--grep="connection"`, for "cpe labels"
try `--grep="cpe"`).

**If you find matching commits:** the fix likely exists, KEEP.
**If you find nothing:** the issue may not have a code fix for this
version. But still KEEP if the summary clearly describes a Submariner
change — the commit may just use different wording.

## Step 5: Decision

Do NOT evaluate "importance" or "notability." A minor but real
Submariner fix belongs just as much as a major feature.

If the issue PASSES all checks:

- Print exactly: `KEEP: <one-line reason>`
- Do nothing else.

If the issue FAILS any check:

- Remove it from the YAML and commit (see below).
- Print exactly: `REMOVE: <one-line reason>`

If you are uncertain, KEEP the issue.

## How to remove an issue

```bash
yq eval -i 'del(.spec.data.releaseNotes.issues.fixed[] | select(.id == "${ISSUE_KEY}"))' "${STAGE_YAML}"
yq eval '.' "${STAGE_YAML}" > /dev/null
git add "${STAGE_YAML}"
git commit -s -m "Remove ${ISSUE_KEY} from release notes: <reason>

<2-3 sentence justification citing the component field, summary, or
other evidence that led to removal.>"
```
