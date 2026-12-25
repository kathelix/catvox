#!/usr/bin/env bash
# Print an environment's security tier (ADR-0026) from its xcconfig: "true" for
# protected, "false" for mutable. Anything less certain exits 2 with the reason
# on stderr and nothing on stdout, so no caller can mistake it for mutable.
#
# This is the only reader for decisions that depend on the tier. It reads the
# file itself, not the Makefile's cached fragment (which can outlive an edit or
# the file), and requires exactly one CATVOX_ENVIRONMENT_PROTECTED assignment:
# with two, Make and Xcode would each pick a different one.
#
# A CATVOX_ENVIRONMENT_PROTECTED inherited from the shell or given on the make
# command line never overrides the file. One that disagrees with it is refused.
#
# The tier belongs to the environment, project, and state bucket named in the
# same file. The caller can hold others: the shell and the make command line
# override the xcconfig. So a caller that acts on an environment passes the three
# values it is about to use, and any that differs from the file is refused. Only a
# caller that has no state bucket, such as the integration tests, leaves it out.
# Without any of them this only reports what the file says, for validators.
#
# Usage: read-environment-tier.sh <xcconfig> [<environment> <project-id> [<state-bucket>]]
#        (relative paths: from the repo root)

set -euo pipefail

die() { printf 'error: %s\n' "$*" >&2; exit 2; }

[[ $# -eq 1 || $# -eq 3 || $# -eq 4 ]] || die "usage: read-environment-tier.sh <xcconfig> [<environment> <project-id> [<state-bucket>]]"
file="$1"
[[ -n "$file" ]] || die "read-environment-tier.sh needs an xcconfig path"
if [[ "$file" != /* ]]; then
  file="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/${file}"
fi
[[ -f "$file" ]] || die "security tier unknown: ${file} does not exist"

# Print the value of every assignment of key $1, as [value], one per line.
# Conditional assignments (KEY[config=...]) count too: Xcode would honour them.
assignments_of() {
  awk -v key="$1" '
    $0 ~ "^[ \t]*" key "[ \t]*(=|\\[)" {
      sub(/^[^=]*=/, ""); gsub(/^[ \t\r]+|[ \t\r]+$/, ""); print "[" $0 "]"
    }' "$file"
}

# Refuse unless the file assigns key $1 exactly once, to the value $2 that the
# caller is about to act on.
require_same() {
  local found value
  found="$(assignments_of "$1")"
  [[ "$found" != *$'\n'* ]] || die "$1 must be assigned exactly once in ${file}, found: ${found//$'\n'/ }"
  value="${found#\[}"
  value="${value%\]}"
  case "$value" in
    "" | *replace-with* | *'<'* | *'$('*)
      die "$1 is not set in ${file} (found: '${value}'). Set it there first: the security tier covers only what that file names." ;;
  esac
  [[ "$2" == "$value" ]] || die "$1 is '$2' for this run, but '${value}' in ${file}, so that file's security tier does not cover it. Check CATVOX_ENVIRONMENT, CATVOX_ENV_CONFIG, and any value exported in the shell or given to make."
}

assignments="$(assignments_of CATVOX_ENVIRONMENT_PROTECTED)"
case "$assignments" in
  "[true]")  tier=true ;;
  "[false]") tier=false ;;
  "") die "security tier not declared: set CATVOX_ENVIRONMENT_PROTECTED to true or false in ${file}" ;;
  *$'\n'*) die "security tier ambiguous: CATVOX_ENVIRONMENT_PROTECTED must be assigned exactly once in ${file}, found: ${assignments//$'\n'/ }" ;;
  *) die "CATVOX_ENVIRONMENT_PROTECTED must be true or false in ${file}, found: ${assignments}" ;;
esac

if [[ -n "${CATVOX_ENVIRONMENT_PROTECTED+set}" && "$CATVOX_ENVIRONMENT_PROTECTED" != "$tier" ]]; then
  die "CATVOX_ENVIRONMENT_PROTECTED is '${CATVOX_ENVIRONMENT_PROTECTED}' in the shell or on the make command line, but ${tier} in ${file}. Unset it and re-run."
fi

if [[ $# -ge 3 ]]; then
  require_same CATVOX_ENVIRONMENT "$2"
  require_same CATVOX_PROJECT_ID "$3"
fi
if [[ $# -eq 4 ]]; then
  require_same CATVOX_TF_STATE_BUCKET "$4"
fi

printf '%s\n' "$tier"
