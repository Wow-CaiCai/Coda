#!/usr/bin/env bash
set -euo pipefail

# Compute and persist the next iOS CFBundleVersion so every local build
# strictly increments by +1 (preventing iOS LaunchServices cache staleness
# when sideloading over the same Bundle ID without a new git commit).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
COUNTER_FILE="$REPO_ROOT/dist/.ios-build-number"

GIT_BASE=100
if GIT_COUNT="$(git -C "$REPO_ROOT" rev-list --count HEAD 2>/dev/null)"; then
  GIT_BASE=$((100 + GIT_COUNT))
fi

LAST_BUILD=0
if [ -f "$COUNTER_FILE" ]; then
  RAW_LAST="$(tr -dc '0-9' < "$COUNTER_FILE" || true)"
  if [ -n "$RAW_LAST" ]; then
    LAST_BUILD="$RAW_LAST"
  fi
fi

BASE="$GIT_BASE"
if [ "$LAST_BUILD" -gt "$BASE" ]; then
  BASE="$LAST_BUILD"
fi

NEXT_BUILD=$((BASE + 1))
mkdir -p "$REPO_ROOT/dist"
printf '%s\n' "$NEXT_BUILD" > "$COUNTER_FILE"
printf '%s\n' "$NEXT_BUILD"
