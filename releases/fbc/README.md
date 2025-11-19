# FBC Release YAMLs

This directory contains Release CRs for File-Based Catalog (FBC) deployments to stage and production.

## Directory Structure

```text
fbc/
├── 4-14/           # OCP 4.14 (may be EOL)
│   ├── stage/
│   └── prod/
├── 4-15/           # OCP 4.15 (may be EOL)
│   ├── stage/
│   └── prod/
├── 4-16/           # OCP 4.16 (active)
│   ├── stage/
│   └── prod/
├── 4-17/           # OCP 4.17 (active)
│   ├── stage/
│   └── prod/
├── 4-18/           # OCP 4.18 (active)
│   ├── stage/
│   └── prod/
├── 4-19/           # OCP 4.19 (active)
│   ├── stage/
│   └── prod/
└── 4-20/           # OCP 4.20 (active)
    ├── stage/
    └── prod/
```

## Organization

**By OpenShift Version:** FBCs are organized by OCP version (not Submariner version) because each OCP release has its own catalog application.

**Stage vs Prod:**

- `stage/`: Releases to internal testing environment for QE validation
- `prod/`: Releases to customer-facing registries (registry.redhat.io)

## File Naming Convention

```text
submariner-fbc-<ocp-version>-<stage|prod>-<YYYYMMDD>-<NN>.yaml
```

Examples:

- `submariner-fbc-4-20-stage-20251119-01.yaml`
- `submariner-fbc-4-20-prod-20251119-02.yaml`

## Key Differences from Component Releases

| Aspect | Component Releases | FBC Releases |
| ------ | ------------------ | ------------ |
| Organization | By Submariner version (0-20, 0-21) | By OCP version (4-16, 4-17, etc.) |
| Components | 9 per snapshot | 1 per snapshot |
| Release Notes | Detailed CVE tracking, issues list | Simple template from ReleasePlan |
| CVE Tracking | Yes (RHSA/RHBA/RHEA) | No (catalogs can't have CVEs) |
| Frequency | 1 per Submariner release | Multiple per Submariner release (one per OCP version) |

## Workflows

- **Create Stage:** `.agents/workflows/create-fbc-stage-release.md`
- **Create Prod:** `.agents/workflows/create-fbc-prod-release.md`
- **Update Catalog:** `.agents/workflows/update-fbc-stage.md`, `.agents/workflows/update-fbc-prod.md`

## Example Release YAML

```yaml
---
apiVersion: appstudio.redhat.com/v1alpha1
kind: Release
metadata:
  name: submariner-fbc-4-20-stage-20251119-01
  namespace: submariner-tenant
  labels:
    release.appstudio.openshift.io/author: 'dfarrell07'
spec:
  releasePlan: submariner-fbc-release-plan-stage-4-20
  snapshot: submariner-fbc-4-20-tbsd9
  # Note: No spec.data.releaseNotes - inherited from ReleasePlan
```

## Active OCP Versions

As of November 2025, active OCP versions with recent snapshots:

- 4-16, 4-17, 4-18, 4-19, 4-20

Older versions (4-14, 4-15) may be EOL - verify before releasing.

## Related Components

- **FBC Repo:** <https://github.com/stolostron/submariner-operator-fbc>
- **Konflux Applications:** `submariner-fbc-4-14` through `submariner-fbc-4-20`
- **ReleasePlans:** `submariner-fbc-release-plan-{stage,prod}-4-X`
- **Snapshots:** `submariner-fbc-4-X-xxxxx`
