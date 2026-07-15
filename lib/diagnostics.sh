#!/usr/bin/env bash
# diagnostics.sh - Comprehensive system diagnostics and recommended fixes.

# Check loaded wireless kernel modules.
diagnostics_loaded_modules() {
    local modules=""
    modules="$(lsmod 2>/dev/null | awk '{print $1}' | grep -iE '^(iwlwifi|mt76|ath9k|ath10k|ath11k|rtw88|rtl|cfg80211|mac80211|brcmfmac)' || true)"
    printf '%s' "${modules}"
}

# Generate recommended fixes based on detected issues.
diagnostics_recommendations() {
    local recs=()
    local iface=""
    local driver=""

    if [[ ${#HOTSPOT_WIRELESS_IFACES[@]} -eq 0 ]]; then
        recs+=("No wireless interfaces found. Check that Wi-Fi hardware is connected and drivers are loaded.")
    fi

    if [[ -z "${HOTSPOT_DEFAULT_ROUTE_IFACE}" ]]; then
        recs+=("No default route detected. Connect to the internet before starting hotspot.")
    fi

    for iface in "${HOTSPOT_WIRELESS_IFACES[@]}"; do
        driver="${HOTSPOT_IFACE_DRIVER[${iface}]:-}"
        if [[ "$(get_driver_family "${driver}")" == "realtek" ]]; then
            recs+=("Interface ${iface} uses Realtek driver '${driver}' which may not support AP mode. Consider an Atheros or MediaTek adapter.")
        fi
    done

    if ! command_exists nmcli; then
        recs+=("NetworkManager (nmcli) not found. Install network-manager for best interface management.")
    fi

    if [[ -z "${HOTSPOT_FIREWALL_BACKEND}" ]]; then
        recs+=("No firewall backend detected. Install nftables or iptables for NAT/forwarding.")
    fi

    if [[ "${HOTSPOT_REG_DOMAIN}" == "00" ]]; then
        recs+=("Regulatory domain not set. Run: sudo iw reg set ${HOTSPOT_COUNTRY}")
    fi

    # Self-managed radio associated on a 5GHz NO-IR channel: single-radio
    # concurrent STA+AP will fail because the AP is forced onto that channel.
    for iface in "${HOTSPOT_WIRELESS_IFACES[@]}"; do
        local sm_phy="${HOTSPOT_IFACE_PHY[${iface}]:-}"
        local sm_ch="${HOTSPOT_IFACE_CHANNEL[${iface}]:-}"
        [[ -z "${sm_phy}" || -z "${sm_ch}" || "${sm_ch}" == "0" ]] && continue
        [[ "${sm_ch}" -le 14 ]] && continue
        if phy_is_self_managed "${sm_phy}" && ! channel_ap_allowed "${sm_phy}" "${sm_ch}"; then
            recs+=("Interface ${iface} (phy${sm_phy}) is a self-managed radio associated on 5GHz channel ${sm_ch}, which is NO-IR for AP mode. Single-radio concurrent STA+AP cannot work here. Connect the uplink to 2.4GHz (channels 1/6/11), or use a second, non-associated Wi-Fi adapter for the AP (5GHz channels 36-48).")
        fi
    done

    if is_container; then
        recs+=("Running in a container. Network namespace isolation may prevent hotspot from working.")
    fi

    if [[ ${#recs[@]} -eq 0 ]]; then
        recs+=("No issues detected. System appears ready for hotspot operation.")
    fi

    local i=0
    for i in "${!recs[@]}"; do
        printf '  %d. %s\n' "$((i + 1))" "${recs[$i]}"
    done
}

# Check hostapd compatibility.
diagnostics_hostapd_compat() {
    local hv=""
    hv="$(get_hostapd_version)"
    print_header "hostapd Compatibility"
    print_kv "Version" "${hv:-unknown}"
    # Note: `hostapd -v` exits non-zero on many builds, so base availability
    # on whether the version string was actually produced.
    print_kv "Config test" "$([[ -n "${hv}" ]] && echo available || echo failed)"
    print_kv "SAE (WPA3)" "$(hostapd -v 2>&1 | grep -qi sae && echo supported || echo unknown)"
}

# Check dnsmasq compatibility.
diagnostics_dnsmasq_compat() {
    print_header "dnsmasq Compatibility"
    print_kv "Version" "$(get_dnsmasq_version)"
    print_kv "DHCP" "supported"
    print_kv "DNS relay" "supported"
}

# Check firewall status.
diagnostics_firewall_compat() {
    print_header "Firewall"
    print_kv "Backend" "${HOTSPOT_FIREWALL_BACKEND:-none}"
    print_kv "nftables" "$([[ ${HOTSPOT_HAS_NFTABLES:-0} -eq 1 ]] && echo available || echo not available)"
    print_kv "iptables" "$([[ ${HOTSPOT_HAS_IPTABLES:-0} -eq 1 ]] && echo available || echo not available)"
}

# Check NetworkManager and wpa_supplicant.
diagnostics_nm_wpa_status() {
    print_header "NetworkManager / wpa_supplicant"
    if command_exists nmcli; then
        print_kv "NetworkManager" "available"
        print_kv "NM devices" "$(nmcli -t -f DEVICE,TYPE,STATE device 2>/dev/null | paste -sd'; ' - || echo none)"
    else
        print_kv "NetworkManager" "not available"
    fi

    local wpa_pid=""
    wpa_pid="$(pgrep -x wpa_supplicant 2>/dev/null | head -1 || true)"
    if [[ -n "${wpa_pid}" ]]; then
        print_kv "wpa_supplicant" "running (PID ${wpa_pid})"
    else
        print_kv "wpa_supplicant" "not running"
    fi
}

# Check kernel and modules.
diagnostics_kernel_info() {
    print_header "Kernel"
    print_kv "Version" "$(uname -r)"
    print_kv "Architecture" "$(uname -m)"
    print_kv "Wireless modules" "$(diagnostics_loaded_modules)"
}

# Run role selection in dry mode for diagnostics.
diagnostics_topology_analysis() {
    print_header "Topology Analysis"

    if [[ -n "${HOTSPOT_DEFAULT_ROUTE_IFACE}" ]]; then
        # Run in a subshell: select_hotspot_roles() may hotspot_die (exit) on
        # unsupported topologies (e.g. self-managed NO-IR concurrent, or no
        # second adapter). Without isolation that would abort the whole
        # diagnostic report before the Recommended Fixes section prints.
        ( select_hotspot_roles ) 2>/dev/null || true
        interfaces_capabilities_summary
    else
        print_kv "Status" "Cannot analyze topology without internet connection"
    fi
}

# Full diagnostic report.
diagnostics_run() {
    local dry_run="${1:-0}"

    printf '\n%b=== Hotspot Diagnostics ===%b\n\n' "${COLOR_HEADER}" "${COLOR_RESET}"

    requirements_summary
    diagnostics_kernel_info
    detect_summary
    interfaces_capabilities_summary
    diagnostics_hostapd_compat
    diagnostics_dnsmasq_compat
    diagnostics_firewall_compat
    diagnostics_nm_wpa_status

    if [[ "${dry_run}" -eq 0 ]] && [[ -n "${HOTSPOT_DEFAULT_ROUTE_IFACE}" ]]; then
        diagnostics_topology_analysis
    fi

    print_header "Recommended Fixes"
    diagnostics_recommendations
    printf '\n'
}
