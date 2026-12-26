#!/usr/bin/env bash
# Shared xcconfig checks. Sourced (not executed) by the scripts in scripts/lib that
# read an xcconfig, and by scripts that act on a value from one.
#
# Validation rules:
# - keys ending in _HOST or _HOST_NAME must be hostnames only: no scheme, path,
#   or trailing slash. config/environments/<env>.xcconfig stores hostnames
#   only; full URLs are composed downstream (Makefile, project.yml). xcconfig
#   also truncates "https://..." values at the "//" because "//" starts a
#   comment, so an unvalidated scheme silently corrupts the value.
# - retired duplicate aliases must not be reintroduced. CATVOX_PROJECT_ID and
#   CATVOX_IOS_BUNDLE_ID are the canonical committed keys.
#
# Usage:
#   if ! err=$(xcconfig_validate_value "$file" "$key" "$value"); then
#     printf '%s\n' "$err" >&2
#     exit 2
#   fi

xcconfig_validate_value() {
  local file="$1" key="$2" value="$3"
  case "$key" in
    GCP_PROJECT_ID|FIREBASE_PROJECT)
      printf 'error: %s in %s is retired; use CATVOX_PROJECT_ID' \
        "$key" "$file"
      return 1
      ;;
    CATVOX_PRODUCT_BUNDLE_IDENTIFIER)
      printf 'error: %s in %s is retired; use CATVOX_IOS_BUNDLE_ID' \
        "$key" "$file"
      return 1
      ;;
  esac

  if [[ "$key" =~ (_HOST|_HOST_NAME)$ && "$value" == *"/"* ]]; then
    printf 'error: %s in %s must be a hostname only, got %s' \
      "$key" "$file" "$value"
    return 1
  fi
  return 0
}

# Print the value of every assignment of key $2 in file $1, as [value], one per line.
# Conditional assignments (KEY[config=...]) count too: Xcode would honour them.
xcconfig_assignments() {
  awk -v key="$2" '
    $0 ~ "^[ \t]*" key "[ \t]*(=|\\[)" {
      sub(/^[^=]*=/, ""); gsub(/^[ \t\r]+|[ \t\r]+$/, ""); print "[" $0 "]"
    }' "$1"
}

# Return 2, with the reason on stderr, unless file $1 assigns key $2 exactly once, to
# the value $3 that the caller is about to act on. The shell and the make command line
# override the file. With two assignments, Make takes the first and Xcode the last.
xcconfig_require_value() {
  local file="$1" key="$2" used="$3" found value
  found="$(xcconfig_assignments "$file" "$key")"
  if [[ "$found" == *$'\n'* ]]; then
    printf 'error: %s must be assigned exactly once in %s, found: %s\n' "$key" "$file" "${found//$'\n'/ }" >&2
    return 2
  fi
  value="${found#\[}"
  value="${value%\]}"
  case "$value" in
    "" | *replace-with* | *'<'* | *'$('*)
      printf "error: %s is not set in %s (found: '%s'). Set it there first.\n" "$key" "$file" "$value" >&2
      return 2 ;;
  esac
  if [[ "$used" != "$value" ]]; then
    printf "error: %s is '%s' for this run, but '%s' in %s. Check CATVOX_ENVIRONMENT, CATVOX_ENV_CONFIG, and any value exported in the shell or given to make.\n" \
      "$key" "$used" "$value" "$file" >&2
    return 2
  fi
}
