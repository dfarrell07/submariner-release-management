# Submariner FBC rollout to OCP 5.0

**Status, December 16, 2026:** `5-0` is active in `scripts/lib/fbc-scope.sh`. Its
first production release was Submariner 0.25.0 on November 4, 2026.

Execution observations below are dated October 26, 2026. Tracking: [ACM-48200][delivery]. Release management
owns the automated installation test; QE follows the normal stage handoff.
Use the [onboarding workflow][onboarding] for mechanics. Keep one candidate
record linked from ACM-48200: bundle/channel, source SHA, push build, snapshot,
image, lifecycle reference, test results, release identities and QE approval.

**Terms.** The *candidate build* is the one push build of the 5.0 catalog being
qualified, and the *candidate record* is the ACM-48200 notes that identify it. A
rebuild creates a new candidate build and a new record. The OCP update channel is
always written `candidate-5.0`, never just "candidate". ITS means integration test
scenario; PaC means Pipelines as Code; IIB means index image build.

Name these owners in ACM-48200 now, because later sections depend on them: the
reviewer for the cluster-profile change, the owner of the Pyxis FBC opt-in, and the
QE approver.

The October 26 candidate was Submariner **0.24.1**, channel **stable-0.24**, for
OCP **5.0**. A later [0.25.0 stage record](../releases/fbc/5-0/stage/submariner-fbc-5-0-0-25-0-stage-20261102-01.yaml)
is now committed. That YAML alone proves preparation, not application, installation,
QE approval or publication. Select the intended release version and candidate record
before executing this runbook; replace every version, channel and snapshot example
below consistently and refresh the live prerequisites.

For the October 26 candidate, [FBC PR #81][catalog] merged the catalog and tooling;
[FBC PR #82][pipelines] merged the four-platform build (`amd64`, `arm64`,
`ppc64le`, `s390x`) using the OCP 5 RHEL9 registry base and lifecycle injection.
Confirm the intended bundle digest against the approved component release
before qualification. Product compatibility and lifecycle-support changes
remain separate.

Status as of October 26, 2026. Tenant resources and admissions have reconciled.
FBC PR #82 merged as `13b7416`; its push build produced snapshot
`submariner-fbc-5-0-20261026-144157-000` and image digest
`sha256:6bd0ce2161ac…` (the [PR build][pr-build] for head `897c64a` had already passed on all four platforms).
The [cluster-profile PR][profile] and [helper PR #120][helper] were open at that
cutoff. By November 3, #120 and [FBC PR #86][lifecycle-builds] had merged October 27,
and the cluster-profile change October 29. Use the merged helper and verify live
profile access and the selected build; merged prerequisites do not qualify a candidate.

The optional operator scenario now creates its PipelineRun: the tenant fix
removing `CHANNEL_NAME` (release-data !24109) is deployed, and the first push
run completed `get-unreleased-bundle` (channel `stable-0.24`, the 0.24.1 bundle) and
`pick-cluster-params` (OCP 5.0, amd64). `provision-cluster` then failed
validation: `konflux cluster "kflux-prd-rh02" and tenant "submariner-tenant"
don't own the cluster profile "aws-konflux-prod"`
(`EphemeralClusterValidationFailure`). The task kept polling the
`InitializationFailed` phase for its full 2-hour timeout and exited 255, so the
scenario ended `TestFail`. That is a profile-ownership failure addressed by
the later cluster-profile PR; it is not installation evidence and says nothing yet
about the OCP release. The `stable-5.0` update graph still has no nodes
(`candidate-5.0` has releases, for example `5.0.0-rc.7`). Refresh these
observations when executing the plan.

## 1. Reconcile tenant resources and admissions

[Release-data !23786][tenant] merged both tenant resources and admissions.
Live account ownership, credential bindings and stage/prod admission matching
were verified on October 26. Keep autorelease disabled.

The tenant follow-up removing the entire `CHANNEL_NAME` parameter from the 5.0
operator scenario (release-data !24109) has merged and reconciled, and the
first push run confirmed it: the scenario now creates its PipelineRun instead
of failing admission. Reviewed integration-service source converts an empty ITS
value to JSON `null`; server controls reproduced the same admission error for
null. Omission uses the upstream pipeline's empty-string default and preserves
catalog-default selection. Removing only the value is insufficient. Keep this
shape in any regenerated manifest.

For any new build, recheck the 5.0 Application, Component, ImageRepository,
build-account ownership and image-push secret bindings. Check the registry
credential binding on `konflux-integration-runner` and confirm authenticated
pulls in the eventual test. ServiceAccount existence alone is insufficient.
Reconcile any bot-generated pipeline PR with #82 rather than merging two
competing pipeline definitions.

Release qualification needs the recorded candidate push build below. Both
stage/prod ReleasePlans must remain matched before live verification and
release.

Verify cluster-profile access and OCP 5 release availability before installation.
Build readiness and installation have separate gates.

## 2. Build and identify the candidate

**Required for release:** every build must include the `fbc-inject-lifecycle-oci-ta`
task. Snapshots built without it, such as the Pipelines as Code (PaC) push snapshots
from `main` before FBC #86 merged, need a rebuild before a production release. The
0.23.4 stage replacement builds of October 12 already include it.

Before merging the candidate source, record whether all intended bundle and
operand digests can be pulled from production or need approved 0.24 stage
mirrors. Verify mappings and pull access if mirrors are needed. The install
pipeline reads `.tekton/images-mirror-set.yaml` at that SHA; the October 26
source targeted 0.23 only. The first push run was given that 0.23 mirror set, but it
failed before any bundle or operand pull, so pull behavior is unobserved. Both
5.0 catalog bundles are `registry.redhat.io` digests and the mirrors use
`AllowContactingSource`; record the actual pull behavior of the installing run
rather than assuming it. Any change to `images-mirror-set.yaml` triggers new
builds of every FBC pipeline, including 5-0, and so replaces the candidate build.

Build PipelineRuns are short-lived. The push run for `13b7416`
(`submariner-fbc-5-0-on-push-lcghf`) and its operator-test run were already gone
from the cluster a few hours after they finished, before any of this evidence
could be captured. The snapshot, its recorded image digest and the lifecycle
artifact tag `13b7416f64ac909538ac5ec818ffcad7491f17ae.lifecycle` remain in
quay, but the helper needs the build's live resolved spec, and retained
check/image evidence alone cannot satisfy it. Treat `13b7416` as unverifiable
unless a reviewed Tekton Results (or equivalent) path recovers its run.

**Task-pin expiry dates are a hedge, not a deadline.** Conforma's legacy
trusted-task list marks several pins with an `expires_on` date (checked October 26):
`init` on 2026-11-16 and `git-clone-oci-ta`, `build-image-index` (an 11-18 record
also exists) and `fbc-inject-lifecycle-oci-ta` on 2026-11-22 in the merged 5.0
pipelines, and from 2026-10-30 in the 4.x pipelines before FBC #86 merged. They did
not block release under the policy inspected October 26: `fbc-standard` and `fbc-stage` load
`policy-data`, which has `trusted_task_rules_enabled: true`, and when rules data is
present the policy checks task versions against allow and deny rules and does not
consult the expiry list. If that flag were false or the rules empty, the policy
would fall back to the list, which is the one way the dates start to matter. The
policy references float (`:konflux`, `:latest`), so re-read the flag and the deny
rules before each release.

To refresh the pins anyway, take the current non-expiring digests from Conforma's
trusted-task data (`quay.io/konflux-ci/tekton-catalog/data-acceptable-bundles`), not
from this plan, in a standalone FBC change. Merging it starts a 5.0 push build, so
time it with the candidate build below; an earlier build is not the candidate build.

**Getting the candidate build.** The candidate build is the build recorded in the
candidate record: `13b7416` only if its run is recovered as above, otherwise the
first build made by these steps.

1. Confirm live profile access and OCP release availability: `stable-5.0` needs
   nodes, or an approved test using the `candidate-5.0` OCP channel must be ready.
   Use the merged #120 helper.
2. Merge a commit to `main` that touches the 5.0 build files. A rebuild needs such a
   commit; a retest comment on a pushed commit does not count, because its snapshot
   is not labelled as a push event.
3. Capture the push PipelineRun, TaskRuns, logs and the lifecycle artifact digest
   immediately after the build completes.
4. Rerun the scenario on that push snapshot, then run `verify-live`, the same day.
   If that is not possible, first establish a Tekton Results path.
5. Record the new candidate record (source SHA, snapshot, image, lifecycle digest and
   `FBC_EXPECTED_COMMIT`). Each rebuild replaces it, and every gate repeats.

FBC PR #82 has merged and its gating checks passed at the merged head.
Verify all four platforms, effective build arguments, OCP base annotations,
catalog validation and lifecycle-task execution using the onboarding workflow.
Retain resolved task/image identities and the policy used by the build.

Obtain `lifecycle.json` from the candidate push build's digest-pinned lifecycle
`SOURCE_ARTIFACT`. Check TaskRun ownership, successful injection `TEST_OUTPUT`
and resolved task/image pins; review the lifecycle contents and retain the
artifact digest and file SHA256. Review the contents against the catalog: the
reference taken from the `13b7416` build lists versions 0.13 to 0.20 and 0.22 but
none for 0.23 or 0.24, the only versions the 5.0 catalog shipped at that source,
while the verifier
checks only the schema, the package and a non-empty version list. Record any such
gap as an open lifecycle-data issue ([OPGM-364][lifecycle]) or require an entry for
each bundle in the catalog. Do not extract the reference from the catalog
image under test. Reference provenance and support policy are manual review
inputs, not claims established by the content verifier.

The merged #120 helper checks omitted default-channel parameters,
required operator-test labels and exact source/reference content.
Use it and the updated workflow for `verify-live` with
`--expected-lifecycle` pointing to the reviewed candidate push reference.

## 3. Qualify installation and catalog contents

Actual provisioning requires [cluster-profile access][profile] and an available
requested OCP release, checked in that order because the profile check fails
first: without access the claim is rejected within a second
(`don't own the cluster profile "aws-konflux-prod"`) yet the task polls for its
full 2-hour timeout before exiting 255. Provisioning runs only on push events;
the PR-event `TestPassed` skips every install task, so it proves nothing here.
The reviewed upstream pipeline requests `stable`;
recheck `stable-5.0` (its graph had no nodes on October 26) rather than
assuming GA makes it available. If earlier
testing is needed, separately review a temporary pipeline copy that requests the
`candidate-5.0` OCP channel, and a tenant resolver revision, selecting an approved exact prerelease with a
removal plan. Verify the observed cluster version matches that selection.
Tenant `CHANNEL_NAME` selects the OLM channel, not the OCP release channel.

Require successful intended-bundle selection, provisioning and deployment.
For the upstream path, inspect `get-unreleased-bundle`, `pick-cluster-params`,
`provision-cluster` and `deploy-operator`. Record the bundle digest/channel,
installed CSV and the cluster's observed **5.0.x** version from test artifacts.
PR-event skips, empty-result push no-ops and fallback 4.x clusters do not
satisfy this gate. The install task also pushes its workspace (gathered cluster
resources, CSV and InstallPlan dumps) to `<OCI_REF>:<source-sha>-<taskrun-uid>` in
the FBC component's quay repository, which outlives the pruned run; pull it after
a run that reaches that step and look for the cluster version. Its contents are
not yet verified for 5.0.
If no eligible unreleased bundle remains, use a separately reviewed explicit
bundle/channel test; rerunning the unchanged selection is insufficient.

Prepare a separate tenant follow-up, including regenerated manifests, making
the live 5.0 operator scenario required (`optional: "false"`) before final
verification; review and reconcile it when the installation path is usable.
Making it required does not by itself add assurance: a push run that selects no
unreleased bundle also ends `TestPassed` without installing, so the evidence above
is still what proves installation.
Reuse a completed `TestPassed` run only if its candidate and test
definition are unchanged and the installation evidence above is present.
Otherwise, after existing tests finish, rerun the scenario on the recorded
push snapshot (not a new build, and never a PR-event snapshot, which skips
installation) using [Konflux instructions][rerun]; confirm its snapshot/scenario identities and
successful completion. Retain resolved wrapper/pipeline/StepAction revisions
and image digests; their Git resolver chain follows `main`.

Then run the merged helper's live verification for the recorded source SHA and
reviewed lifecycle reference. Require its reported snapshot/image and that
snapshot's linked build PipelineRun to match the candidate record. Stop on
mismatch. A replacement must pass the build and installation gates with its
own lifecycle and test evidence. Require matched admissions, account bindings,
completed successful tests and exact source/reference content on all four
platforms, alongside the actual installation evidence above.

## 4. Stage the pinned candidate and hand it to QE

Follow [stage creation][stage], scoped to `0.24.1` and `--ocp 5.0`. Pin both
`FBC_EXPECTED_COMMIT` and `FBC_EXPECTED_SNAPSHOTS` to the recorded candidate:
the commit is the 40-character SHA, and the snapshots are a JSON map keyed by the
hyphenated OCP ID, for example
`FBC_EXPECTED_SNAPSHOTS='{"5-0":"submariner-fbc-5-0-<timestamp>"}'`. Production
creation does not read either pin.
Inspect the generated Release's exact name, plan and snapshot; use that file
for [application][apply] and [completion checks][check], not an mtime lookup.

Require the exact stage Release to finish `Released=True/Succeeded` with no
policy violations and no production-index publication. Follow the
[QE handoff][qe] for the released fragment and intended bundle/channel, using
the verified mirrors if needed. Compare any URL-helper result with that exact
Release, snapshot and fragment; a latest-successful lookup can select another
candidate. Record these identities and artifact digests in the QE handoff, and
wait for approval of those artifacts before production.

## 5. Publish the approved snapshot and activate scope

Follow [production creation][prod], still scoped to `0.24.1` and OCP 5.0.
Confirm production bundle availability and required Pyxis FBC opt-in; this
repository has no procedure for the opt-in, so name its owner and the way to
confirm it before the production Release. The helper
selects the latest version-matched stage YAML; it does not establish QE approval.
Check that its selected stage record and the generated production Release's
snapshot are exactly the recorded QE-approved candidate before application.
If they differ, stop and reconcile rather than releasing the newer candidate.
Complete these checks before committing the first production Release YAML, and
add `5-0` to `scripts/lib/fbc-scope.sh` in that same commit (`make test-fbc-scope`
fails on a catalog with production Releases that is not listed).

Verify the exact production Release succeeds, then inspect the actual v5.0
index for the approved bundle digest and intended channel. A printed URL or
version-named catalog file alone is insufficient. Confirm production bundle
and operand pulls resolve without stage mirrors, then complete the normal
QE/tracker closeout. Retain release, snapshot, IIB (index image build) and lifecycle evidence for
[OPGM-364][lifecycle]; check its criteria before closure. Compatibility changes
under [OPGM-261][compatibility] remain separate work.

## Failure and rollback

If a stage Release fails policy or QE rejects the artifacts, do not edit the
candidate record in place: fix the cause, build again, and restart sections 2 to 4
with a new record. A failed or mistaken production Release is fixed forward:
keep `5-0` active, and move it to `FBC_RETIRED_OCP_VERSIONS` only if the catalog is
truly no longer a release target. Treat a published bad bundle as a new release
problem (a new bundle version) rather than something this plan reverses. If OCP 5.0 GA slips, nothing here
expires: hold at the last completed gate and rerun the checks in the order above
when the install path becomes usable.

[delivery]: https://redhat.atlassian.net/browse/ACM-48200
[catalog]: https://github.com/stolostron/submariner-operator-fbc/pull/81
[pipelines]: https://github.com/stolostron/submariner-operator-fbc/pull/82
[pr-build]: https://konflux-ui.apps.kflux-prd-rh02.0fk9.p1.openshiftapps.com/ns/submariner-tenant/pipelinerun/submariner-fbc-5-0-on-pull-request-npbx4
[profile]: https://github.com/openshift/release/pull/87176
[helper]: https://github.com/stolostron/submariner-release-management/pull/120
[lifecycle-builds]: https://github.com/stolostron/submariner-operator-fbc/pull/86
[tenant]: https://gitlab.cee.redhat.com/releng/konflux-release-data/-/merge_requests/23786
[rerun]: https://konflux-ci.dev/docs/testing/integration/rerunning/
[lifecycle]: https://redhat.atlassian.net/browse/OPGM-364
[compatibility]: https://redhat.atlassian.net/browse/OPGM-261
[onboarding]: ../.agents/workflows/add-fbc-ocp-version.md
[stage]: ../.agents/workflows/create-fbc-stage-release.md
[apply]: ../.agents/workflows/apply-fbc-releases.md
[check]: ../.agents/workflows/check-fbc-releases.md
[qe]: ../.agents/workflows/share-with-qe.md
[prod]: ../.agents/workflows/create-fbc-prod-release.md
