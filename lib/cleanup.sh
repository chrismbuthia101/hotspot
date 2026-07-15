#!/usr/bin/env bash
# cleanup.sh - Graceful teardown and signal trap handling.

HOTSPOT_CLEANUP_DONE=0

# Full cleanup in reverse order of startup.
cleanup_hotspot() {
    if [[ "${HOTSPOT_CLEANUP_DONE}" -eq 1 ]]; then
        return 0
    fi
    HOTSPOT_CLEANUP_DONE=1

    log_info "cleanup" "Shutting down hotspot"

    monitor_stop
    firewall_remove
    dnsmasq_stop
    hostapd_stop
    network_restore

    # Remove runtime PID files
    rm -f "${HOTSPOT_RUNTIME}/hostapd.pid"
    rm -f "${HOTSPOT_RUNTIME}/dnsmasq.pid"
    rm -f "${HOTSPOT_RUNTIME}/monitor.pid"

    state_clear

    log_info "cleanup" "Hotspot stopped"
}

# Register signal traps for graceful shutdown.
cleanup_register_traps() {
    trap 'log_info "cleanup" "Received EXIT signal"; cleanup_hotspot' EXIT
    trap 'log_info "cleanup" "Received INT signal"; cleanup_hotspot; exit "${HOTSPOT_EXIT_SUCCESS}"' INT
    trap 'log_info "cleanup" "Received TERM signal"; cleanup_hotspot; exit "${HOTSPOT_EXIT_SUCCESS}"' TERM
}

# Stop hotspot without traps (for explicit stop command).
cleanup_stop() {
    HOTSPOT_CLEANUP_DONE=0
    cleanup_hotspot
}

# Remove generated runtime configs.
cleanup_runtime_files() {
    rm -f "${HOTSPOT_RUNTIME}/hostapd.conf"
    rm -f "${HOTSPOT_RUNTIME}/dnsmasq.conf"
    rm -f "${HOTSPOT_RUNTIME}/dnsmasq.leases"
    rm -f "${HOTSPOT_RUNTIME}/hostapd.pid"
    rm -f "${HOTSPOT_RUNTIME}/dnsmasq.pid"
    rm -f "${HOTSPOT_RUNTIME}/monitor.pid"
}
