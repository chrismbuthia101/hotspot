#!/usr/bin/env bash
# uninstall.sh - Remove a previously installed hotspot utility.
# Stops any running instance, then removes only the files installed by
# install.sh. Never touches /etc/hostapd.conf, NetworkManager profiles, or
# user firewall rules.

set -Eeuo pipefail

INSTALL_PREFIX="${INSTALL_PREFIX:-/usr/local}"
LIB_DIR="${INSTALL_PREFIX}/lib/hotspot"
BIN_FILE="${INSTALL_PREFIX}/bin/hotspot"
# Secondary symlink created in /usr/bin for sudo secure_path reachability.
BIN_FILE_USR="/usr/bin/hotspot"

log() { printf '%b[uninstall]%b %s\n' "${COLOR_CYAN:-}" "${COLOR_RESET:-}" "$1"; }
err() { printf '%b[uninstall]%b %s\n' "${COLOR_RED:-}" "${COLOR_RESET:-}" "$1" >&2; }

main() {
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

    log "Uninstall complete."
    log "System files (/etc/hostapd.conf, NetworkManager profiles, firewall rules) were left untouched."
}

main "$@"
