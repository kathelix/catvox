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
# Usage: read-environment-tier.sh <xcconfig>   (relative paths: from the repo root)

set -euo pipefail

die() { printf 'error: %s\n' "$*" >&2; exit 2; }

file="${1:-}"
[[ -n "$file" ]] || die "read-environment-tier.sh needs an xcconfig path"
if [[ "$file" != /* ]]; then
  file="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/${file}"
fi
[[ -f "$file" ]] || die "security tier unknown: ${file} does not exist"

# Conditional assignments (KEY[config=...]) count too: Xcode would honour them.
assignments="$(awk '
  /^[ \t]*CATVOX_ENVIRONMENT_PROTECTED[ \t]*(=|\[)/ {
    sub(/^[^=]*=/, ""); gsub(/^[ \t\r]+|[ \t\r]+$/, ""); print "[" $0 "]"
  }' "$file")"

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

printf '%s\n' "$tier"
