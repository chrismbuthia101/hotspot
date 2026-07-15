#!/usr/bin/env bash
# monitor.sh - Background health monitoring and automatic recovery.

HOTSPOT_MONITOR_PID_FILE=""
HOTSPOT_MONITOR_RECOVERY_COUNT=0
readonly HOTSPOT_MONITOR_MAX_RECOVERY=3

# Initialize monitor paths.
monitor_init() {
    HOTSPOT_MONITOR_PID_FILE="${HOTSPOT_RUNTIME}/monitor.pid"
}

# Single health check iteration.
monitor_check_health() {
    local issues=0

    if ! hostapd_health_check; then
        log_warn "monitor" "hostapd health check failed"
        issues=$((issues + 1))
    fi

    if ! dnsmasq_health_check; then
        log_warn "monitor" "dnsmasq health check failed"
        issues=$((issues + 1))
    fi

    local ap_iface=""
    ap_iface="$(state_get "AP_IFACE" "${HOTSPOT_AP_IFACE}")"
    if [[ -n "${ap_iface}" ]] && ! iface_exists "${ap_iface}"; then
        log_warn "monitor" "AP interface ${ap_iface} disappeared"
        issues=$((issues + 1))
    fi

    if network_nm_reclaim_check; then
        log_warn "monitor" "NetworkManager reclaimed AP interface; re-applying unmanage"
        network_nm_reclaim_fix
    fi

    return "${issues}"
}

# Attempt service recovery.
monitor_recover() {
    HOTSPOT_MONITOR_RECOVERY_COUNT=$((HOTSPOT_MONITOR_RECOVERY_COUNT + 1))

    if (( HOTSPOT_MONITOR_RECOVERY_COUNT > HOTSPOT_MONITOR_MAX_RECOVERY )); then
        log_error "monitor" "Max recovery attempts (${HOTSPOT_MONITOR_MAX_RECOVERY}) exceeded; giving up"
        return 1
    fi

    log_info "monitor" "Recovery attempt ${HOTSPOT_MONITOR_RECOVERY_COUNT}/${HOTSPOT_MONITOR_MAX_RECOVERY}"

    if ! hostapd_health_check; then
        # A NO-IR / self-managed regulatory rejection is permanent: retrying
        # hostapd will fail identically every time (and would burn all recovery
        # attempts, or kill this monitor via hotspot_die). Detect the reason
        # recorded by hostapd_start() and stop trying, with actionable guidance.
        if [[ "$(state_get "HOSTAPD_FAIL_REASON" "")" == "NO_IR" ]]; then
            log_error "monitor" "hostapd cannot run on the selected channel: NO-IR regulatory limit (self-managed radio). Not retrying - this is a permanent hardware/driver restriction."
            log_error "monitor" "Fix: connect the uplink Wi-Fi to a 2.4GHz network (channels 1/6/11), or use a second, non-associated Wi-Fi adapter for the AP."
            HOTSPOT_MONITOR_RECOVERY_COUNT="${HOTSPOT_MONITOR_MAX_RECOVERY}"
            return 1
        fi
        log_info "monitor" "Restarting hostapd"
        hostapd_stop
        sleep 1
        # Run in a subshell so a hotspot_die (e.g. a fresh NO-IR failure) exits
        # only the attempt, not the whole monitor loop; the failure reason is
        # persisted to the state file and picked up on the next iteration.
        ( hostapd_start ) || log_error "monitor" "hostapd restart failed"
    fi

    if ! dnsmasq_health_check; then
        log_info "monitor" "Restarting dnsmasq"
        dnsmasq_stop
        sleep 1
        dnsmasq_start || log_error "monitor" "dnsmasq restart failed"
    fi

    return 0
}

# Background monitor loop (runs as subprocess).
monitor_loop() {
    local interval="${HOTSPOT_MONITOR_INTERVAL:-5}"

    log_info "monitor" "Monitor started (interval: ${interval}s, PID: $$)"
    write_pid_file "${HOTSPOT_MONITOR_PID_FILE}" "$$"

    while true; do
        if monitor_check_health; then
            HOTSPOT_MONITOR_RECOVERY_COUNT=0
        else
            monitor_recover || true
        fi
        sleep "${interval}"
    done
}

# Start background monitor process.
monitor_start() {
    monitor_init

    if [[ "${HOTSPOT_DRY_RUN}" -eq 1 ]]; then
        log_info "monitor" "[dry-run] Would start background monitor"
        return 0
    fi

    if pid_is_running "${HOTSPOT_MONITOR_PID_FILE}"; then
        log_warn "monitor" "Monitor already running"
        return 0
    fi

    # Export required state for subprocess
    export HOTSPOT_ROOT HOTSPOT_RUNTIME HOTSPOT_LOGS HOTSPOT_LIB
    export HOTSPOT_AP_IFACE HOTSPOT_UPLINK_IFACE HOTSPOT_MONITOR_INTERVAL

    monitor_loop &
    local monitor_pid=$!
    write_pid_file "${HOTSPOT_MONITOR_PID_FILE}" "${monitor_pid}"
    state_set "MONITOR_PID" "${monitor_pid}"
    log_info "monitor" "Background monitor started (PID ${monitor_pid})"
}

# Stop background monitor.
monitor_stop() {
    local pid=""
    monitor_init

    if [[ -f "${HOTSPOT_MONITOR_PID_FILE}" ]]; then
        pid="$(cat "${HOTSPOT_MONITOR_PID_FILE}")"
        if kill -0 "${pid}" 2>/dev/null; then
            kill "${pid}" 2>/dev/null || true
            sleep 1
            kill -9 "${pid}" 2>/dev/null || true
            log_info "monitor" "Stopped monitor (PID ${pid})"
        fi
        rm -f "${HOTSPOT_MONITOR_PID_FILE}"
    fi
}

# Print monitor status.
monitor_status() {
    monitor_init
    local pid=""

    if pid_is_running "${HOTSPOT_MONITOR_PID_FILE}"; then
        pid="$(cat "${HOTSPOT_MONITOR_PID_FILE}")"
        print_kv "Monitor" "running (PID ${pid})"
    else
        print_kv "Monitor" "not running"
    fi
}
