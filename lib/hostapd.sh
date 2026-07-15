#!/usr/bin/env bash
# hostapd.sh - hostapd configuration generation, start, stop, and health checks.

HOTSPOT_HOSTAPD_CONF=""
HOTSPOT_HOSTAPD_PID_FILE=""
HOTSPOT_HOSTAPD_LOG=""
HOTSPOT_HOSTAPD_SECURITY_MODE=""

# Initialize hostapd paths.
hostapd_init() {
    HOTSPOT_HOSTAPD_CONF="${HOTSPOT_RUNTIME}/hostapd.conf"
    HOTSPOT_HOSTAPD_PID_FILE="${HOTSPOT_RUNTIME}/hostapd.pid"
    HOTSPOT_HOSTAPD_LOG="${HOTSPOT_LOGS}/hostapd.log"
}

# Determine WPA security mode based on config and capabilities.
hostapd_select_security() {
    local security="${HOTSPOT_SECURITY}"

    HOTSPOT_HOSTAPD_SECURITY_MODE="wpa2"

    case "${security}" in
        wpa2)
            HOTSPOT_HOSTAPD_SECURITY_MODE="wpa2"
            ;;
        wpa3)
            if [[ "${HOTSPOT_AP_SUPPORTS_WPA3}" -eq 1 ]]; then
                HOTSPOT_HOSTAPD_SECURITY_MODE="wpa3"
            else
                log_warn "hostapd" "WPA3 requested but not supported; falling back to WPA2"
                HOTSPOT_HOSTAPD_SECURITY_MODE="wpa2"
            fi
            ;;
        auto|*)
            if [[ "${HOTSPOT_AP_SUPPORTS_WPA3}" -eq 1 ]]; then
                HOTSPOT_HOSTAPD_SECURITY_MODE="wpa3"
            else
                HOTSPOT_HOSTAPD_SECURITY_MODE="wpa2"
            fi
            ;;
    esac

    log_debug "hostapd" "Security mode: ${HOTSPOT_HOSTAPD_SECURITY_MODE}"
}

# Build WPA configuration block for template.
hostapd_build_wpa_block() {
    local block=""

    case "${HOTSPOT_HOSTAPD_SECURITY_MODE}" in
        wpa3)
            block="wpa=2
ieee80211w=2
rsn_pairwise=CCMP"
            ;;
        wpa2)
            block="wpa=2
ieee80211w=0
rsn_pairwise=CCMP"
            ;;
    esac

    printf '%s' "${block}"
}

# Build optional 802.11 feature lines.
hostapd_build_feature_lines() {
    local n_line=""
    local ht_line=""
    local ac_line=""
    local vht_line=""
    local ax_line=""

    if [[ "${HOTSPOT_AP_SUPPORTS_HT}" -eq 1 ]]; then
        n_line="ieee80211n=1"
        if [[ -n "${HOTSPOT_AP_HT_CAPAB}" ]]; then
            ht_line="ht_capab=${HOTSPOT_AP_HT_CAPAB}"
        fi
    fi

    if [[ "${HOTSPOT_AP_SUPPORTS_VHT}" -eq 1 ]] && [[ "${HOTSPOT_AP_HW_MODE}" == "a" ]]; then
        ac_line="ieee80211ac=1"
        if [[ -n "${HOTSPOT_AP_VHT_CAPAB}" ]]; then
            vht_line="vht_capab=${HOTSPOT_AP_VHT_CAPAB}"
        fi
    fi

    if [[ "${HOTSPOT_AP_HE_ENABLED}" -eq 1 ]]; then
        ax_line="ieee80211ax=1"
    fi

    IEEE80211N_LINE="${n_line}"
    HT_CAPAB_LINE="${ht_line}"
    IEEE80211AC_LINE="${ac_line}"
    VHT_CAPAB_LINE="${vht_line}"
    IEEE80211AX_LINE="${ax_line}"
}

# Generate hostapd.conf from template.
hostapd_generate_config() {
    local template="${HOTSPOT_TEMPLATES}/hostapd.template"
    local wpa_block=""
    local wpa_key_mgmt=""
    local rsn_pairwise="CCMP"
    local extra=""

    hostapd_init
    hostapd_select_security
    hostapd_build_feature_lines

    wpa_block="$(hostapd_build_wpa_block)"

    case "${HOTSPOT_HOSTAPD_SECURITY_MODE}" in
        wpa3)
            wpa_key_mgmt="SAE"
            rsn_pairwise="CCMP"
            ;;
        wpa2)
            wpa_key_mgmt="WPA-PSK"
            rsn_pairwise="CCMP"
            ;;
    esac

    # Safety-net fallback: normally configure_ap_capabilities() (in
    # interfaces.sh) already applied HOTSPOT_COUNTRY before the AP channel
    # was chosen/validated, so this is a no-op in the common path. It stays
    # here in case hostapd_generate_config() is ever called directly without
    # going through configure_ap_capabilities() first (e.g. `hostapd
    # -validate`), so the generated config is never missing a country code.
    if [[ "${HOTSPOT_COUNTRY}" != "${HOTSPOT_REG_DOMAIN}" ]]; then
        log_info "hostapd" "Setting regulatory domain: ${HOTSPOT_COUNTRY}"
        if iw reg set "${HOTSPOT_COUNTRY}" 2>/dev/null; then
            sleep 0.2
            detect_reg_domain
        else
            log_warn "hostapd" "Could not set regulatory domain to ${HOTSPOT_COUNTRY}"
        fi
    fi

    # DFS support: 5GHz channels 52-144 (UNII-2/2e) require radar detection
    # (DFS) before hostapd can transmit on them. Without ieee80211h=1,
    # hostapd either refuses to start on these channels or starts without
    # doing the required Channel Availability Check, so these channels
    # previously appeared to just fail silently on 5GHz.
    if [[ "${HOTSPOT_AP_HW_MODE}" == "a" ]] && \
       [[ "${HOTSPOT_AP_CHANNEL}" -ge 52 ]] && \
       [[ "${HOTSPOT_AP_CHANNEL}" -le 144 ]]; then
        extra="ieee80211h=1"
        log_info "hostapd" "Channel ${HOTSPOT_AP_CHANNEL} requires DFS; enabling ieee80211h"
    fi

    render_template "${template}" "${HOTSPOT_HOSTAPD_CONF}" \
        "INTERFACE" "${HOTSPOT_AP_IFACE}" \
        "DRIVER" "${HOTSPOT_HOSTAPD_DRIVER}" \
        "COUNTRY_CODE" "${HOTSPOT_COUNTRY}" \
        "SSID" "${HOTSPOT_SSID}" \
        "IGNORE_BROADCAST_SSID" "${HOTSPOT_IGNORE_BROADCAST_SSID}" \
        "HW_MODE" "${HOTSPOT_AP_HW_MODE}" \
        "CHANNEL" "${HOTSPOT_AP_CHANNEL}" \
        "IEEE80211N_LINE" "${IEEE80211N_LINE}" \
        "HT_CAPAB_LINE" "${HT_CAPAB_LINE}" \
        "IEEE80211AC_LINE" "${IEEE80211AC_LINE}" \
        "VHT_CAPAB_LINE" "${VHT_CAPAB_LINE}" \
        "IEEE80211AX_LINE" "${IEEE80211AX_LINE}" \
        "WPA_CONFIG_BLOCK" "${wpa_block}" \
        "WPA_KEY_MGMT" "${wpa_key_mgmt}" \
        "RSN_PAIRWISE" "${rsn_pairwise}" \
        "WPA_PASSPHRASE" "${HOTSPOT_PASSWORD}" \
        "EXTRA_OPTIONS" "${extra}"

    state_set "HOSTAPD_CONF" "${HOTSPOT_HOSTAPD_CONF}"
    log_info "hostapd" "Generated config: ${HOTSPOT_HOSTAPD_CONF}"
}

# Validate hostapd configuration.
hostapd_validate_config() {
    hostapd_init

    if [[ ! -f "${HOTSPOT_HOSTAPD_CONF}" ]]; then
        hostapd_generate_config
    fi

    if hostapd -d "${HOTSPOT_HOSTAPD_CONF}" 2>/dev/null; then
        log_debug "hostapd" "Configuration validation passed"
        return 0
    fi

    # hostapd -d returns non-zero even on success in some versions; check syntax differently
    if hostapd -t "${HOTSPOT_HOSTAPD_CONF}" 2>/dev/null; then
        log_debug "hostapd" "Configuration syntax OK"
        return 0
    fi

    log_warn "hostapd" "Could not validate config with hostapd -t (may still work)"
    return 0
}

# Start hostapd daemon.
hostapd_start() {
    local pid=""

    hostapd_init
    hostapd_generate_config

    if pid_is_running "${HOTSPOT_HOSTAPD_PID_FILE}"; then
        log_warn "hostapd" "hostapd already running (PID file exists)"
        return 0
    fi

    # Bring AP interface up
    ip link set "${HOTSPOT_AP_IFACE}" up 2>/dev/null || true

    # hostapd's ctrl_interface socket needs its directory to exist; hostapd
    # does not create it and fails to start if it is missing.
    mkdir -p /var/run/hostapd 2>/dev/null || true

    if [[ "${HOTSPOT_DRY_RUN}" -eq 1 ]]; then
        log_info "hostapd" "[dry-run] Would start hostapd with ${HOTSPOT_HOSTAPD_CONF}"
        return 0
    fi

    hostapd -B -P "${HOTSPOT_HOSTAPD_PID_FILE}" \
        -f "${HOTSPOT_HOSTAPD_LOG}" \
        "${HOTSPOT_HOSTAPD_CONF}" 2>/dev/null || true

    sleep 1

    if ! pid_is_running "${HOTSPOT_HOSTAPD_PID_FILE}"; then
        local err_log=""
        err_log="$(tail -20 "${HOTSPOT_HOSTAPD_LOG}" 2>/dev/null || true)"

        # Safety net: if the pre-start checks in configure_ap_capabilities()
        # didn't catch it, hostapd itself may reject the channel with a NO-IR /
        # "not allowed for AP mode" driver error (typical of self-managed radios
        # forced onto the STA's 5GHz channel). Translate that cryptic log into
        # accurate guidance instead of the generic "update driver/firmware" hint,
        # and record the reason so the monitor doesn't waste recovery attempts
        # retrying a permanent regulatory failure.
        if echo "${err_log}" | grep -qiE "not allowed for AP mode|no[ -]?IR"; then
            state_set "HOSTAPD_FAIL_REASON" "NO_IR"
            hotspot_die "${HOTSPOT_EXIT_HOSTAPD_FAIL}" \
                "hostapd failed to start: channel ${HOTSPOT_AP_CHANNEL} (${HOTSPOT_AP_FREQ} MHz) is not allowed for AP mode (NO-IR)." \
                "The radio (phy${HOTSPOT_AP_PHY}) will not transmit on this channel in AP mode. On self-managed drivers (Intel iwlwifi / MediaTek mt76 / Qualcomm ath1xk) this is a firmware/regulatory limit that 'iw reg set' cannot override, and in single-radio STA+AP the AP is forced onto the uplink's channel." \
                "Connect your uplink Wi-Fi to a 2.4GHz network (channels 1/6/11), or add a second, non-associated Wi-Fi adapter dedicated to the AP (clean 5GHz non-DFS channels 36-48). Log tail: ${err_log}"
        fi

        state_set "HOSTAPD_FAIL_REASON" "UNKNOWN"
        hotspot_die "${HOTSPOT_EXIT_HOSTAPD_FAIL}" \
            "hostapd failed to start." \
            "Check ${HOTSPOT_HOSTAPD_LOG} for details." \
            "Common fixes: update driver/firmware, try 2.4GHz channel, check regulatory domain. Log tail: ${err_log}"
    fi

    state_set "HOSTAPD_FAIL_REASON" ""

    pid="$(cat "${HOTSPOT_HOSTAPD_PID_FILE}")"
    state_set "HOSTAPD_PID" "${pid}"
    log_info "hostapd" "Started hostapd (PID ${pid})"
}

# Stop hostapd daemon.
hostapd_stop() {
    local pid=""
    local pid_file=""

    hostapd_init
    pid_file="${HOTSPOT_HOSTAPD_PID_FILE}"

    if [[ -f "${pid_file}" ]]; then
        pid="$(cat "${pid_file}")"
        if kill -0 "${pid}" 2>/dev/null; then
            kill "${pid}" 2>/dev/null || true
            sleep 1
            kill -9 "${pid}" 2>/dev/null || true
            log_info "hostapd" "Stopped hostapd (PID ${pid})"
        fi
        rm -f "${pid_file}"
    fi

    # Fallback: kill any hostapd using our config
    pkill -f "hostapd.*${HOTSPOT_RUNTIME}/hostapd.conf" 2>/dev/null || true
}

# Check if hostapd is healthy.
hostapd_health_check() {
    hostapd_init

    if ! pid_is_running "${HOTSPOT_HOSTAPD_PID_FILE}"; then
        return 1
    fi

    if ! iface_exists "${HOTSPOT_AP_IFACE}"; then
        return 1
    fi

    return 0
}

# Get hostapd status for display.
hostapd_status() {
    hostapd_init
    local pid=""

    if pid_is_running "${HOTSPOT_HOSTAPD_PID_FILE}"; then
        pid="$(cat "${HOTSPOT_HOSTAPD_PID_FILE}")"
        print_kv "hostapd" "running (PID ${pid})"
        print_kv "Config" "${HOTSPOT_HOSTAPD_CONF}"
        print_kv "Interface" "${HOTSPOT_AP_IFACE}"
        print_kv "SSID" "${HOTSPOT_SSID}"
        print_kv "Channel" "${HOTSPOT_AP_CHANNEL}"
        print_kv "Security" "${HOTSPOT_HOSTAPD_SECURITY_MODE}"
    else
        print_kv "hostapd" "not running"
    fi
}