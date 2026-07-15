#!/usr/bin/env bash
# dnsmasq.sh - dnsmasq configuration generation, start, stop, and health checks.

HOTSPOT_DNSMASQ_CONF=""
HOTSPOT_DNSMASQ_PID_FILE=""
HOTSPOT_DNSMASQ_LOG=""
HOTSPOT_DNSMASQ_LEASE_FILE=""

# Initialize dnsmasq paths.
dnsmasq_init() {
    HOTSPOT_DNSMASQ_CONF="${HOTSPOT_RUNTIME}/dnsmasq.conf"
    HOTSPOT_DNSMASQ_PID_FILE="${HOTSPOT_RUNTIME}/dnsmasq.pid"
    HOTSPOT_DNSMASQ_LOG="${HOTSPOT_LOGS}/dnsmasq.log"
    HOTSPOT_DNSMASQ_LEASE_FILE="${HOTSPOT_RUNTIME}/dnsmasq.leases"
}

# Resolve upstream DNS servers.
dnsmasq_resolve_upstream() {
    local servers=()
    local server=""
    local resolved=""

    if [[ -n "${HOTSPOT_DNS_UPSTREAM}" ]]; then
        read -ra servers <<< "${HOTSPOT_DNS_UPSTREAM}"
    else
        # Use system resolvers from /etc/resolv.conf
        while IFS= read -r server; do
            [[ -n "${server}" ]] && servers+=("${server}")
        done < <(grep -E '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}')
    fi

    for server in "${servers[@]}"; do
        if [[ -n "${resolved}" ]]; then
            resolved="${resolved}
server=${server}"
        else
            resolved="server=${server}"
        fi
    done

    if [[ -z "${resolved}" ]]; then
        resolved="server=8.8.8.8
server=1.1.1.1"
        log_warn "dnsmasq" "No upstream DNS found; using Google and Cloudflare"
    fi

    printf '%s' "${resolved}"
}

# Build IPv6 block if enabled.
dnsmasq_build_ipv6_block() {
    if [[ "${HOTSPOT_ENABLE_IPV6}" -eq 1 ]]; then
        printf 'dhcp-range=::,constructor:%s,ra-names,ra-stateless,12h' "${HOTSPOT_AP_IFACE}"
    fi
}

# Generate dnsmasq.conf from template.
dnsmasq_generate_config() {
    local template="${HOTSPOT_TEMPLATES}/dnsmasq.template"
    local dns_block=""
    local ipv6_block=""
    local extra=""

    dnsmasq_init
    dns_block="$(dnsmasq_resolve_upstream)"
    ipv6_block="$(dnsmasq_build_ipv6_block)"

    render_template "${template}" "${HOTSPOT_DNSMASQ_CONF}" \
        "INTERFACE" "${HOTSPOT_AP_IFACE}" \
        "DHCP_RANGE_START" "${HOTSPOT_DHCP_RANGE_START}" \
        "DHCP_RANGE_END" "${HOTSPOT_DHCP_RANGE_END}" \
        "DHCP_LEASE_TIME" "${HOTSPOT_DHCP_LEASE_TIME}" \
        "AP_IP" "${HOTSPOT_AP_IP}" \
        "DNS_SERVERS_BLOCK" "${dns_block}" \
        "LEASE_FILE" "${HOTSPOT_DNSMASQ_LEASE_FILE}" \
        "PID_FILE" "${HOTSPOT_DNSMASQ_PID_FILE}" \
        "LOG_FILE" "${HOTSPOT_DNSMASQ_LOG}" \
        "IPV6_BLOCK" "${ipv6_block}" \
        "EXTRA_OPTIONS" "${extra}"

    state_set "DNSMASQ_CONF" "${HOTSPOT_DNSMASQ_CONF}"
    log_info "dnsmasq" "Generated config: ${HOTSPOT_DNSMASQ_CONF}"
}

# Validate dnsmasq configuration.
dnsmasq_validate_config() {
    dnsmasq_init

    if [[ ! -f "${HOTSPOT_DNSMASQ_CONF}" ]]; then
        dnsmasq_generate_config
    fi

    if dnsmasq --test -C "${HOTSPOT_DNSMASQ_CONF}" 2>/dev/null; then
        log_debug "dnsmasq" "Configuration validation passed"
        return 0
    fi

    hotspot_die "${HOTSPOT_EXIT_DNSMASQ_FAIL}" \
        "dnsmasq configuration validation failed." \
        "Generated config has syntax errors." \
        "Check ${HOTSPOT_DNSMASQ_CONF} and DHCP range settings."
}

# Start dnsmasq daemon.
dnsmasq_start() {
    dnsmasq_init
    dnsmasq_generate_config

    if pid_is_running "${HOTSPOT_DNSMASQ_PID_FILE}"; then
        log_warn "dnsmasq" "dnsmasq already running (PID file exists)"
        return 0
    fi

    if [[ "${HOTSPOT_DRY_RUN}" -eq 1 ]]; then
        log_info "dnsmasq" "[dry-run] Would start dnsmasq with ${HOTSPOT_DNSMASQ_CONF}"
        return 0
    fi

    # NOTE: pid-file and log-facility are already defined in the generated
    # config (templates/dnsmasq.template). Passing -x/-l here too would create
    # duplicate options and make dnsmasq reject the configuration.
    dnsmasq --keep-in-foreground \
        -C "${HOTSPOT_DNSMASQ_CONF}" \
        >/dev/null 2>&1 &

    sleep 1

    if ! pid_is_running "${HOTSPOT_DNSMASQ_PID_FILE}"; then
        local err_log=""
        err_log="$(tail -20 "${HOTSPOT_DNSMASQ_LOG}" 2>/dev/null || true)"
        hotspot_die "${HOTSPOT_EXIT_DNSMASQ_FAIL}" \
            "dnsmasq failed to start." \
            "Check ${HOTSPOT_DNSMASQ_LOG} for details." \
            "Ensure AP interface has IP assigned and port 53 is free. Log tail: ${err_log}"
    fi

    local pid=""
    pid="$(cat "${HOTSPOT_DNSMASQ_PID_FILE}")"
    state_set "DNSMASQ_PID" "${pid}"
    log_info "dnsmasq" "Started dnsmasq (PID ${pid})"
}

# Stop dnsmasq daemon.
dnsmasq_stop() {
    local pid=""
    local pid_file=""

    dnsmasq_init
    pid_file="${HOTSPOT_DNSMASQ_PID_FILE}"

    if [[ -f "${pid_file}" ]]; then
        pid="$(cat "${pid_file}")"
        if kill -0 "${pid}" 2>/dev/null; then
            kill "${pid}" 2>/dev/null || true
            sleep 1
            kill -9 "${pid}" 2>/dev/null || true
            log_info "dnsmasq" "Stopped dnsmasq (PID ${pid})"
        fi
        rm -f "${pid_file}"
    fi

    pkill -f "dnsmasq.*${HOTSPOT_RUNTIME}/dnsmasq.conf" 2>/dev/null || true
}

# Check if dnsmasq is healthy.
dnsmasq_health_check() {
    dnsmasq_init

    if ! pid_is_running "${HOTSPOT_DNSMASQ_PID_FILE}"; then
        return 1
    fi

    return 0
}

# Get dnsmasq status for display.
dnsmasq_status() {
    dnsmasq_init
    local pid=""
    local lease_count=0

    if pid_is_running "${HOTSPOT_DNSMASQ_PID_FILE}"; then
        pid="$(cat "${HOTSPOT_DNSMASQ_PID_FILE}")"
        if [[ -f "${HOTSPOT_DNSMASQ_LEASE_FILE}" ]]; then
            lease_count="$(wc -l < "${HOTSPOT_DNSMASQ_LEASE_FILE}" 2>/dev/null || echo 0)"
        fi
        print_kv "dnsmasq" "running (PID ${pid})"
        print_kv "DHCP range" "${HOTSPOT_DHCP_RANGE_START} - ${HOTSPOT_DHCP_RANGE_END}"
        print_kv "Active leases" "${lease_count}"
    else
        print_kv "dnsmasq" "not running"
    fi
}

# Get path to lease file.
dnsmasq_lease_file() {
    dnsmasq_init
    printf '%s' "${HOTSPOT_DNSMASQ_LEASE_FILE}"
}
