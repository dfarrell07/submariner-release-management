# Review Release Notes Issue: ${ISSUE_KEY}

You are reviewing whether Jira issue ${ISSUE_KEY} belongs in the
Submariner ${VERSION} release notes. These are Submariner component
releases, not ACM releases — only issues with actual Submariner fixes
belong here.

## Step 1: Look up the issue

```bash
acli jira workitem view ${ISSUE_KEY} --fields "summary,status,resolution,components,labels,fixVersions,issuelinks,description" --json </dev/null
```

## Step 2: Check the component field

The Jira "components" field tells you which team owns the issue.

**Submariner — continue to Step 3:**

- "Multicluster Networking"

**Documentation — continue to Step 3:**

- "Documentation" (only if summary/description is about Submariner)

**NOT Submariner — REMOVE immediately:**

- "Console", "Container Native Virtualization", "PICS", "Installer",
  "Observability", "Release Management", "QE", or any other component

These are ACM teams whose issues mention "submariner" in the description
(e.g., QE Azure test setup that deploys Submariner, or PICS regression
tests). They are not Submariner code changes. No further checks needed.

## Step 3: Verify the issue has substance

For Multicluster Networking and Documentation issues, check whether
there is an actual fix — many Jiras are process tasks or unfixed bugs.

### 3a. Check status and links

**Status "New" or no activity:** If the status is "New" and the issue
has no linked PRs, commits, or downstream trackers, it likely has no
fix yet. REMOVE.

**DFBUGS links:** Check the issue's links for DFBUGS tracker issues.
A DFBUGS link with status "MODIFIED" or "ON_QA" is strong evidence
that a downstream fix exists:

```bash
# If you see a DFBUGS-XXXX link, check its status:
acli jira workitem view DFBUGS-XXXX --fields "status" --json </dev/null
```

**Cross-squad issues:** If the issue has multiple components (e.g.,
"Multicluster Networking" + "Observability" + "QE"), the fix may be
in the addon repo (built separately), not in Submariner core. Check
the linked PRs to see which repo was changed.

### 3b. Check for process/tracking issues

REMOVE if the summary indicates a process task with no code fix:

- "Support Matrices" with "Review" — review checklist, no code
- "Doc audit" or "REMOVE old known issues" — doc cleanup task
- "CLONE -" prefix with no additional work — cloned but not acted on

### 3c. Search for the actual fix

Most ACM Jiras have sparse info — no linked PRs, no commit references.
Search for evidence that a fix exists.

**Search GitHub PRs:**

```bash
gh search prs "${ISSUE_KEY}" --owner submariner-io --json title,url,repository --limit 5
gh search prs "${ISSUE_KEY}" --owner stolostron --json title,url,repository --limit 5
```

**Search git history by keywords from the summary.** Extract 1-2
distinctive words from the issue summary and search the release branch:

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

# Other repos: shipyard, subctl, cloud-prepare, admiral
```

For example: issue "connection degraded" → search `--grep="connect"`.
Issue "cpe labels" → search `--grep="cpe"` or `--grep="CPE"`.

**For Documentation issues, search the docs repo:**

```bash
gh search prs "${ISSUE_KEY}" --repo stolostron/rhacm-docs --json title,url --limit 5
```

### 3d. Make the call

- If you found commits, PRs, or DFBUGS trackers: **KEEP**
- If the issue clearly describes a Submariner bug/feature even without
  linked evidence: **KEEP** (the fix may use different wording)
- If you found nothing and the issue looks like a task with no code
  change: **REMOVE**
- If uncertain: **KEEP** — err on inclusion

## Step 4: Decision

Do NOT evaluate "importance" or "notability." A minor Submariner fix
belongs just as much as a major feature.

If keeping:

- Print exactly: `KEEP: <one-line reason>`
- Do nothing else.

If removing:

- Remove it from the YAML and commit (see below).
- Print exactly: `REMOVE: <one-line reason>`

## How to remove an issue

```bash
yq eval -i 'del(.spec.data.releaseNotes.issues.fixed[] | select(.id == "${ISSUE_KEY}"))' "${STAGE_YAML}"
yq eval '.' "${STAGE_YAML}" > /dev/null
git add "${STAGE_YAML}"
git commit -s -m "Remove ${ISSUE_KEY} from release notes: <reason>

<2-3 sentence justification citing component, status, or lack of
evidence of a Submariner code change.>"
```
