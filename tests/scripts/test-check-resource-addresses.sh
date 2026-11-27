#!/usr/bin/env bash
# Offline test for tests/scripts/lib/resource-addresses.sh, the comparison
# behind check-resource-addresses.sh. No terraform, no network.
#
# Usage: tests/scripts/test-check-resource-addresses.sh
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/resource-addresses.sh
source "$SCRIPT_DIR/lib/resource-addresses.sh"

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fails=0
expect() { # name expected actual
  if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: expected [$2] got [$3]"; fails=$((fails + 1)); fi
}

# plan_addresses keeps created managed resources, drops data reads and noise.
got="$(plan_addresses <<'PLAN'
  # module.n8n.data.aws_caller_identity.current will be read during apply
  # module.n8n.aws_db_instance.n8n[0] will be created
  # module.n8n.aws_s3_bucket.n8n will be created
  # module.n8n.aws_s3_bucket.n8n will be created
  # (depends on a resource or a module with changes pending)
PLAN
)"
expect "plan_addresses" $'module.n8n.aws_db_instance.n8n[0]\nmodule.n8n.aws_s3_bucket.n8n' "$got"

# moved_pairs reads from/to inside moved blocks only.
mkdir "$T/m"
cat >"$T/m/a.tf" <<'TF'
resource "aws_x" "y" {
  from = "not a moved block"
}
moved {
  from = aws_db_instance.n8n # trailing comment
  to   = aws_db_instance.n8n[0]
}
moved {
  from = module.old
  to   = module.new
}
TF
expect "moved_pairs" $'aws_db_instance.n8n\taws_db_instance.n8n[0]\nmodule.old\tmodule.new' "$(moved_pairs "$T/m")"

printf 'module.n8n.aws_db_instance.n8n\nmodule.n8n.aws_s3_bucket.n8n\nmodule.n8n.module.old.aws_a.b["k"]\nmodule.n8n.aws_kept.k\nmodule.n8n.aws_db_instance.n8n_replica\n' | sort >"$T/old"
printf 'module.n8n.aws_kept.k\nmodule.n8n.aws_db_instance.n8n[0]\nmodule.n8n.module.new.aws_a.b["k"]\nmodule.n8n.aws_s3_bucket.n8n[0]\n' | sort >"$T/new"

# No moved block: everything gone is reported, including a near-miss name
# (n8n_replica must not be excused by a from of n8n).
printf '' >"$T/none"
expect "uncovered without moved" "$(grep -v aws_kept "$T/old" | sort)" "$(uncovered_removals "$T/old" "$T/new" "$T/none" | sort)"

# from+to present in the new plan covers the address, instance and module forms.
printf 'aws_db_instance.n8n\taws_db_instance.n8n[0]\naws_s3_bucket.n8n\taws_s3_bucket.n8n[0]\nmodule.old\tmodule.new\n' >"$T/pairs"
expect "covered by moved" "module.n8n.aws_db_instance.n8n_replica" "$(uncovered_removals "$T/old" "$T/new" "$T/pairs")"

# A moved block whose target the new plan does not create covers nothing.
printf 'aws_s3_bucket.n8n\taws_s3_bucket.somewhere_else\n' >"$T/pairs2"
printf 'module.n8n.aws_s3_bucket.n8n\n' >"$T/old3"
expect "moved target absent" "module.n8n.aws_s3_bucket.n8n" "$(uncovered_removals "$T/old3" "$T/new" "$T/pairs2")"

# An allowlisted address (empty target) is covered.
printf 'aws_s3_bucket.n8n\t\n' >"$T/pairs3"
expect "allowlisted" "" "$(uncovered_removals "$T/old3" "$T/new" "$T/pairs3")"

# An address still in the new plan is never reported.
expect "unchanged ignored" "" "$(uncovered_removals "$T/new" "$T/new" "$T/none")"

if [[ "$fails" -eq 0 ]]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
