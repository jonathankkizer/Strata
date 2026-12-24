#!/usr/bin/env bash
#
# Prints one version's section of the changelog, or fails if it hasn't got one.
#
#   release-notes.sh 0.7.0

set -euo pipefail
CHANGELOG="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/Strata/Resources/CHANGELOG.md"
NOTES="$(awk -v heading="## $1" '$0 == heading { found = 1; next } /^## / { found = 0 } found' "$CHANGELOG")"
if [[ -z "${NOTES//[[:space:]]/}" ]]; then
    echo "There's nothing under \"## $1\" in $CHANGELOG." >&2
    exit 1
fi
printf '%s\n' "$NOTES"
