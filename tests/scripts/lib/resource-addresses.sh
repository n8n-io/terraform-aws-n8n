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

# module_calls <dir>
# stdout: "name<TAB>resolved-dir" for every `module` block in <dir>'s *.tf
# files whose source is a local path (./ or ../). Registry and git sources are
# not ours, so their `moved` blocks are not either.
module_calls() {
  local dir="$1" f name src
  for f in "$dir"/*.tf; do
    [[ -f "$f" ]] || continue
    awk '
      /^module[[:space:]]+"[^"]+"[[:space:]]*\{/ { name = $2; gsub(/"/, "", name); next }
      name != "" && /^[[:space:]]*source[[:space:]]*=/ {
        src = $0
        sub(/^[[:space:]]*source[[:space:]]*=[[:space:]]*"/, "", src)
        sub(/".*/, "", src)
        if (src ~ /^\.\.?\//) print name "\t" src
        name = ""
      }
      /^\}/ { name = "" }
    ' "$f"
  done | while IFS=$'\t' read -r name src; do
    (cd "$dir/$src" 2>/dev/null && printf '%s\t%s\n' "$name" "$(pwd)")
  done
}

# scoped_pairs <dir> [prefix] [depth]
# stdout: moved_pairs for <dir> and every local module it calls, recursively,
# with both addresses rewritten to the full address they have from <dir>: a
# `moved { from = aws_x.y }` in the module that examples/small calls as
# module "n8n" becomes `module.n8n.aws_x.y`. A block therefore only ever
# accounts for addresses inside the module that declares it, never for a
# same-named resource somewhere else.
scoped_pairs() {
  local dir="$1" prefix="${2:-}" depth="${3:-0}" from to name sub
  ((depth < 8)) || return 0
  moved_pairs "$dir" | while IFS=$'\t' read -r from to; do
    printf '%s%s\t%s%s\n' "$prefix" "$from" "$prefix" "$to"
  done
  module_calls "$dir" | while IFS=$'\t' read -r name sub; do
    scoped_pairs "$sub" "${prefix}module.${name}." $((depth + 1))
  done
}

# addr_matches <address> <pattern>
# True when <pattern> names <address>: the address itself, an instance of it
# (A = P[key]), or anything under it (A = P.x, which is how a whole-module move
# reads). Both are full addresses (see scoped_pairs), so there is no suffix
# matching across module boundaries.
addr_matches() {
  case "$1" in
    "$2" | "$2["* | "$2."*) return 0 ;;
  esac
  return 1
}

# uncovered_removals <old-addresses-file> <new-addresses-file> <pairs-file>
# stdout: addresses present in the old plan, absent from the new plan, and not
# accounted for. <pairs-file> holds full-address "from<TAB>to" lines
# (scoped_pairs output, plus allowlisted removals as "address<TAB>" with an
# empty `to`). An address is accounted for when a pair's `from` names it AND
# the pair's `to` names an address the new plan actually creates: a `moved`
# block whose target is not in the new plan (a rename that drifted from its
# block, a toggle that is off) moves nothing, so the resource is still
# destroyed.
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
