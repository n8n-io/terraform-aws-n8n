#!/usr/bin/env bash
# Offline test for tests/scripts/lib/resource-addresses.sh, the comparison
# behind check-resource-addresses.sh. No terraform, no network.
#
# Usage: tests/scripts/test-check-resource-addresses.sh
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=SCRIPTDIR/lib/resource-addresses.sh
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

# module_calls / scoped_pairs: a fixture tree shaped like this repo. The root
# module declares a block, calls a submodule that declares its own, and an
# example calls the root as "n8n" plus a registry module that is ignored.
mkdir -p "$T/tree/modules/sub" "$T/tree/examples/ex"
cat >"$T/tree/refactoring.tf" <<'TF'
moved {
  from = aws_s3_bucket.n8n
  to   = aws_s3_bucket.n8n[0]
}
TF
cat >"$T/tree/controllers.tf" <<'TF'
module "controllers" {
  source = "./modules/sub"
}
TF
cat >"$T/tree/modules/sub/a.tf" <<'TF'
moved {
  from = aws_iam_role.lbc
  to   = aws_iam_role.lbc[0]
}
TF
cat >"$T/tree/examples/ex/main.tf" <<'TF'
module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 5.0"
}

module "n8n" {
  source = "../.."
}
TF
expect "module_calls" "n8n	$(cd "$T/tree" && pwd)" "$(module_calls "$T/tree/examples/ex")"
expect "scoped_pairs" $'module.n8n.aws_s3_bucket.n8n\tmodule.n8n.aws_s3_bucket.n8n[0]\nmodule.n8n.module.controllers.aws_iam_role.lbc\tmodule.n8n.module.controllers.aws_iam_role.lbc[0]' "$(scoped_pairs "$T/tree/examples/ex" | sort)"

printf 'module.n8n.aws_db_instance.n8n\nmodule.n8n.aws_s3_bucket.n8n\nmodule.n8n.module.old.aws_a.b["k"]\nmodule.n8n.aws_kept.k\nmodule.n8n.aws_db_instance.n8n_replica\n' | sort >"$T/old"
printf 'module.n8n.aws_kept.k\nmodule.n8n.aws_db_instance.n8n[0]\nmodule.n8n.module.new.aws_a.b["k"]\nmodule.n8n.aws_s3_bucket.n8n[0]\n' | sort >"$T/new"

# No moved block: everything gone is reported, including a near-miss name
# (n8n_replica must not be excused by a from of n8n).
printf '' >"$T/none"
expect "uncovered without moved" "$(grep -v aws_kept "$T/old" | sort)" "$(uncovered_removals "$T/old" "$T/new" "$T/none" | sort)"

# from+to present in the new plan covers the address, instance and module forms.
printf 'module.n8n.aws_db_instance.n8n\tmodule.n8n.aws_db_instance.n8n[0]\nmodule.n8n.aws_s3_bucket.n8n\tmodule.n8n.aws_s3_bucket.n8n[0]\nmodule.n8n.module.old\tmodule.n8n.module.new\n' >"$T/pairs"
expect "covered by moved" "module.n8n.aws_db_instance.n8n_replica" "$(uncovered_removals "$T/old" "$T/new" "$T/pairs")"

# A moved block whose target the new plan does not create covers nothing.
printf 'module.n8n.aws_s3_bucket.n8n\tmodule.n8n.aws_s3_bucket.somewhere_else\n' >"$T/pairs2"
printf 'module.n8n.aws_s3_bucket.n8n\n' >"$T/old3"
expect "moved target absent" "module.n8n.aws_s3_bucket.n8n" "$(uncovered_removals "$T/old3" "$T/new" "$T/pairs2")"

# A block scoped to one module does not cover a same-named resource in another
# (here: the example's own root-level resource of the same type and name).
printf 'aws_s3_bucket.n8n\n' >"$T/old4"
printf 'aws_s3_bucket.renamed\n' >"$T/new4"
cat "$T/new" >>"$T/new4"
expect "no cross-module cover" "aws_s3_bucket.n8n" "$(uncovered_removals "$T/old4" "$T/new4" "$T/pairs")"

# A whole-module move covers each address only if its counterpart exists: a
# resource deleted from the moved module is still reported, even though other
# addresses under the new module path exist.
printf 'module.n8n.module.old.aws_a.b["k"]\nmodule.n8n.module.old.aws_gone.x\n' | sort >"$T/old5"
printf 'module.n8n.module.old\tmodule.n8n.module.new\n' >"$T/pairs5"
expect "module move maps exactly" "module.n8n.module.old.aws_gone.x" "$(uncovered_removals "$T/old5" "$T/new" "$T/pairs5")"

# Moves chain, as Terraform applies them: a -> a[0] -> module.c.a[0].
printf 'module.n8n.helm_release.lbc\n' >"$T/old6"
printf 'module.n8n.module.controllers.helm_release.lbc[0]\n' >"$T/new6"
printf 'module.n8n.helm_release.lbc\tmodule.n8n.helm_release.lbc[0]\nmodule.n8n.helm_release.lbc[0]\tmodule.n8n.module.controllers.helm_release.lbc[0]\n' >"$T/pairs6"
expect "chained moves" "" "$(uncovered_removals "$T/old6" "$T/new6" "$T/pairs6")"
head -1 "$T/pairs6" >"$T/pairs6b"
expect "broken chain" "module.n8n.helm_release.lbc" "$(uncovered_removals "$T/old6" "$T/new6" "$T/pairs6b")"

# from = r, to = r[0] moves only the no-key instance; r["k"] is not moved.
printf 'module.n8n.aws_s3_bucket.n8n["k"]\n' >"$T/old7"
expect "instance target, keyed source" 'module.n8n.aws_s3_bucket.n8n["k"]' "$(uncovered_removals "$T/old7" "$T/new" "$T/pairs")"

# A resource-to-resource rename carries every instance key along.
printf 'module.n8n.aws_a.old["k"]\n' >"$T/old8"
printf 'module.n8n.aws_a.new["k"]\n' >"$T/new8"
printf 'module.n8n.aws_a.old\tmodule.n8n.aws_a.new\n' >"$T/pairs8"
expect "rename keeps keys" "" "$(uncovered_removals "$T/old8" "$T/new8" "$T/pairs8")"

# An allowlisted address (empty target) is covered.
printf 'module.n8n.aws_s3_bucket.n8n\t\n' >"$T/pairs3"
expect "allowlisted" "" "$(uncovered_removals "$T/old3" "$T/new" "$T/pairs3")"

# An address still in the new plan is never reported.
expect "unchanged ignored" "" "$(uncovered_removals "$T/new" "$T/new" "$T/none")"

if [[ "$fails" -eq 0 ]]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
