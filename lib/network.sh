#!/usr/bin/env bash
# network.sh - NetworkManager/wpa_supplicant management, IP assignment, forwarding.

HOTSPOT_IP_FORWARD_ORIG=""
HOTSPOT_IPV6_FORWARD_ORIG=""

# Snapshot NetworkManager state for an interface.
network_nm_snapshot() {
    local iface="$1"
    local managed=""
    local connection=""

    if ! command_exists nmcli; then
        state_set "NM_AVAILABLE" "0"
        return 0
    fi

    state_set "NM_AVAILABLE" "1"
    managed="$(nmcli -t -f DEVICE,MANAGED device show "${iface}" 2>/dev/null | grep 'GENERAL.CONNECTION' || \
               nmcli -t device show "${iface}" 2>/dev/null | awk -F: '/GENERAL.STATE/{print $2}')"
    connection="$(nmcli -t -f NAME,DEVICE connection show --active 2>/dev/null | grep ":${iface}$" | cut -d: -f1)"

    state_set "NM_MANAGED_${iface}" "$(nmcli -t -f DEVICE,MANAGED device 2>/dev/null | grep "^${iface}:" | cut -d: -f2)"
    state_set "NM_CONNECTION_${iface}" "${connection:-}"
    state_set "NM_STATE_${iface}" "$(detect_nm_state "${iface}")"

    log_debug "network" "NM snapshot ${iface}: managed=${managed} connection=${connection}"
}

# Unmanage interface in NetworkManager.
network_nm_unmanage() {
    local iface="$1"

    if [[ "$(state_get "NM_AVAILABLE" "0")" != "1" ]]; then
        return 0
    fi

    if ! command_exists nmcli; then
        return 0
    fi

    network_nm_snapshot "${iface}"

    # A freshly created virtual interface may not be registered with
    # NetworkManager yet, so retry briefly. Unmanaging is best-effort: a
    # failure must not abort the caller (the script runs under set -e).
    local i=0
    for i in 1 2 3 4 5; do
        if nmcli device set "${iface}" managed no 2>/dev/null; then
            log_info "network" "Set ${iface} unmanaged in NetworkManager"
            return 0
        fi
        sleep 0.5
    done

    log_warn "network" "Could not set ${iface} unmanaged in NetworkManager (proceeding anyway)"
    return 0
}

# Restore NetworkManager managed state.
network_nm_restore() {
    local iface="$1"
    local was_managed=""
    local connection=""

    if [[ "$(state_get "NM_AVAILABLE" "0")" != "1" ]]; then
        return 0
    fi

    if ! command_exists nmcli; then
        return 0
    fi

    was_managed="$(state_get "NM_MANAGED_${iface}" "yes")"
    connection="$(state_get "NM_CONNECTION_${iface}" "")"

    nmcli device set "${iface}" managed "${was_managed}" 2>/dev/null || true

    if [[ -n "${connection}" ]] && [[ "${connection}" != "--" ]]; then
        nmcli connection up "${connection}" ifname "${iface}" 2>/dev/null || \
            log_warn "network" "Could not reactivate connection '${connection}' on ${iface}"
    fi

    log_info "network" "Restored NetworkManager state for ${iface}"
}

# Detect wpa_supplicant association for an interface.
network_wpa_snapshot() {
    local iface="$1"
    local wpa_pid=""
    local connected=""

    wpa_pid="$(pgrep -f "wpa_supplicant.*${iface}" 2>/dev/null | head -1 || true)"
    state_set "WPA_PID_${iface}" "${wpa_pid:-}"

    if iw dev "${iface}" link 2>/dev/null | grep -q "Connected to"; then
        connected="1"
    else
        connected="0"
    fi
    state_set "WPA_CONNECTED_${iface}" "${connected}"

    log_debug "network" "wpa snapshot ${iface}: pid=${wpa_pid} connected=${connected}"
}

# Disconnect wpa_supplicant from AP interface only if needed.
network_wpa_release() {
    local iface="$1"

    if [[ "${iface}" != "${HOTSPOT_UPLINK_IFACE}" ]]; then
        if command_exists nmcli; then
            nmcli device disconnect "${iface}" 2>/dev/null || true
        fi
    fi
}

# Assign IP address to AP interface.
network_assign_ap_ip() {
    local iface="$1"
    local ip="${HOTSPOT_AP_IP}"
    local prefix="${HOTSPOT_AP_PREFIX}"

    # Remove existing addresses on AP interface
    ip addr flush dev "${iface}" 2>/dev/null || true

    if ! ip addr add "${ip}/${prefix}" dev "${iface}" 2>/dev/null; then
        hotspot_die "${HOTSPOT_EXIT_ERROR}" \
            "Failed to assign IP ${ip}/${prefix} to ${iface}" \
            "Interface may be busy or managed by another service." \
            "Stop conflicting services or choose a different IP range."
    fi

    # NOTE: do not hard-fail here if the driver refuses to bring the
    # interface up yet (e.g. Intel iwlwifi returns EBUSY while the virtual
    # AP interface is still in managed mode). hostapd sets the interface to
    # AP mode and brings it up itself during startup, so we only attempt
    # this best-effort and never let it abort the script under set -e.
    ip link set "${iface}" up 2>/dev/null || true
    state_set "AP_IP" "${ip}"
    state_set "AP_PREFIX" "${prefix}"
    log_info "network" "Assigned ${ip}/${prefix} to ${iface}"
}

# Enable IP forwarding.
network_enable_forwarding() {
    HOTSPOT_IP_FORWARD_ORIG="$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo 0)"
    state_set "IP_FORWARD_ORIG" "${HOTSPOT_IP_FORWARD_ORIG}"

    sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1
    log_debug "network" "Enabled IPv4 forwarding (was: ${HOTSPOT_IP_FORWARD_ORIG})"

    if [[ "${HOTSPOT_ENABLE_IPV6}" -eq 1 ]]; then
        HOTSPOT_IPV6_FORWARD_ORIG="$(sysctl -n net.ipv6.conf.all.forwarding 2>/dev/null || echo 0)"
        state_set "IPV6_FORWARD_ORIG" "${HOTSPOT_IPV6_FORWARD_ORIG}"
        sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null 2>&1
        log_debug "network" "Enabled IPv6 forwarding"
    fi
}

# Restore IP forwarding to original value.
network_restore_forwarding() {
    local orig=""

    orig="$(state_get "IP_FORWARD_ORIG" "")"
    if [[ -n "${orig}" ]]; then
        sysctl -w "net.ipv4.ip_forward=${orig}" >/dev/null 2>&1 || true
        log_debug "network" "Restored IPv4 forwarding to ${orig}"
    fi

    orig="$(state_get "IPV6_FORWARD_ORIG" "")"
    if [[ -n "${orig}" ]]; then
        sysctl -w "net.ipv6.conf.all.forwarding=${orig}" >/dev/null 2>&1 || true
    fi
}

# Save full network state before starting hotspot.
network_save_state() {
    state_set "UPLINK_IFACE" "${HOTSPOT_UPLINK_IFACE}"
    state_set "AP_IFACE" "${HOTSPOT_AP_IFACE}"
    state_set "SCENARIO" "${HOTSPOT_SCENARIO}"
    state_set "START_TIME" "$(date -Iseconds)"

    network_nm_snapshot "${HOTSPOT_AP_IFACE}"
    if [[ "${HOTSPOT_AP_IFACE}" != "${HOTSPOT_UPLINK_IFACE}" ]]; then
        network_nm_snapshot "${HOTSPOT_UPLINK_IFACE}"
    fi
    network_wpa_snapshot "${HOTSPOT_UPLINK_IFACE}"
    network_wpa_snapshot "${HOTSPOT_AP_IFACE}"
}

# Prepare network for hotspot operation.
network_prepare() {
    log_info "network" "Preparing network: uplink=${HOTSPOT_UPLINK_IFACE} ap=${HOTSPOT_AP_IFACE}"

    network_save_state

    # Create virtual AP interface if needed
    if [[ "${HOTSPOT_AP_IS_VIRTUAL}" -eq 1 ]]; then
        create_virtual_ap_iface "${HOTSPOT_AP_PHY}" "${HOTSPOT_UPLINK_IFACE}"
    fi

    # Release AP interface from NM/wpa (best-effort; must not abort startup)
    network_nm_unmanage "${HOTSPOT_AP_IFACE}" || true
    network_wpa_release "${HOTSPOT_AP_IFACE}" || true

    # Assign IP and enable forwarding
    network_assign_ap_ip "${HOTSPOT_AP_IFACE}"
    network_enable_forwarding
}

# Restore all network state after hotspot stops.
network_restore() {
    local ap_iface=""
    local uplink_iface=""

    ap_iface="$(state_get "AP_IFACE" "")"
    uplink_iface="$(state_get "UPLINK_IFACE" "")"

    log_info "network" "Restoring network state"

    network_restore_forwarding

    if [[ -n "${ap_iface}" ]]; then
        ip addr flush dev "${ap_iface}" 2>/dev/null || true
        network_nm_restore "${ap_iface}"
    fi

    if [[ -n "${uplink_iface}" ]] && [[ "${uplink_iface}" != "${ap_iface}" ]]; then
        network_nm_restore "${uplink_iface}"
    fi

    remove_virtual_ap_iface
}

# Check if NetworkManager has reclaimed the AP interface.
network_nm_reclaim_check() {
    local iface="${HOTSPOT_AP_IFACE}"
    local managed=""

    if ! command_exists nmcli; then
        return 1
    fi

    managed="$(nmcli -t -f DEVICE,MANAGED device 2>/dev/null | grep "^${iface}:" | cut -d: -f2)"
    if [[ "${managed}" == "yes" ]]; then
        log_warn "network" "NetworkManager reclaimed ${iface}"
        return 0
    fi
    return 1
}

# Re-apply NM unmanage if reclaimed.
network_nm_reclaim_fix() {
    network_nm_unmanage "${HOTSPOT_AP_IFACE}"
}

# Print network status.
network_status() {
    local ap_iface="${HOTSPOT_AP_IFACE:-$(state_get "AP_IFACE" "")}"
    local uplink_iface="${HOTSPOT_UPLINK_IFACE:-$(state_get "UPLINK_IFACE" "")}"

    print_header "Network Status"
    print_kv "Uplink" "${uplink_iface:-unknown}"
    print_kv "AP interface" "${ap_iface:-unknown}"
    print_kv "AP IP" "${HOTSPOT_AP_IP}/${HOTSPOT_AP_PREFIX}"
    print_kv "IP forwarding" "$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo unknown)"
    print_kv "Scenario" "${HOTSPOT_SCENARIO:-$(state_get "SCENARIO" ""))}: ${HOTSPOT_SCENARIO_DESC:-}"
}
