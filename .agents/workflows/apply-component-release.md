# Apply Component Release

**Used by:** Step 10 (stage), Step 16 (prod)

## Process

Apply component YAML to cluster.

**Repo:** `~/konflux/submariner-release-management`

## Apply Release

Agent provides user with commands. `make apply` validates the release file (schema,
cluster references, bundle images, CVEs) and applies it only if that passes:

```bash
# For stage (Step 10):
make apply FILE=releases/0.Y/stage/submariner-0-Y-Z-stage-YYYYMMDD-01.yaml
make watch NAME=submariner-0-Y-Z-stage-YYYYMMDD-01

# For prod (Step 16):
make apply FILE=releases/0.Y/prod/submariner-0-Y-Z-prod-YYYYMMDD-01.yaml
make watch NAME=submariner-0-Y-Z-prod-YYYYMMDD-01
```

Placeholders to replace: `0.Y` = Y-stream (e.g., `0.21`), `0.Y.Z` = full version (e.g., `0.21.2`),
`0-Y-Z` = full version with dashes (e.g., `0-21-2`), `YYYYMMDD` = date from create step.

## Done When

Release running on cluster and completes successfully.

```bash
# Verify release exists and completed
oc get release submariner-0-Y-Z-{stage,prod}-YYYYMMDD-01 -n submariner-tenant
```

**Stage:** Bundle now available in stage registry for Step 11 (catalog update).

**Prod:** Bundle now available in prod registry.
