#!/usr/bin/env bash
# Pure helpers for tests/scripts/check-resource-addresses.sh and its offline
# test, tests/scripts/test-check-resource-addresses.sh. Sourced, never run.
# No terraform, no network: text in, text out.

# plan_addresses
# stdin: `terraform test -verbose -no-color` output. stdout: sorted unique
# addresses of managed resources the plan creates. Data sources are left out:
# a data read that disappears destroys nothing.
plan_addresses() {
  sed -n 's/^[[:space:]]*# \([^[:space:]]*\) will be created$/\1/p' | sort -u
}

# moved_pairs <dir>
# stdout: "from<TAB>to" for every `moved` block in <dir>'s *.tf files (the
# directory only, not subdirectories).
moved_pairs() {
  local dir="$1" f
  for f in "$dir"/*.tf; do
    [[ -f "$f" ]] || continue
    awk '
      function val(line) {
        sub(/^[[:space:]]*[a-z]+[[:space:]]*=[[:space:]]*/, "", line)
        sub(/[[:space:]]*(#.*)?$/, "", line)
        return line
      }
      /^[[:space:]]*moved[[:space:]]*\{/ { inmoved = 1; from = ""; to = ""; next }
      inmoved && /^[[:space:]]*from[[:space:]]*=/ { from = val($0) }
      inmoved && /^[[:space:]]*to[[:space:]]*=/ { to = val($0) }
      inmoved && /^[[:space:]]*\}/ { inmoved = 0; if (from != "") print from "\t" to }
    ' "$f"
  done | sort -u
}

# addr_matches <address> <pattern>
# True when <pattern> names <address>: the address itself, an instance of it
# (A = P[key]), or anything under it (A = P.x, which is how a whole-module move
# reads), optionally beneath a module path (A ends in ".P..."). The suffix form
# lets one `moved { from = aws_x.y }` inside the module cover
# `module.n8n.aws_x.y` in every example.
addr_matches() {
  case "$1" in
    "$2" | "$2["* | "$2."* | *".$2" | *".$2["* | *".$2."*) return 0 ;;
  esac
  return 1
}

# uncovered_removals <old-addresses-file> <new-addresses-file> <pairs-file>
# stdout: addresses present in the old plan, absent from the new plan, and not
# accounted for. <pairs-file> holds "from<TAB>to" lines (moved_pairs output,
# plus allowlisted removals as "address<TAB>" with an empty `to`). An address
# is accounted for when a pair's `from` names it AND the pair's `to` names an
# address that the new plan actually creates: a `moved` block whose target is
# not in the new plan (a rename that drifted from its block, a toggle that is
# off) moves nothing, so the resource is still destroyed.
uncovered_removals() {
  local old="$1" new="$2" pairs="$3" addr from to n covered
  while IFS= read -r addr; do
    [[ -n "$addr" ]] || continue
    grep -Fxq -- "$addr" "$new" && continue
    covered=0
    while IFS=$'\t' read -r from to; do
      [[ -n "$from" ]] || continue
      addr_matches "$addr" "$from" || continue
      if [[ -z "$to" ]]; then covered=1; break; fi
      while IFS= read -r n; do
        if addr_matches "$n" "$to"; then covered=1; break; fi
      done <"$new"
      ((covered)) && break
    done <"$pairs"
    ((covered)) || echo "$addr"
  done <"$old"
}
