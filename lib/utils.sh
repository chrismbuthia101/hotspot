#!/usr/bin/env bash
# utils.sh - Core utilities: logging, config, paths, command runners, state I/O.
# Sourced by all hotspot modules. Not executed directly.

# shellcheck disable=SC2034
# Globals set by hotspot_resolve_root and load_config
HOTSPOT_ROOT="${HOTSPOT_ROOT:-}"
HOTSPOT_LIB=""
HOTSPOT_CONFIGS=""
HOTSPOT_TEMPLATES=""
HOTSPOT_RUNTIME=""
HOTSPOT_LOGS=""
HOTSPOT_CONFIG_FILE=""
HOTSPOT_LOG_LEVEL_NUM=20
HOTSPOT_DRY_RUN=0
HOTSPOT_DEBUG=0
HOTSPOT_TRACE=0

# Exit codes (shared across modules)
readonly HOTSPOT_EXIT_SUCCESS=0
readonly HOTSPOT_EXIT_ERROR=1
readonly HOTSPOT_EXIT_MISSING_DEP=2
readonly HOTSPOT_EXIT_NO_INTERFACE=3
readonly HOTSPOT_EXIT_NO_CONCURRENT=4
readonly HOTSPOT_EXIT_HOSTAPD_FAIL=5
readonly HOTSPOT_EXIT_DNSMASQ_FAIL=6
readonly HOTSPOT_EXIT_FIREWALL_FAIL=7
readonly HOTSPOT_EXIT_NM_CONFLICT=8
readonly HOTSPOT_EXIT_STATE=9
readonly HOTSPOT_EXIT_PRIVILEGE=10

# Log level numeric values
readonly HOTSPOT_LOG_TRACE=10
readonly HOTSPOT_LOG_DEBUG=20
readonly HOTSPOT_LOG_INFO=30
readonly HOTSPOT_LOG_WARN=40
readonly HOTSPOT_LOG_ERROR=50

# Source colors if not already loaded
if [[ -z "${COLOR_RESET:-}" ]]; then
    # shellcheck source=colors.sh
    source "$(dirname "${BASH_SOURCE[0]}")/colors.sh"
fi

# Resolve installation root directory.
# Supports development tree and /usr/local/lib/hotspot install layout.
hotspot_resolve_root() {
    local script_path=""
    if [[ -z "${HOTSPOT_ROOT:-}" ]] || [[ ! -d "${HOTSPOT_ROOT}" ]]; then
        if [[ -n "${BASH_SOURCE[1]:-}" ]]; then
            script_path="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[1]}")")" && pwd)"
            if [[ -f "${script_path}/hotspot" ]] || [[ -d "${script_path}/lib" ]]; then
                HOTSPOT_ROOT="${script_path}"
            fi
        fi

        if [[ -z "${HOTSPOT_ROOT}" ]] && [[ -d "/usr/local/lib/hotspot" ]]; then
            HOTSPOT_ROOT="/usr/local/lib/hotspot"
        fi

        if [[ -z "${HOTSPOT_ROOT}" ]]; then
            script_path="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
            HOTSPOT_ROOT="${script_path}"
        fi
    fi

    HOTSPOT_LIB="${HOTSPOT_ROOT}/lib"
    HOTSPOT_CONFIGS="${HOTSPOT_ROOT}/configs"
    HOTSPOT_TEMPLATES="${HOTSPOT_ROOT}/templates"
    HOTSPOT_RUNTIME="${HOTSPOT_ROOT}/runtime"
    HOTSPOT_LOGS="${HOTSPOT_ROOT}/logs"

    mkdir -p "${HOTSPOT_RUNTIME}" "${HOTSPOT_LOGS}"
}

# Source a library module once.
hotspot_source_lib() {
    local module="$1"
    local module_path="${HOTSPOT_LIB}/${module}"
    if [[ ! -f "${module_path}" ]]; then
        echo "hotspot: missing library module: ${module_path}" >&2
        exit "${HOTSPOT_EXIT_ERROR}"
    fi
    # shellcheck source=/dev/null
    source "${module_path}"
}

# Convert log level name to numeric value.
hotspot_log_level_to_num() {
    local level="${1^^}"
    case "${level}" in
        TRACE) echo "${HOTSPOT_LOG_TRACE}" ;;
        DEBUG) echo "${HOTSPOT_LOG_DEBUG}" ;;
        INFO)  echo "${HOTSPOT_LOG_INFO}" ;;
        WARN)  echo "${HOTSPOT_LOG_WARN}" ;;
        ERROR) echo "${HOTSPOT_LOG_ERROR}" ;;
        *)     echo "${HOTSPOT_LOG_INFO}" ;;
    esac
}

# Internal: write a log entry.
_hotspot_log() {
    local level="$1"
    local module="$2"
    local message="$3"
    local level_num
    local timestamp
    local log_file="${HOTSPOT_LOGS}/hotspot.log"
    local color=""

    level_num="$(hotspot_log_level_to_num "${level}")"
    if (( level_num < HOTSPOT_LOG_LEVEL_NUM )); then
        return 0
    fi

    timestamp="$(date '+%Y-%m-%d %H:%M:%S').$(date '+%N' | cut -c1-3)"

    case "${level}" in
        ERROR) color="${COLOR_ERROR}" ;;
        WARN)  color="${COLOR_WARN}" ;;
        INFO)  color="${COLOR_INFO}" ;;
        DEBUG) color="${COLOR_DIM}" ;;
        TRACE) color="${COLOR_DIM}" ;;
    esac

    # Best-effort file write. Test writability FIRST: if the log file (or its
    # directory) is not writable, skip the redirect entirely. A failed ">>"
    # redirection makes bash emit its own "Permission denied" diagnostic that
    # cannot be suppressed by redirecting the command's stderr, and it would
    # mask the real message printed on stderr below.
    if [[ -w "${log_file}" ]] || { [[ ! -e "${log_file}" ]] && [[ -w "$(dirname "${log_file}")" ]]; }; then
        printf '%s [%s] [%s] %s\n' \
            "${timestamp}" "${level}" "${module}" "${message}" >> "${log_file}" 2>/dev/null || true
    fi

    if [[ -t 2 ]] || [[ "${HOTSPOT_DEBUG}" -eq 1 ]] || [[ "${level}" == "ERROR" ]] || [[ "${level}" == "WARN" ]]; then
        if (( level_num >= HOTSPOT_LOG_INFO )); then
            printf '%b[%s]%b [%s] %s\n' \
                "${color}" "${level}" "${COLOR_RESET}" "${module}" "${message}" >&2
        fi
    fi
}

log_trace() { _hotspot_log "TRACE" "$1" "$2"; }
log_debug() { _hotspot_log "DEBUG" "$1" "$2"; }
log_info()  { _hotspot_log "INFO"  "$1" "$2"; }
log_warn()  { _hotspot_log "WARN"  "$1" "$2"; }
log_error() { _hotspot_log "ERROR" "$1" "$2"; }

# Print user-facing error with remediation hint.
hotspot_die() {
    local exit_code="$1"
    local what="$2"
    local why="${3:-}"
    local fix="${4:-}"

    log_error "hotspot" "${what}"
    if [[ -n "${why}" ]]; then
        log_error "hotspot" "Reason: ${why}"
    fi
    if [[ -n "${fix}" ]]; then
        printf '%bHow to fix:%b %s\n' "${COLOR_YELLOW}" "${COLOR_RESET}" "${fix}" >&2
    fi
    exit "${exit_code}"
}

# Require root privileges.
require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        hotspot_die "${HOTSPOT_EXIT_PRIVILEGE}" \
            "hotspot requires root privileges." \
            "NAT, interface management, and firewall rules need elevated access." \
            "Run: sudo hotspot $*"
    fi
}

# Load configuration file (key=value format).
load_config() {
    local config_file="${1:-}"

    if [[ -z "${config_file}" ]]; then
        config_file="${HOTSPOT_CONFIGS}/defaults.conf"
    fi

    if [[ ! -f "${config_file}" ]]; then
        hotspot_die "${HOTSPOT_EXIT_ERROR}" \
            "Configuration file not found: ${config_file}" \
            "" \
            "Ensure configs/defaults.conf exists or pass --config PATH."
    fi

    HOTSPOT_CONFIG_FILE="${config_file}"

    # shellcheck disable=SC1090
    source "${config_file}"

    # Apply defaults for unset variables
    HOTSPOT_SSID="${HOTSPOT_SSID:-Hotspot}"
    HOTSPOT_PASSWORD="${HOTSPOT_PASSWORD:-hotspot1234}"
    HOTSPOT_COUNTRY="${HOTSPOT_COUNTRY:-US}"
    HOTSPOT_DHCP_RANGE_START="${HOTSPOT_DHCP_RANGE_START:-192.168.50.10}"
    HOTSPOT_DHCP_RANGE_END="${HOTSPOT_DHCP_RANGE_END:-192.168.50.250}"
    HOTSPOT_DHCP_LEASE_TIME="${HOTSPOT_DHCP_LEASE_TIME:-12h}"
    HOTSPOT_AP_IP="${HOTSPOT_AP_IP:-192.168.50.1}"
    HOTSPOT_AP_PREFIX="${HOTSPOT_AP_PREFIX:-24}"
    HOTSPOT_SECURITY="${HOTSPOT_SECURITY:-auto}"
    HOTSPOT_ENABLE_IPV6="${HOTSPOT_ENABLE_IPV6:-0}"
    HOTSPOT_DNS_UPSTREAM="${HOTSPOT_DNS_UPSTREAM:-}"
    HOTSPOT_LOG_LEVEL="${HOTSPOT_LOG_LEVEL:-INFO}"
    HOTSPOT_MONITOR_INTERVAL="${HOTSPOT_MONITOR_INTERVAL:-5}"
    HOTSPOT_NFTABLES_CHAIN="${HOTSPOT_NFTABLES_CHAIN:-hotspot}"
    HOTSPOT_IPTABLES_CHAIN="${HOTSPOT_IPTABLES_CHAIN:-HOTSPOT}"
    HOTSPOT_HOSTAPD_DRIVER="${HOTSPOT_HOSTAPD_DRIVER:-nl80211}"
    HOTSPOT_IGNORE_BROADCAST_SSID="${HOTSPOT_IGNORE_BROADCAST_SSID:-0}"
    HOTSPOT_BRIDGE_MODE="${HOTSPOT_BRIDGE_MODE:-0}"
    HOTSPOT_STA_SSID="${HOTSPOT_STA_SSID:-}"
    HOTSPOT_STA_PASSWORD="${HOTSPOT_STA_PASSWORD:-}"
    HOTSPOT_CMD_TIMEOUT="${HOTSPOT_CMD_TIMEOUT:-15}"

    if [[ "${HOTSPOT_DEBUG}" -eq 1 ]]; then
        HOTSPOT_LOG_LEVEL="DEBUG"
    fi
    if [[ "${HOTSPOT_TRACE}" -eq 1 ]]; then
        HOTSPOT_LOG_LEVEL="TRACE"
    fi

    HOTSPOT_LOG_LEVEL_NUM="$(hotspot_log_level_to_num "${HOTSPOT_LOG_LEVEL}")"
    log_debug "utils" "Loaded config: ${config_file}"
}

# Default wall-clock timeout (seconds) applied to external mutating commands
# (ip/nmcli/iw) so a wedged driver or unresponsive D-Bus can never hang
# `hotspot start` indefinitely. Tune via HOTSPOT_CMD_TIMEOUT in config.
HOTSPOT_CMD_TIMEOUT="${HOTSPOT_CMD_TIMEOUT:-15}"

# Run an external command under `timeout`, with logging and dry-run support.
# Usage: hotspot_run <secs> <desc> -- <cmd> [args...]
#   - In dry-run mode, only logs the intent and returns 0 (does NOT run).
#   - On timeout/non-zero exit, returns non-zero so the caller can decide.
#   - stderr is suppressed; callers that need errors should capture logs.
hotspot_run() {
    local secs="$1"; shift
    local desc="$1"; shift
    shift  # drop the "--" separator

    if [[ "${HOTSPOT_DRY_RUN}" -eq 1 ]]; then
        log_info "utils" "[dry-run] ${desc}: $*"
        return 0
    fi

    log_debug "utils" "Running (${secs}s): ${desc} -> $*"
    timeout "${secs}" "$@" 2>/dev/null
}

# Run an external command under the default timeout; best-effort (never
# aborts the caller under set -e). Usage: hotspot_run_best <desc> -- <cmd...>
hotspot_run_best() {
    local desc="$1"; shift
    shift
    if [[ "${HOTSPOT_DRY_RUN}" -eq 1 ]]; then
        log_info "utils" "[dry-run] ${desc}: $*"
        return 0
    fi
    timeout "${HOTSPOT_CMD_TIMEOUT}" "$@" 2>/dev/null || \
        log_warn "utils" "Command timed out or failed (${desc}): $*"
    return 0
}

# Run a command with logging; respect dry-run mode.
run_cmd() {
    local description="$1"
    shift
    log_debug "utils" "Running: ${*} (${description})"
    if [[ "${HOTSPOT_DRY_RUN}" -eq 1 ]]; then
        log_info "utils" "[dry-run] Would run: $*"
        return 0
    fi
    if ! "$@"; then
        log_error "utils" "Command failed (${description}): $*"
        return 1
    fi
    return 0
}

# Run a command and capture stdout.
capture_cmd() {
    local output=""
    if ! output="$("$@" 2>/dev/null)"; then
        return 1
    fi
    printf '%s' "${output}"
    return 0
}

# Check if a command exists.
command_exists() {
    command -v "$1" >/dev/null 2>&1
}

# Check if a process is running by PID file.
pid_is_running() {
    local pid_file="$1"
    local pid=""
    if [[ ! -f "${pid_file}" ]]; then
        return 1
    fi
    pid="$(cat "${pid_file}" 2>/dev/null)"
    if [[ -z "${pid}" ]] || ! kill -0 "${pid}" 2>/dev/null; then
        return 1
    fi
    return 0
}

# Write a PID file.
write_pid_file() {
    local pid_file="$1"
    local pid="$2"
    printf '%s\n' "${pid}" > "${pid_file}"
}

# Read state value from runtime/state.env (shell-compatible key=value store).
state_get() {
    local key="$1"
    local default="${2:-}"
    local state_file="${HOTSPOT_RUNTIME}/state.env"
    local value=""

    if [[ ! -f "${state_file}" ]]; then
        printf '%s' "${default}"
        return 0
    fi

    # shellcheck disable=SC1090
    value="$(grep -E "^${key}=" "${state_file}" 2>/dev/null | tail -1 | cut -d= -f2-)"
    if [[ -z "${value}" ]]; then
        printf '%s' "${default}"
    else
        printf '%s' "${value}"
    fi
}

# Set state value in runtime/state.env.
state_set() {
    local key="$1"
    local value="$2"
    local state_file="${HOTSPOT_RUNTIME}/state.env"
    local tmp_file=""

    mkdir -p "${HOTSPOT_RUNTIME}"
    touch "${state_file}"
    tmp_file="$(mktemp)"
    grep -v -E "^${key}=" "${state_file}" > "${tmp_file}" 2>/dev/null || true
    printf '%s=%s\n' "${key}" "${value}" >> "${tmp_file}"
    mv "${tmp_file}" "${state_file}"
}

# Remove state file entirely.
state_clear() {
    local state_file="${HOTSPOT_RUNTIME}/state.env"
    if [[ -f "${state_file}" ]]; then
        rm -f "${state_file}"
    fi
}

# Check if hotspot is currently running.
hotspot_is_running() {
    local monitor_pid="${HOTSPOT_RUNTIME}/monitor.pid"
    if pid_is_running "${monitor_pid}"; then
        return 0
    fi
    if pid_is_running "${HOTSPOT_RUNTIME}/hostapd.pid"; then
        return 0
    fi
    return 1
}

# Validate SSID and password.
validate_credentials() {
    local ssid="$1"
    local password="$2"

    if [[ ${#ssid} -lt 1 ]] || [[ ${#ssid} -gt 32 ]]; then
        hotspot_die "${HOTSPOT_EXIT_ERROR}" \
            "Invalid SSID length (must be 1-32 characters)." \
            "SSID: '${ssid}'" \
            "Set HOTSPOT_SSID in config."
    fi

    if [[ ${#password} -lt 8 ]] || [[ ${#password} -gt 63 ]]; then
        hotspot_die "${HOTSPOT_EXIT_ERROR}" \
            "Invalid WPA passphrase length (must be 8-63 characters)." \
            "" \
            "Set HOTSPOT_PASSWORD in config."
    fi
}

# Replace @@VAR@@ placeholders in a template file.
render_template() {
    local template_file="$1"
    local output_file="$2"
    shift 2
    local content=""
    local var_name=""
    local var_value=""

    if [[ ! -f "${template_file}" ]]; then
        hotspot_die "${HOTSPOT_EXIT_ERROR}" \
            "Template not found: ${template_file}" \
            "" \
            "Verify templates directory is intact."
    fi

    content="$(cat "${template_file}")"

    while [[ $# -ge 2 ]]; do
        var_name="$1"
        var_value="$2"
        content="${content//@@${var_name}@@/${var_value}}"
        shift 2
    done

    printf '%s\n' "${content}" > "${output_file}"
    log_debug "utils" "Rendered template ${template_file} -> ${output_file}"
}

# Extract CIDR network address from IP and prefix.
cidr_network() {
    local ip="$1"
    local prefix="$2"
    python3 -c "
import ipaddress
net = ipaddress.ip_network('${ip}/${prefix}', strict=False)
print(net.network_address)
" 2>/dev/null || printf '%s' "${ip}"
}

# Get prefix length from CIDR or prefix variable.
get_prefix_len() {
    local prefix="${1}"
    prefix="${prefix#*/}"
    if [[ -z "${prefix}" ]]; then
        printf '24'
    else
        printf '%s' "${prefix}"
    fi
}

# Print a section header for CLI output.
print_header() {
    local title="$1"
    printf '\n%b%s%b\n' "${COLOR_HEADER}" "${title}" "${COLOR_RESET}"
    printf '%s\n' "$(printf '=%.0s' $(seq 1 ${#title}))"
}

# Print key-value line.
print_kv() {
    local key="$1"
    local value="$2"
    printf '  %-24s %s\n' "${key}:" "${value}"
}

# Ensure directory exists.
ensure_dir() {
    local dir="$1"
    if [[ ! -d "${dir}" ]]; then
        mkdir -p "${dir}"
    fi
}

# Safe interface name validation.
is_valid_iface_name() {
    local iface="$1"
    [[ "${iface}" =~ ^[a-zA-Z0-9._-]+$ ]]
}

# Read file content safely.
read_file() {
    local file="$1"
    local default="${2:-}"
    if [[ -f "${file}" ]]; then
        cat "${file}"
    else
        printf '%s' "${default}"
    fi
}

# Trim whitespace.
trim() {
    local var="$1"
    var="${var#"${var%%[![:space:]]*}"}"
    var="${var%"${var##*[![:space:]]}"}"
    printf '%s' "${var}"
}

# Check if interface exists in /sys/class/net.
iface_exists() {
    local iface="$1"
    [[ -e "/sys/class/net/${iface}" ]]
}

# Get sysfs property for an interface.
iface_sysfs() {
    local iface="$1"
    local prop="$2"
    local path="/sys/class/net/${iface}/${prop}"
    if [[ -f "${path}" ]]; then
        cat "${path}"
    fi
}
