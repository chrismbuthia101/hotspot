#!/usr/bin/env bash
# clients.sh - Connected client enumeration from dnsmasq leases and hostapd.

# Print connected clients from dnsmasq lease file.
clients_from_leases() {
    local lease_file=""
    local line=""
    local timestamp=""
    local mac=""
    local ip=""
    local hostname=""
    local client_id=""

    lease_file="$(dnsmasq_lease_file)"

    if [[ ! -f "${lease_file}" ]]; then
        log_debug "clients" "No lease file found: ${lease_file}"
        return 0
    fi

    printf '%-18s %-16s %-24s %s\n' "MAC" "IP" "Hostname" "Lease expiry"
    printf '%s\n' "----------------------------------------------------------------"

    while IFS= read -r line; do
        [[ -z "${line}" ]] && continue
        timestamp="$(echo "${line}" | awk '{print $1}')"
        mac="$(echo "${line}" | awk '{print $2}')"
        ip="$(echo "${line}" | awk '{print $3}')"
        hostname="$(echo "${line}" | awk '{print $4}')"
        client_id="$(echo "${line}" | awk '{print $5}')"

        if [[ -z "${hostname}" ]] || [[ "${hostname}" == "*" ]]; then
            hostname="${client_id:-unknown}"
        fi

        printf '%-18s %-16s %-24s %s\n' \
            "${mac}" "${ip}" "${hostname}" "$(date -d "@${timestamp}" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "${timestamp}")"
    done < "${lease_file}"
}

# Get connected stations from hostapd_cli if available.
clients_from_hostapd() {
    local iface="${HOTSPOT_AP_IFACE:-$(state_get "AP_IFACE" "")}"
    local sta_info=""

    if ! command_exists hostapd_cli; then
        return 0
    fi

    if [[ -z "${iface}" ]]; then
        return 0
    fi

    sta_info="$(hostapd_cli -i "${iface}" all_sta 2>/dev/null || true)"
    if [[ -z "${sta_info}" ]]; then
        return 0
    fi

    print_header "hostapd Stations"
    printf '%s\n' "${sta_info}"
}

# Count connected clients.
clients_count() {
    local lease_file=""
    local count=0

    lease_file="$(dnsmasq_lease_file)"

    if [[ -f "${lease_file}" ]]; then
        count="$(wc -l < "${lease_file}" 2>/dev/null || echo 0)"
    fi

    printf '%s' "${count}"
}

# List all connected clients (main entry point).
clients_list() {
    local count=0

    print_header "Connected Clients"
    count="$(clients_count)"
    print_kv "DHCP leases" "${count}"
    printf '\n'

    clients_from_leases
    printf '\n'
    clients_from_hostapd
}

# Print brief client summary for status command.
clients_status() {
    local count=0
    count="$(clients_count)"
    print_kv "Connected clients" "${count}"
}
