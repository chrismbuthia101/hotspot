#!/usr/bin/env bash
# install.sh - Install the hotspot utility system-wide.
# Detects the package manager, installs runtime dependencies, copies the
# library/config/template tree to /usr/local/lib/hotspot, installs the
# executable to /usr/local/bin/hotspot, and verifies it runs.

set -Eeuo pipefail

# shellcheck disable=SC2154

INSTALL_PREFIX="${INSTALL_PREFIX:-/usr/local}"
LIB_DIR="${INSTALL_PREFIX}/lib/hotspot"
BIN_DIR="${INSTALL_PREFIX}/bin"
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Package lists per package manager.
readonly APT_DEPS=(hostapd dnsmasq iw iproute2 nftables network-manager wireless-tools rfkill)
readonly DNF_DEPS=(hostapd dnsmasq iw iproute2 nftables NetworkManager wireless-tools rfkill)
readonly PACMAN_DEPS=(hostapd dnsmasq iw iproute2 nftables networkmanager wireless_tools rfkill)
readonly ZYPPER_DEPS=(hostapd dnsmasq iw iproute2 nftables NetworkManager wireless-tools rfkill)

log() { printf '%b[install]%b %s\n' "${COLOR_CYAN:-}" "${COLOR_RESET:-}" "$1"; }
err() { printf '%b[install]%b %s\n' "${COLOR_RED:-}" "${COLOR_RESET:-}" "$1" >&2; }

detect_pm() {
    if command -v apt-get >/dev/null 2>&1; then echo apt
    elif command -v dnf >/dev/null 2>&1; then echo dnf
    elif command -v pacman >/dev/null 2>&1; then echo pacman
    elif command -v zypper >/dev/null 2>&1; then echo zypper
    else echo unknown
    fi
}

install_deps() {
    local pm="$1"
    case "${pm}" in
        apt)
            log "Installing dependencies via apt: ${APT_DEPS[*]}"
            apt-get update
            # shellcheck disable=SC2086
            DEBIAN_FRONTEND=noninteractive apt-get install -y ${APT_DEPS[*]} shellcheck || \
                DEBIAN_FRONTEND=noninteractive apt-get install -y ${APT_DEPS[*]}
            ;;
        dnf)
            log "Installing dependencies via dnf: ${DNF_DEPS[*]}"
            # shellcheck disable=SC2086
            dnf install -y ${DNF_DEPS[*]} shellcheck || true
            ;;
        pacman)
            log "Installing dependencies via pacman: ${PACMAN_DEPS[*]}"
            # shellcheck disable=SC2086
            pacman -S --needed --noconfirm ${PACMAN_DEPS[*]} shellcheck || true
            ;;
        zypper)
            log "Installing dependencies via zypper: ${ZYPPER_DEPS[*]}"
            # shellcheck disable=SC2086
            zypper install -y ${ZYPPER_DEPS[*]} shellcheck || true
            ;;
        *)
            err "Unknown package manager; please install hostapd, dnsmasq, iw, iproute2, nftables/iptables, network-manager, wireless-tools, rfkill manually."
            ;;
    esac
}

copy_tree() {
    log "Installing library and assets to ${LIB_DIR}"
    mkdir -p "${LIB_DIR}"
    # Code/asset dirs are always refreshed.
    rm -rf "${LIB_DIR:?}/lib" "${LIB_DIR:?}/templates"
    cp -r "${SRC_DIR}/lib" "${LIB_DIR}/lib"
    cp -r "${SRC_DIR}/templates" "${LIB_DIR}/templates"

    # Preserve any existing user config across reinstalls. Only install the
    # default config when none is present, and always keep a fresh reference
    # copy as defaults.conf.example.
    mkdir -p "${LIB_DIR}/configs"
    if [[ ! -f "${LIB_DIR}/configs/defaults.conf" ]]; then
        cp "${SRC_DIR}/configs/defaults.conf" "${LIB_DIR}/configs/defaults.conf"
        log "Installed default config to ${LIB_DIR}/configs/defaults.conf"
    else
        log "Preserving existing config at ${LIB_DIR}/configs/defaults.conf"
    fi
    cp "${SRC_DIR}/configs/defaults.conf" "${LIB_DIR}/configs/defaults.conf.example"

    mkdir -p "${LIB_DIR}/runtime" "${LIB_DIR}/logs"
    chmod 755 "${LIB_DIR}/lib"/*.sh
}

install_bin() {
    log "Installing executable to ${LIB_DIR}/hotspot and symlinking ${BIN_DIR}/hotspot"
    mkdir -p "${LIB_DIR}" "${BIN_DIR}"
    cp "${SRC_DIR}/hotspot" "${LIB_DIR}/hotspot"
    chmod 755 "${LIB_DIR}/hotspot"
    ln -sf "${LIB_DIR}/hotspot" "${BIN_DIR}/hotspot"

    # Some distros' sudo secure_path omits /usr/local/bin, so `sudo hotspot`
    # fails with "command not found". Also symlink into /usr/bin, which is
    # universally present on sudo's secure_path, so the command is reachable
    # under privilege escalation regardless of sudo configuration.
    if [[ "${BIN_DIR}" != "/usr/bin" ]] && [[ -d /usr/bin ]]; then
        ln -sf "${LIB_DIR}/hotspot" /usr/bin/hotspot
    fi
}

verify() {
    log "Verifying installation: hotspot diagnose --dry-run"
    if PATH="${BIN_DIR}:${PATH}" hotspot diagnose --dry-run >/dev/null 2>&1; then
        log "Verification succeeded."
    else
        err "Verification failed (non-fatal). Run 'hotspot diagnose' as root for details."
    fi
}

post_install_note() {
    cat <<EOF

${COLOR_BOLD:-}Installation complete.${COLOR_RESET:-}

Next steps:
  1. (Optional) Edit ${LIB_DIR}/configs/defaults.conf to set SSID/password.
  2. Set your regulatory domain so 5 GHz channels are available:
       sudo iw reg set US
  3. Start the hotspot:
       sudo hotspot start
  4. Diagnostics / status:
       sudo hotspot diagnose
       sudo hotspot status

Note: Some Realtek USB Wi-Fi drivers advertise AP mode but fail at runtime.
Use Atheros (ath9k_htc), MediaTek (mt76), or Intel (iwlwifi) adapters for best results.
EOF
}

main() {
    if [[ "${EUID}" -ne 0 ]]; then
        err "install.sh must be run as root (use sudo)."
        exit 1
    fi

    local pm
    pm="$(detect_pm)"
    log "Detected package manager: ${pm}"

    install_deps "${pm}"
    copy_tree
    install_bin
    verify
    post_install_note
}

main "$@"
