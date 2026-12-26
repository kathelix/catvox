#!/usr/bin/env bash
# Refuse (exit 2) while a dotenv file exists that a Functions deploy to this project
# would load. The Firebase CLI puts these files into the deployed functions, where a
# CATVOX_PROJECT_ID replaces the project they run in. No environment needs one, and git
# ignores functions/.env, so a leftover does not show.
#
# Usage: check-functions-env-files.sh <project-id>

set -euo pipefail

if [[ $# -ne 1 || -z "$1" ]]; then
  echo "usage: check-functions-env-files.sh <project-id>" >&2
  exit 2
fi

cd "$(dirname "${BASH_SOURCE[0]}")/../.."

for file in functions/.env "functions/.env.$1"; do
  if [[ -e "$file" ]]; then
    printf 'error: %s exists, and the Firebase CLI would load it into the deployed functions. Move it out of functions/ and re-run.\n' "$file" >&2
    exit 2
  fi
done
