## Find and Verify Release Jiras

**When:** Y-stream (0.20 → 0.21) and Z-stream (0.20.1 → 0.20.2), after QE approval, before prod release

**Goal:** Find security CVEs for a Submariner release to populate release YAML.

## Version Mapping

| Submariner | ACM   |
|------------|-------|
| 0.22       | 2.15  |
| 0.21       | 2.14  |
| 0.20       | 2.13  |
| 0.19       | 2.12  |
| 0.18       | 2.11  |
| 0.17       | 2.10  |

## Jira CLI Setup (One-Time)

1. Create a Personal Access Token at https://issues.redhat.com/secure/ViewProfile.jspa?selectedTab=com.atlassian.pats.pats-plugin:jira-user-personal-access-tokens
2. Install jira-cli: `go install github.com/ankitpokhrel/jira-cli/cmd/jira@latest`
3. Export token: `export JIRA_API_TOKEN="your-token"`
4. Initialize: `jira init --installation local --auth-type bearer --server https://issues.redhat.com --login rhn-support-tiwillia --project OCM --board none`

## Finding CVEs for a Release

Replace `ACM 2.13.0` with target ACM version (use version mapping above):

```bash
jira issue list --raw -q 'project=ACM AND labels in (Security) AND (text ~ submariner OR text ~ lighthouse OR text ~ subctl OR text ~ nettest) AND affectedVersion = "ACM 2.13.0"'
```

## Extract CVE Data

```bash
jira issue list --raw -q '...' | jq -r '.[] | {
  issue: .key,
  cve: (.fields.labels[] | select(startswith("CVE-"))),
  component: (.fields.labels[] | select(startswith("pscomponent:")) | sub("pscomponent:"; ""))
}'
```

## Component Mapping

Map Jira pscomponent to release YAML component (add version suffix):

- `rhacm2/lighthouse-coredns-rhel9` → `lighthouse-coredns-0-20`
- `rhacm2/lighthouse-agent-rhel9` → `lighthouse-agent-0-20`
- `lighthouse-coredns-container` → `lighthouse-coredns-0-20`
- `lighthouse-agent-container` → `lighthouse-agent-0-20`
- `submariner-*-container` → `submariner-*-0-20`
- `rhacm2/submariner-*-rhel9` → `submariner-*-0-20`

## Advisory Type

- **RHSA**: Has ≥1 CVE (security)
- **RHBA**: No CVEs (bug fix)
- **RHEA**: No CVEs (enhancement)

## Example

For Submariner 0.20 (ACM 2.13):

Query returns:
```
ACM-21731, CVE-2025-47950, rhacm2/lighthouse-coredns-rhel9
```

Release YAML:
```yaml
releaseNotes:
  type: RHSA
  issues:
    fixed:
      - id: ACM-21731
        source: issues.redhat.com
  cves:
    - key: CVE-2025-47950
      component: lighthouse-coredns-0-20
```

## MCP Servers (Alternative)

**Current limitation:** Official Atlassian MCP works with UAT (uat-2-2-redhat.atlassian.net) but not production (issues.redhat.com). UAT has incomplete/stale data.

**Options:**
- Official: `claude mcp add --transport sse atlassian https://mcp.atlassian.com/v1/sse`
- Alternatives: https://github.com/redhat-community-ai-tools/jira-mcp, https://github.com/redhat-community-ai-tools/jira-mcp-snowflake

**Note:** Check #forum-mcp Slack for updates.
