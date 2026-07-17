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
    # Valid nmcli fields for `device show` are GENERAL.* (not DEVICE,MANAGED).
    # GENERAL.STATE "10 (unmanaged)" means NM does not manage the device.
    local state_line=""
    state_line="$(hotspot_run_best "nmcli device show ${iface}" -- nmcli -t -f GENERAL.DEVICE,GENERAL.STATE device show "${iface}")"
    local managed="yes"
    # GENERAL.STATE "10 (unmanaged)" means NM does not manage the device.
    # Anchor on ":10 (" so we don't match "100 (connected)" etc.
    if echo "${state_line}" | grep -qiE "GENERAL.STATE:10[[:space:]]*\("; then
        managed="no"
    fi
    connection="$(hotspot_run_best "nmcli active connections" -- nmcli -t -f NAME,DEVICE connection show --active | grep ":${iface}$" | cut -d: -f1)"

    state_set "NM_MANAGED_${iface}" "${managed}"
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
    # Each nmcli call is timeout-wrapped so an unresponsive D-Bus cannot hang
    # `start`.
    local i=0
    for i in 1 2 3 4 5; do
        if hotspot_run_best "nmcli set ${iface} unmanaged" -- nmcli device set "${iface}" managed no; then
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

    hotspot_run_best "nmcli restore managed ${iface}" -- nmcli device set "${iface}" managed "${was_managed}" || true

    if [[ -n "${connection}" ]] && [[ "${connection}" != "--" ]]; then
        hotspot_run_best "nmcli up ${connection} on ${iface}" -- nmcli connection up "${connection}" ifname "${iface}" || \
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
            hotspot_run_best "nmcli disconnect ${iface}" -- nmcli device disconnect "${iface}" || true
        fi
    fi
}

# Assign IP address to AP interface.
network_assign_ap_ip() {
    local iface="$1"
    local ip="${HOTSPOT_AP_IP}"
    local prefix="${HOTSPOT_AP_PREFIX}"

    # Remove existing addresses on AP interface (timeout-wrapped: a wedged
    # USB driver must not hang `start`).
    hotspot_run_best "ip addr flush ${iface}" -- ip addr flush dev "${iface}" || true

    if ! hotspot_run "${HOTSPOT_CMD_TIMEOUT}" "ip addr add ${ip}/${prefix} on ${iface}" -- \
            ip addr add "${ip}/${prefix}" dev "${iface}"; then
        local driver="${HOTSPOT_IFACE_DRIVER[${iface}]:-unknown}"
        hotspot_die "${HOTSPOT_EXIT_ERROR}" \
            "Failed to assign IP ${ip}/${prefix} to ${iface}" \
            "The adapter '${iface}' (driver: ${driver}) could not be configured as an access point. This is common with fragile USB Wi-Fi drivers (e.g. Realtek rtw88) that block or reject AP-mode setup." \
            "Try a different AP adapter (Atheros AR9271 / MediaTek MT76 recommended), use Ethernet as the uplink, or run 'hotspot diagnose' for capability details."
    fi

    # NOTE: do not hard-fail here if the driver refuses to bring the
    # interface up yet (e.g. Intel iwlwifi returns EBUSY while the virtual
    # AP interface is still in managed mode). hostapd sets the interface to
    # AP mode and brings it up itself during startup, so we only attempt
    # this best-effort and never let it abort the script under set -e.
    hotspot_run_best "ip link set ${iface} up" -- ip link set "${iface}" up || true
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

# Connect a wireless interface that is used as the internet uplink (STA/input)
# to a Wi-Fi network. This is needed for the "two wireless adapters" topology
# where one adapter is the input (client) and the other is the AP. If the
# interface is already associated, or NetworkManager is unavailable, this is a
# no-op. Best-effort: a failure is logged but does not abort startup (the
# caller runs under set -e).
#
# Selection order:
#   1. An existing saved NM connection matching the interface (auto-connect).
#   2. Otherwise the known SSID from HOTSPOT_STA_SSID (if set) + password.
#   3. Otherwise let NetworkManager pick the best known/open network.
network_connect_sta_uplink() {
    local iface="${HOTSPOT_UPLINK_IFACE}"
    local iface_type="${HOTSPOT_IFACE_TYPE[${iface}]:-}"

    # Only wireless uplinks need an explicit connect; ethernet/bridge already
    # carry the default route and are brought up by the OS / NM already.
    if [[ "${iface_type}" != "wireless" ]]; then
        return 0
    fi

    # Already associated to an AP? Leave it exactly as-is. Critically, do NOT
    # touch `nmcli device set managed yes` or trigger a `wifi rescan` here: on
    # a self-managed radio (Intel iwlwifi / MediaTek mt76) a rescan/role change
    # can transiently drop the link and block for a long time, stalling the
    # whole `start`. The uplink is already our internet source, so just return.
    if iw dev "${iface}" link 2>/dev/null | grep -q "Connected to"; then
        log_info "network" "Uplink ${iface} already associated to a Wi-Fi network"
        return 0
    fi

    # --- Below this point the uplink is genuinely disconnected. ---

    if ! command_exists nmcli; then
        log_warn "network" "nmcli unavailable; cannot auto-connect uplink ${iface} to Wi-Fi."
        log_warn "network" "Connect ${iface} to a Wi-Fi network manually, then re-run 'hotspot start'."
        return 0
    fi

    # Every NM action below is wrapped in `timeout` + `|| true`: a stuck or
    # self-managed radio must never block `start` or abort it under set -e.
    # The STA uplink is best-effort; the AP still comes up regardless.

    # Make sure the device is managed (it may have been left unmanaged).
    timeout 15 nmcli device set "${iface}" managed yes >/dev/null 2>&1 || \
        log_warn "network" "Could not set ${iface} managed in NetworkManager (continuing)"

    # Force a fresh scan so `nmcli device wifi connect` has current results.
    timeout 15 nmcli device wifi rescan ifname "${iface}" >/dev/null 2>&1 || true

    local ssid="${HOTSPOT_STA_SSID:-}"
    local password="${HOTSPOT_STA_PASSWORD:-}"
    local conn=""
    local cmd=()

    # Prefer an existing saved connection for this device.
    conn="$(timeout 15 nmcli -t -f NAME,DEVICE connection show 2>/dev/null | grep ":${iface}$" | cut -d: -f1 | head -1)"

    if [[ -n "${conn}" ]]; then
        log_info "network" "Bringing up saved Wi-Fi connection '${conn}' on ${iface} (input/uplink)"
        timeout 30 nmcli connection up "${conn}" ifname "${iface}" >/dev/null 2>&1 || \
            log_warn "network" "Could not bring up saved connection '${conn}' on ${iface}"
    elif [[ -n "${ssid}" ]]; then
        log_info "network" "Connecting uplink ${iface} (input) to Wi-Fi SSID '${ssid}'"
        cmd=(timeout 30 nmcli device wifi connect "${ssid}" ifname "${iface}")
        if [[ -n "${password}" ]]; then
            cmd+=(password "${password}")
        fi
        "${cmd[@]}" >/dev/null 2>&1 || \
            log_warn "network" "Could not connect ${iface} to SSID '${ssid}'; clients may have no internet."
    else
        log_warn "network" "Uplink ${iface} is not associated and no Wi-Fi SSID was provided."
        log_warn "network" "Set HOTSPOT_STA_SSID (and HOTSPOT_STA_PASSWORD) in config, or connect ${iface} manually."
        return 0
    fi

    # Give association a moment; if it failed we still proceed (AP comes up,
    # but clients simply won't reach the internet through this uplink).
    local i=0
    for i in 1 2 3 4 5; do
        if iw dev "${iface}" link 2>/dev/null | grep -q "Connected to"; then
            log_info "network" "Uplink ${iface} associated to Wi-Fi (input uplink ready)"
            return 0
        fi
        sleep 1
    done

    log_warn "network" "Uplink ${iface} did not associate within 5s; hotspot AP will start but may lack internet."
    return 0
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

    # A fragile USB adapter can re-enumerate (disappear and reappear as a new
    # interface/phy) during the capability probe or unmanage step, leaving our
    # saved AP iface name stale. If the iface vanished, try to re-detect it on
    # the same phy; otherwise fail with a clear, adapter-specific message
    # instead of silently operating on a missing interface.
    if ! iface_exists "${HOTSPOT_AP_IFACE}"; then
        local re_iface=""
        re_iface="$(phy_find_iface "${HOTSPOT_AP_PHY}")"
        if [[ -n "${re_iface}" ]] && iface_exists "${re_iface}"; then
            log_warn "network" "AP interface ${HOTSPOT_AP_IFACE} re-enumerated as ${re_iface}; updating"
            HOTSPOT_AP_IFACE="${re_iface}"
            state_set "AP_IFACE" "${HOTSPOT_AP_IFACE}"
        else
            local driver="${HOTSPOT_IFACE_DRIVER[${HOTSPOT_AP_IFACE}]:-unknown}"
            hotspot_die "${HOTSPOT_EXIT_ERROR}" \
                "AP interface ${HOTSPOT_AP_IFACE} (driver: ${driver}) disappeared during setup." \
                "Fragile USB Wi-Fi adapters can drop off the bus when switched into AP mode." \
                "Try a different AP adapter (Atheros AR9271 / MediaTek MT76 recommended) or use Ethernet as the uplink."
        fi
    fi

    # Assign IP and enable forwarding so clients can associate immediately.
    network_assign_ap_ip "${HOTSPOT_AP_IFACE}"
    network_enable_forwarding

    # If the uplink is a wireless interface acting as the internet input, make
    # sure it is associated to a Wi-Fi network. This is best-effort and must
    # never block or abort startup: the AP is already up, and clients simply
    # get internet once the input link connects. For an already-associated
    # uplink this returns immediately without touching NetworkManager.
    network_connect_sta_uplink || true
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

    # Valid field for `nmcli device` is GENERAL.STATE (not DEVICE,MANAGED).
    # The AP iface is "reclaimed" when NetworkManager manages it again, i.e.
    # its GENERAL.STATE is NOT "10 (unmanaged)".
    local unmanaged=""
    unmanaged="$(hotspot_run_best "nmcli managed check ${iface}" -- nmcli -t -f GENERAL.DEVICE,GENERAL.STATE device 2>/dev/null | grep -iE "GENERAL.STATE:10[[:space:]]*\(" || true)"
    if [[ -z "${unmanaged}" ]]; then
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
    local uplink_role="uplink"
    if [[ -n "${uplink_iface}" ]] && [[ "${HOTSPOT_IFACE_TYPE[${uplink_iface}]:-}" == "wireless" ]]; then
        uplink_role="input (Wi-Fi STA)"
    fi
    print_kv "Uplink" "${uplink_iface:-unknown} (${uplink_role})"
    print_kv "AP interface" "${ap_iface:-unknown}"
    print_kv "AP IP" "${HOTSPOT_AP_IP}/${HOTSPOT_AP_PREFIX}"
    print_kv "IP forwarding" "$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo unknown)"
    print_kv "Scenario" "${HOTSPOT_SCENARIO:-$(state_get "SCENARIO" ""))}: ${HOTSPOT_SCENARIO_DESC:-}"
}
