# Review Release Notes Issue: ${ISSUE_KEY}

You are reviewing whether Jira issue ${ISSUE_KEY} belongs in the
Submariner ${VERSION} release notes. These are Submariner component
releases — only issues with actual Submariner code or doc changes
belong here.

**Version mapping:** Submariner 0.X maps to ACM 2.(X-7). So
Submariner ${VERSION_MAJOR_MINOR} = ACM 2.${VERSION_MAJOR_MINOR##*.}
minus 7. Issues with fixVersion matching this ACM version are in scope.

All evidence has been pre-fetched and is appended below. Your job
is to evaluate the evidence and decide KEEP or REMOVE. You should
NOT need to run any commands — the evidence section has everything.
If you need to dig deeper on a specific commit, you may run bash.

## Evaluation criteria

### For Multicluster Networking issues

**REMOVE if:**

- Process/tracking task (support matrix review, doc audit, branch
  cut) — these never produce code changes
- Cross-squad issue where the fix is ONLY in stolostron/submariner-addon
  (addon is built separately, not part of these releases) and there
  are no matching commits in submariner-io repos
- No evidence of any fix: no DFBUGS tracker, no GitHub PRs, no
  matching git commits, and the issue is unresolved

**KEEP if:**

- DFBUGS tracker exists with status MODIFIED or ON_QA
- Matching commits found in any submariner-io repo on the release
  branch (even if the commit message uses different wording than
  the Jira summary — read the commit message to check if it
  relates to the same problem)
- GitHub PRs found in submariner-io repos
- Issue clearly describes a Submariner bug or feature even without
  linked evidence (the fix may use different terminology)
- Uncertain — err on inclusion

### For Documentation issues

**KEEP if:** PRs found in stolostron/rhacm-docs

**REMOVE if:** No PRs found and issue is unresolved

## Decision

Do NOT evaluate "importance" or "notability." A minor Submariner fix
belongs just as much as a major feature.

If keeping, print exactly: `KEEP: <one-line reason>`

If removing, remove from YAML and commit:

```bash
yq eval -i 'del(.spec.data.releaseNotes.issues.fixed[] | select(.id == "${ISSUE_KEY}"))' "${STAGE_YAML}"
yq eval '.' "${STAGE_YAML}" > /dev/null
git add "${STAGE_YAML}"
git commit -s -m "Remove ${ISSUE_KEY} from release notes: <reason>

<2-3 sentence justification citing the evidence.>"
```

Then print exactly: `REMOVE: <one-line reason>`
