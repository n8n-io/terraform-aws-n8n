#!/usr/bin/env bash
# bump-chart-version.sh: move n8n_chart_version's default to a newer chart in
# the same major, and update everything a chart bump has to carry with it.
#
# .github/workflows/bump-chart-version.yml runs this every week; it also works
# by hand. It rewrites:
#   - variables.tf: n8n_chart_version's default.
#   - docs/helm-chart-coverage.md: the "Verified against chart version" line
#     and the image.tag row's appVersion, which
#     tests/scripts/check-helm-chart-coverage.sh requires to match the pin.
#   - README.md: regenerated with terraform-docs, since the reference table
#     shows the default (CI's docs job fails otherwise).
#
# It writes no CHANGELOG entry: release-please builds the changelog from the
# pull request's conventional-commit title.
#
# It does not decide whether the new chart is safe. That is what CI does on
# the pull request: check-main-chart.sh renders the new chart,
# check-helm-chart-coverage.sh compares its top-level values keys, and
# check-webhook-routes.sh compares the new n8n's webhook routes. A human
# reviews the result.
#
# Only moves forward within the current chart major. A chart major changes
# how values reach n8n and is Verification-required work (docs/versioning.md),
# so it is a hand-written pull request, not this script.
#
# Every rewrite is an exact match on the current text and must hit exactly
# once; if the wording around a pin has changed, this fails rather than
# leaving a stale value behind, and writes nothing.
#
# Usage: scripts/bump-chart-version.sh <version>   e.g. 2.1.0
# Requires: helm, python3, terraform-docs (the version in
# .github/workflows/terraform-tests.yml, or the README table may differ in
# whitespace from what CI generates).

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"
# shellcheck disable=SC1091 # path is repo-relative, resolved at runtime, not statically
source "$REPO_ROOT/tests/scripts/lib/tf-defaults.sh"

if [[ $# -ne 1 ]]; then
  echo "usage: $0 <chart-version>" >&2
  exit 1
fi
target=$1

for tool in helm python3 terraform-docs; do
  command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 1; }
done

version_re='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
current=$(read_default n8n_chart_version variables.tf)
repository=$(read_default n8n_chart_repository variables.tf)

[[ "$target" =~ $version_re ]] \
  || { echo "'$target' is not a released chart version (X.Y.Z, no prerelease)" >&2; exit 1; }
[[ "$current" =~ $version_re ]] \
  || { echo "n8n_chart_version's default is '$current', not X.Y.Z; nothing to compare against" >&2; exit 1; }

IFS=. read -r cur_major cur_minor cur_patch <<< "$current"
IFS=. read -r new_major new_minor new_patch <<< "$target"
if [[ "$new_major" != "$cur_major" ]]; then
  echo "$target crosses a chart major from $current. That is a hand-written pull request; see docs/versioning.md." >&2
  exit 1
fi
if [[ "$target" == "$current" ]]; then
  echo "Already on $current."
  exit 0
fi
if (( 10#$new_minor < 10#$cur_minor || (10#$new_minor == 10#$cur_minor && 10#$new_patch < 10#$cur_patch) )); then
  echo "$target is behind $current. This script only moves forward." >&2
  exit 1
fi

app_version() {
  helm show chart "$repository/n8n" --version "$1" \
    | awk '$1 == "appVersion:" { gsub(/"/, "", $2); print $2 }'
}
current_app=$(app_version "$current")
target_app=$(app_version "$target")
for v in "$current_app" "$target_app"; do
  [[ "$v" =~ $version_re ]] || { echo "could not read a concrete appVersion from the chart (got '$v')" >&2; exit 1; }
done
# Chart majors track n8n majors (chart 2.x ships n8n 3.x). A chart minor that
# moved n8n's major would break that, and the module's n8n 3.x assumptions with it.
if [[ "${target_app%%.*}" != "${current_app%%.*}" ]]; then
  echo "chart $target ships n8n $target_app, a different n8n major from $current_app. Not a mechanical bump." >&2
  exit 1
fi
# Unpinned callers run the chart's appVersion, so a newer chart shipping an
# older n8n would downgrade them.
if [[ "$(printf '%s\n%s\n' "$current_app" "$target_app" | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)" != "$target_app" ]]; then
  echo "chart $target ships n8n $target_app, older than $current_app in chart $current. Unpinned callers would downgrade n8n." >&2
  exit 1
fi

python3 -I - "$current" "$target" "$current_app" "$target_app" <<'PY'
import re
import sys

cur, new, cur_app, new_app = sys.argv[1:]
# Every rewrite is computed in memory first and nothing is written until all
# of them have matched, so a failed match leaves the tree untouched.
pending = {}


def read(path):
    if path not in pending:
        with open(path, encoding="utf-8") as f:
            pending[path] = f.read()
    return pending[path]


def replace_once(path, old, repl):
    text = read(path)
    count = text.count(old)
    if count != 1:
        sys.exit(f"{path}: expected exactly one {old!r}, found {count}. "
                 "Its wording changed; update scripts/bump-chart-version.sh.")
    pending[path] = text.replace(old, repl)


# variables.tf: only the default inside the n8n_chart_version block.
path = "variables.tf"
text = read(path)
block = re.search(r'variable "n8n_chart_version" \{.*?\n\}', text, re.S)
if not block:
    sys.exit(f"{path}: no n8n_chart_version block")
old_default = f'default     = "{cur}"'
if block.group(0).count(old_default) != 1:
    sys.exit(f"{path}: expected one {old_default!r} in n8n_chart_version")
pending[path] = text[:block.start()] + block.group(0).replace(
    old_default, f'default     = "{new}"') + text[block.end():]

doc = "docs/helm-chart-coverage.md"
replace_once(doc, f"**Verified against chart version `{cur}`**",
             f"**Verified against chart version `{new}`**")
replace_once(doc, f"appVersion `{cur_app}`, n8n", f"appVersion `{new_app}`, n8n")
replace_once(doc, f"reflects `{cur}`'s `values.yaml` keys",
             f"reflects `{new}`'s `values.yaml` keys")
replace_once(doc, f"`appVersion: {cur_app}` in `{cur}`",
             f"`appVersion: {new_app}` in `{new}`")

for path, text in pending.items():
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)
PY

terraform-docs . >/dev/null

echo "Moved n8n_chart_version from $current to $target (n8n $current_app to $target_app)."
