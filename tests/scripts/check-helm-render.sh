#!/usr/bin/env bash
# Render the Helm values the module sends to helm_release.n8n against the chart
# version that release pins. Requires Terraform, Helm, jq and network access to
# the chart registry. No AWS or cluster credentials.
#
# Why this exists: helm_release.values is unknown under plan mocks, so the
# plan-time suites cannot see the values the module hands to Helm, and #206's
# chart render failures surfaced only on a live deploy. Chart 2.0's values
# schema is strict, so any retired, misspelt or misplaced key fails the apply.
#
# Each target below has a tests/helm-render.tftest.hcl that pins the computed
# values the values map reads (override_resource / override_data /
# override_module), which makes helm_release.n8n's planned `values` known. This
# script runs that file with `terraform test -verbose -json` and, for every run
# that plans the release, lifts the planned values, repository and version out
# of the plan and runs `helm template` on them. The chart version is read from
# the release, not from the module default, so a run that sets its own
# n8n_chart_version is rendered against that chart.
#
# Targets:
#   .               the module itself, one run per group of inputs that changes
#                   the values' shape. This is where coverage lives.
#   examples/small  a real caller's wiring, at module defaults.
#   examples/medium a real caller's wiring, with the sizing-tier overrides.
# The other examples are deliberately not targets: they add no value shapes
# the root runs don't already render.
#
# It proves the values render. It does not prove the rendered objects are
# accepted by a cluster, and it checks nothing about the AWS side. It also
# cannot catch a typo the chart's schema doesn't check: env var names under
# env.* (only their format is checked), or the contents of extraVolumes,
# dnsConfig, podAnnotations and the KEDA trigger metadata. The plan-time
# asserts on the module's locals are what cover those.
#
# Usage: check-helm-render.sh [target ...]   (default: every target above)
# N8N_CHART_DIR: render against a local chart checkout instead of pulling the
# release's version, for a chart still in review. Resolved before this script
# cd's to the repo root. Every run is rendered against that one chart.
set -euo pipefail
if [[ -n "${N8N_CHART_DIR:-}" ]]; then
  chart_dir_arg=$N8N_CHART_DIR
  N8N_CHART_DIR="$(cd "$chart_dir_arg" && pwd)" || { echo "N8N_CHART_DIR not found: $chart_dir_arg" >&2; exit 1; }
fi
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
# shellcheck source=SCRIPTDIR/lib/tf-defaults.sh
source tests/scripts/lib/tf-defaults.sh
default_repository=$(read_default n8n_chart_repository variables.tf)
for tool in terraform helm jq; do
  command -v "$tool" >/dev/null || { echo "Required tool missing: $tool" >&2; exit 1; }
done

ALL_TARGETS=(. examples/small examples/medium)
targets=("$@")
((${#targets[@]})) || targets=("${ALL_TARGETS[@]}")

# The veksh/godaddy-dns provider requires credentials even in plan-time tests.
export GODADDY_API_KEY="${GODADDY_API_KEY:-stub}" GODADDY_API_SECRET="${GODADDY_API_SECRET:-stub}"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failed=()
skipped=()

# render <label> <file holding one helm_release change as JSON>
render() {
  local label=$1 change=$2 repository version namespace chart chart_dir objects
  if ! jq -e '.after.values[0] != null and (.after_unknown.values // [true] | .[0] | not)' "$change" >/dev/null; then
    echo "FAIL: $label: helm_release.n8n values are still unknown at plan; a value the values map reads needs an override in that tests/helm-render.tftest.hcl" >&2
    failed+=("$label")
    return
  fi
  jq -r '.after.values[0]' "$change" > "$change.values.yaml"
  repository=$(jq -r '.after.repository' "$change")
  version=$(jq -r '.after.version' "$change")
  namespace=$(jq -r '.after.namespace // "n8n"' "$change")

  if [[ -n "${N8N_CHART_DIR:-}" ]]; then
    chart="$N8N_CHART_DIR"
    version="local"
  else
    chart_dir="$tmp/chart-$(printf '%s' "$repository@$version" | tr -c 'A-Za-z0-9.-' _)"
    if [[ ! -d "$chart_dir" ]]; then
      # OCI registries take the chart reference directly; a classic HTTP
      # repository needs --repo.
      local ref=("$repository/n8n")
      [[ "$repository" == oci://* ]] || ref=(n8n --repo "$repository")
      if ! helm pull "${ref[@]}" --version "$version" --untar --untardir "$chart_dir" >/dev/null 2> "$change.pull.err"; then
        rm -rf "$chart_dir"
        # The root worker_pools run pins a `preview.` chart that upstream has
        # not published yet. That run, at the module's default repository and
        # failing on exactly that tag's missing manifest, is the only absence
        # tolerated. The repository check matters because GHCR answers a
        # missing repository with the same "not found" when the client is
        # logged in (anonymously it is 403 denied). Anything else (another
        # run, another repository, an unreachable registry, an auth failure)
        # is a broken pin and fails.
        if [[ "$label" == module/worker_pools && "$version" == *-preview.* \
              && "$repository" == "$default_repository" && "$repository" == oci://* ]] \
          && grep -qF "${repository#oci://}/n8n:$version: not found" "$change.pull.err"; then
          echo "SKIP: $label: chart $version is not published to $repository yet (see N8N_CHART_DIR to render against a local checkout)"
          skipped+=("$label")
        else
          echo "FAIL: $label: could not pull chart $version from $repository:" >&2
          sed 's/^/  /' "$change.pull.err" >&2
          failed+=("$label")
        fi
        return
      fi
    fi
    chart="$chart_dir/n8n"
  fi

  if helm template n8n "$chart" --namespace "$namespace" -f "$change.values.yaml" > "$change.rendered.yaml" 2> "$change.helm.err"; then
    objects=$(grep -c '^kind:' "$change.rendered.yaml" || true)
    echo "PASS: $label renders against chart $version ($objects objects)"
  else
    echo "FAIL: $label: helm template rejected the values against chart $version:" >&2
    sed 's/^/  /' "$change.helm.err" >&2
    failed+=("$label")
  fi
}

for target in "${targets[@]}"; do
  name=${target#examples/}
  [[ "$target" == . ]] && name=module
  work="$tmp/$name"
  mkdir -p "$work"
  if [[ ! -f "$target/tests/helm-render.tftest.hcl" ]]; then
    echo "FAIL: $name: no $target/tests/helm-render.tftest.hcl" >&2
    failed+=("$name")
    continue
  fi
  log="$work/test.json"
  if ! (cd "$target" && terraform init -backend=false -input=false >/dev/null \
      && terraform test -filter=tests/helm-render.tftest.hcl -verbose -json) > "$log" 2> "$work/test.err"; then
    echo "FAIL: $name: terraform test failed" >&2
    # A run fails on an error, or on any `check` block whose assertion fails
    # (terraform test promotes those warnings to failures).
    jq -r 'select(.type == "diagnostic" and (.diagnostic.severity == "error" or (.diagnostic.summary | test("^Check block"))))
           | "  " + (.["@testrun"] // "-") + ": " + .diagnostic.summary + ": " + ((.diagnostic.detail // "") | .[0:400])' "$log" 2>/dev/null | head -20 >&2 || true
    cat "$work/test.err" >&2
    failed+=("$name")
    continue
  fi

  # One name per run that planned helm_release.n8n, wherever the target nests
  # the module. Run names are HCL identifiers, so they are safe as file names.
  jq -r 'select(.type == "test_plan") | .["@testrun"] as $run
         | .test_plan.resource_changes[]
         | select(.type == "helm_release" and .name == "n8n") | $run' "$log" > "$work/runs"
  if [[ ! -s "$work/runs" ]]; then
    echo "FAIL: $name: no run planned helm_release.n8n" >&2
    failed+=("$name")
    continue
  fi
  dupes=$(sort "$work/runs" | uniq -d)
  if [[ -n "$dupes" ]]; then
    echo "FAIL: $name: more than one helm_release.n8n in run(s): $dupes" >&2
    failed+=("$name")
    continue
  fi
  while read -r run; do
    jq -c --arg run "$run" 'select(.type == "test_plan" and .["@testrun"] == $run)
         | .test_plan.resource_changes[]
         | select(.type == "helm_release" and .name == "n8n") | .change' "$log" > "$work/$run.json"
    render "$name/$run" "$work/$run.json"
  done < "$work/runs"
done

if ((${#skipped[@]})); then
  echo "NOTE: not rendered: ${skipped[*]}" >&2
fi
if ((${#failed[@]})); then
  echo "FAILED: ${failed[*]}" >&2
  exit 1
fi
