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
# tree accounts for it. Each address is mapped through the blocks exactly as
# Terraform would (instance keys and paths under a moved module carried along,
# chains followed hop by hop), and it is accounted for only if it lands on an
# address the new plan creates. Blocks are read from the
# example and every local module it calls, and scoped to the module that
# declares them, so refactoring.tf's blocks apply under `module.n8n.` and
# modules/controllers' under `module.n8n.module.controllers.`.
#
# The plan is a `terraform test` run built from the header of the example's
# own tests/defaults.tftest.hcl (its mock_provider blocks and `variables`), so
# each side is planned with the inputs and mocks that side's tests already
# use, and no AWS credentials are needed.
#
# What it cannot see: a replacement caused by an attribute change (a changed
# name, an immutable argument) rather than an address change, anything behind
# a toggle the example leaves off, an example new since the base ref, and the
# examples in EXPECTED_SKIPS below, which cannot plan under mocks at all. Each
# of those is reported as SKIP, not as a pass. Any other example that fails to
# plan, on either side, is an error: a flaky provider download must not turn
# into a silently unchecked example. It is a guard for the most dangerous
# case, not an upgrade rehearsal.
#
# Requires: terraform, git, bash, awk, sed. Run from anywhere in the repo.
#
# Usage: tests/scripts/check-resource-addresses.sh [BASE_REF]
#   BASE_REF defaults to the highest X.Y.Z (or vX.Y.Z) tag. In CI the checkout
#   must include tags (fetch-depth: 0).
# Exit: 0 clean, 1 removed addresses without a `moved` block, 2 the check
#   could not run (no base ref, an example that should plan did not, or
#   nothing was compared). 2 wins over 1.
#
# Env: EXAMPLES overrides the space-separated example list; EXPECTED_SKIPS
#   overrides the list of examples that are never planned (see below).

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
# shellcheck source=SCRIPTDIR/lib/resource-addresses.sh
source "$SCRIPT_DIR/lib/resource-addresses.sh"
cd "$REPO_ROOT"

# The veksh/godaddy-dns provider wants credentials even under mocks.
export GODADDY_API_KEY="${GODADDY_API_KEY:-stub}" GODADDY_API_SECRET="${GODADDY_API_SECRET:-stub}"
# An exported TF_VAR_* would override the test files' own variables.
while IFS= read -r v; do unset "$v"; done < <(compgen -e | grep '^TF_VAR_' || true)

# Examples that cannot complete a plan under mocks, on any ref. Their test
# files explain why (create_eks = false reads a data source that stays unknown
# under mocks). They are not planned at all. If that ever changes, remove the
# entry here so the example is checked. Overridable from the environment, which
# is how the error path is exercised (EXPECTED_SKIPS= EXAMPLES=customer-managed-cluster).
EXPECTED_SKIPS="${EXPECTED_SKIPS-customer-managed-cluster customer-managed-everything}"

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
    # The log's tail is only the runner's "Failure! 0 passed" summary. The
    # cause is an `Error:` or, under `terraform test`, a check-block
    # `Warning:` (which fails the run); print each heading with the location
    # line under it. Fall back to the tail if there is none.
    { grep -E -A2 '^(Error:|Warning: Check block)' "$log" | grep -E '^(Error|Warning)|^  on ' \
      || tail -5 "$log"; } >&2
    return 1
  fi
  rm -f "$gen"
  plan_addresses <"$log" >"$out"
  [[ -s "$out" ]] || { echo "plan produced no resource addresses" >&2; return 1; }
}

# Removals made on purpose: full addresses, `#` comments allowed. Turned into
# "address<TAB>" pairs with no target, which uncovered_removals accepts as-is.
allowed="$WORK/allowed"
if [[ -f tests/resource-addresses-allowed.txt ]]; then
  awk '{ sub(/[[:space:]]*#.*/, ""); gsub(/[[:space:]]/, "") } $0 != "" { print $0 "\t" }' \
    tests/resource-addresses-allowed.txt >"$allowed"
else
  : >"$allowed"
fi

status=0
checked=0
for ex in $EXAMPLES; do
  if [[ " $EXPECTED_SKIPS " == *" $ex "* ]]; then
    echo "SKIP  $ex: cannot plan under mocks (EXPECTED_SKIPS)"
    continue
  fi
  if [[ ! -d "$WORK/base/examples/$ex" ]]; then
    echo "SKIP  $ex: new since $base_ref, nothing to compare"
    continue
  fi
  old="$WORK/old-$ex.txt" new="$WORK/new-$ex.txt" pairs="$WORK/pairs-$ex.txt"
  if ! plan_example "$WORK/base" "$ex" "$old" 2>"$WORK/err-old"; then
    echo "ERROR $ex: did not plan at $base_ref (add it to EXPECTED_SKIPS only if it never can):" >&2
    sed 's/^/        /' "$WORK/err-old" >&2
    status=2
    continue
  fi
  if ! plan_example "$REPO_ROOT" "$ex" "$new" 2>"$WORK/err-new"; then
    echo "ERROR $ex: the working tree does not plan under mocks:" >&2
    sed 's/^/        /' "$WORK/err-new" >&2
    status=2
    continue
  fi
  { scoped_pairs "$REPO_ROOT/examples/$ex"; cat "$allowed"; } | sort -u >"$pairs"
  checked=$((checked + 1))
  missing="$(uncovered_removals "$old" "$new" "$pairs")"
  removed_total="$(comm -23 "$old" "$new" | wc -l | tr -d ' ')"
  if [[ -n "$missing" ]]; then
    echo "FAIL  $ex: $(echo "$missing" | wc -l | tr -d ' ') address(es) gone since $base_ref with no moved block:"
    printf '        %s\n' "$missing"
    [[ "$status" -eq 2 ]] || status=1
  else
    echo "OK    $ex: $(wc -l <"$old" | tr -d ' ') addresses at $base_ref, $removed_total gone, all accounted for"
  fi
done

if [[ "$status" -eq 1 ]]; then
  cat >&2 <<MSG

A removed address means the upgrade destroys that resource and creates its
replacement. If the resource was renamed or re-keyed, add a \`moved\` block to
refactoring.tf (and never delete one). If it was removed on purpose, that is a
breaking change: record it in CHANGELOG.md and add the address to
tests/resource-addresses-allowed.txt (full address, as printed above).
MSG
fi
[[ "$checked" -gt 0 ]] || { echo "nothing compared" >&2; [[ "$status" -ne 0 ]] || status=2; }
exit "$status"
