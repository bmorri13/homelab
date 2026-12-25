#!/usr/bin/env bash
# Upgrade Trivy Operator from main's version to this branch's on a throwaway k3s, and go
# back again. After each step it must scan a new workload, with this chart's values and
# under the namespace's `restricted` Pod Security level, and write the reports Splunk reads.
#
# It proves: the operator and the Trivy server start and download the vulnerability
# database; scans finish with the expected Trivy version; the report fields the Splunk
# alerts use are there; SBOM reports stay off (they crashed k3s on 2026-11-18); and a
# revert of the merge works with the database volume the new version wrote.
# It does not prove that the reports reach Splunk.
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=../../.github/scripts/throwaway-k3s.sh
source ../../.github/scripts/throwaway-k3s.sh

release=trivy-operator ns=trivy-system
vulnerable=mirror.gcr.io/library/alpine:3.14.0 # old on purpose: it has known critical CVEs

on_failure() {
  kubectl -n $ns logs deployment/trivy-operator --tail=60 || true
  kubectl -n $ns logs statefulset/trivy-server --tail=30 || true
  kubectl get vulnerabilityreports,exposedsecretreports,configauditreports -A || true
}

chart_version() { sed -n 's/^    version: //p' "$1/Chart.yaml"; }
trivy_version() { awk '/repository: aquasec\/trivy$/ {found=1} found && /tag:/ {print $2; exit}' "$1/values.yaml"; }

check() { # <chart dir> <name>
  local trivy report
  trivy="$(trivy_version "$1")"
  say "chart $(chart_version "$1"), Trivy $trivy"
  deploy "$1" $release $ns
  kubectl -n $ns rollout status statefulset/trivy-server --timeout=300s
  kubectl -n $ns rollout status deployment/trivy-operator --timeout=300s
  kubectl create deployment "$2" -n target --image=$vulnerable --dry-run=client -o json -- sleep 1d |
    jq --arg n "$2" '.spec.template.spec.containers[0].name = $n' | kubectl apply -f - >/dev/null
  for kind in vulnerabilityreports exposedsecretreports; do
    for _ in $(seq 1 96); do
      [[ -n "$(kubectl -n target get $kind -l "trivy-operator.container.name=$2" -o name)" ]] && continue 2
      sleep 5
    done
    die "no $kind for a new workload after 8 minutes"
  done
  report="$(kubectl -n target get vulnerabilityreports -l "trivy-operator.container.name=$2" -o json | jq '.items[0]')"
  # the fields the alerts in 85_homelab_ops read
  jq -e --arg v "$trivy" '
    (.report.scanner.version == $v)
    and (.report.artifact.repository | type == "string" and length > 0)
    and (.report.artifact.tag == "3.14.0")
    and (.metadata.labels["trivy-operator.resource.namespace"] == "target")
    and (.metadata.labels["trivy-operator.resource.kind"] | length > 0)
    and (.metadata.labels["trivy-operator.resource.name"] | length > 0)
    and (.report.summary.criticalCount > 0)
    and ([.report.vulnerabilities[] | select(.severity == "CRITICAL")] | length > 0)
    and (.report.vulnerabilities | all(.vulnerabilityID and .resource and (.severity | IN("HIGH", "CRITICAL"))))
  ' <<<"$report" >/dev/null || { jq '.metadata.labels, .report.scanner, .report.artifact, .report.summary, .report.vulnerabilities[0]' <<<"$report"; die "the vulnerability report is not what Splunk expects"; }
  jq -r '"scanned by Trivy \(.report.scanner.version): \(.report.summary.criticalCount) critical, \(.report.summary.highCount) high"' <<<"$report"
  [[ -n "$(kubectl -n target get configauditreports -o name)" ]] || die "no config audit report"
  [[ -z "$(kubectl get sbomreports,clustersbomreports -A -o name)" ]] || die "SBOM reports are being written: they must stay off (values.yaml)"
}

start_k3s --disable traefik
kubectl create namespace $ns
kubectl label namespace $ns pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/enforce-version=latest
kubectl create namespace target

base_chart trivy_operator
check "$BASE" before
check . after
say "going back"
check "$BASE" back
say "ok: chart $(chart_version "$BASE") -> $(chart_version .), Trivy $(trivy_version "$BASE") -> $(trivy_version .), and back"
