#!/usr/bin/env bash
# detect.sh - Network interface discovery and classification.
# Enumerates wireless, ethernet, bridge, and virtual interfaces with full metadata.

# Associative arrays populated by detect_all_interfaces
declare -gA HOTSPOT_IFACE_TYPE=()
declare -gA HOTSPOT_IFACE_DRIVER=()
declare -gA HOTSPOT_IFACE_FIRMWARE=()
declare -gA HOTSPOT_IFACE_BUS=()
declare -gA HOTSPOT_IFACE_MAC=()
declare -gA HOTSPOT_IFACE_PHY=()
declare -gA HOTSPOT_IFACE_STATE=()
declare -gA HOTSPOT_IFACE_IPV4=()
declare -gA HOTSPOT_IFACE_IPV6=()
declare -gA HOTSPOT_IFACE_SSID=()
declare -gA HOTSPOT_IFACE_BSSID=()
declare -gA HOTSPOT_IFACE_SIGNAL=()
declare -gA HOTSPOT_IFACE_FREQ=()
declare -gA HOTSPOT_IFACE_CHANNEL=()
declare -gA HOTSPOT_IFACE_WIDTH=()
declare -gA HOTSPOT_IFACE_NM_STATE=()
declare -gA HOTSPOT_IFACE_CHIPSET=()

HOTSPOT_DEFAULT_ROUTE_IFACE=""
HOTSPOT_DEFAULT_ROUTE_GW=""
HOTSPOT_WIRELESS_IFACES=()
HOTSPOT_ETHERNET_IFACES=()
HOTSPOT_BRIDGE_IFACES=()
HOTSPOT_VIRTUAL_IFACES=()
HOTSPOT_ALL_IFACES=()
HOTSPOT_REG_DOMAIN=""

# Determine interface type from sysfs and ip link.
detect_iface_type() {
    local iface="$1"
    local type="unknown"

    if [[ -e "/sys/class/net/${iface}/wireless" ]] || \
       [[ -e "/sys/class/net/${iface}/phy80211" ]] || \
       iw dev "${iface}" info >/dev/null 2>&1; then
        type="wireless"
    elif [[ -e "/sys/class/net/${iface}/bridge" ]]; then
        type="bridge"
    elif [[ -e "/sys/class/net/${iface}/tun_flags" ]] || \
         [[ -e "/sys/class/net/${iface}/tun_type" ]]; then
        type="virtual"
    elif [[ -d "/sys/class/net/${iface}/device" ]]; then
        local dev_path=""
        dev_path="$(readlink -f "/sys/class/net/${iface}/device" 2>/dev/null || true)"
        if [[ "${dev_path}" == *"/virtual/net/"* ]]; then
            type="virtual"
        elif [[ "${dev_path}" == *"/usb"* ]]; then
            type="ethernet"
        elif [[ -e "/sys/class/net/${iface}/device/net/${iface}/wireless" ]]; then
            type="wireless"
        else
            type="ethernet"
        fi
    else
        type="virtual"
    fi

    # Re-check wireless via iw for USB Wi-Fi adapters
    if [[ "${type}" == "ethernet" ]] && iw dev "${iface}" info >/dev/null 2>&1; then
        type="wireless"
    fi

    printf '%s' "${type}"
}

# Get driver name via ethtool or sysfs.
detect_iface_driver() {
    local iface="$1"
    local driver=""

    if command_exists ethtool; then
        driver="$(ethtool -i "${iface}" 2>/dev/null | awk '/driver:/{print $2}')"
    fi

    if [[ -z "${driver}" ]] && [[ -L "/sys/class/net/${iface}/device/driver" ]]; then
        driver="$(basename "$(readlink -f "/sys/class/net/${iface}/device/driver" 2>/dev/null)" 2>/dev/null || true)"
    fi

    printf '%s' "${driver:-unknown}"
}

# Get firmware version.
detect_iface_firmware() {
    local iface="$1"
    local firmware=""

    if command_exists ethtool; then
        firmware="$(ethtool -i "${iface}" 2>/dev/null | awk '/firmware-version:/{print $2}')"
    fi

    printf '%s' "${firmware:-unknown}"
}

# Determine bus type (usb, pci, sdio, platform, virtual).
detect_iface_bus() {
    local iface="$1"
    local dev_path=""

    dev_path="$(readlink -f "/sys/class/net/${iface}/device" 2>/dev/null || true)"

    if [[ -z "${dev_path}" ]] || [[ "${dev_path}" == *"/virtual/net/"* ]]; then
        printf 'virtual'
        return 0
    fi

    if [[ "${dev_path}" == *"/usb"* ]]; then
        printf 'usb'
    elif [[ "${dev_path}" == *"/pci"* ]]; then
        printf 'pci'
    elif [[ "${dev_path}" == *"/mmc"* ]] || [[ "${dev_path}" == *"/sdio"* ]]; then
        printf 'sdio'
    else
        printf 'platform'
    fi
}

# Get MAC address.
detect_iface_mac() {
    local iface="$1"
    cat "/sys/class/net/${iface}/address" 2>/dev/null || printf 'unknown'
}

# Get phy index for wireless interface.
detect_iface_phy() {
    local iface="$1"
    local phy=""

    phy="$(iw dev "${iface}" info 2>/dev/null | awk '/wiphy/{print $2}')"
    printf '%s' "${phy:-}"
}

# Get interface operational state.
detect_iface_state() {
    local iface="$1"
    cat "/sys/class/net/${iface}/operstate" 2>/dev/null || printf 'unknown'
}

# Get IPv4 address.
detect_iface_ipv4() {
    local iface="$1"
    ip -4 -o addr show dev "${iface}" 2>/dev/null | awk '{print $4}' | head -1 || true
}

# Get IPv6 addresses (comma-separated).
detect_iface_ipv6() {
    local iface="$1"
    ip -6 -o addr show dev "${iface}" scope global 2>/dev/null | awk '{print $4}' | paste -sd, - || true
}

# Get wireless link info (SSID, BSSID, signal, freq, channel, width).
detect_wireless_link_info() {
    local iface="$1"
    local link_info=""

    link_info="$(iw dev "${iface}" link 2>/dev/null || true)"

    if echo "${link_info}" | grep -q "Not connected"; then
        HOTSPOT_IFACE_SSID["${iface}"]=""
        HOTSPOT_IFACE_BSSID["${iface}"]=""
        HOTSPOT_IFACE_SIGNAL["${iface}"]=""
        HOTSPOT_IFACE_FREQ["${iface}"]=""
        HOTSPOT_IFACE_CHANNEL["${iface}"]=""
        HOTSPOT_IFACE_WIDTH["${iface}"]=""
        return 0
    fi

    HOTSPOT_IFACE_SSID["${iface}"]="$(echo "${link_info}" | awk -F: '/SSID:/{sub(/^ /,"",$2); print $2}')"
    HOTSPOT_IFACE_BSSID["${iface}"]="$(echo "${link_info}" | awk '/Connected to/{print $3}')"
    HOTSPOT_IFACE_SIGNAL["${iface}"]="$(echo "${link_info}" | awk '/signal:/{print $2}')"
    HOTSPOT_IFACE_FREQ["${iface}"]="$(echo "${link_info}" | awk '/freq:/{print $2}')"
    HOTSPOT_IFACE_WIDTH["${iface}"]="$(echo "${link_info}" | awk '/width:/{print $5 $6 $7}')"

    local freq="${HOTSPOT_IFACE_FREQ[${iface}]}"
    if [[ -n "${freq}" ]]; then
        HOTSPOT_IFACE_CHANNEL["${iface}"]="$(freq_to_channel "${freq}")"
    fi
}

# Convert frequency in MHz to channel number.
freq_to_channel() {
    local freq="$1"
    local channel=""

    # iw may report a floating-point frequency (e.g. 5240.0); keep the integer part.
    freq="${freq%.*}"
    if [[ "${freq}" -ge 2412 ]] && [[ "${freq}" -le 2484 ]]; then
        if [[ "${freq}" -eq 2484 ]]; then
            channel="14"
        else
            channel=$(( (freq - 2407) / 5 ))
        fi
    elif [[ "${freq}" -ge 5170 ]] && [[ "${freq}" -le 5825 ]]; then
        channel=$(( (freq - 5000) / 5 ))
    elif [[ "${freq}" -ge 5955 ]] && [[ "${freq}" -le 7115 ]]; then
        channel=$(( (freq - 5950) / 5 ))
    else
        channel="0"
    fi
    printf '%s' "${channel}"
}

# Get chipset description from driver and PCI/USB IDs.
detect_iface_chipset() {
    local iface="$1"
    local driver="${HOTSPOT_IFACE_DRIVER[${iface}]:-}"
    local bus="${HOTSPOT_IFACE_BUS[${iface}]:-}"
    local vendor=""
    local device=""
    local dev_path=""

    dev_path="$(readlink -f "/sys/class/net/${iface}/device" 2>/dev/null || true)"

    if [[ -n "${dev_path}" ]] && [[ -f "${dev_path}/vendor" ]]; then
        vendor="$(cat "${dev_path}/vendor" 2>/dev/null)"
        device="$(cat "${dev_path}/device" 2>/dev/null)"
        printf '%s [%s:%s]' "${driver}" "${vendor}" "${device}"
    else
        printf '%s (%s)' "${driver}" "${bus}"
    fi
}

# Detect default route interface and gateway.
detect_default_route() {
    local route_info=""

    route_info="$(ip -4 route show default 2>/dev/null | head -1)"
    if [[ -z "${route_info}" ]]; then
        HOTSPOT_DEFAULT_ROUTE_IFACE=""
        HOTSPOT_DEFAULT_ROUTE_GW=""
        return 1
    fi

    HOTSPOT_DEFAULT_ROUTE_IFACE="$(echo "${route_info}" | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}')"
    HOTSPOT_DEFAULT_ROUTE_GW="$(echo "${route_info}" | awk '{for(i=1;i<=NF;i++) if($i=="via") print $(i+1)}')"
    log_debug "detect" "Default route: dev=${HOTSPOT_DEFAULT_ROUTE_IFACE} via=${HOTSPOT_DEFAULT_ROUTE_GW}"
    return 0
}

# Get current regulatory domain.
detect_reg_domain() {
    HOTSPOT_REG_DOMAIN="$(iw reg get 2>/dev/null | awk '/country/{print $2}' | head -1 | tr -d ':')"
    if [[ -z "${HOTSPOT_REG_DOMAIN}" ]]; then
        HOTSPOT_REG_DOMAIN="00"
    fi
}

# Find a wireless interface name for a given phy index (used to recover from a
# USB adapter that re-enumerated and changed its iface name). Prints the first
# matching iface or nothing.
phy_find_iface() {
    local phy="$1"
    iw dev 2>/dev/null | awk -v p="phy${phy}" '/phy#/{cur=$1} /Interface/{if (cur==p) print $2}' | head -1
}

# Get NetworkManager device state (timeout-wrapped so a wedged D-Bus cannot
# hang callers).
detect_nm_state() {
    local iface="$1"
    local state=""

    if ! command_exists nmcli; then
        printf 'unavailable'
        return 0
    fi

    state="$(timeout "${HOTSPOT_CMD_TIMEOUT:-15}" nmcli -t -f DEVICE,STATE device status 2>/dev/null | grep "^${iface}:" | cut -d: -f2)"
    printf '%s' "${state:-unknown}"
}

# Enumerate all network interfaces.
detect_all_interfaces() {
    local iface=""
    local iface_type=""

    HOTSPOT_WIRELESS_IFACES=()
    HOTSPOT_ETHERNET_IFACES=()
    HOTSPOT_BRIDGE_IFACES=()
    HOTSPOT_VIRTUAL_IFACES=()
    HOTSPOT_ALL_IFACES=()

    while IFS= read -r iface; do
        [[ -z "${iface}" ]] && continue
        [[ "${iface}" == "lo" ]] && continue

        if ! is_valid_iface_name "${iface}"; then
            log_warn "detect" "Skipping invalid interface name: ${iface}"
            continue
        fi

        iface_type="$(detect_iface_type "${iface}")"
        HOTSPOT_IFACE_TYPE["${iface}"]="${iface_type}"
        HOTSPOT_IFACE_DRIVER["${iface}"]="$(detect_iface_driver "${iface}")"
        HOTSPOT_IFACE_FIRMWARE["${iface}"]="$(detect_iface_firmware "${iface}")"
        HOTSPOT_IFACE_BUS["${iface}"]="$(detect_iface_bus "${iface}")"
        HOTSPOT_IFACE_MAC["${iface}"]="$(detect_iface_mac "${iface}")"
        HOTSPOT_IFACE_STATE["${iface}"]="$(detect_iface_state "${iface}")"
        HOTSPOT_IFACE_IPV4["${iface}"]="$(detect_iface_ipv4 "${iface}")"
        HOTSPOT_IFACE_IPV6["${iface}"]="$(detect_iface_ipv6 "${iface}")"
        HOTSPOT_IFACE_NM_STATE["${iface}"]="$(detect_nm_state "${iface}")"
        HOTSPOT_IFACE_CHIPSET["${iface}"]="$(detect_iface_chipset "${iface}")"

        if [[ "${iface_type}" == "wireless" ]]; then
            HOTSPOT_IFACE_PHY["${iface}"]="$(detect_iface_phy "${iface}")"
            detect_wireless_link_info "${iface}"
            HOTSPOT_WIRELESS_IFACES+=("${iface}")
        elif [[ "${iface_type}" == "ethernet" ]]; then
            HOTSPOT_ETHERNET_IFACES+=("${iface}")
        elif [[ "${iface_type}" == "bridge" ]]; then
            HOTSPOT_BRIDGE_IFACES+=("${iface}")
        else
            HOTSPOT_VIRTUAL_IFACES+=("${iface}")
        fi

        HOTSPOT_ALL_IFACES+=("${iface}")
        log_debug "detect" "Found ${iface}: type=${iface_type} driver=${HOTSPOT_IFACE_DRIVER[${iface}]} bus=${HOTSPOT_IFACE_BUS[${iface}]}"
    done < <(ls /sys/class/net/ 2>/dev/null)

    detect_default_route
    detect_reg_domain

    log_info "detect" "Discovered ${#HOTSPOT_ALL_IFACES[@]} interfaces (${#HOTSPOT_WIRELESS_IFACES[@]} wireless)"
}

# Check if interface has internet connectivity (has default route through it or is default route dev).
iface_has_internet() {
    local iface="$1"
    if [[ "${iface}" == "${HOTSPOT_DEFAULT_ROUTE_IFACE}" ]]; then
        return 0
    fi
    # Check if iface is parent of default route (bridge, etc.)
    if ip -4 route show default dev "${iface}" >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

# Get wireless interfaces sorted by bus type.
get_wireless_by_bus() {
    local bus_filter="$1"
    local iface=""
    for iface in "${HOTSPOT_WIRELESS_IFACES[@]}"; do
        if [[ "${HOTSPOT_IFACE_BUS[${iface}]}" == "${bus_filter}" ]]; then
            printf '%s\n' "${iface}"
        fi
    done
}

# Print interface details for diagnostics.
detect_print_interface() {
    local iface="$1"
    local type="${HOTSPOT_IFACE_TYPE[${iface}]:-unknown}"

    print_kv "Name" "${iface}"
    print_kv "Type" "${type}"
    print_kv "Driver" "${HOTSPOT_IFACE_DRIVER[${iface}]:-unknown}"
    print_kv "Firmware" "${HOTSPOT_IFACE_FIRMWARE[${iface}]:-unknown}"
    print_kv "Chipset" "${HOTSPOT_IFACE_CHIPSET[${iface}]:-unknown}"
    print_kv "Bus" "${HOTSPOT_IFACE_BUS[${iface}]:-unknown}"
    print_kv "MAC" "${HOTSPOT_IFACE_MAC[${iface}]:-unknown}"
    print_kv "State" "${HOTSPOT_IFACE_STATE[${iface}]:-unknown}"
    print_kv "IPv4" "${HOTSPOT_IFACE_IPV4[${iface}]:-none}"
    print_kv "IPv6" "${HOTSPOT_IFACE_IPV6[${iface}]:-none}"
    print_kv "NM state" "${HOTSPOT_IFACE_NM_STATE[${iface}]:-unavailable}"

    if [[ "${type}" == "wireless" ]]; then
        print_kv "PHY" "${HOTSPOT_IFACE_PHY[${iface}]:-unknown}"
        print_kv "SSID" "${HOTSPOT_IFACE_SSID[${iface}]:-not connected}"
        print_kv "BSSID" "${HOTSPOT_IFACE_BSSID[${iface}]:-}"
        print_kv "Signal" "${HOTSPOT_IFACE_SIGNAL[${iface}]:-} dBm"
        print_kv "Frequency" "${HOTSPOT_IFACE_FREQ[${iface}]:-} MHz"
        print_kv "Channel" "${HOTSPOT_IFACE_CHANNEL[${iface}]:-}"
        print_kv "Bandwidth" "${HOTSPOT_IFACE_WIDTH[${iface}]:-}"
    fi
}

# Full detection summary for diagnostics.
detect_summary() {
    local iface=""

    print_header "Network Interfaces"
    print_kv "Regulatory domain" "${HOTSPOT_REG_DOMAIN}"
    print_kv "Default route iface" "${HOTSPOT_DEFAULT_ROUTE_IFACE:-none}"
    print_kv "Default gateway" "${HOTSPOT_DEFAULT_ROUTE_GW:-none}"
    printf '\n'

    for iface in "${HOTSPOT_ALL_IFACES[@]}"; do
        printf '%bInterface: %s%b\n' "${COLOR_BOLD}" "${iface}" "${COLOR_RESET}"
        detect_print_interface "${iface}"
        printf '\n'
    done
}
