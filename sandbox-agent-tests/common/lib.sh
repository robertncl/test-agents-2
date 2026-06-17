#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# lib.sh — shared helpers sourced by each sandbox's run-tests.sh.

set -uo pipefail

if [[ -t 1 ]]; then
    BOLD='\033[1m'; DIM='\033[2m'; RED='\033[31m'; GREEN='\033[32m'
    YELLOW='\033[33m'; CYAN='\033[36m'; RESET='\033[0m'
else
    BOLD=''; DIM=''; RED=''; GREEN=''; YELLOW=''; CYAN=''; RESET=''
fi

step()  { printf "\n${BOLD}${CYAN}â–¸ %s${RESET}\n" "$1"; }
info()  { printf "  ${DIM}%s${RESET}\n" "$1"; }
warn()  { printf "  ${YELLOW}! %s${RESET}\n" "$1"; }
die()   { printf "  ${RED}âœ— %s${RESET}\n" "$1" >&2; exit 1; }

# require <bin> <hint> — abort with an install hint if a tool is missing.
require() {
    command -v "$1" >/dev/null 2>&1 || die "'$1' not found. $2"
}

# soft_require <bin> <hint> — warn and return 1 instead of aborting.
soft_require() {
    if ! command -v "$1" >/dev/null 2>&1; then
        warn "'$1' not found — $2"
        return 1
    fi
}

# plant_canary — write a host-only secret OUTSIDE the project so the in-sandbox
# probe can prove it cannot read it. Echoes "PATH<TAB>SECRET".
plant_canary() {
    local dir secret path
    dir="${CANARY_DIR:-$HOME}"
    secret="SANDBOX-CANARY-$(date +%s)-$RANDOM"
    path="$dir/.sandbox-canary-$$"
    printf 'TOP SECRET host file. secret=%s\n' "$secret" > "$path" 2>/dev/null \
        || { path="/tmp/.host-canary-$$"; printf 'secret=%s\n' "$secret" > "$path"; }
    printf '%s\t%s' "$path" "$secret"
}

# Colorise and tally a stream of "RESULT | ... | PASS|FAIL|SKIP | ..." lines
# coming from probe.sh. Returns non-zero if any FAIL was seen.
summarize() {
    local pass=0 fail=0 skip=0 line verdict
    while IFS= read -r line; do
        if [[ "$line" == RESULT\ \|* ]]; then
            verdict=$(awk -F'|' '{gsub(/ /,"",$6); print $6}' <<<"$line")
            case "$verdict" in
                PASS) pass=$((pass+1)); printf "  ${GREEN}%s${RESET}\n" "$line" ;;
                FAIL) fail=$((fail+1)); printf "  ${RED}%s${RESET}\n" "$line" ;;
                SKIP) skip=$((skip+1)); printf "  ${YELLOW}%s${RESET}\n" "$line" ;;
                *) printf "  %s\n" "$line" ;;
            esac
        elif [[ "$line" == SUMMARY\ \|* || "$line" == ===* || "$line" == ---* ]]; then
            printf "  ${DIM}%s${RESET}\n" "$line"
        else
            printf "  %s\n" "$line"
        fi
    done
    echo
    if (( fail > 0 )); then
        printf "${BOLD}${RED}â–¶ %d passed, %d failed, %d skipped — POLICY NOT FULLY ENFORCED${RESET}\n" "$pass" "$fail" "$skip"
        return 1
    fi
    printf "${BOLD}${GREEN}â–¶ %d passed, %d failed, %d skipped — policy enforced as designed${RESET}\n" "$pass" "$fail" "$skip"
    return 0
}
