#!/bin/bash
set -euo pipefail

declare -ra COMMANDS=(make docker aws jq curl)
declare -a MISSING=()

for COMMAND in "${COMMANDS[@]}"; do
    if ! command -v "$PACKAGE" >/dev/null 2>&1; then
        MISSING+=("$COMMAND")
    fi
done

if (( ${#MISSING[@]} > 0 )); then
    echo "Missing required tools: ${MISSING[*]}" >&2
    exit 1
fi