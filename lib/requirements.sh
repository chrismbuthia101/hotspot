#!/usr/bin/env bash
# requirements.sh - Dependency and environment validation.
# Sourced by hotspot main executable and diagnostics.

# Distribution information
HOTSPOT_DISTRO_ID=""
HOTSPOT_DISTRO_VERSION=""
HOTSPOT_DISTRO_NAME=""
HOTSPOT_KERNEL_VERSION=""
HOTSPOT_PACKAGE_MANAGER=""
HOTSPOT_HAS_NFTABLES=0
HOTSPOT_HAS_IPTABLES=0
HOTSPOT_FIREWALL_BACKEND=""

# Required commands
readonly HOTSPOT_REQUIRED_COMMANDS=(
    iw
    ip
    hostapd
    dnsmasq
    sysctl
)

# Optional but recommended commands
readonly HOTSPOT_OPTIONAL_COMMANDS=(
    nmcli
    ethtool
    hostapd_cli
    nft
    iptables
    modprobe
    rfkill
    python3
)

# Detect Linux distribution from /etc/os-release.
detect_distro() {
    if [[ -f /etc/os-release ]]; then
        # shellcheck disable=SC1091
        source /etc/os-release
        HOTSPOT_DISTRO_ID="${ID:-unknown}"
        HOTSPOT_DISTRO_VERSION="${VERSION_ID:-unknown}"
        HOTSPOT_DISTRO_NAME="${PRETTY_NAME:-unknown}"
    else
        HOTSPOT_DISTRO_ID="unknown"
        HOTSPOT_DISTRO_VERSION="unknown"
        HOTSPOT_DISTRO_NAME="unknown"
    fi
    HOTSPOT_KERNEL_VERSION="$(uname -r)"
    log_debug "requirements" "Distro: ${HOTSPOT_DISTRO_NAME}, kernel: ${HOTSPOT_KERNEL_VERSION}"
}

# Detect package manager.
detect_package_manager() {
    if command_exists apt-get; then
        HOTSPOT_PACKAGE_MANAGER="apt"
    elif command_exists dnf; then
        HOTSPOT_PACKAGE_MANAGER="dnf"
    elif command_exists yum; then
        HOTSPOT_PACKAGE_MANAGER="yum"
    elif command_exists pacman; then
        HOTSPOT_PACKAGE_MANAGER="pacman"
    elif command_exists zypper; then
        HOTSPOT_PACKAGE_MANAGER="zypper"
    else
        HOTSPOT_PACKAGE_MANAGER="unknown"
    fi
    log_debug "requirements" "Package manager: ${HOTSPOT_PACKAGE_MANAGER}"
}

# Detect firewall backend availability.
detect_firewall_backend() {
    HOTSPOT_HAS_NFTABLES=0
    HOTSPOT_HAS_IPTABLES=0
    HOTSPOT_FIREWALL_BACKEND=""

    # We only need to confirm the userspace tool is present and runnable.
    # Listing/reading the live ruleset (nft list ruleset / iptables -L)
    # requires CAP_NET_ADMIN, which is not available during a non-privileged
    # invocation, so it would produce a false "no backend" and skip NAT.
    if command_exists nft && nft --version >/dev/null 2>&1; then
        HOTSPOT_HAS_NFTABLES=1
        HOTSPOT_FIREWALL_BACKEND="nftables"
        log_debug "requirements" "Firewall backend: nftables"
        return 0
    fi

    if command_exists iptables && iptables --version >/dev/null 2>&1; then
        HOTSPOT_HAS_IPTABLES=1
        HOTSPOT_FIREWALL_BACKEND="iptables"
        log_debug "requirements" "Firewall backend: iptables"
        return 0
    fi

    log_warn "requirements" "No functional firewall backend detected"
}

# Check a single required command.
check_required_command() {
    local cmd="$1"
    local missing=0

    if ! command_exists "${cmd}"; then
        log_error "requirements" "Missing required command: ${cmd}"
        missing=1
    fi
    return "${missing}"
}

# Validate all required dependencies.
check_requirements() {
    local cmd=""
    local missing_list=()
    local missing_str=""

    detect_distro
    detect_package_manager
    detect_firewall_backend

    for cmd in "${HOTSPOT_REQUIRED_COMMANDS[@]}"; do
        if ! command_exists "${cmd}"; then
            missing_list+=("${cmd}")
        fi
    done

    if [[ ${#missing_list[@]} -gt 0 ]]; then
        missing_str="$(IFS=', '; echo "${missing_list[*]}")"
        hotspot_die "${HOTSPOT_EXIT_MISSING_DEP}" \
            "Missing required dependencies: ${missing_str}" \
            "These tools are required for hotspot operation." \
            "Install them with your package manager or run install.sh"
    fi

    if ! command_exists nmcli; then
        log_warn "requirements" "nmcli not found; NetworkManager integration disabled"
    fi

    if [[ -z "${HOTSPOT_FIREWALL_BACKEND}" ]]; then
        log_warn "requirements" "No firewall backend available; NAT may not work"
    fi

    if ! command_exists python3; then
        log_warn "requirements" "python3 not found; some network calculations may be limited"
    fi

    log_info "requirements" "All required dependencies satisfied"
    return 0
}

# Return list of missing optional commands (space-separated).
get_missing_optional() {
    local cmd=""
    local missing=()
    for cmd in "${HOTSPOT_OPTIONAL_COMMANDS[@]}"; do
        if ! command_exists "${cmd}"; then
            missing+=("${cmd}")
        fi
    done
    echo "${missing[*]}"
}

# Check if hostapd supports a given option (via help output).
hostapd_supports_option() {
    local option="$1"
    if hostapd -h 2>&1 | grep -q "${option}"; then
        return 0
    fi
    return 1
}

# Get hostapd version string.
get_hostapd_version() {
    local version=""
    version="$(hostapd -v 2>&1 | head -1 || true)"
    printf '%s' "${version}"
}

# Get dnsmasq version string.
get_dnsmasq_version() {
    local version=""
    version="$(dnsmasq --version 2>&1 | head -1 || true)"
    printf '%s' "${version}"
}

# Check if running in a container (limited network capabilities).
is_container() {
    if [[ -f /.dockerenv ]]; then
        return 0
    fi
    if grep -q 'docker\|lxc\|kubepods' /proc/1/cgroup 2>/dev/null; then
        return 0
    fi
    return 1
}

# Report environment summary for diagnostics.
requirements_summary() {
    print_header "System Requirements"
    print_kv "Distribution" "${HOTSPOT_DISTRO_NAME}"
    print_kv "Kernel" "${HOTSPOT_KERNEL_VERSION}"
    print_kv "Package manager" "${HOTSPOT_PACKAGE_MANAGER}"
    print_kv "Firewall backend" "${HOTSPOT_FIREWALL_BACKEND:-none}"
    print_kv "hostapd" "$(get_hostapd_version)"
    print_kv "dnsmasq" "$(get_dnsmasq_version)"

    local optional_missing
    optional_missing="$(get_missing_optional)"
    if [[ -n "${optional_missing}" ]]; then
        print_kv "Missing optional" "${optional_missing}"
    fi

    if is_container; then
        print_kv "Container" "yes (some features may be limited)"
    fi
}
