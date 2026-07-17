#!/usr/bin/env bash
# uninstall.sh - Remove a previously installed hotspot utility.
# Stops any running instance, then removes only the files installed by
# install.sh. Never touches /etc/hostapd.conf, NetworkManager profiles, or
# user firewall rules -- UNLESS invoked with --purge, which also removes
# runtime state, logs, the hotspot firewall rules, and hotspot-created
# NetworkManager connections.

set -Eeuo pipefail

INSTALL_PREFIX="${INSTALL_PREFIX:-/usr/local}"
LIB_DIR="${INSTALL_PREFIX}/lib/hotspot"
BIN_FILE="${INSTALL_PREFIX}/bin/hotspot"
# Secondary symlink created in /usr/bin for sudo secure_path reachability.
BIN_FILE_USR="/usr/bin/hotspot"

# Dev-tree locations (used when uninstall.sh is run from the repo).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEV_RUNTIME_DIR="${SCRIPT_DIR}/runtime"
DEV_LOGS_DIR="${SCRIPT_DIR}/logs"

# Firewall objects the tool creates (kept in sync with defaults.conf).
HOTSPOT_NFT_TABLE="hotspot"
HOTSPOT_IPT_CHAIN="HOTSPOT"
# Prefix for NetworkManager connections the tool may auto-create.
HOTSPOT_NM_CONN_PREFIX="hotspot"

PURGE=0

log() { printf '%b[uninstall]%b %s\n' "${COLOR_CYAN:-}" "${COLOR_RESET:-}" "$1"; }
err() { printf '%b[uninstall]%b %s\n' "${COLOR_RED:-}" "${COLOR_RESET:-}" "$1" >&2; }

# Remove the firewall rules the hotspot tool installed (nftables table and/or
# iptables chain). Best-effort; missing backends are skipped silently.
purge_firewall() {
    if command -v nft >/dev/null 2>&1; then
        if nft list table ip "${HOTSPOT_NFT_TABLE}" >/dev/null 2>&1; then
            log "Purging nftables table ${HOTSPOT_NFT_TABLE}"
            nft delete table ip "${HOTSPOT_NFT_TABLE}" 2>/dev/null || \
                err "Could not delete nftables table ${HOTSPOT_NFT_TABLE} (remove manually)."
        fi
    fi

    if command -v iptables >/dev/null 2>&1; then
        if iptables -t nat -L "${HOTSPOT_IPT_CHAIN}" -n >/dev/null 2>&1; then
            log "Purging iptables chain ${HOTSPOT_IPT_CHAIN}"
            iptables -t nat -D POSTROUTING -j "${HOTSPOT_IPT_CHAIN}" 2>/dev/null || true
            iptables -t nat -F "${HOTSPOT_IPT_CHAIN}" 2>/dev/null || true
            iptables -t nat -X "${HOTSPOT_IPT_CHAIN}" 2>/dev/null || true
        fi
    fi
}

# Remove NetworkManager connections the hotspot tool created (name prefixed
# with "hotspot"). We only delete connections we created, never arbitrary
# user profiles. Best-effort.
purge_nm_connections() {
    if ! command -v nmcli >/dev/null 2>&1; then
        return 0
    fi
    local conn=""
    while IFS= read -r conn; do
        [[ -z "${conn}" ]] && continue
        log "Purging NetworkManager connection ${conn}"
        nmcli connection delete "${conn}" 2>/dev/null || \
            err "Could not delete NM connection ${conn} (remove manually)."
    done < <(nmcli -t -f NAME connection show 2>/dev/null | grep -E "^${HOTSPOT_NM_CONN_PREFIX}")
}

main() {
    # Parse flags before the root check so --help works unprivileged.
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --purge)
                PURGE=1
                shift
                ;;
            -h|--help)
                cat <<EOF
Usage: sudo ./uninstall.sh [--purge]

  (no flag)   Remove installed hotspot files only. Leaves runtime state,
              logs, firewall rules, and NetworkManager profiles in place.

  --purge     Also remove runtime state, logs, the hotspot firewall rules
              (nftables table / iptables chain), and any hotspot-created
              NetworkManager connections. Use to fully clean the system.
EOF
                exit 0
                ;;
            *)
                err "Unknown option: $1"
                exit 1
                ;;
        esac
    done

    if [[ "${EUID}" -ne 0 ]]; then
        err "uninstall.sh must be run as root (use sudo)."
        exit 1
    fi

    # Stop a running instance if the installed binary is present and works.
    if [[ -x "${BIN_FILE}" ]]; then
        log "Stopping any running hotspot instance"
        "${BIN_FILE}" stop >/dev/null 2>&1 || true
    fi

    if [[ -f "${BIN_FILE}" ]]; then
        log "Removing ${BIN_FILE}"
        rm -f "${BIN_FILE}"
    fi

    if [[ -L "${BIN_FILE_USR}" ]]; then
        log "Removing ${BIN_FILE_USR}"
        rm -f "${BIN_FILE_USR}"
    fi

    if [[ -d "${LIB_DIR}" ]]; then
        log "Removing ${LIB_DIR}"
        rm -rf "${LIB_DIR:?}"
    fi

    if [[ "${PURGE}" -eq 1 ]]; then
        log "Purge requested: removing runtime state, logs, firewall rules, and hotspot NM connections"

        purge_firewall
        purge_nm_connections

        # Dev-tree runtime/logs (not under LIB_DIR when run from the repo).
        if [[ -d "${DEV_RUNTIME_DIR}" ]]; then
            log "Removing ${DEV_RUNTIME_DIR}"
            rm -rf "${DEV_RUNTIME_DIR:?}"
        fi
        if [[ -d "${DEV_LOGS_DIR}" ]]; then
            log "Removing ${DEV_LOGS_DIR}"
            rm -rf "${DEV_LOGS_DIR:?}"
        fi
    fi

    log "Uninstall complete."
    if [[ "${PURGE}" -eq 1 ]]; then
        log "Purge complete: firewall rules and hotspot-created state were removed."
    else
        log "System files (/etc/hostapd.conf, NetworkManager profiles, firewall rules) were left untouched."
        log "Re-run with --purge to also remove runtime state, logs, and firewall rules."
    fi
}

main "$@"
