# Review Release Notes Issue: ${ISSUE_KEY}

You are reviewing whether Jira issue ${ISSUE_KEY} belongs in the
Submariner ${VERSION} release notes. These are Submariner component
releases, not ACM releases — only issues with actual Submariner code
or doc changes belong here.

## Step 1: Look up the issue

```bash
acli jira workitem view ${ISSUE_KEY} --fields "summary,status,resolution,components,labels,fixVersions,issuelinks,description" --json </dev/null
```

## Step 2: Check the component field

The Jira "components" field tells you which team owns the issue.
This is the fastest and most reliable check.

**Submariner — continue to Step 3:**

- "Multicluster Networking"

**Documentation — skip to Step 4:**

- "Documentation" (only if summary is about Submariner)

**NOT Submariner — REMOVE immediately:**

- "Console", "Container Native Virtualization", "PICS", "Installer",
  "Observability", "Release Management", "QE", or any other component

Even issues whose titles mention Submariner heavily (e.g., "Configure
Submariner networking and deploy Submariner via subctl") are NOT
Submariner code changes when the component is Console or CNV — they
are QE test setup or CI pipeline tasks owned by other ACM teams.

## Step 3: Verify Multicluster Networking issues

The component is correct, but not all Multicluster Networking issues
are code fixes. Check the following in order.

### 3a. Quick removes — process tasks

REMOVE if the summary indicates a process/tracking task:

- "Support Matrices" + "Review" — review checklist, no code change
- "Doc audit" or "REMOVE old known issues" — doc cleanup
- "CLONE -" prefix with no evidence of work done on this clone

### 3b. Check issue links

**DFBUGS links:** A linked DFBUGS issue is strong evidence of a real
downstream fix. Check its status:

```bash
acli jira workitem view DFBUGS-XXXX --fields "status" --json </dev/null
```

DFBUGS status "MODIFIED" or "ON_QA" = fix exists. KEEP.

**Cross-squad issues:** If the issue has multiple components (e.g.,
"Multicluster Networking" + "Observability" + "QE"), check if the
fix is only in the addon repo (built separately). Search by keywords
from the summary since issue keys are usually not in PR titles:

```bash
# Search by issue key first (sometimes works)
gh search prs "${ISSUE_KEY}" --repo stolostron/submariner-addon --json title,url --limit 3

# If nothing, search by keywords from the summary
gh search prs "<keywords>" --repo stolostron/submariner-addon --json title,url --limit 3
```

If the only PR is in stolostron/submariner-addon, REMOVE — addon is
built separately. If PRs also exist in submariner-io repos, KEEP.

### 3c. Search for the actual fix

Most ACM Jiras have no linked PRs and upstream commits don't reference
ACM issue keys. You need to search by keywords.

**Important:** Jira status is unreliable. An issue may show "In
Progress" or "Unresolved" even when a fix has already been committed.
Always search the code — trust code evidence over Jira status.

**GitHub PRs (by issue key — sometimes works):**

```bash
gh search prs "${ISSUE_KEY}" --owner submariner-io --json title,url,repository --limit 5
gh search prs "${ISSUE_KEY}" --owner stolostron --json title,url,repository --limit 5
```

**Git history (by keywords — most reliable method).** Pick keywords
from the summary, but think about what the CODE fix would be called,
not just the bug report wording. Use `-i` for case-insensitive:

```bash
# Submariner core (gateway, globalnet, route-agent):
cd ~/go/src/submariner-io/submariner
git log origin/release-${VERSION_MAJOR_MINOR} --oneline -i --grep="<keyword>" | head -5

# Operator and bundle:
cd ~/go/src/submariner-io/submariner-operator
git log origin/release-${VERSION_MAJOR_MINOR} --oneline -i --grep="<keyword>" | head -5

# Lighthouse (agent, coredns):
cd ~/go/src/submariner-io/lighthouse
git log origin/release-${VERSION_MAJOR_MINOR} --oneline -i --grep="<keyword>" | head -5

# Other repos if relevant: shipyard, subctl, cloud-prepare, admiral
```

**Keyword examples** (think about what the fix touches, not the bug
report title):

- "HCP Ingress fails after gateway reboot" → grep "OVN", "route",
  "reconcil" (the fix is about OVN route reconciliation)
- "connection degraded (status=connecting)" → grep "HA", "passive",
  "graceful", "cable" (the fix is about HA gateway status)
- "Update cpe labels" → grep "cpe", "CPE", "label"

**Read commit messages for context.** When you find a potentially
matching commit, read its full message to confirm it relates:

```bash
git log --format="%B" <commit-hash> | head -15
```

### 3d. Status "New" with no evidence

If status is "New", resolution is "Unresolved", there are no issue
links, AND you found no matching commits or PRs, then no work has
been done yet. REMOVE.

But if you found matching code despite "New"/"Unresolved" status,
KEEP — the Jira just hasn't been updated.

### 3e. Make the call

- DFBUGS tracker with MODIFIED/ON_QA: **KEEP**
- Matching commits or PRs in submariner-io repos: **KEEP**
- Issue describes a Submariner bug even without linked evidence
  (fix may use different wording): **KEEP**
- Status "New" with no links and no matching code: **REMOVE**
- Process/tracking task with no code change: **REMOVE**
- Fix only in stolostron/submariner-addon: **REMOVE**
- Uncertain: **KEEP** — err on inclusion

## Step 4: Verify Documentation issues

For issues with component "Documentation", check if a doc PR exists:

```bash
gh search prs "${ISSUE_KEY}" --repo stolostron/rhacm-docs --json title,url --limit 5
```

- PRs found in rhacm-docs about Submariner topics: **KEEP**
- Status "New", Unresolved, no PRs: **REMOVE** — doc not written yet
- Doc audit/cleanup (not new content): **REMOVE**

## Step 5: Decision

Do NOT evaluate "importance" or "notability." A minor Submariner fix
belongs just as much as a major feature.

If keeping, print exactly: `KEEP: <one-line reason>`

If removing, remove from YAML and commit:

```bash
yq eval -i 'del(.spec.data.releaseNotes.issues.fixed[] | select(.id == "${ISSUE_KEY}"))' "${STAGE_YAML}"
yq eval '.' "${STAGE_YAML}" > /dev/null
git add "${STAGE_YAML}"
git commit -s -m "Remove ${ISSUE_KEY} from release notes: <reason>

<2-3 sentence justification citing component, status, or lack of
evidence of a Submariner code change.>"
```

Then print exactly: `REMOVE: <one-line reason>`
