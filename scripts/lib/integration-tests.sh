#!/usr/bin/env bash
# Select the newest branch-build snapshot from a SnapshotList on stdin.
# A merged push can carry its PR label. A retest needs a push pipeline and no PR label.
# Manual assembly is not a Konflux build; only an explicitly named snapshot
# (optional second argument) may bypass that exclusion.
component_snapshot_candidates() {
  jq -ce --arg app "$1" --arg snapshot "${2:-}" '
    if (.items | type) != "array" then error("invalid SnapshotList") else
      [.items[] | select(.spec.application == $app) |
       select(.metadata.name == $snapshot or
         (.metadata.labels // {} | has("submariner.io/manual-assemble") | not)) |
       select(.metadata.labels["pac.test.appstudio.openshift.io/event-type"] as $event |
         $event == "push" or $event == "incoming" or
         ($event == "retest-all-comment" and
          (.metadata.labels | has("pac.test.appstudio.openshift.io/pull-request") | not) and
          (.metadata.labels["pac.test.appstudio.openshift.io/original-prname"] // "" | endswith("-on-push"))))] |
      sort_by(.metadata.creationTimestamp) | reverse
    end'
}

latest_component_snapshot() {
  component_snapshot_candidates "$1" | jq -ce '.[0] // empty'
}

# Empty output means the snapshot or its bundle image could not be read.
_bundle_digest() {
  local image
  image=$(oc get snapshot "$1" -n submariner-tenant \
    -o jsonpath="{.spec.components[?(@.name==\"$2\")].containerImage}" 2>/dev/null) || return 0
  grep -oE 'sha256:[a-f0-9]+' <<< "$image" || true
}

# Kubernetes creationTimestamp is UTC RFC3339. Return 2 if either time is unreadable.
snapshot_created_after() {
  local chosen source
  chosen=$(oc get snapshot "$1" -n submariner-tenant -o jsonpath='{.metadata.creationTimestamp}' |
    jq -Rer 'fromdateiso8601') && [ -n "$chosen" ] || return 2
  source=$(oc get snapshot "$2" -n submariner-tenant -o jsonpath='{.metadata.creationTimestamp}' |
    jq -Rer 'fromdateiso8601') && [ -n "$source" ] || return 2
  [ "$chosen" -gt "$source" ]
}

# Validate the complete immutable payload for a component application.
# Args: application name (submariner-X-Y); Snapshot JSON on stdin.
component_payload_valid() {
  jq -e --arg app "$1" '
    ($app | ltrimstr("submariner-")) as $stream |
    (["submariner-operator", "submariner-gateway", "submariner-globalnet",
      "submariner-route-agent", "lighthouse-agent", "lighthouse-coredns",
      "nettest", "subctl", "submariner-bundle"] | map(. + "-" + $stream)) as $expected |
    .spec.application == $app and
    (.spec.components | type == "array" and length == ($expected | length) and
      ([.[].name] | sort == ($expected | sort)) and
      all(.[]; (.containerImage | type) == "string" and
        (.containerImage | test("^[^[:space:]@]+@sha256:[a-f0-9]{64}$"))))
  ' >/dev/null 2>&1
}

# A full component snapshot needs finished aggregate and scenario evidence,
# including exactly one enterprise-contract result. Missing/malformed data fails.
component_tests_passed() {
  jq -e '
    def condition($kind; $reason):
      [.status.conditions[]? | select(.type == $kind)] |
      length == 1 and .[0].status == "True" and .[0].reason == $reason;
    condition("AppStudioIntegrationStatus"; "Finished") and
    condition("AppStudioTestSucceeded"; "Passed") and
    (.metadata.annotations["test.appstudio.openshift.io/status"] | fromjson |
      type == "array" and length > 0 and
      all(.[];
        (.scenario | type == "string" and length > 0) and
        (.completionTime | type == "string" and length > 0) and
        (.status == "TestPassed" or .status == "TestWarning" or .status == "BuildPLRInProgress")) and
      ([.[].scenario] | length == (unique | length)) and
      ([.[] | select(.scenario | contains("enterprise-contract"))] | length == 1))
  ' >/dev/null 2>&1
}

# Read a complete Snapshot and report its enterprise-contract result. A retained
# marker is only usable with completion evidence and a successful aggregate verdict.
ec_status_from_snapshot() {
  jq -r '
    def condition($kind; $reason):
      [.status.conditions[]? | select(.type == $kind)] |
      length == 1 and .[0].status == "True" and .[0].reason == $reason;
    . as $snapshot |
    (.metadata.annotations["test.appstudio.openshift.io/status"] // "[]" | fromjson |
      [.[] | select(.scenario | contains("enterprise-contract"))]) as $ec |
    if ($ec | length) != 1 then "no-ec-result"
    elif ($ec[0].status != "TestPassed" and $ec[0].status != "TestWarning" and
          $ec[0].status != "BuildPLRInProgress") then $ec[0].status
    elif ($snapshot | condition("AppStudioIntegrationStatus"; "Finished") and
          condition("AppStudioTestSucceeded"; "Passed")) and
         ($ec[0].completionTime | type == "string" and length > 0)
    then $ec[0].status else "not-finished" end
  ' 2>/dev/null || echo "parse-error"
}
