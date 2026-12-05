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

# map_address <address> <from> <to>
# stdout: where a `moved { from = <from>, to = <to> }` block puts <address>, or
# nothing (exit 1) when the block does not name it. The block names the address
# itself (A = from, giving to), an instance of it (A = from[key], giving
# to[key]) or anything under a moved module (A = from.x, giving to.x). Both are
# full addresses (see scoped_pairs), so there is no suffix matching across
# module boundaries. When <to> is an instance (it ends in `]`), Terraform reads
# <from> as one instance too, so from[key] is not moved: that is the
# `aws_x.y` to `aws_x.y[0]` shape a new count gate uses.
map_address() {
  local addr="$1" from="$2" to="$3"
  if [[ "$addr" == "$from" ]]; then
    printf '%s\n' "$to"
  elif [[ "$addr" == "${from}["* && "$to" != *"]" ]]; then
    printf '%s%s\n' "$to" "${addr#"$from"}"
  elif [[ "$addr" == "$from."* ]]; then
    printf '%s%s\n' "$to" "${addr#"$from"}"
  else
    return 1
  fi
}

# uncovered_removals <old-addresses-file> <new-addresses-file> <pairs-file>
# stdout: addresses present in the old plan, absent from the new plan, and not
# accounted for. <pairs-file> holds full-address "from<TAB>to" lines
# (scoped_pairs output, plus allowlisted removals as "address<TAB>" with an
# empty `to`). An address is accounted for when it is allowlisted (an empty-`to`
# pair whose `from` is the address or an ancestor of it), or when following the
# `moved` blocks from it, hop by hop as Terraform chains them, lands on an
# address the new plan creates. A block whose target is not in the new plan (a
# rename that drifted from its block, a toggle that is off) moves nothing, so
# the resource is still destroyed. So does a whole-module move that leaves one
# of the module's resources behind: each address is mapped exactly, not
# excused because something else exists under the new module path.
uncovered_removals() {
  local old="$1" new="$2" pairs="$3" addr cur next from to hops covered
  while IFS= read -r addr; do
    [[ -n "$addr" ]] || continue
    grep -Fxq -- "$addr" "$new" && continue
    covered=0
    # Allowlisted: the address, an instance of it, or anything beneath it.
    while IFS=$'\t' read -r from to; do
      [[ -n "$from" && -z "$to" ]] || continue
      case "$addr" in "$from" | "${from}["* | "$from."*) covered=1; break ;; esac
    done <"$pairs"
    cur="$addr" hops=0
    while ((!covered && hops < 16)); do
      next=""
      while IFS=$'\t' read -r from to; do
        [[ -n "$from" && -n "$to" ]] || continue
        next="$(map_address "$cur" "$from" "$to")" && break
        next=""
      done <"$pairs"
      [[ -n "$next" ]] || break
      if grep -Fxq -- "$next" "$new"; then covered=1; break; fi
      cur="$next" hops=$((hops + 1))
    done
    ((covered)) || echo "$addr"
  done <"$old"
}
