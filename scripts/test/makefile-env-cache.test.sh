#!/usr/bin/env bash
# Tests for the Makefile xcconfig env-cache rule. Covers the cache-key
# derivation so overriding CATVOX_ENV_CONFIG never reads a stale fragment
# built from a different file path.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root" || exit 1

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir" "$repo_root/.make.d"' EXIT

# Snapshot Makefile is built once and reused across cases.
snapshot_mk="${tmpdir}/snapshot-vars.mk"
cat > "$snapshot_mk" <<'EOF'
.PHONY: snapshot
snapshot:
	@printf 'CATVOX_PROJECT_ID=%s\n' '$(CATVOX_PROJECT_ID)'
	@printf 'CATVOX_FUNCTION_REGION=%s\n' '$(CATVOX_FUNCTION_REGION)'
EOF

pass=0
fail=0
failed_cases=()

note() { printf '  %s\n' "$*"; }

# Portable mtime in seconds since epoch. GNU `stat -f` exists but means
# something completely different (filesystem info) and exits 0, so the naive
# `stat -f '%m' || stat -c '%Y'` chain never falls through on Linux. Branch
# on `uname` to pick the right invocation up front.
mtime_epoch() {
  if [[ "$(uname)" == "Darwin" ]]; then
    stat -f '%m' "$1"
  else
    stat -c '%Y' "$1"
  fi
}

run_case() {
  local name="$1"
  rm -rf "${repo_root}/.make.d"
  initialize_roots catvox-tf-state-proj
  if "case_${name}"; then
    pass=$((pass + 1))
    printf '  ok  %s\n' "$name"
  else
    fail=$((fail + 1))
    failed_cases+=("$name")
    printf '  FAIL %s\n' "$name"
  fi
}

# Default config path → cache filename derived from the path.
case_cache_filename_encodes_default_path() {
  make -f Makefile -f "$snapshot_mk" snapshot > /dev/null 2>&1
  local expected="config__environments__dev.xcconfig.env.mk"
  if [[ ! -f ".make.d/${expected}" ]]; then
    note "expected .make.d/${expected}, got: $(ls .make.d/ 2>/dev/null)"
    return 1
  fi
}

# Different config paths must produce different cache files. This is the
# F1 regression test: a stale `dev` cache must not satisfy a request that
# overrides CATVOX_ENV_CONFIG to a different file.
case_distinct_cache_per_config_path() {
  # Step 1: build the default-path cache.
  make -f Makefile -f "$snapshot_mk" snapshot > /dev/null 2>&1
  local default_cache="config__environments__dev.xcconfig.env.mk"

  # Step 2: prepare a deliberately wrong override config with an older mtime
  # so a mtime-only check would mistakenly think the cache is fresh enough.
  local override="${tmpdir}/staging-fake.xcconfig"
  printf 'CATVOX_PROJECT_ID = wrong-project-id\nCATVOX_FUNCTION_REGION = europe-west1\n' > "$override"
  touch -t 202001010000 "$override"

  # Step 3: invoke with the override.
  local out
  out="$(make -f Makefile -f "$snapshot_mk" "CATVOX_ENV_CONFIG=$override" snapshot 2>/dev/null)" || return 1

  # Step 4: assert the override values won, not the dev cache.
  if [[ "$out" != *"CATVOX_PROJECT_ID=wrong-project-id"* ]]; then
    note "override config was ignored; got:"
    note "$out"
    return 1
  fi
  if [[ "$out" != *"CATVOX_FUNCTION_REGION=europe-west1"* ]]; then
    note "override config was ignored for CATVOX_FUNCTION_REGION; got:"
    note "$out"
    return 1
  fi

  # Step 5: assert both cache files coexist.
  if [[ ! -f ".make.d/${default_cache}" ]]; then
    note "expected default cache .make.d/${default_cache} to remain"
    return 1
  fi
  local found=0
  for entry in .make.d/*staging-fake.xcconfig.env.mk; do
    [[ -e "$entry" ]] && found=1
  done
  if [[ "$found" -ne 1 ]]; then
    note "expected an override-path cache file under .make.d/; got: $(echo .make.d/*)"
    return 1
  fi
}

# Cache hit: second invocation against the same config does not rebuild.
case_cache_hit_on_repeat() {
  make -f Makefile -f "$snapshot_mk" snapshot > /dev/null 2>&1
  local cache=".make.d/config__environments__dev.xcconfig.env.mk"
  local mtime1
  mtime1=$(mtime_epoch "$cache")
  sleep 1
  make -f Makefile -f "$snapshot_mk" snapshot > /dev/null 2>&1
  local mtime2
  mtime2=$(mtime_epoch "$cache")
  if [[ "$mtime1" != "$mtime2" ]]; then
    note "cache file mtime changed: $mtime1 -> $mtime2 (expected no rebuild)"
    return 1
  fi
}

# Touching xcconfig invalidates the cache.
case_cache_invalidates_on_xcconfig_touch() {
  make -f Makefile -f "$snapshot_mk" snapshot > /dev/null 2>&1
  local cache=".make.d/config__environments__dev.xcconfig.env.mk"
  local mtime1
  mtime1=$(mtime_epoch "$cache")
  sleep 1
  touch config/environments/dev.xcconfig
  make -f Makefile -f "$snapshot_mk" snapshot > /dev/null 2>&1
  local mtime2
  mtime2=$(mtime_epoch "$cache")
  if [[ "$mtime1" == "$mtime2" ]]; then
    note "cache file mtime unchanged after touching xcconfig"
    return 1
  fi
}

# Fresh environment bootstrap has no xcconfig yet, so CATVOX_PROJECT_ID must be
# supplied explicitly instead of falling through to a placeholder project ID.
case_missing_config_requires_explicit_project_id() {
  local missing_config="${tmpdir}/missing-env.xcconfig"
  local cache_dir="${tmpdir}/missing-cache"
  local out rc=0

  out="$(make -f Makefile \
    CATVOX_ENVIRONMENT=fresh \
    "CATVOX_ENV_CONFIG=${missing_config}" \
    "CATVOX_ENV_CACHE_DIR=${cache_dir}" \
    environment-create 2>&1)" || rc=$?

  if [[ "$rc" -eq 0 ]]; then
    note "expected environment-create to fail without CATVOX_PROJECT_ID"
    note "$out"
    return 1
  fi

  if [[ "$out" != *"CATVOX_PROJECT_ID is required."* ]]; then
    note "expected missing CATVOX_PROJECT_ID failure, got:"
    note "$out"
    return 1
  fi

  if [[ "$out" == *"replace-with-dev-project-id"* ]]; then
    note "unexpected placeholder project ID leaked into output:"
    note "$out"
    return 1
  fi
}

# --- Security tier -----------------------------------------------------------
# The real recipes, with every cloud tool replaced by one that logs its call and
# the tier it was given. The tier must come from the xcconfig as it is now: not
# from a cached fragment, an inherited value, or one of two assignments.

tier_bin="${tmpdir}/tier-bin"
tier_log="${tmpdir}/tier-calls.log"
tier_args="${tmpdir}/tier-args.log"   # the same calls with all their arguments
tier_cfg="${tmpdir}/tier.xcconfig"
tier_cache="${tmpdir}/tier-cache"
mkdir -p "$tier_bin"
for tool in terraform gcloud gh npm firebase; do
  printf '#!/usr/bin/env bash\necho "%s $1 tier=[${TF_VAR_environment_protected-unset}]" >> "%s"\necho "%s $*" >> "%s"\n' \
    "$tool" "$tier_log" "$tool" "$tier_args" > "${tier_bin}/${tool}"
  chmod +x "${tier_bin}/${tool}"
done
echo 'echo "npm env=[$CATVOX_ENVIRONMENT] project=[$CATVOX_PROJECT_ID] config=[$CATVOX_ENV_CONFIG]" >> "'"$tier_args"'"' >> "${tier_bin}/npm"
echo 'echo "firebase region=[$CATVOX_FUNCTION_REGION] account=[$CATVOX_BACKEND_SERVICE_ACCOUNT]" >> "'"$tier_args"'"' >> "${tier_bin}/firebase"

# `terraform init` records its backend, and -backend=false keeps the recorded one,
# as Terraform 1.17.3 does. So these recipes run in a copy of the repository, not
# in the roots a developer has initialized, nor in a data directory they exported.
# TIER_INIT_DURING_PLAN=<bucket> is an `init` for another environment, run in the
# same checkout while the plan is still going.
unset TF_DATA_DIR TF_CLI_ARGS_init CATVOX_TF_STATE_PREFIX CATVOX_POSTHOG_TF_STATE_PREFIX CATVOX_FUNCTION_REGION
cat >> "${tier_bin}/terraform" <<'EOS'
if [[ "$1" == -chdir=* ]]; then cd "${1#-chdir=}" || exit 1; shift; fi
record="${TF_DATA_DIR:-.terraform}/terraform.tfstate"
case "$1" in
  init)
    bucket="" prefix=""
    for arg in "$@" ${TF_CLI_ARGS_init-}; do
      case "$arg" in
        -backend=false) exit 0 ;;
        -backend-config=bucket=*) bucket="${arg#-backend-config=bucket=}" ;;
        -backend-config=prefix=*) prefix="${arg#-backend-config=prefix=}" ;;
      esac
    done
    mkdir -p "$(dirname "$record")"
    printf '{"version":3,"backend":{"type":"gcs","config":{"bucket":"%s","prefix":"%s"}}}\n' "$bucket" "$prefix" > "$record" ;;
  plan)
    if [[ -n "${TIER_INIT_DURING_PLAN-}" ]]; then
      sed -i.bak "s/\"bucket\":\"[^\"]*\"/\"bucket\":\"${TIER_INIT_DURING_PLAN}\"/" "$record"
    fi ;;
  output) printf 'plist from the state' | base64 ;;
esac
EOS
# Lets a smoke run stop before it calls the backend endpoints.
echo '[[ -z "${TIER_GCLOUD_FAILS-}" ]] || exit 1' >> "${tier_bin}/gcloud"
tier_repo="${tmpdir}/repo"
mkdir -p "${tier_repo}/terraform/core" "${tier_repo}/terraform/posthog"
cp -R Makefile scripts "$tier_repo/"

# Record $1 as the bucket both roots were last initialized with; none without $1.
# Every case starts with this environment's own.
initialize_roots() {
  local root prefix
  for root in core posthog; do
    if [[ "$root" == core ]]; then prefix=catvox/state; else prefix=posthog/state; fi
    rm -rf "${tier_repo}/terraform/${root}/.terraform"
    if [[ -n "${1:-}" ]]; then
      (cd "${tier_repo}/terraform/${root}" \
        && "${tier_bin}/terraform" init "-backend-config=bucket=$1" "-backend-config=prefix=${prefix}")
    fi
  done
}

write_tier_config() {  # one tier assignment per argument
  local value
  printf '%s\n' 'CATVOX_ENVIRONMENT = tiertest' 'CATVOX_PROJECT_ID = proj' \
    'CATVOX_TF_STATE_BUCKET = catvox-tf-state-proj' 'CATVOX_GCP_WIF_GITHUB_REF = refs/heads/main' \
    'CATVOX_FUNCTION_REGION = us-central1' > "$tier_cfg"
  for value in "$@"; do printf 'CATVOX_ENVIRONMENT_PROTECTED = %s\n' "$value" >> "$tier_cfg"; done
}

# environment-destroy needs the project number before it changes anything.
echo 'if [[ "$1 $2" == "projects describe" ]]; then echo 123456; fi' >> "${tier_bin}/gcloud"

# Usage: tier_make <target> [KEY=val make arguments]. Set TIER_SHELL to export
# that CATVOX_ENVIRONMENT_PROTECTED. The cache is kept between calls.
tier_make() {
  local shell_tier=(-u CATVOX_ENVIRONMENT_PROTECTED)
  if [[ -n "${TIER_SHELL+set}" ]]; then shell_tier=("CATVOX_ENVIRONMENT_PROTECTED=${TIER_SHELL}"); fi
  : > "$tier_log"
  : > "$tier_args"
  env -u MAKEFLAGS -u MAKELEVEL "${shell_tier[@]}" PATH="${tier_bin}:$PATH" make -C "$tier_repo" "$@" \
    CATVOX_ENVIRONMENT=tiertest "CATVOX_ENV_CONFIG=$tier_cfg" "CATVOX_ENV_CACHE_DIR=$tier_cache" \
    > "${tmpdir}/tier.out" 2>&1
}

# Every target that acts on the tier stops before any tool runs.
expect_tier_refused() {  # $1 = scenario; the rest are extra make arguments
  local scenario="$1" target; shift
  for target in terraform-init terraform-plan terraform-ci-plan "terraform-apply CONFIRM=apply" terraform-ci-apply \
    "terraform-import ADDRESS=a ID=b" "terraform-destroy CONFIRM=destroy" \
    posthog-terraform-init posthog-terraform-plan posthog-terraform-ci-plan \
    "posthog-terraform-apply CONFIRM=apply" posthog-terraform-ci-apply \
    "posthog-terraform-destroy CONFIRM=destroy" "environment-destroy CONFIRM=destroy" \
    terraform-check-backend posthog-terraform-check-backend \
    terraform-output-firebase-plist ios-validate-env-config-drift \
    configure-github-environment functions-integration functions-deploy ios-validate-env-config; do
    # shellcheck disable=SC2086 # a target with its own arguments
    if tier_make $target "$@"; then
      note "${scenario}: ${target} was not refused; calls: $(cat "$tier_log")"
      return 1
    fi
    if [[ -s "$tier_log" ]]; then
      note "${scenario}: ${target} ran a tool before refusing: $(cat "$tier_log")"
      return 1
    fi
    if ! grep -qE 'security tier|must be assigned exactly once|CATVOX_ENVIRONMENT_PROTECTED' "${tmpdir}/tier.out"; then
      note "${scenario}: ${target} failed for another reason: $(cat "${tmpdir}/tier.out")"
      return 1
    fi
  done
}

expect_terraform_tier() {  # $1 = scenario, $2 = tier
  if ! tier_make terraform-ci-plan || ! grep -qxF "terraform plan tier=[$2]" "$tier_log"; then
    note "$1: expected Terraform to get tier $2; calls: $(cat "$tier_log"); output: $(cat "${tmpdir}/tier.out")"
    return 1
  fi
}

case_tier_reaches_terraform() {
  rm -rf "$tier_cache"
  write_tier_config true;  expect_terraform_tier "protected config" true || return 1
  rm -rf "$tier_cache"
  write_tier_config false; expect_terraform_tier "mutable config" false || return 1
  # Control for the refusals below: a certain mutable tier reaches the tools.
  tier_make environment-destroy CONFIRM=destroy
  grep -q '^gcloud ' "$tier_log" || { note "mutable destroy never reached gcloud: $(cat "${tmpdir}/tier.out")"; return 1; }
}

case_uncertain_tier_is_refused() {
  rm -rf "$tier_cache"
  write_tier_config;            expect_tier_refused "undeclared" || return 1
  rm -rf "$tier_cache"
  write_tier_config false true; expect_tier_refused "false then true" || return 1
  rm -rf "$tier_cache"
  write_tier_config true false; expect_tier_refused "true then false" || return 1
  rm -rf "$tier_cache"
  write_tier_config "" true;    expect_tier_refused "blank then true" || return 1
}

# The cached fragment still says "false", but its config is gone.
case_stale_tier_cache_without_config_is_refused() {
  rm -rf "$tier_cache"
  write_tier_config false; expect_terraform_tier "warm the cache" false || return 1
  rm -f "$tier_cfg"
  expect_tier_refused "config deleted, cache kept" CATVOX_PROJECT_ID=proj || return 1
  # Nor may the deleted config's other values survive in the cache.
  tier_make environment-destroy CONFIRM=destroy && return 1
  grep -qF "CATVOX_PROJECT_ID is required" "${tmpdir}/tier.out" || { note "old project ID survived: $(cat "${tmpdir}/tier.out")"; return 1; }
  # Targets that need no environment keep working.
  tier_make help || { note "make help needs a config"; return 1; }
}

# The config became protected, but its timestamp says the cache is current.
case_stale_tier_cache_with_preserved_mtime_is_ignored() {
  rm -rf "$tier_cache"
  write_tier_config false; expect_terraform_tier "warm the cache" false || return 1
  touch -r "$tier_cfg" "${tmpdir}/mtime"
  write_tier_config true
  touch -r "${tmpdir}/mtime" "$tier_cfg"
  grep -q 'CATVOX_ENVIRONMENT_PROTECTED ?= false' "$tier_cache"/* || { note "the cache is not stale, so this proves nothing"; return 1; }
  expect_terraform_tier "stale cache" true || return 1
  if tier_make environment-destroy CONFIRM=destroy || [[ -s "$tier_log" ]] || ! grep -q "PROTECTED environment" "${tmpdir}/tier.out"; then
    note "destroy missed the protected gate; calls: $(cat "$tier_log"); output: $(cat "${tmpdir}/tier.out")"
    return 1
  fi
  if tier_make configure-github-environment || ! grep -q "GITHUB_ENVIRONMENT_REVIEWERS is required" "${tmpdir}/tier.out"; then
    note "configure treated a protected environment as mutable; output: $(cat "${tmpdir}/tier.out")"
    return 1
  fi
}

case_conflicting_tier_is_refused() {
  rm -rf "$tier_cache"
  write_tier_config true
  TIER_SHELL=false expect_tier_refused "shell says false" || return 1
  TIER_SHELL="" expect_tier_refused "shell says blank" || return 1
  expect_tier_refused "command line says false" CATVOX_ENVIRONMENT_PROTECTED=false || return 1
  TIER_SHELL=true expect_terraform_tier "shell agrees" true || return 1
}

# The tier covers only the environment, project, and state bucket named in the
# same xcconfig. A mutable environment's name with a protected project's ID used
# to pass as mutable: a debug token reached the apply, and destroy skipped the
# protected gate.
case_tier_of_another_environment_is_refused() {
  rm -rf "$tier_cache"
  write_tier_config false
  expect_tier_refused "project on the command line" CATVOX_PROJECT_ID=proj-protected || return 1
  CATVOX_PROJECT_ID=proj-protected expect_tier_refused "project in the shell" || return 1
  expect_tier_refused "state bucket" CATVOX_TF_STATE_BUCKET=catvox-tf-state-proj-protected || return 1
  if POSTHOG_API_KEY=phx_test tier_make posthog-environment-provision CATVOX_TF_STATE_BUCKET=catvox-tf-state-proj-protected \
    || [[ -s "$tier_log" ]]; then
    note "PostHog provisioning used another state bucket; calls: $(cat "$tier_args")"
    return 1
  fi
  sed -i.bak 's/^CATVOX_ENVIRONMENT = .*/CATVOX_ENVIRONMENT = other/' "$tier_cfg"
  expect_tier_refused "config of another environment" || return 1
}

# The PostHog root once had its own bucket variable. Set to another environment's
# bucket, it passed the tier check and reached an auto-approved apply there.
expect_posthog_bucket() {  # $1 = scenario, $2 = last Terraform command; the rest are make arguments
  local scenario="$1" last="$2" inits; shift 2
  # Provisioning still fails in its last step: the stand-ins have no outputs.
  POSTHOG_API_KEY=phx_test tier_make "$@"
  inits="$(grep '^terraform init ' "$tier_args")"
  if [[ -z "$inits" ]] || ! grep -q "^terraform ${last} " "$tier_args" \
    || grep -qvF -- '-backend-config=bucket=catvox-tf-state-proj -backend-config=prefix=posthog/state' <<<"$inits"; then
    note "${scenario}: expected init on catvox-tf-state-proj, then ${last}; calls: $(cat "$tier_args"); output: $(cat "${tmpdir}/tier.out")"
    return 1
  fi
}

case_posthog_uses_the_checked_state_bucket() {
  local other=catvox-tf-state-proj-protected
  # No deploy branch: provisioning would read the branch policy back from GitHub,
  # which the gh stand-in cannot answer.
  write_tier_config false; sed -i.bak '/^CATVOX_GCP_WIF_GITHUB_REF/d' "$tier_cfg"
  expect_posthog_bucket "provision" apply posthog-environment-provision || return 1
  expect_posthog_bucket "provision, command line" apply \
    posthog-environment-provision "CATVOX_POSTHOG_TF_STATE_BUCKET=$other" || return 1
  expect_posthog_bucket "destroy, command line" destroy \
    posthog-terraform-destroy CONFIRM=destroy "CATVOX_POSTHOG_TF_STATE_BUCKET=$other" || return 1
  CATVOX_POSTHOG_TF_STATE_BUCKET="$other" expect_posthog_bucket "provision, shell" apply \
    posthog-environment-provision || return 1
  CATVOX_POSTHOG_TF_STATE_BUCKET="$other" expect_posthog_bucket "destroy, shell" destroy \
    posthog-terraform-destroy CONFIRM=destroy || return 1
}

# Terraform acts on the backend its root was last initialized with, so every value
# above can be right and the state still be another environment's.
tf_targets_without_init=(terraform-ci-plan terraform-ci-apply "terraform-import ADDRESS=a ID=b"
  posthog-terraform-ci-plan posthog-terraform-ci-apply)
tf_targets_with_init=(terraform-plan "terraform-apply CONFIRM=apply" "terraform-destroy CONFIRM=destroy"
  posthog-terraform-plan "posthog-terraform-apply CONFIRM=apply" "posthog-terraform-destroy CONFIRM=destroy")

expect_backend_refused() {  # $1 = scenario, $2 = expected message, $3 = target; the rest are make arguments
  local scenario="$1" message="$2" target="$3"; shift 3
  # shellcheck disable=SC2086 # a target with its own arguments
  if tier_make $target "$@" || grep -qE '^terraform (plan|apply|import|destroy) ' "$tier_log" \
    || ! grep -qF "$message" "${tmpdir}/tier.out"; then
    note "${scenario}: ${target} was not refused; calls: $(cat "$tier_args"); output: $(cat "${tmpdir}/tier.out")"
    return 1
  fi
}

case_another_environments_backend_is_refused() {
  local other=catvox-tf-state-proj-protected target root
  write_tier_config false
  for target in "${tf_targets_without_init[@]}"; do
    initialize_roots "$other"
    expect_backend_refused "last init was another environment's" "against state bucket '${other}'" "$target" || return 1
    if [[ -s "$tier_log" ]]; then note "${target} ran a tool before refusing: $(cat "$tier_log")"; return 1; fi
    # The other root's backend says nothing about this one.
    initialize_roots catvox-tf-state-proj
    root=core
    if [[ "$target" == posthog-* ]]; then root=posthog; fi
    rm -rf "${tier_repo}/terraform/${root}/.terraform"
    expect_backend_refused "never initialized" "Terraform is not initialized here" "$target" || return 1
  done
  initialize_roots "$other"
  for target in "${tf_targets_with_init[@]}"; do
    expect_backend_refused "init kept the old backend" "against state bucket '${other}'" "$target" \
      CATVOX_TF_INIT_FLAGS=-backend=false CATVOX_POSTHOG_TF_INIT_FLAGS=-backend=false || return 1
  done
  # Control: the same targets run once their own init, or an earlier one, has
  # switched the root to this environment.
  for target in "${tf_targets_with_init[@]}" "${tf_targets_without_init[@]}"; do
    case "$target" in *-ci-* | *-import*) initialize_roots catvox-tf-state-proj ;; *) initialize_roots "$other" ;; esac
    # shellcheck disable=SC2086 # a target with its own arguments
    if ! tier_make $target || ! grep -qE '^terraform (plan|apply|import|destroy) ' "$tier_log"; then
      note "${target} was refused on this environment's backend: $(cat "${tmpdir}/tier.out")"
      return 1
    fi
  done
}

# `apply` reads the recorded backend again, after a plan that can take minutes. An
# `init` for another environment in that time used to send the apply there.
case_backend_switched_during_the_plan_is_refused() {
  local other=catvox-tf-state-proj-protected target
  write_tier_config false
  for target in "terraform-apply CONFIRM=apply" "posthog-terraform-apply CONFIRM=apply"; do
    # shellcheck disable=SC2086 # a target with its own arguments
    if TIER_INIT_DURING_PLAN="$other" tier_make $target || ! grep -q '^terraform plan ' "$tier_log" \
      || grep -q '^terraform apply ' "$tier_log" || ! grep -qF "against state bucket '${other}'" "${tmpdir}/tier.out"; then
      note "${target}: calls: $(cat "$tier_args"); output: $(cat "${tmpdir}/tier.out")"
      return 1
    fi
  done
}

# One TF_DATA_DIR for both roots gives them one record. The bucket is right in it,
# but PostHog planned to destroy core's resources, and the other way round.
expect_other_roots_state_refused() {  # $1 = own init, $2 = the other root's, $3 = its prefix; the rest are targets
  local own="$1" other="$2" prefix="$3" target; shift 3
  export TF_DATA_DIR="${tmpdir}/shared-data"
  tier_make "$other" || { note "${other} failed: $(cat "${tmpdir}/tier.out")"; return 1; }
  for target in "$@"; do
    expect_backend_refused "last init was the other root's" "prefix '${prefix}'" "$target" \
      CATVOX_TF_INIT_FLAGS=-backend=false CATVOX_POSTHOG_TF_INIT_FLAGS=-backend=false || return 1
    grep -qF "Run 'make ${own} CATVOX_ENVIRONMENT=tiertest'" "${tmpdir}/tier.out" \
      || { note "${target} names another init: $(cat "${tmpdir}/tier.out")"; return 1; }
  done
  # Control: the init that the message asks for is all it takes.
  tier_make "$own" || { note "${own} failed: $(cat "${tmpdir}/tier.out")"; return 1; }
  for target in "$@"; do
    # shellcheck disable=SC2086 # a target with its own arguments
    tier_make $target || { note "${target} still refused: $(cat "${tmpdir}/tier.out")"; return 1; }
  done
}

case_another_roots_state_is_refused() {
  local target core=() posthog=()
  write_tier_config false
  for target in "${tf_targets_without_init[@]}" "${tf_targets_with_init[@]}"; do
    if [[ "$target" == posthog-* ]]; then posthog+=("$target"); else core+=("$target"); fi
  done
  # Subshells, so that TF_DATA_DIR does not outlive them.
  (expect_other_roots_state_refused terraform-init posthog-terraform-init posthog/state "${core[@]}") || return 1
  (expect_other_roots_state_refused posthog-terraform-init terraform-init catvox/state "${posthog[@]}") || return 1
}

# Print every command in the Makefile on stdin that reads or changes state, as
# "checked line N: ..." when the line right before it is the check of that same
# root, and as "UNCHECKED line N: ..." otherwise. It knows the root from one
# `cd terraform/<root>` or one `-chdir=terraform/<root>`. Any other form, or two
# commands behind one check, is unchecked too.
state_commands() {
  awk '
    { line = line $0 }
    /\\$/ { next }
    line !~ /^[ \t]*#/ {
      rest = line; commands = 0
      while (match(rest, /(^|[^A-Za-z0-9_.-])terraform([ \t]+-[^ \t]+)*[ \t\\]+(apply|console|destroy|force-unlock|graph|import|output|plan|query|refresh|show|state|taint|untaint|workspace)([^A-Za-z0-9_-]|$)/)) {
        commands++
        rest = substr(rest, RSTART + RLENGTH - 1)
      }
      if (commands) {
        root = "unknown"; copy = line
        if (gsub(/(^|[^A-Za-z0-9_])cd[ \t]|-chdir=/, "&", copy) == 1 \
          && match(line, /(cd[ \t]+|-chdir=)terraform\/[a-z]+([ \t;&"]|$)/)) {
          root = substr(line, RSTART, RLENGTH); sub(/.*terraform\//, "", root); sub(/[^a-z].*/, "", root)
        }
        checked = (commands == 1 && previous == "\t$(catvox_require_" root "_backend)")
        print (checked ? "checked" : "UNCHECKED") " line " FNR ": " line
      }
    }
    { previous = line; line = "" }
  '
}

# A new target must not reopen the gap. A script that calls Terraform itself needs
# its own check, and then a place in the list below.
case_every_state_command_follows_its_check() {
  local commands unchecked callers recipe
  commands="$(state_commands < Makefile)"
  unchecked="$(grep '^UNCHECKED' <<<"$commands")"
  if [[ -n "$unchecked" || "$(grep -c '^checked' <<<"$commands")" -lt 15 ]]; then
    note "state commands without their check: ${unchecked:-too few commands found: ${commands}}"
    return 1
  fi
  callers="$(grep -rlE "terraform.*-chdir=|-chdir=terraform|cd [^ ]*terraform/(core|posthog)|['\"]terraform['\"], *\[" \
    scripts --exclude-dir=test | sort | tr '\n' ' ')"
  if [[ "$callers" != "scripts/create-environment.sh scripts/import-preexisting-resources.sh scripts/smoke.mjs scripts/write-environment-config.sh " ]]; then
    note "scripts that call Terraform have changed: ${callers}"
    return 1
  fi
  # The search itself. Nobody guarded any of these recipes (\n and \t are escapes).
  while IFS= read -r recipe; do
    commands="$(printf 'new-target:\n%b\n' "$recipe" | state_commands)"
    if ! grep -q '^UNCHECKED' <<<"$commands"; then
      note "not noticed: ${recipe}"
      return 1
    fi
  done <<'EOS'
\t@cd terraform/core && terraform apply -auto-approve
\t@cd terraform/core && terraform apply
\t@terraform -chdir=terraform/core apply -auto-approve
\t@terraform -chdir=terraform/core apply
\t@terraform -chdir=terraform/posthog -no-color destroy; echo done
\t@cd terraform/core && $(catvox_tf_env_args) terraform apply $(FLAGS)
\t@cd terraform/core && \\\n\t\tterraform \\\n\t\tapply
\t@cd terraform/core && terraform state list
\t@x="$$(terraform -chdir=terraform/core output -raw name)"
\t@cd terraform/core && /opt/bin/terraform apply
\t$(catvox_require_posthog_backend)\n\t@terraform -chdir=terraform/core apply
\t$(catvox_require_core_backend)\n\t@cd terraform/core && terraform plan && terraform apply
\t$(catvox_require_core_backend)\n\t@cd terraform/core && terraform -chdir=../posthog apply
\t$(catvox_require_core_backend)\n\t@terraform -chdir=$(ROOT) apply
\t$(catvox_require_core_backend)\n\t@echo ready\n\t@cd terraform/core && terraform apply
EOS
  # Controls: both forms pass behind their own check, and so does what needs none.
  while IFS= read -r recipe; do
    commands="$(printf 'new-target:\n%b\n' "$recipe" | state_commands)"
    if grep -q '^UNCHECKED' <<<"$commands"; then
      note "wrongly refused: ${recipe}"
      return 1
    fi
  done <<'EOS'
\t$(catvox_require_core_backend)\n\t@cd terraform/core && terraform apply
\t$(catvox_require_posthog_backend)\n\t@terraform -chdir=terraform/posthog apply
\t@cd terraform/core && terraform init && terraform validate -no-color
\t@make terraform-apply CONFIRM=apply
\t# then terraform apply
EOS
}

# Reading another environment's state is a mistake too: its Firebase plist would
# replace this environment's.
case_state_readers_need_this_environments_backend() {
  local other=catvox-tf-state-proj-protected target plist="${tier_repo}/exported.plist"
  local output=CATVOX_FIREBASE_PLIST_OUTPUT=exported.plist
  write_tier_config false
  echo 'committed plist' > "$plist"
  initialize_roots "$other"
  for target in terraform-output-firebase-plist ios-validate-env-config-drift \
    terraform-check-backend posthog-terraform-check-backend; do
    if tier_make "$target" "$output" || [[ -s "$tier_log" ]] \
      || ! grep -qF "against state bucket '${other}'" "${tmpdir}/tier.out"; then
      note "${target} was not refused; calls: $(cat "$tier_args"); output: $(cat "${tmpdir}/tier.out")"
      return 1
    fi
  done
  [[ "$(cat "$plist")" == 'committed plist' ]] || { note "the plist was overwritten: $(cat "$plist")"; return 1; }
  # Controls. This config has no Firebase values yet, as in a first bootstrap, so
  # the export ends with a failed validation, after it has written the plist.
  initialize_roots catvox-tf-state-proj
  for target in terraform-check-backend posthog-terraform-check-backend; do
    tier_make "$target" || { note "${target}: own backend refused: $(cat "${tmpdir}/tier.out")"; return 1; }
  done
  tier_make terraform-output-firebase-plist "$output"
  [[ "$(cat "$plist")" == 'plist from the state' ]] || { note "no export: $(cat "${tmpdir}/tier.out")"; return 1; }
  tier_make ios-validate-env-config-drift "$output" || { note "drift check failed: $(cat "${tmpdir}/tier.out")"; return 1; }
}

# scripts/smoke.mjs runs its own init and then refreshes, without going through a
# make target. It needs a complete config. gcloud fails here, so no run gets as
# far as the endpoints.
write_smoke_config() {
  cat > "$tier_cfg" <<'EOS'
CATVOX_ENVIRONMENT = tiertest
CATVOX_ENVIRONMENT_PROTECTED = false
CATVOX_PROJECT_ID = proj
CATVOX_TF_STATE_BUCKET = catvox-tf-state-proj
CATVOX_FUNCTION_REGION = us-central1
CATVOX_FIRESTORE_LOCATION = nam5
CATVOX_GCP_CI_SERVICE_ACCOUNT = catvox-ci-sa@proj.iam.gserviceaccount.com
CATVOX_GCP_WIF_PROVIDER = projects/1/locations/global/workloadIdentityPools/pool/providers/provider
CATVOX_IOS_BUNDLE_ID = com.example.tiertest
CATVOX_FIREBASE_IOS_APP_DISPLAY_NAME = Tier Test
CATVOX_FIREBASE_IOS_APP_DELETION_POLICY = DELETE
CATVOX_FIREBASE_APPLE_TEAM_ID = TEAM123456
CATVOX_FIREBASE_FIRESTORE_APP_CHECK_ENFORCEMENT = UNENFORCED
CATVOX_MANAGE_GCF_SOURCES_BUCKET_IAM = true
CATVOX_SIGNED_UPLOAD_URL_HOST = upload.invalid
CATVOX_ANALYSE_VIDEO_HOST = analyse.invalid
CATVOX_FIREBASE_APP_ID = 1:1:ios:1
CATVOX_FIREBASE_API_KEY = key
CATVOX_POSTHOG_PROJECT_TOKEN = phc_token
CATVOX_POSTHOG_HOST_NAME = us.i.posthog.com
CATVOX_POSTHOG_API_HOST_NAME = us.posthog.com
CATVOX_POSTHOG_PROJECT_ID = 1
CATVOX_POSTHOG_ORGANIZATION_ID = org
EOS
}

smoke() { TF_VAR_alert_email=a@example.com TIER_GCLOUD_FAILS=1 tier_make smoke; }

expect_smoke_refused() {  # $1 = scenario, $2 = expected message
  if smoke || grep -q ' plan ' "$tier_args" || grep -qF 'refresh-only plan completed' "${tmpdir}/tier.out" \
    || ! grep -qF "$2" "${tmpdir}/tier.out"; then
    note "smoke, $1: not refused; calls: $(cat "$tier_args"); output: $(cat "${tmpdir}/tier.out")"
    return 1
  fi
}

expect_smoke_refreshes() {  # $1 = scenario
  smoke
  if ! grep -qF 'ok: terraform refresh-only plan completed' "${tmpdir}/tier.out"; then
    note "smoke, $1: did not refresh; calls: $(cat "$tier_args"); output: $(cat "${tmpdir}/tier.out")"
    return 1
  fi
}

case_smoke_refreshes_only_its_own_state() {
  local other=catvox-tf-state-proj-protected
  write_smoke_config
  initialize_roots "$other"
  TF_CLI_ARGS_init=-backend=false expect_smoke_refused "another environment's backend kept" "against state bucket '${other}'" || return 1
  expect_smoke_refreshes "after its own init" || return 1
  TF_CLI_ARGS_init=-backend=false CATVOX_TF_STATE_PREFIX=posthog/state expect_smoke_refused "another prefix kept" "prefix 'catvox/state'" || return 1
  CATVOX_TF_STATE_PREFIX=other/state expect_smoke_refreshes "its own prefix" || return 1
  TF_DATA_DIR=.smoke-data expect_smoke_refreshes "data directory relative to the root" || return 1
}

# The check reads the file Terraform reads, and nothing it cannot read passes.
case_backend_check_reads_what_terraform_reads() {
  local dir="${tmpdir}/root" check="${repo_root}/scripts/lib/require-terraform-backend.mjs" content
  backend_check() { (cd "$dir" && env -u TF_DATA_DIR "$@" node "$check" mine pre/fix 'make init') > "${tmpdir}/backend.out" 2>&1; }
  mkdir -p "$dir/.terraform" "$dir/elsewhere"
  echo '{"backend":{"type":"gcs","config":{"bucket":"mine","prefix":"pre/fix"}}}' > "$dir/.terraform/terraform.tfstate"
  echo '{"backend":{"type":"gcs","config":{"bucket":"other","prefix":"pre/fix"}}}' > "$dir/elsewhere/terraform.tfstate"
  backend_check || { note "own bucket refused: $(cat "${tmpdir}/backend.out")"; return 1; }
  backend_check TF_DATA_DIR= || { note "empty TF_DATA_DIR refused: $(cat "${tmpdir}/backend.out")"; return 1; }
  if backend_check TF_DATA_DIR=elsewhere; then note "TF_DATA_DIR ignored"; return 1; fi
  for content in '' 'not json' 'null' '{}' '{"backend":{"type":"gcs"}}' '{"backend":{"type":"gcs","config":{}}}' \
    '{"backend":{"type":"s3","config":{"bucket":"mine","prefix":"pre/fix"}}}' \
    '{"backend":{"type":"gcs","config":{"bucket":"mine-too","prefix":"pre/fix"}}}' \
    '{"backend":{"type":"gcs","config":{"bucket":"mine","prefix":"pre/fix2"}}}' \
    '{"backend":{"type":"gcs","config":{"bucket":"mine","prefix":null}}}'; do
    printf '%s' "$content" > "$dir/.terraform/terraform.tfstate"
    if backend_check; then note "accepted: ${content}"; return 1; fi
  done
  # Nothing to compare with is not a match, even when nothing was recorded either.
  echo '{"backend":{"type":"gcs","config":{"bucket":"","prefix":"pre/fix"}}}' > "$dir/.terraform/terraform.tfstate"
  if (cd "$dir" && node "$check" "" pre/fix 'make init') > /dev/null 2>&1; then note "accepted an empty bucket"; return 1; fi
  echo '{"backend":{"type":"gcs","config":{"bucket":"mine","prefix":""}}}' > "$dir/.terraform/terraform.tfstate"
  if (cd "$dir" && node "$check" mine "" 'make init') > /dev/null 2>&1; then note "accepted an empty prefix"; return 1; fi
}

# The mutation gate goes by environment name. The refusals are in
# expect_tier_refused; this is the run that must still get through.
case_integration_tests_run_against_their_own_project() {
  rm -rf "$tier_cache"
  write_tier_config false
  if ! tier_make functions-integration || ! grep -qxF "npm env=[tiertest] project=[proj] config=[${tier_cfg}]" "$tier_args"; then
    note "calls: $(cat "$tier_args"); output: $(cat "${tmpdir}/tier.out")"
    return 1
  fi
}

# A deploy also acts on the region: the cleanup policy goes there. The refusals of
# another project are in expect_tier_refused.
expect_deploy_refused() {  # $1 = scenario, $2 = expected message; the rest are extra make arguments
  local scenario="$1" message="$2"; shift 2
  if tier_make functions-deploy "$@" || [[ -s "$tier_log" ]] || ! grep -qF "$message" "${tmpdir}/tier.out"; then
    note "${scenario}: not refused; calls: $(cat "$tier_args"); output: $(cat "${tmpdir}/tier.out")"
    return 1
  fi
}
expect_deploy_region_refused() { expect_deploy_refused "$1" 'error: CATVOX_FUNCTION_REGION ' "${@:2}"; }

expect_deploy_to_own_project() {  # $1 = scenario; the rest are extra make arguments
  local scenario="$1" expected; shift
  expected='firebase functions:artifacts:setpolicy --project proj --location us-central1 --days 7 --non-interactive --force
firebase deploy --only functions --project proj
firebase region=[us-central1] account=[catvox-backend-sa@proj.iam.gserviceaccount.com]'
  if ! tier_make functions-deploy "$@" || [[ "$(head -n 1 "$tier_args")" != "npm --prefix functions run build" ]] \
    || [[ "$(grep '^firebase ' "$tier_args" | sed '2d')" != "$expected" ]]; then
    note "${scenario}: calls: $(cat "$tier_args"); output: $(cat "${tmpdir}/tier.out")"
    return 1
  fi
}

case_functions_deploy_uses_its_own_project_and_region() {
  local other=catvox-backend-sa@proj-protected.iam.gserviceaccount.com
  rm -rf "$tier_cache"
  write_tier_config false
  expect_deploy_to_own_project "nothing overridden" || return 1
  expect_deploy_to_own_project "same values on the command line" CATVOX_PROJECT_ID=proj CATVOX_FUNCTION_REGION=us-central1 || return 1
  # The functions must never run as another project's account.
  expect_deploy_to_own_project "account on the command line" "CATVOX_BACKEND_SERVICE_ACCOUNT=$other" || return 1
  CATVOX_BACKEND_SERVICE_ACCOUNT="$other" expect_deploy_to_own_project "account in the shell" || return 1
  expect_deploy_region_refused "region on the command line" CATVOX_FUNCTION_REGION=europe-west1 || return 1
  CATVOX_FUNCTION_REGION=europe-west1 expect_deploy_region_refused "region in the shell" || return 1
  CATVOX_FUNCTION_REGION="" expect_deploy_region_refused "blank region in the shell" || return 1
  echo 'CATVOX_FUNCTION_REGION = europe-west1' >> "$tier_cfg"
  expect_deploy_region_refused "two regions" || return 1
  rm -rf "$tier_cache"
  write_tier_config false; sed -i.bak '/^CATVOX_FUNCTION_REGION/d' "$tier_cfg"
  expect_deploy_region_refused "no region in the config" CATVOX_FUNCTION_REGION=us-central1 || return 1
}

# The Firebase CLI loads these files into the deployed functions, whose code prefers a
# CATVOX_PROJECT_ID from there to the project they run in.
case_functions_deploy_refuses_env_files() {
  local dir="${tier_repo}/functions" file rc=0
  rm -rf "$tier_cache"
  write_tier_config false
  mkdir -p "$dir"
  for file in .env .env.proj; do
    echo 'CATVOX_PROJECT_ID=proj-protected' > "${dir}/${file}"
    expect_deploy_refused "$file" "error: functions/${file} exists" || rc=1
    rm -f "${dir}/${file}"
  done
  # Controls: the CLI does not read these on a deploy to this project.
  touch "${dir}/.env.local" "${dir}/.env.proj-protected"
  expect_deploy_to_own_project "files the CLI does not read" || rc=1
  rm -rf "$dir"
  return "$rc"
}

# A target that is given the project ID must prove whose it is. The ones listed here
# hand it to a script. Each script makes the same check itself, except the doctor,
# which only reads.
case_every_target_given_the_project_checks_it() {
  local unchecked
  unchecked="$(awk '
    function report() { if (given && !checked) print target }
    /^[A-Za-z0-9_.-]+:([^=]|$)/ {
      report(); target = $1; sub(/:.*/, "", target); given = 0; checked = /[ \t]check-environment-tier([ \t]|$)/
    }
    /^\t.*\$\((CATVOX_PROJECT_ID|catvox_tf_env_args)\)/ { given = 1 }
    /^\t\$\(call catvox_require_destroy_ack,/ { checked = 1 }
    END { report() }
  ' Makefile | sort | tr '\n' ' ')"
  if [[ "$unchecked" != "environment-create environment-destroy environment-doctor environment-write-config posthog-environment-provision " ]]; then
    note "targets given the project ID without a check: ${unchecked}"
    return 1
  fi
}

# With nothing to compare against, a match would prove nothing.
case_unset_project_is_refused() {
  rm -rf "$tier_cache"
  write_tier_config false; sed -i.bak '/^CATVOX_PROJECT_ID/d' "$tier_cfg"
  expect_tier_refused "no project in the config" CATVOX_PROJECT_ID=proj || return 1
  rm -rf "$tier_cache"
  write_tier_config false; sed -i.bak 's/^CATVOX_PROJECT_ID = .*/CATVOX_PROJECT_ID = replace-with-project-id/' "$tier_cfg"
  expect_tier_refused "placeholder project" || return 1
  rm -rf "$tier_cache"
  write_tier_config false; echo 'CATVOX_PROJECT_ID = proj-protected' >> "$tier_cfg"
  expect_tier_refused "two projects" || return 1
}

# The cache still names the old project; the config, with its old timestamp,
# already names a new one.
case_stale_project_cache_is_refused() {
  rm -rf "$tier_cache"
  write_tier_config false; expect_terraform_tier "warm the cache" false || return 1
  touch -r "$tier_cfg" "${tmpdir}/mtime"
  sed -i.bak 's/^CATVOX_PROJECT_ID = .*/CATVOX_PROJECT_ID = proj-new/' "$tier_cfg"
  touch -r "${tmpdir}/mtime" "$tier_cfg"
  expect_tier_refused "stale project" || return 1
}

case_single_root_destroys_need_the_protected_ack() {
  local target
  rm -rf "$tier_cache"
  write_tier_config true
  for target in terraform-destroy posthog-terraform-destroy; do
    for ack in "" other; do
      if tier_make "$target" CONFIRM=destroy "ALLOW_PROTECTED_DESTROY=$ack" || [[ -s "$tier_log" ]] \
        || ! grep -q "PROTECTED environment" "${tmpdir}/tier.out"; then
        note "${target} missed the protected gate (ack '${ack}'); calls: $(cat "$tier_log"); output: $(cat "${tmpdir}/tier.out")"
        return 1
      fi
    done
    if tier_make "$target" ALLOW_PROTECTED_DESTROY=tiertest || [[ -s "$tier_log" ]]; then
      note "${target} ran without CONFIRM=destroy; calls: $(cat "$tier_log")"
      return 1
    fi
    if ! tier_make "$target" CONFIRM=destroy ALLOW_PROTECTED_DESTROY=tiertest || ! grep -q '^terraform destroy ' "$tier_log"; then
      note "${target} refused a matching ack; output: $(cat "${tmpdir}/tier.out")"
      return 1
    fi
  done
  # environment-destroy hands the ack to both nested makes. The run then fails at
  # the last step, because the gcloud stand-in never reports a bucket as gone.
  tier_make environment-destroy CONFIRM=destroy ALLOW_PROTECTED_DESTROY=tiertest
  if [[ "$(grep -c '^terraform destroy ' "$tier_log")" != 2 ]]; then
    note "environment-destroy did not reach both Terraform destroys; calls: $(cat "$tier_log"); output: $(cat "${tmpdir}/tier.out")"
    return 1
  fi
  rm -rf "$tier_cache"
  write_tier_config false
  for target in terraform-destroy posthog-terraform-destroy; do
    if ! tier_make "$target" CONFIRM=destroy || ! grep -q '^terraform destroy ' "$tier_log"; then
      note "${target} refused a mutable environment; output: $(cat "${tmpdir}/tier.out")"
      return 1
    fi
  done
}

# scripts/smoke.mjs builds its own TF_VAR_* set and no CI job runs it, so a
# variable added only to the Makefile would first fail at a protected smoke.
case_smoke_passes_the_same_terraform_variables() {
  local from_make from_smoke
  from_make="$(grep '^catvox_tf_env_args = ' Makefile | grep -oE 'TF_VAR_[a-z_]+' | sort -u)"
  from_smoke="$(sed -n '/^function terraformEnvironment/,/^}/p' scripts/smoke.mjs | grep -oE 'TF_VAR_[a-z_]+' | sort -u)"
  if [[ -z "$from_make" || "$from_make" != "$from_smoke" ]]; then
    note "Makefile and scripts/smoke.mjs pass different Terraform variables:"
    note "$(diff <(echo "$from_make") <(echo "$from_smoke"))"
    return 1
  fi
}

printf 'makefile env-cache tests\n'
run_case cache_filename_encodes_default_path
run_case distinct_cache_per_config_path
run_case cache_hit_on_repeat
run_case cache_invalidates_on_xcconfig_touch
run_case missing_config_requires_explicit_project_id
run_case tier_reaches_terraform
run_case uncertain_tier_is_refused
run_case stale_tier_cache_without_config_is_refused
run_case stale_tier_cache_with_preserved_mtime_is_ignored
run_case conflicting_tier_is_refused
run_case tier_of_another_environment_is_refused
run_case posthog_uses_the_checked_state_bucket
run_case another_environments_backend_is_refused
run_case backend_switched_during_the_plan_is_refused
run_case another_roots_state_is_refused
run_case every_state_command_follows_its_check
run_case state_readers_need_this_environments_backend
run_case smoke_refreshes_only_its_own_state
run_case backend_check_reads_what_terraform_reads
run_case integration_tests_run_against_their_own_project
run_case functions_deploy_uses_its_own_project_and_region
run_case functions_deploy_refuses_env_files
run_case every_target_given_the_project_checks_it
run_case unset_project_is_refused
run_case stale_project_cache_is_refused
run_case single_root_destroys_need_the_protected_ack
run_case smoke_passes_the_same_terraform_variables

printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [[ "$fail" -ne 0 ]]; then
  printf 'failed: %s\n' "${failed_cases[*]}"
  exit 1
fi
