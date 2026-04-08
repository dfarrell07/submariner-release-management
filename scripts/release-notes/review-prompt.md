# Review Release Notes Issue: ${ISSUE_KEY}

You are reviewing whether Jira issue ${ISSUE_KEY} belongs in the
Submariner ${VERSION} release notes. These are Submariner component
releases — only issues with actual Submariner code or doc changes
belong here.

Non-Submariner components (Console, CNV, PICS, etc.) were already
filtered out. This issue has component "Multicluster Networking" or
"Documentation".

## Step 1: Look up the issue

```bash
acli jira workitem view ${ISSUE_KEY} --fields "summary,status,resolution,components,labels,fixVersions,issuelinks,description" --json </dev/null
```

If component is "Documentation", skip to Step 5.

## Step 2: Quick check — process tasks

REMOVE if the summary indicates a process/tracking task:

- "Support Matrices" + "Review" — review checklist, no code change
- "Doc audit" or "REMOVE old known issues" — doc cleanup task
  that produced no changes (even if Closed/Done)

## Step 3: Check issue links

**DFBUGS links:** Look at the issuelinks from Step 1 for any key
starting with "DFBUGS-". A linked DFBUGS issue is strong evidence
of a real downstream fix. Check its status:

```bash
acli jira workitem view DFBUGS-XXXX --fields "status" --json </dev/null
```

DFBUGS status "MODIFIED" or "ON_QA" = fix exists. KEEP.

## Step 4: Search for the actual fix

Most ACM Jiras have no linked PRs and upstream commits don't reference
ACM issue keys. You need to search by keywords.

**Important:** Jira status is unreliable. An issue may show "In
Progress" or "Unresolved" even when a fix has already been committed.
Trust code evidence over Jira status.

### 4a. GitHub PRs

```bash
gh search prs "${ISSUE_KEY}" --owner submariner-io --json title,url,repository --limit 5
gh search prs "${ISSUE_KEY}" --owner stolostron --json title,url,repository --limit 5
```

### 4b. Git history (most reliable)

Pick keywords from the summary, but think about what the CODE fix
would be called, not just the bug report wording. Use `-i` for
case-insensitive:

```bash
cd ~/go/src/submariner-io/submariner
git log origin/release-${VERSION_MAJOR_MINOR} --oneline -i --grep="<keyword>" | head -5

cd ~/go/src/submariner-io/submariner-operator
git log origin/release-${VERSION_MAJOR_MINOR} --oneline -i --grep="<keyword>" | head -5

cd ~/go/src/submariner-io/lighthouse
git log origin/release-${VERSION_MAJOR_MINOR} --oneline -i --grep="<keyword>" | head -5

# Other repos if relevant:
cd ~/go/src/submariner-io/shipyard      # nettest
cd ~/go/src/submariner-io/subctl
cd ~/go/src/submariner-io/cloud-prepare
cd ~/go/src/submariner-io/admiral
```

**Keyword examples** (think about what the fix touches, not the bug
report title):

- "HCP Ingress fails after gateway reboot" → grep "OVN", "route",
  "reconcil" (the fix is about OVN route reconciliation)
- "connection degraded (status=connecting)" → grep "HA", "passive",
  "graceful" (the fix is about HA gateway status)
- "Update cpe labels" → grep "cpe", "CPE"

When you find a potentially matching commit, read its full message:

```bash
git log --format="%B" <commit-hash> | head -15
```

### 4c. Cross-squad issues

If the issue has multiple components (e.g., "Multicluster Networking",
"Observability", "QE"), check whether the fix is in Submariner
core repos or only in the addon repo (built separately):

```bash
gh search prs "<keywords>" --repo stolostron/submariner-addon --json title,url --limit 3
```

If the fix is ONLY in stolostron/submariner-addon and you found
nothing in submariner-io repos (4b), REMOVE — addon is built
separately and not part of these releases.

### 4d. Make the call

- DFBUGS tracker with MODIFIED/ON_QA: **KEEP**
- Matching commits or PRs in submariner-io repos: **KEEP**
- Issue describes a Submariner bug even without linked evidence
  (fix may use different wording): **KEEP**
- Status "New" with no links and no matching code: **REMOVE**
- Process/tracking task with no code change: **REMOVE**
- Fix only in stolostron/submariner-addon: **REMOVE**
- Uncertain: **KEEP** — err on inclusion

## Step 5: Documentation issues

For issues with component "Documentation", check if a doc PR exists:

```bash
gh search prs "${ISSUE_KEY}" --repo stolostron/rhacm-docs --json title,url --limit 5
```

- PRs found in rhacm-docs about Submariner topics: **KEEP**
- Status "New", Unresolved, no PRs: **REMOVE** — doc not written yet
- Doc audit/cleanup (not new content): **REMOVE**

## Step 6: Output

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
