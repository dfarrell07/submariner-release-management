# CLAUDE.md

## 1. Configure Downstream (Y-stream only)

@.agents/workflows/configure-downstream.md

## 2. Create Upstream Release Branch (Y-stream only)

@.agents/workflows/create-release-branch.md

## 3. Fix Tekton Config PRs (Y-stream only)

@.agents/workflows/fix-tekton-prs.md

## 4. Update Tekton Tasks and Resolve EC Violations

@.agents/workflows/fix-ec-violations.md

## 5. Scan for CVEs

@.agents/workflows/scan-cves.md

## 6. Cut Upstream Release

@.agents/workflows/cut-upstream-release.md

## 7. Update Bundle SHAs

@.agents/workflows/update-bundle-shas.md

## 8. Create Downstream Stage Release

@.agents/workflows/create-release.md

## 9. Update FBC with Stage Release

@.agents/workflows/update-fbc-stage.md

## 10. Create FBC Stage Release

@.agents/workflows/create-fbc-stage-release.md

## 11. Share FBC with QE

@.agents/workflows/share-fbc-with-qe.md

## 12. Add or Verify Release Notes

@.agents/workflows/add-release-notes.md

## 13. Create Downstream Prod Release

@.agents/workflows/create-prod-release.md

## 14. Update FBC with Prod Release

**Skipped** - prod FBC releases reuse stage catalog (same snapshots)

## 15. Create FBC Prod Release

@.agents/workflows/create-fbc-prod-release.md
