#!/usr/bin/env bash
# colors.sh - TTY-aware color constants for hotspot CLI output.
# Sourced by utils.sh and the main executable. Not executed directly.

if [[ -t 1 ]] && [[ -z "${NO_COLOR:-}" ]]; then
    COLOR_RESET='\033[0m'
    COLOR_BOLD='\033[1m'
    COLOR_DIM='\033[2m'
    COLOR_RED='\033[31m'
    COLOR_GREEN='\033[32m'
    COLOR_YELLOW='\033[33m'
    COLOR_BLUE='\033[34m'
    COLOR_MAGENTA='\033[35m'
    COLOR_CYAN='\033[36m'
    COLOR_WHITE='\033[37m'
else
    COLOR_RESET=''
    COLOR_BOLD=''
    COLOR_DIM=''
    COLOR_RED=''
    COLOR_GREEN=''
    COLOR_YELLOW=''
    COLOR_BLUE=''
    COLOR_MAGENTA=''
    COLOR_CYAN=''
    COLOR_WHITE=''
fi

# Semantic aliases
COLOR_INFO="${COLOR_CYAN}"
COLOR_WARN="${COLOR_YELLOW}"
COLOR_ERROR="${COLOR_RED}"
COLOR_SUCCESS="${COLOR_GREEN}"
COLOR_HEADER="${COLOR_BOLD}${COLOR_BLUE}"
