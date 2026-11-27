#!/usr/bin/env bash
# check-resource-addresses.sh: fail when an upgrade would silently destroy a
# resource.
#
# Without real state a plan cannot show what an upgrade replaces, but one case
# is visible from the code alone: a resource renamed (or re-keyed) without a
# `moved` block disappears from the configuration, so Terraform plans its
# destruction and the creation of a new one. For the database that is data loss.
#
# For each example, this plans the example under mocked providers at a base
# ref (default: the latest release tag) and at the working tree, lists the
# managed-resource addresses each plan creates, and fails on any address the
# base plan has and the new one lacks, unless a `moved` block in the working
# tree names it as `from` and its `to` is an address the new plan creates. The plan is a `terraform test` run built from the header of the
# example's own tests/defaults.tftest.hcl (its mock_provider blocks and
# `variables`), so each side is planned with the inputs and mocks that side's
# tests already use, and no AWS credentials are needed.
#
# What it cannot see: a replacement caused by an attribute change (a changed
# name, an immutable argument) rather than an address change, anything behind
# a toggle the example leaves off, and the base plan of an example that did
# not exist or could not plan at the base ref (reported as SKIP, not as a
# pass). It is a guard for the most dangerous case, not an upgrade rehearsal.
#
# Requires: terraform, git, bash, awk, sed. Run from anywhere in the repo.
#
# Usage: tests/scripts/check-resource-addresses.sh [BASE_REF]
#   BASE_REF defaults to the highest X.Y.Z (or vX.Y.Z) tag. In CI the checkout
#   must include tags (fetch-depth: 0).
# Exit: 0 clean (or nothing comparable), 1 removed addresses without a `moved`
#   block, 2 the check could not run (no base ref, plan failure on the working tree).
#
# Env: EXAMPLES overrides the space-separated example list.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
# shellcheck source=lib/resource-addresses.sh
source "$SCRIPT_DIR/lib/resource-addresses.sh"
cd "$REPO_ROOT"

# The veksh/godaddy-dns provider wants credentials even under mocks.
export GODADDY_API_KEY="${GODADDY_API_KEY:-stub}" GODADDY_API_SECRET="${GODADDY_API_SECRET:-stub}"
# An exported TF_VAR_* would override the test files' own variables.
while IFS= read -r v; do unset "$v"; done < <(compgen -e | grep '^TF_VAR_' || true)

EXAMPLES="${EXAMPLES:-$(find examples -mindepth 1 -maxdepth 1 -type d -exec basename {} \; | sort | tr '\n' ' ')}"

base_ref="${1:-}"
if [[ -z "$base_ref" ]]; then
  base_ref="$(git tag --list | grep -E '^v?[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1 || true)"
fi
if [[ -z "$base_ref" ]] || ! git rev-parse --verify --quiet "$base_ref^{commit}" >/dev/null; then
  echo "no release tag found (base ref \"${base_ref}\"); CI needs fetch-depth: 0" >&2
  exit 2
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"; rm -f "$REPO_ROOT"/examples/*/tests/zz-resource-addresses.tftest.hcl' EXIT
mkdir "$WORK/base"
git archive "$base_ref" | tar -x -C "$WORK/base"
echo "base: $base_ref ($(git rev-parse --short "$base_ref^{commit}"))  vs  working tree"

# plan_example <root> <example> <out-file>
# Plans <root>/examples/<example> and writes its sorted addresses to <out-file>.
# Returns 1 when the example is absent or does not plan; the reason goes to
# stderr. It drops a generated test file into the example and removes it again
# (also on exit, see the trap), so the working tree is left as found.
plan_example() {
  local root="$1" ex="$2" out="$3" dir="$1/examples/$2" test_file log
  [[ -d "$dir" ]] || { echo "example not present" >&2; return 1; }
  test_file="$dir/tests/defaults.tftest.hcl"
  [[ -f "$test_file" ]] || { echo "no tests/defaults.tftest.hcl" >&2; return 1; }
  log="$WORK/$(basename "$root")-$ex.log"

  # Header = everything before the first run block: mocks and `variables`.
  local gen="$dir/tests/zz-resource-addresses.tftest.hcl"
  awk '/^run[[:space:]]/ { exit } { print }' "$test_file" >"$gen"
  printf 'run "addresses" {\n  command = plan\n}\n' >>"$gen"

  if ! (cd "$dir" && terraform init -backend=false -input=false -no-color >"$log" 2>&1 \
    && terraform test -verbose -no-color -filter=tests/zz-resource-addresses.tftest.hcl >>"$log" 2>&1); then
    rm -f "$gen"
    tail -5 "$log" >&2
    return 1
  fi
  rm -f "$gen"
  plan_addresses <"$log" >"$out"
  [[ -s "$out" ]] || { echo "plan produced no resource addresses" >&2; return 1; }
}

# The working tree is planned in place (the generated test file is removed
# straight after); the base tree is already a throwaway copy.
froms="$WORK/froms"
{
  moved_pairs "$REPO_ROOT"
  # Removals made on purpose: "address<TAB>" pairs with no target.
  [[ -f tests/resource-addresses-allowed.txt ]] && sed -e 's/[[:space:]]*#.*//' -e '/^[[:space:]]*$/d' -e 's/$/\t/' tests/resource-addresses-allowed.txt
  true
} | sort -u >"$froms"
echo "moved blocks / allowed removals: $(wc -l <"$froms" | tr -d ' ')"

status=0
checked=0
for ex in $EXAMPLES; do
  old="$WORK/old-$ex.txt" new="$WORK/new-$ex.txt"
  if ! plan_example "$WORK/base" "$ex" "$old" 2>"$WORK/err-old"; then
    echo "SKIP  $ex: no base plan at $base_ref (absent at that ref, or cannot plan under mocks)"
    continue
  fi
  if ! plan_example "$REPO_ROOT" "$ex" "$new" 2>"$WORK/err-new"; then
    echo "ERROR $ex: the working tree does not plan under mocks" >&2
    cat "$WORK/err-new" >&2
    status=2
    continue
  fi
  checked=$((checked + 1))
  missing="$(uncovered_removals "$old" "$new" "$froms")"
  removed_total="$(comm -23 "$old" "$new" | wc -l | tr -d ' ')"
  if [[ -n "$missing" ]]; then
    echo "FAIL  $ex: $(echo "$missing" | wc -l | tr -d ' ') address(es) gone since $base_ref with no moved block:"
    printf '        %s\n' "$missing"
    [[ "$status" -eq 2 ]] || status=1
  else
    echo "OK    $ex: $removed_total address(es) changed since $base_ref, all covered by moved blocks"
  fi
done

if [[ "$status" -eq 1 ]]; then
  cat >&2 <<MSG

A removed address means the upgrade destroys that resource and creates its
replacement. If the resource was renamed or re-keyed, add a \`moved\` block to
refactoring.tf (and never delete one). If it was removed on purpose, that is a
breaking change: record it in CHANGELOG.md and add the address to
tests/resource-addresses-allowed.txt.
MSG
fi
[[ "$checked" -gt 0 ]] || { echo "nothing compared" >&2; [[ "$status" -ne 0 ]] || status=2; }
exit "$status"
