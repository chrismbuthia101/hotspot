#!/usr/bin/env bash
# firewall.sh - nftables/iptables NAT and forwarding with isolated chains.

HOTSPOT_FW_BACKEND=""
HOTSPOT_FW_AP_IFACE=""
HOTSPOT_FW_UPLINK_IFACE=""
HOTSPOT_FW_AP_SUBNET=""

# Detect and set firewall backend.
firewall_detect_backend() {
    if [[ "${HOTSPOT_HAS_NFTABLES:-0}" -eq 1 ]]; then
        HOTSPOT_FW_BACKEND="nftables"
    elif [[ "${HOTSPOT_HAS_IPTABLES:-0}" -eq 1 ]]; then
        HOTSPOT_FW_BACKEND="iptables"
    else
        HOTSPOT_FW_BACKEND=""
    fi
    log_debug "firewall" "Backend: ${HOTSPOT_FW_BACKEND:-none}"
}

# Compute AP subnet from config.
firewall_compute_subnet() {
    local ip="${HOTSPOT_AP_IP}"
    local prefix="${HOTSPOT_AP_PREFIX}"
    HOTSPOT_FW_AP_SUBNET="${ip}/${prefix}"
}

# Check if nftables hotspot table exists.
firewall_nft_exists() {
    nft list table ip "${HOTSPOT_NFTABLES_CHAIN}" >/dev/null 2>&1
}

# Apply nftables rules.
firewall_nft_apply() {
    local chain="${HOTSPOT_NFTABLES_CHAIN}"
    local uplink="${HOTSPOT_FW_UPLINK_IFACE}"
    local ap_subnet="${HOTSPOT_FW_AP_SUBNET}"

    if firewall_nft_exists; then
        log_debug "firewall" "nftables table ${chain} already exists"
        return 0
    fi

    # Guard the nft invocation so a failure is returned (and reported
    # cleanly by the caller) instead of aborting the whole script via set -e.
    if ! nft -f - <<EOF
table ip ${chain} {
    chain prerouting {
        type nat hook prerouting priority -100; policy accept;
    }

    chain postrouting {
        type nat hook postrouting priority 100; policy accept;
        oifname "${uplink}" ip saddr ${ap_subnet} masquerade comment "hotspot_masquerade"
    }

    chain forward {
        type filter hook forward priority 0; policy accept;
        iifname "${HOTSPOT_FW_AP_IFACE}" oifname "${uplink}" accept comment "hotspot_forward_up"
        iifname "${uplink}" oifname "${HOTSPOT_FW_AP_IFACE}" ct state established,related accept comment "hotspot_forward_down"
    }
}
EOF
    then
        log_error "firewall" "Failed to apply nftables ruleset"
        return 1
    fi

    state_set "FW_BACKEND" "nftables"
    state_set "FW_NFT_TABLE" "${chain}"
    log_info "firewall" "Applied nftables rules (table: ${chain})"
    return 0
}

# Remove nftables hotspot rules.
firewall_nft_remove() {
    local chain="${HOTSPOT_NFTABLES_CHAIN}"
    local saved_chain=""

    saved_chain="$(state_get "FW_NFT_TABLE" "${chain}")"

    if nft list table ip "${saved_chain}" >/dev/null 2>&1; then
        nft delete table ip "${saved_chain}" 2>/dev/null || true
        log_info "firewall" "Removed nftables table ${saved_chain}"
    fi
}

# Check if iptables hotspot chain exists.
firewall_ipt_exists() {
    iptables -t nat -L "${HOTSPOT_IPTABLES_CHAIN}" -n >/dev/null 2>&1
}

# Apply iptables rules.
firewall_ipt_apply() {
    local chain="${HOTSPOT_IPTABLES_CHAIN}"
    local uplink="${HOTSPOT_FW_UPLINK_IFACE}"
    local ap_iface="${HOTSPOT_FW_AP_IFACE}"
    local ap_subnet="${HOTSPOT_FW_AP_SUBNET}"

    if firewall_ipt_exists; then
        log_debug "firewall" "iptables chain ${chain} already exists"
        return 0
    fi

    # Create custom chain for hotspot NAT
    iptables -t nat -N "${chain}" 2>/dev/null || true

    # Check if MASQUERADE rule already exists
    if ! iptables -t nat -C "${chain}" -o "${uplink}" -s "${ap_subnet}" -j MASQUERADE 2>/dev/null; then
        iptables -t nat -A "${chain}" -o "${uplink}" -s "${ap_subnet}" -j MASQUERADE -m comment --comment "hotspot_masquerade" || true
    fi

    # Hook into POSTROUTING if not already
    if ! iptables -t nat -C POSTROUTING -j "${chain}" 2>/dev/null; then
        iptables -t nat -A POSTROUTING -j "${chain}" -m comment --comment "hotspot_jump" || true
    fi

    # Forwarding rules
    if ! iptables -C FORWARD -i "${ap_iface}" -o "${uplink}" -j ACCEPT 2>/dev/null; then
        iptables -A FORWARD -i "${ap_iface}" -o "${uplink}" -j ACCEPT -m comment --comment "hotspot_forward_up" || true
    fi

    if ! iptables -C FORWARD -i "${uplink}" -o "${ap_iface}" -m state --state ESTABLISHED,RELATED -j ACCEPT 2>/dev/null; then
        iptables -A FORWARD -i "${uplink}" -o "${ap_iface}" -m state --state ESTABLISHED,RELATED -j ACCEPT -m comment --comment "hotspot_forward_down" || true
    fi

    # Verify the core MASQUERADE rule is present; if not, the apply failed.
    if ! iptables -t nat -C "${chain}" -o "${uplink}" -s "${ap_subnet}" -j MASQUERADE 2>/dev/null; then
        log_error "firewall" "Failed to install iptables MASQUERADE rule"
        return 1
    fi

    state_set "FW_BACKEND" "iptables"
    state_set "FW_IPT_CHAIN" "${chain}"
    log_info "firewall" "Applied iptables rules (chain: ${chain})"
    return 0
}

# Remove iptables hotspot rules.
firewall_ipt_remove() {
    local chain="${HOTSPOT_IPTABLES_CHAIN}"
    local saved_chain=""
    local ap_iface=""
    local uplink=""

    saved_chain="$(state_get "FW_IPT_CHAIN" "${chain}")"
    ap_iface="$(state_get "AP_IFACE" "")"
    uplink="$(state_get "UPLINK_IFACE" "")"

    # Remove jump rule from POSTROUTING
    iptables -t nat -D POSTROUTING -j "${saved_chain}" 2>/dev/null || true

    # Flush and delete custom chain
    iptables -t nat -F "${saved_chain}" 2>/dev/null || true
    iptables -t nat -X "${saved_chain}" 2>/dev/null || true

    # Remove forward rules by comment
    if [[ -n "${ap_iface}" ]] && [[ -n "${uplink}" ]]; then
        iptables -D FORWARD -i "${ap_iface}" -o "${uplink}" -j ACCEPT 2>/dev/null || true
        iptables -D FORWARD -i "${uplink}" -o "${ap_iface}" -m state --state ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || true
    fi

    log_info "firewall" "Removed iptables chain ${saved_chain}"
}

# Apply firewall rules for hotspot.
firewall_apply() {
    HOTSPOT_FW_AP_IFACE="${HOTSPOT_AP_IFACE}"
    HOTSPOT_FW_UPLINK_IFACE="${HOTSPOT_UPLINK_IFACE}"

    firewall_detect_backend
    firewall_compute_subnet

    if [[ "${HOTSPOT_DRY_RUN}" -eq 1 ]]; then
        log_info "firewall" "[dry-run] Would apply ${HOTSPOT_FW_BACKEND} rules: ${HOTSPOT_FW_AP_SUBNET} -> ${HOTSPOT_FW_UPLINK_IFACE}"
        return 0
    fi

    case "${HOTSPOT_FW_BACKEND}" in
        nftables)
            if ! firewall_nft_apply; then
                hotspot_die "${HOTSPOT_EXIT_FIREWALL_FAIL}" \
                    "Failed to apply nftables rules." \
                    "nft command failed." \
                    "Check nftables service: systemctl status nftables"
            fi
            ;;
        iptables)
            if ! firewall_ipt_apply; then
                hotspot_die "${HOTSPOT_EXIT_FIREWALL_FAIL}" \
                    "Failed to apply iptables rules." \
                    "iptables command failed." \
                    "Check iptables is installed and you have CAP_NET_ADMIN."
            fi
            ;;
        *)
            log_warn "firewall" "No firewall backend available; clients may not have internet access"
            ;;
    esac
}

# Remove all hotspot firewall rules.
firewall_remove() {
    local backend=""

    backend="$(state_get "FW_BACKEND" "")"

    case "${backend}" in
        nftables)
            firewall_nft_remove
            ;;
        iptables)
            firewall_ipt_remove
            ;;
        *)
            firewall_nft_remove
            firewall_ipt_remove
            ;;
    esac
}

# Print firewall status.
firewall_status() {
    local backend="${HOTSPOT_FW_BACKEND:-$(state_get "FW_BACKEND" "none")}"

    print_kv "Firewall backend" "${backend}"
    if [[ "${backend}" == "nftables" ]]; then
        if firewall_nft_exists; then
            print_kv "nftables table" "${HOTSPOT_NFTABLES_CHAIN} (active)"
        else
            print_kv "nftables table" "not active"
        fi
    elif [[ "${backend}" == "iptables" ]]; then
        if firewall_ipt_exists; then
            print_kv "iptables chain" "${HOTSPOT_IPTABLES_CHAIN} (active)"
        else
            print_kv "iptables chain" "not active"
        fi
    fi
}
