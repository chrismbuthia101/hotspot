#!/usr/bin/env bash
# interfaces.sh - Wireless capability parsing, AP verification, and role selection.
# Parses iw list, handles driver quirks, and selects uplink/AP interfaces.

# Selected roles
HOTSPOT_UPLINK_IFACE=""
HOTSPOT_AP_IFACE=""
HOTSPOT_AP_PHY=""
HOTSPOT_AP_IS_VIRTUAL=0
HOTSPOT_SCENARIO=""
HOTSPOT_SCENARIO_DESC=""

# Capability flags for selected AP
HOTSPOT_AP_SUPPORTS_HT=0
HOTSPOT_AP_SUPPORTS_VHT=0
HOTSPOT_AP_SUPPORTS_HE=0
HOTSPOT_AP_SUPPORTS_WPA3=0
HOTSPOT_AP_HW_MODE=""
HOTSPOT_AP_CHANNEL=""
HOTSPOT_AP_FREQ=""
HOTSPOT_AP_HT_CAPAB=""
HOTSPOT_AP_VHT_CAPAB=""
HOTSPOT_AP_HE_ENABLED=0

# Driver quirk table: drivers that advertise AP but often fail
readonly HOTSPOT_REALTEK_DRIVERS=(
    rtw88_8822ce rtw88_8822be rtw88_8723de rtw88_8821ce rtw88_8822cu
    rtw88_8723du rtw88_8821cu rtw88_8822bu rtw88_8821au
    rtl88xxau rtl8812au rtl8821cu rtl8814au rtl8822bu rtl8821au
    rtl8xxxu r8188eu r8723bu
)

readonly HOTSPOT_INTEL_DRIVERS=(
    iwlwifi
)

readonly HOTSPOT_MEDIATEK_DRIVERS=(
    mt76x0u mt76x2u mt7603e mt7615e mt7915e mt7921e mt7925e
    mt76x0e mt76x2e mt7603u
)

readonly HOTSPOT_ATHEROS_DRIVERS=(
    ath9k ath9k_htc ath10k_pci ath10k_sdio ath11k
)

# Check if driver is in a given list.
driver_in_list() {
    local driver="$1"
    shift
    local d=""
    for d in "$@"; do
        if [[ "${driver}" == "${d}" ]] || [[ "${driver}" == *"${d}"* ]]; then
            return 0
        fi
    done
    return 1
}

# Get driver family name.
get_driver_family() {
    local driver="$1"
    if driver_in_list "${driver}" "${HOTSPOT_REALTEK_DRIVERS[@]}"; then
        printf 'realtek'
    elif driver_in_list "${driver}" "${HOTSPOT_INTEL_DRIVERS[@]}"; then
        printf 'intel'
    elif driver_in_list "${driver}" "${HOTSPOT_MEDIATEK_DRIVERS[@]}"; then
        printf 'mediatek'
    elif driver_in_list "${driver}" "${HOTSPOT_ATHEROS_DRIVERS[@]}"; then
        printf 'atheros'
    else
        printf 'generic'
    fi
}

# Get iw phy info output for a phy index.
get_phy_info() {
    local phy="$1"
    iw phy "phy${phy}" info 2>/dev/null || iw phy "${phy}" info 2>/dev/null
}

# Check if phy supports AP mode from iw output.
phy_supports_ap_mode() {
    local phy="$1"
    local phy_info=""

    phy_info="$(get_phy_info "${phy}")"
    if echo "${phy_info}" | grep -A 20 "Supported interface modes" | grep -q "AP"; then
        return 0
    fi
    return 1
}

# Check if phy supports concurrent STA+AP from valid interface combinations.
phy_supports_concurrent_sta_ap() {
    local phy="$1"
    local phy_info=""
    local in_combos=0
    local line=""

    phy_info="$(get_phy_info "${phy}")"

    while IFS= read -r line; do
        if [[ "${line}" == *"valid interface combinations"* ]]; then
            in_combos=1
            continue
        fi
        if [[ "${in_combos}" -eq 1 ]]; then
            if [[ "${line}" =~ ^[[:space:]]*\*[[:space:]] ]]; then
                if echo "${line}" | grep -q "managed" && echo "${line}" | grep -q "AP"; then
                    return 0
                fi
            fi
            if [[ -z "${line// }" ]]; then
                break
            fi
        fi
    done <<< "${phy_info}"

    return 1
}

# Check whether a phy is self-managed (driver derives its own regulatory
# state from firmware + the associated AP's country element, and ignores
# `iw reg set`/global regulatory hints). `iw reg get` prints a per-phy block
# headed e.g. `phy#0 (self-managed)` for such radios. Common on Intel
# iwlwifi, many MediaTek mt76 (mt7921/mt7925), and Qualcomm ath10k/ath11k.
phy_is_self_managed() {
    local phy="$1"
    iw reg get 2>/dev/null | grep -qE "^phy#${phy}[[:space:]]*\(self-managed\)"
}

# Get maximum interface count for a phy.
phy_max_interfaces() {
    local phy="$1"
    local phy_info=""
    local count=""

    phy_info="$(get_phy_info "${phy}")"
    count="$(echo "${phy_info}" | awk -F: '/max # scan SSIDs:/{print $2}' | tr -d ' ')"
    if [[ -z "${count}" ]]; then
        count="$(echo "${phy_info}" | awk '/valid interface combinations/{found=1} found && /\*/{print; exit}' | grep -o '[0-9]*' | head -1)"
    fi
    printf '%s' "${count:-1}"
}

# Parse supported frequencies and channels from phy info.
phy_get_supported_channels() {
    local phy="$1"
    local band="$2"
    local phy_info=""
    local channels=()

    phy_info="$(get_phy_info "${phy}")"

    if [[ "${band}" == "2.4" ]]; then
        while IFS= read -r line; do
            if [[ "${line}" =~ 2412|2417|2422|2427|2432|2437|2442|2447|2452|2457|2462|2467|2472|2484 ]]; then
                local ch=""
                ch="$(echo "${line}" | grep -oE '\[([0-9]+)\]' | tr -d '[]' | head -1)"
                if [[ -n "${ch}" ]]; then
                    channels+=("${ch}")
                fi
            fi
        done < <(echo "${phy_info}" | grep -E "MHz|GHz")
    elif [[ "${band}" == "5" ]]; then
        while IFS= read -r line; do
            if [[ "${line}" =~ 5[0-9]{3}\. ]] || [[ "${line}" =~ 5\.[0-9]+ ]]; then
                local ch=""
                ch="$(echo "${line}" | grep -oE '\[([0-9]+)\]' | tr -d '[]' | head -1)"
                if [[ -n "${ch}" ]] && [[ "${ch}" -gt 30 ]]; then
                    channels+=("${ch}")
                fi
            fi
        done < <(echo "${phy_info}" | grep -E "MHz|GHz")
    fi

    echo "${channels[@]}"
}

# Detect HT/VHT/HE capabilities from phy info.
phy_detect_capabilities() {
    local phy="$1"
    local phy_info=""

    phy_info="$(get_phy_info "${phy}")"

    HOTSPOT_AP_SUPPORTS_HT=0
    HOTSPOT_AP_SUPPORTS_VHT=0
    HOTSPOT_AP_SUPPORTS_HE=0
    HOTSPOT_AP_SUPPORTS_WPA3=0

    if echo "${phy_info}" | grep -q "HT capabilities"; then
        HOTSPOT_AP_SUPPORTS_HT=1
    fi
    if echo "${phy_info}" | grep -q "VHT capabilities"; then
        HOTSPOT_AP_SUPPORTS_VHT=1
    fi
    if echo "${phy_info}" | grep -q "HE Iftypes"; then
        HOTSPOT_AP_SUPPORTS_HE=1
    fi
    if echo "${phy_info}" | grep -q "SAE"; then
        HOTSPOT_AP_SUPPORTS_WPA3=1
    fi
}

# Select best channel for AP based on capabilities and regulatory domain.
select_ap_channel() {
    local phy="$1"
    local prefer_band="${2:-auto}"
    local channels_5=""
    local channels_24=""
    local ch=""

    channels_24="$(phy_get_supported_channels "${phy}" "2.4")"
    channels_5="$(phy_get_supported_channels "${phy}" "5")"

    if [[ "${prefer_band}" == "5" ]] || \
       { [[ "${prefer_band}" == "auto" ]] && [[ -n "${channels_5}" ]]; }; then
        for ch in ${channels_5}; do
            # Skip DFS channels (52-144) for reliability unless only option
            if [[ "${ch}" -ge 36 ]] && [[ "${ch}" -le 48 ]]; then
                HOTSPOT_AP_CHANNEL="${ch}"
                HOTSPOT_AP_HW_MODE="a"
                HOTSPOT_AP_FREQ="$(( ch * 5 + 5000 ))"
                return 0
            fi
        done
        # Fallback to any 5GHz channel
        for ch in ${channels_5}; do
            HOTSPOT_AP_CHANNEL="${ch}"
            HOTSPOT_AP_HW_MODE="a"
            HOTSPOT_AP_FREQ="$(( ch * 5 + 5000 ))"
            return 0
        done
    fi

    # Default to 2.4 GHz channel 6 (common, non-overlapping center)
    for ch in ${channels_24}; do
        if [[ "${ch}" -eq 6 ]] || [[ "${ch}" -eq 1 ]] || [[ "${ch}" -eq 11 ]]; then
            HOTSPOT_AP_CHANNEL="${ch}"
            HOTSPOT_AP_HW_MODE="g"
            HOTSPOT_AP_FREQ="$(( ch * 5 + 2407 ))"
            return 0
        fi
    done

    # Any 2.4 GHz channel
    for ch in ${channels_24}; do
        HOTSPOT_AP_CHANNEL="${ch}"
        HOTSPOT_AP_HW_MODE="g"
        HOTSPOT_AP_FREQ="$(( ch * 5 + 2407 ))"
        return 0
    done

    # Last resort
    HOTSPOT_AP_CHANNEL="6"
    HOTSPOT_AP_HW_MODE="g"
    HOTSPOT_AP_FREQ="2437"
    return 0
}

# Build HT/VHT capab strings for hostapd.
build_ht_capab() {
    local phy="$1"
    local phy_info=""

    phy_info="$(get_phy_info "${phy}")"
    HOTSPOT_AP_HT_CAPAB=""
    HOTSPOT_AP_VHT_CAPAB=""

    if [[ "${HOTSPOT_AP_SUPPORTS_HT}" -eq 1 ]]; then
        if echo "${phy_info}" | grep -q "RX HT20 SGI"; then
            HOTSPOT_AP_HT_CAPAB="[SHORT-GI-20]"
        fi
        if echo "${phy_info}" | grep -q "RX HT40"; then
            if [[ -n "${HOTSPOT_AP_HT_CAPAB}" ]]; then
                HOTSPOT_AP_HT_CAPAB="${HOTSPOT_AP_HT_CAPAB}[HT40+]"
            else
                HOTSPOT_AP_HT_CAPAB="[HT40+]"
            fi
        fi
    fi

    if [[ "${HOTSPOT_AP_SUPPORTS_VHT}" -eq 1 ]] && [[ "${HOTSPOT_AP_HW_MODE}" == "a" ]]; then
        HOTSPOT_AP_VHT_CAPAB="[VHT160][RXLDPC][SHORT-GI-80][TX-STBC-2BY1][RX-STBC-1][MAX-MPDU-11454][MAX-A-MPDU-LEN-EXP7]"
    fi

    if [[ "${HOTSPOT_AP_SUPPORTS_HE}" -eq 1 ]]; then
        HOTSPOT_AP_HE_ENABLED=1
    fi
}

# Runtime AP mode verification: create virtual AP interface and tear down.
verify_ap_mode_runtime() {
    local phy="$1"
    local test_iface="hotspot_test_ap"
    local driver=""
    local family=""
    local result=0

    driver="$(detect_iface_driver "$(iw dev 2>/dev/null | awk '/Interface/{print $2}' | head -1)" 2>/dev/null || echo unknown)"
    family="$(get_driver_family "${driver}")"

    log_debug "interfaces" "Runtime AP verification on phy${phy} (driver family: ${family})"

    # Fragile USB drivers (Realtek / unknown) are known to either reject AP
    # mode at runtime or get destabilized by the probe itself (the interface
    # can drop off the bus). Trust the static iw capability check for them and
    # skip the destructive probe entirely.
    if [[ "${family}" == "realtek" || "${family}" == "generic" ]]; then
        log_debug "interfaces" "Skipping destructive AP probe on ${family} driver (phy${phy}); relying on static capability check"
        return 0
    fi

    # Only attempt to remove a stale test interface if it actually exists,
    # so we never log a spurious "timed out" warning for a no-op.
    if iw dev 2>/dev/null | grep -q "Interface: ${test_iface}"; then
        hotspot_run_best "iw del ${test_iface}" -- iw dev "${test_iface}" del || true
    fi

    if ! hotspot_run "${HOTSPOT_CMD_TIMEOUT}" "iw add ${test_iface} on phy${phy}" -- \
            iw phy "phy${phy}" interface add "${test_iface}" type __ap; then
        log_debug "interfaces" "Runtime AP probe failed or timed out on phy${phy}"
        result=1
    else
        log_debug "interfaces" "Runtime AP probe succeeded on phy${phy}"
        if iw dev 2>/dev/null | grep -q "Interface: ${test_iface}"; then
            hotspot_run_best "iw del ${test_iface}" -- iw dev "${test_iface}" del || true
        fi
        result=0
    fi

    if [[ "${result}" -ne 0 ]] && [[ "${family}" == "realtek" ]]; then
        log_error "interfaces" "Realtek driver '${driver}' advertises AP support but failed runtime verification."
        log_error "interfaces" "This is a known limitation of many Realtek USB Wi-Fi drivers."
        log_error "interfaces" "Consider using a different adapter with ath9k_htc, mt76, or Atheros chipset."
    fi

    return "${result}"
}

# Check if a wireless interface supports AP mode (static + runtime check).
iface_supports_ap() {
    local iface="$1"
    local phy="${HOTSPOT_IFACE_PHY[${iface}]:-}"
    local skip_runtime="${2:-0}"

    if [[ -z "${phy}" ]]; then
        phy="$(detect_iface_phy "${iface}")"
    fi

    if [[ -z "${phy}" ]]; then
        return 1
    fi

    if ! phy_supports_ap_mode "${phy}"; then
        return 1
    fi

    if [[ "${skip_runtime}" -eq 0 ]]; then
        if ! verify_ap_mode_runtime "${phy}"; then
            return 1
        fi
    fi

    return 0
}

# Score an AP-capable interface by driver family so the most reliable adapter
# is preferred as the access point. Fragile USB drivers (Realtek) score low;
# Atheros/MediaTek/Intel score high. Returns a numeric score on stdout.
iface_ap_score() {
    local iface="$1"
    local driver="${HOTSPOT_IFACE_DRIVER[${iface}]:-}"
    local family=""
    local score=1

    family="$(get_driver_family "${driver}")"
    case "${family}" in
        realtek)  score=$((score - 3)) ;;
        generic)  score=$((score - 1)) ;;
        atheros|mediatek|intel) score=$((score + 2)) ;;
    esac

    # Prefer USB for dedicated AP when uplink is internal
    if [[ "${HOTSPOT_IFACE_BUS[${iface}]}" == "usb" ]]; then
        score=$((score + 1))
    fi
    # Prefer PCI for dedicated AP when uplink is USB
    if [[ "${HOTSPOT_IFACE_BUS[${iface}]}" == "pci" ]]; then
        score=$((score + 1))
    fi

    printf '%s' "${score}"
}

# Find best AP-capable wireless interface excluding a given iface.
find_ap_iface() {
    local exclude_iface="${1:-}"
    local iface=""
    local best_iface=""
    local best_score=-1000
    local score=0

    for iface in "${HOTSPOT_WIRELESS_IFACES[@]}"; do
        if [[ "${iface}" == "${exclude_iface}" ]]; then
            continue
        fi

        if ! iface_supports_ap "${iface}"; then
            log_debug "interfaces" "${iface} does not support AP mode"
            continue
        fi

        # Any AP-capable adapter is acceptable. Prefer the most reliable one
        # (driver-family aware: Atheros/MediaTek/Intel score high, fragile
        # Realtek USB scores low) but never reject a working candidate just
        # because its score is negative.
        score="$(iface_ap_score "${iface}")"

        if (( score > best_score )); then
            best_score="${score}"
            best_iface="${iface}"
        fi
    done

    if [[ -n "${best_iface}" ]]; then
        printf '%s' "${best_iface}"
        return 0
    fi
    return 1
}

# Determine whether concurrent (single-radio) STA+AP would be blocked by a
# NO-IR restriction on the shared channel. In concurrent mode the AP is forced
# onto the STA's current channel; if that channel is NO-IR for AP mode on this
# phy, the concurrent hotspot cannot start. Returns 0 (blocked) only when we
# can positively confirm the restriction, so we never skip a workable Scenario
# 1 on a parse miss.
concurrent_ap_channel_blocked() {
    local phy="$1"
    local uplink_iface="$2"
    local sta_ch="${HOTSPOT_IFACE_CHANNEL[${uplink_iface}]:-}"

    # Only 5GHz channels are at risk here; 2.4GHz (1-14) is reliably permitted.
    [[ -z "${sta_ch}" || "${sta_ch}" == "0" ]] && return 1
    [[ "${sta_ch}" -le 14 ]] && return 1

    if ! channel_ap_allowed "${phy}" "${sta_ch}"; then
        return 0
    fi
    return 1
}

# Determine hotspot scenario and assign uplink/AP roles.
select_hotspot_roles() {
    local uplink_override="${1:-}"
    local ap_override="${2:-}"
    local uplink_type=""
    local uplink_phy=""
    local concurrent=0

    HOTSPOT_UPLINK_IFACE=""
    HOTSPOT_AP_IFACE=""
    HOTSPOT_AP_IS_VIRTUAL=0
    HOTSPOT_SCENARIO=""
    HOTSPOT_SCENARIO_DESC=""

    # Apply overrides
    if [[ -n "${uplink_override}" ]]; then
        if ! iface_exists "${uplink_override}"; then
            hotspot_die "${HOTSPOT_EXIT_NO_INTERFACE}" \
                "Specified uplink interface not found: ${uplink_override}" \
                "" \
                "Use 'hotspot diagnose' to list available interfaces."
        fi
        HOTSPOT_UPLINK_IFACE="${uplink_override}"
    else
        HOTSPOT_UPLINK_IFACE="${HOTSPOT_DEFAULT_ROUTE_IFACE:-}"
    fi

    if [[ -n "${ap_override}" ]]; then
        if ! iface_exists "${ap_override}"; then
            hotspot_die "${HOTSPOT_EXIT_NO_INTERFACE}" \
                "Specified AP interface not found: ${ap_override}" \
                "" \
                "Use 'hotspot diagnose' to list available interfaces."
        fi
        if ! iface_supports_ap "${ap_override}"; then
            hotspot_die "${HOTSPOT_EXIT_NO_INTERFACE}" \
                "Specified interface does not support AP mode: ${ap_override}" \
                "Driver may not support AP mode or runtime verification failed." \
                "Try a different wireless adapter or run 'hotspot diagnose'."
        fi

        HOTSPOT_AP_IFACE="${ap_override}"
        HOTSPOT_AP_PHY="${HOTSPOT_IFACE_PHY[${ap_override}]:-}"

        # Same iface for uplink and AP means a single adapter must run STA and
        # AP concurrently. Verify that is actually possible before proceeding,
        # otherwise hostapd will fail later with a confusing error.
        if [[ "${HOTSPOT_UPLINK_IFACE}" == "${HOTSPOT_AP_IFACE}" ]]; then
            if ! phy_supports_concurrent_sta_ap "${HOTSPOT_AP_PHY}"; then
                hotspot_die "${HOTSPOT_EXIT_NO_CONCURRENT}"                     "A single adapter (${HOTSPOT_AP_IFACE}) cannot act as both uplink and AP."                     "The interface/radio does not support concurrent STA+AP operation."                     "Add a second Wi-Fi adapter, use Ethernet as the uplink, or connect this adapter to a 2.4GHz network and rely on concurrent mode."
            fi
            if concurrent_ap_channel_blocked "${HOTSPOT_AP_PHY}" "${HOTSPOT_AP_IFACE}"; then
                hotspot_die "${HOTSPOT_EXIT_NO_CONCURRENT}"                     "A single adapter (${HOTSPOT_AP_IFACE}) cannot run concurrent STA+AP on its current channel."                     "The radio is self-managed and associated on a 5GHz NO-IR channel; the AP would be forced onto that channel and cannot transmit."                     "Connect this adapter to a 2.4GHz network (channels 1/6/11), add a second Wi-Fi adapter, or use Ethernet as the uplink."
            fi
        fi

        # When both the uplink and the AP are wireless (and distinct) the user
        # is asking for the "two wireless adapters" topology: one interface is
        # the internet input (STA) and the other is the access point.
        local uplink_type="${HOTSPOT_IFACE_TYPE[${HOTSPOT_UPLINK_IFACE}]:-unknown}"
        local ap_family="$(get_driver_family "${HOTSPOT_IFACE_DRIVER[${HOTSPOT_AP_IFACE}]:-}")"
        if [[ "${ap_family}" == "realtek" || "${ap_family}" == "generic" ]]; then
            log_warn "interfaces" "Explicit AP '${HOTSPOT_AP_IFACE}' uses a fragile driver (${ap_family}); it may fail as an access point. For reliability, prefer an Atheros/MediaTek/Intel adapter as --iface, or use Ethernet as the uplink."
        fi
        if [[ "${uplink_type}" == "wireless" ]] && \
           [[ "${HOTSPOT_UPLINK_IFACE}" != "${HOTSPOT_AP_IFACE}" ]] && \
           [[ "${HOTSPOT_IFACE_TYPE[${HOTSPOT_AP_IFACE}]:-}" == "wireless" ]]; then
            HOTSPOT_SCENARIO="5"
            HOTSPOT_SCENARIO_DESC="Internet via Wi-Fi STA (input) -> Wi-Fi AP (two adapters)"
            log_info "interfaces" "Scenario 5: uplink(input)=${HOTSPOT_UPLINK_IFACE} ap=${HOTSPOT_AP_IFACE}"
        else
            HOTSPOT_SCENARIO="manual"
            HOTSPOT_SCENARIO_DESC="Manual interface selection"
        fi
        return 0
    fi

    if [[ -z "${HOTSPOT_UPLINK_IFACE}" ]]; then
        hotspot_die "${HOTSPOT_EXIT_NO_INTERFACE}" \
            "No default route found; cannot determine internet uplink." \
            "The system has no active internet connection." \
            "Connect to a network first, or specify --uplink IFACE."
    fi

    uplink_type="${HOTSPOT_IFACE_TYPE[${HOTSPOT_UPLINK_IFACE}]:-unknown}"

    # Scenario 2: Ethernet uplink -> Wi-Fi AP
    if [[ "${uplink_type}" == "ethernet" ]] || [[ "${uplink_type}" == "bridge" ]]; then
        HOTSPOT_SCENARIO="2"
        HOTSPOT_SCENARIO_DESC="Internet via Ethernet -> Wi-Fi AP"

        if ! HOTSPOT_AP_IFACE="$(find_ap_iface "")"; then
            hotspot_die "${HOTSPOT_EXIT_NO_INTERFACE}" \
                "No wireless interface supports AP mode." \
                "No suitable Wi-Fi adapter found for access point." \
                "Install a Wi-Fi adapter with confirmed AP support."
        fi

        HOTSPOT_AP_PHY="${HOTSPOT_IFACE_PHY[${HOTSPOT_AP_IFACE}]:-}"
        log_info "interfaces" "Scenario 2: uplink=${HOTSPOT_UPLINK_IFACE} ap=${HOTSPOT_AP_IFACE}"
        return 0
    fi

    # Uplink is wireless
    if [[ "${uplink_type}" == "wireless" ]]; then
        uplink_phy="${HOTSPOT_IFACE_PHY[${HOTSPOT_UPLINK_IFACE}]:-}"

        # Scenario 1: Same phy concurrent STA+AP
        if [[ -n "${uplink_phy}" ]] && phy_supports_concurrent_sta_ap "${uplink_phy}"; then
            if verify_ap_mode_runtime "${uplink_phy}"; then
                # A self-managed radio associated on a 5GHz channel will force
                # the concurrent AP onto that same NO-IR channel and fail. If a
                # second, non-associated adapter is available, prefer it (fall
                # through to the dual-adapter search below) instead of picking a
                # Scenario 1 that is guaranteed to fail at hostapd start.
                if concurrent_ap_channel_blocked "${uplink_phy}" "${HOTSPOT_UPLINK_IFACE}"; then
                    log_warn "interfaces" "Concurrent STA+AP on ${HOTSPOT_UPLINK_IFACE} (phy${uplink_phy}) blocked: STA channel ${HOTSPOT_IFACE_CHANNEL[${HOTSPOT_UPLINK_IFACE}]:-?} is NO-IR for AP mode (self-managed radio); looking for a second adapter"
                else
                    HOTSPOT_SCENARIO="1"
                    HOTSPOT_SCENARIO_DESC="Internet via Wi-Fi STA -> Virtual AP (same adapter)"
                    HOTSPOT_AP_IFACE="${HOTSPOT_UPLINK_IFACE}"
                    HOTSPOT_AP_PHY="${uplink_phy}"
                    HOTSPOT_AP_IS_VIRTUAL=1
                    concurrent=1
                    log_info "interfaces" "Scenario 1: concurrent STA+AP on ${HOTSPOT_UPLINK_IFACE} (phy${uplink_phy})"
                    return 0
                fi
            fi
        fi

        # Need second adapter
        local uplink_bus="${HOTSPOT_IFACE_BUS[${HOTSPOT_UPLINK_IFACE}]:-}"
        local ap_candidate=""

        if ! ap_candidate="$(find_ap_iface "${HOTSPOT_UPLINK_IFACE}")"; then
            # Distinguish the two "no concurrent path" causes so the user gets
            # an actionable message rather than a generic one.
            local wireless_count="${#HOTSPOT_WIRELESS_IFACES[@]}"
            if concurrent_ap_channel_blocked "${uplink_phy}" "${HOTSPOT_UPLINK_IFACE}"; then
                if [[ "${wireless_count}" -le 1 ]]; then
                    hotspot_die "${HOTSPOT_EXIT_NO_CONCURRENT}" \
                        "Only one wireless adapter (${HOTSPOT_UPLINK_IFACE}) is present and it cannot run concurrent STA+AP on its current channel." \
                        "The radio is self-managed and associated on 5GHz channel ${HOTSPOT_IFACE_CHANNEL[${HOTSPOT_UPLINK_IFACE}]:-?}, which is NO-IR for AP mode; the AP would be forced onto that channel and cannot transmit. 'iw reg set' cannot override a self-managed phy." \
                        "Options: (1) connect this Wi-Fi to a 2.4GHz network (channels 1/6/11) and use concurrent STA+AP, (2) add a second Wi-Fi adapter dedicated to the AP, or (3) use an Ethernet uplink."
                fi
                hotspot_die "${HOTSPOT_EXIT_NO_CONCURRENT}" \
                    "Concurrent STA+AP is blocked and no usable second wireless adapter is available." \
                    "Uplink '${HOTSPOT_UPLINK_IFACE}' (phy${uplink_phy}) is a self-managed radio associated on 5GHz channel ${HOTSPOT_IFACE_CHANNEL[${HOTSPOT_UPLINK_IFACE}]:-?}, which is NO-IR for AP mode. The AP is forced onto that same channel and cannot transmit; 'iw reg set' cannot override a self-managed phy." \
                    "Connect your uplink Wi-Fi to a 2.4GHz network (channels 1/6/11), or add a second, non-associated Wi-Fi adapter dedicated to the AP (it can use clean 5GHz non-DFS channels 36-48)."
            fi
            if [[ "${wireless_count}" -le 1 ]]; then
                hotspot_die "${HOTSPOT_EXIT_NO_CONCURRENT}" \
                    "Only one wireless adapter (${HOTSPOT_UPLINK_IFACE}) is present and it cannot run STA and AP simultaneously." \
                    "A single adapter must support concurrent STA+AP to share its own radio as the AP, and this one does not (or its driver rejects it)." \
                    "Add a second Wi-Fi adapter, use Ethernet as the uplink, or connect this adapter to a 2.4GHz network and rely on concurrent mode."
            fi
            hotspot_die "${HOTSPOT_EXIT_NO_CONCURRENT}" \
                "Concurrent STA+AP not supported and no second wireless adapter available." \
                "Uplink '${HOTSPOT_UPLINK_IFACE}' (phy${uplink_phy}) cannot run STA and AP simultaneously." \
                "Add a second Wi-Fi adapter, use Ethernet uplink, or use a driver that supports concurrent mode."
        fi

        HOTSPOT_AP_IFACE="${ap_candidate}"
        HOTSPOT_AP_PHY="${HOTSPOT_IFACE_PHY[${HOTSPOT_AP_IFACE}]:-}"

        # Auto-prefer the more reliable adapter as the AP. If the chosen AP
        # candidate is a fragile driver (e.g. Realtek) while the uplink
        # adapter is not, swap roles: the uplink becomes the AP and the
        # candidate becomes the internet input.
        local ap_family="$(get_driver_family "${HOTSPOT_IFACE_DRIVER[${HOTSPOT_AP_IFACE}]:-}")"
        local uplink_family="$(get_driver_family "${HOTSPOT_IFACE_DRIVER[${HOTSPOT_UPLINK_IFACE}]:-}")"
        if [[ "${ap_family}" == "realtek" || "${ap_family}" == "generic" ]] && \
           [[ "${uplink_family}" != "realtek" && "${uplink_family}" != "generic" ]]; then
            log_info "interfaces" "Swapping roles: '${HOTSPOT_AP_IFACE}' (${ap_family}) is fragile as AP; using '${HOTSPOT_UPLINK_IFACE}' (${uplink_family}) as the AP instead"
            local old_uplink="${HOTSPOT_UPLINK_IFACE}"
            HOTSPOT_UPLINK_IFACE="${HOTSPOT_AP_IFACE}"
            HOTSPOT_AP_IFACE="${old_uplink}"
            HOTSPOT_AP_PHY="${HOTSPOT_IFACE_PHY[${HOTSPOT_AP_IFACE}]:-}"
            uplink_bus="${HOTSPOT_IFACE_BUS[${HOTSPOT_UPLINK_IFACE}]:-}"
        fi

        if [[ "${uplink_bus}" == "usb" ]]; then
            HOTSPOT_SCENARIO="3"
            HOTSPOT_SCENARIO_DESC="Internet via USB Wi-Fi STA -> Internal Wi-Fi AP"
        elif [[ "${HOTSPOT_IFACE_BUS[${HOTSPOT_AP_IFACE}]:-}" == "usb" ]]; then
            HOTSPOT_SCENARIO="4"
            HOTSPOT_SCENARIO_DESC="Internet via Internal Wi-Fi STA -> USB Wi-Fi AP"
        else
            HOTSPOT_SCENARIO="dual"
            HOTSPOT_SCENARIO_DESC="Internet via Wi-Fi STA -> Second Wi-Fi AP"
        fi

        log_info "interfaces" "Scenario ${HOTSPOT_SCENARIO}: uplink=${HOTSPOT_UPLINK_IFACE} ap=${HOTSPOT_AP_IFACE}"
        return 0
    fi

    hotspot_die "${HOTSPOT_EXIT_NO_INTERFACE}" \
        "Cannot determine hotspot topology for uplink type: ${uplink_type}" \
        "Uplink interface '${HOTSPOT_UPLINK_IFACE}' is not ethernet or wireless." \
        "Specify --uplink and --iface manually."
}

# Create virtual AP interface for concurrent mode.
create_virtual_ap_iface() {
    local phy="$1"
    local base_iface="$2"
    local virtual_iface=""

    virtual_iface="${base_iface}-ap0"

    # Remove if already exists, then give the driver a moment to fully tear
    # the old interface down before recreating (iwlwifi can otherwise return
    # EBUSY on the subsequent bring-up).
    iw dev "${virtual_iface}" del 2>/dev/null || true
    sleep 1

    if ! iw phy "phy${phy}" interface add "${virtual_iface}" type __ap 2>/dev/null; then
        hotspot_die "${HOTSPOT_EXIT_NO_INTERFACE}" \
            "Failed to create virtual AP interface on phy${phy}" \
            "Driver rejected virtual interface creation." \
            "Try a different adapter or use dual-adapter mode."
    fi

    HOTSPOT_AP_IFACE="${virtual_iface}"
    state_set "AP_VIRTUAL" "1"
    state_set "AP_VIRTUAL_IFACE" "${virtual_iface}"
    log_info "interfaces" "Created virtual AP interface: ${virtual_iface}"
}

# Remove virtual AP interface.
remove_virtual_ap_iface() {
    local virtual_iface=""

    virtual_iface="$(state_get "AP_VIRTUAL_IFACE" "")"
    if [[ -n "${virtual_iface}" ]]; then
        iw dev "${virtual_iface}" del 2>/dev/null || true
        log_info "interfaces" "Removed virtual AP interface: ${virtual_iface}"
    fi
}

# Configure AP capabilities after role selection.
# Check whether a given channel is permitted for AP (master) mode on a
# specific phy, i.e. not flagged NO-IR / disabled by that phy's active
# regulatory state. Returns 0 if allowed, 1 if restricted. If the channel
# line can't be found (genuine parse miss), we do NOT block startup on that
# uncertainty.
#
# Notes:
#   * The lookup is scoped to the AP's own phy via `iw phy phyN info` rather
#     than the global `iw list`, which merges every radio and gives wrong
#     answers on multi-adapter setups (and matters for self-managed phys).
#   * Modern `iw` (>=5.x) prints fractional frequencies, e.g.
#     "* 5240.0 MHz [48] (22.0 dBm) (no IR)". The channel is matched by its
#     bracket token "[48]" so both "5240" and "5240.0" formats are handled;
#     the previous "[0-9]+ MHz" regex silently failed on the fractional form
#     and let NO-IR channels through into hostapd.
channel_ap_allowed() {
    local phy="$1"
    local channel="$2"
    local line=""

    line="$(get_phy_info "${phy}" | grep -E "^[[:space:]]*\*[[:space:]]+[0-9.]+ MHz \[${channel}\]([[:space:]]|\$)" | head -1)"
    [[ -z "${line}" ]] && return 0
    if echo "${line}" | grep -qiE "no[ -]?IR|disabled"; then
        return 1
    fi
    return 0
}

configure_ap_capabilities() {
    local phy="${HOTSPOT_AP_PHY}"

    if [[ -z "${phy}" ]]; then
        phy="$(detect_iface_phy "${HOTSPOT_AP_IFACE}")"
        HOTSPOT_AP_PHY="${phy}"
    fi

    # Apply the configured regulatory domain BEFORE probing/selecting a
    # channel or checking AP-mode permission below. Previously this only
    # happened inside hostapd_generate_config(), which runs after this
    # function. That meant channel_ap_allowed() was evaluated against
    # whatever regulatory domain the kernel happened to have at boot --
    # typically the generic "00" world domain, which marks nearly all 5GHz
    # channels NO-IR for AP/master mode. As a result, 5GHz hotspots were
    # rejected even when the configured country fully permits AP mode on
    # that channel. Setting it here, first, fixes that.
    if [[ "${HOTSPOT_COUNTRY}" != "${HOTSPOT_REG_DOMAIN}" ]]; then
        log_info "interfaces" "Setting regulatory domain: ${HOTSPOT_COUNTRY}"
        if iw reg set "${HOTSPOT_COUNTRY}" 2>/dev/null; then
            # Give the kernel a moment to update its channel list before
            # we query it again.
            sleep 0.2
            detect_reg_domain
        else
            log_warn "interfaces" "Could not set regulatory domain to ${HOTSPOT_COUNTRY}"
        fi
    fi

    phy_detect_capabilities "${phy}"
    select_ap_channel "${phy}" "auto"

    # Concurrent STA+AP: the AP shares the uplink's PHY, and most drivers
    # (notably Intel iwlwifi) require the AP to operate on the SAME channel as
    # the existing STA. Lock the AP to the uplink's current channel so hostapd
    # doesn't fail or leave clients unable to associate.
    if [[ "${HOTSPOT_AP_IS_VIRTUAL}" -eq 1 ]] && [[ -n "${HOTSPOT_UPLINK_IFACE}" ]]; then
        local sta_ch="${HOTSPOT_IFACE_CHANNEL[${HOTSPOT_UPLINK_IFACE}]:-}"
        if [[ -n "${sta_ch}" ]] && [[ "${sta_ch}" != "0" ]]; then
            HOTSPOT_AP_CHANNEL="${sta_ch}"
            if [[ "${sta_ch}" -le 14 ]]; then
                HOTSPOT_AP_HW_MODE="g"
                HOTSPOT_AP_FREQ="$(( sta_ch * 5 + 2407 ))"
            else
                HOTSPOT_AP_HW_MODE="a"
                HOTSPOT_AP_FREQ="$(( sta_ch * 5 + 5000 ))"
            fi
            log_info "interfaces" "Concurrent mode: locked AP to STA channel ${sta_ch} (shared PHY)"
        fi
    fi

    # The AP channel must be permitted for AP mode. In concurrent STA+AP the
    # AP shares the STA's channel, so if that channel is NO-IR (typically
    # forced by the upstream Wi-Fi AP's regulatory domain on the shared radio)
    # the hotspot cannot start on it.
    if ! channel_ap_allowed "${phy}" "${HOTSPOT_AP_CHANNEL}"; then
        if [[ "${HOTSPOT_AP_IS_VIRTUAL}" -eq 1 ]] && phy_is_self_managed "${phy}"; then
            # Self-managed phy (Intel iwlwifi / MediaTek mt76 / Qualcomm ath1xk):
            # the driver ignores `iw reg set` and derives its own permitted
            # channels from firmware + the associated AP's country element. On a
            # 5GHz STA channel these radios mark the shared channel NO-IR (at
            # best IR-CONCURRENT, which firmware does not honour for the AP
            # netdev role), so there is no reg-set or channel-picking trick that
            # can start a concurrent AP here. This is a driver/hardware limit,
            # not a config problem.
            hotspot_die "${HOTSPOT_EXIT_NO_CONCURRENT}" \
                "Concurrent AP not permitted on channel ${HOTSPOT_AP_CHANNEL} (${HOTSPOT_AP_FREQ} MHz): the radio (phy${phy}) is self-managed and marks this 5GHz channel NO-IR for AP mode." \
                "In single-radio STA+AP the AP is forced onto the uplink's channel (${HOTSPOT_AP_CHANNEL}). This self-managed driver won't grant AP-role radiation there (IR-CONCURRENT is not honoured for a full AP), and 'iw reg set' cannot override it." \
                "Fix by either: (1) connecting your uplink Wi-Fi to a 2.4GHz network (channels 1/6/11 are reliably AP-permitted), or (2) adding a second, non-associated Wi-Fi adapter dedicated to the AP (it can use clean 5GHz non-DFS channels 36-48)."
        else
            hotspot_die "${HOTSPOT_EXIT_NO_INTERFACE}" \
                "Selected AP channel ${HOTSPOT_AP_CHANNEL} (${HOTSPOT_AP_FREQ} MHz) is not permitted for AP mode (NO-IR / disabled) in the current regulatory domain." \
                "The connected Wi-Fi uplink forces this restriction on the shared radio, and concurrent STA+AP requires the AP to use the same channel." \
                "Connect your Wi-Fi to a 2.4 GHz network (channels 1/6/11 are always allowed for AP), or to a 5 GHz network whose regulatory domain permits AP on that channel, then run 'sudo hotspot start' again. You can try: sudo iw reg set ${HOTSPOT_COUNTRY}"
        fi
    fi

    build_ht_capab "${phy}"

    log_info "interfaces" "AP config: hw_mode=${HOTSPOT_AP_HW_MODE} channel=${HOTSPOT_AP_CHANNEL} HT=${HOTSPOT_AP_SUPPORTS_HT} VHT=${HOTSPOT_AP_SUPPORTS_VHT} HE=${HOTSPOT_AP_SUPPORTS_HE}"
}

# Print interface capabilities for diagnostics.
interfaces_capabilities_summary() {
    local iface=""
    local phy=""

    print_header "Wireless Capabilities"

    for iface in "${HOTSPOT_WIRELESS_IFACES[@]}"; do
        phy="${HOTSPOT_IFACE_PHY[${iface}]:-}"
        printf '%b%s%b (phy%s)\n' "${COLOR_BOLD}" "${iface}" "${COLOR_RESET}" "${phy}"
        print_kv "  Driver" "${HOTSPOT_IFACE_DRIVER[${iface}]:-unknown} ($(get_driver_family "${HOTSPOT_IFACE_DRIVER[${iface}]:-}"))"
        print_kv "  Bus" "${HOTSPOT_IFACE_BUS[${iface}]:-unknown}"

        if [[ -n "${phy}" ]]; then
            if phy_supports_ap_mode "${phy}"; then
                print_kv "  AP mode" "supported (iw)"
            else
                print_kv "  AP mode" "not supported"
            fi
            if phy_supports_concurrent_sta_ap "${phy}"; then
                print_kv "  Concurrent STA+AP" "supported"
            else
                print_kv "  Concurrent STA+AP" "not supported"
            fi
            phy_detect_capabilities "${phy}"
            print_kv "  HT" "$([[ ${HOTSPOT_AP_SUPPORTS_HT} -eq 1 ]] && echo yes || echo no)"
            print_kv "  VHT" "$([[ ${HOTSPOT_AP_SUPPORTS_VHT} -eq 1 ]] && echo yes || echo no)"
            print_kv "  HE (Wi-Fi 6)" "$([[ ${HOTSPOT_AP_SUPPORTS_HE} -eq 1 ]] && echo yes || echo no)"
            print_kv "  WPA3 (SAE)" "$([[ ${HOTSPOT_AP_SUPPORTS_WPA3} -eq 1 ]] && echo yes || echo no)"
        fi
        printf '\n'
    done

    if [[ -n "${HOTSPOT_SCENARIO}" ]]; then
        print_header "Selected Topology"
        print_kv "Scenario" "${HOTSPOT_SCENARIO}: ${HOTSPOT_SCENARIO_DESC}"
        local _uplink_role="uplink"
        if [[ "${HOTSPOT_IFACE_TYPE[${HOTSPOT_UPLINK_IFACE}]:-}" == "wireless" ]]; then
            _uplink_role="input (Wi-Fi STA)"
        fi
        print_kv "Uplink" "${HOTSPOT_UPLINK_IFACE} (${_uplink_role})"
        print_kv "AP interface" "${HOTSPOT_AP_IFACE}"
        print_kv "AP PHY" "phy${HOTSPOT_AP_PHY}"
        print_kv "Virtual AP" "$([[ ${HOTSPOT_AP_IS_VIRTUAL} -eq 1 ]] && echo yes || echo no)"
        print_kv "HW mode" "${HOTSPOT_AP_HW_MODE}"
        print_kv "Channel" "${HOTSPOT_AP_CHANNEL}"
    fi
}

# Get driver-specific recommendation message.
get_driver_recommendation() {
    local driver="$1"
    local family=""

    family="$(get_driver_family "${driver}")"
    case "${family}" in
        realtek)
            printf 'Realtek drivers often fail AP mode at runtime. Use Atheros AR9271 (ath9k_htc) or MediaTek MT7612U (mt76) USB adapters.'
            ;;
        intel)
            printf 'Intel iwlwifi supports concurrent STA+AP on many chips but may require same-channel operation. Ensure firmware is up to date.'
            ;;
        mediatek)
            printf 'MediaTek mt76 drivers generally have good AP support. DBDC chips can run STA and AP on different bands.'
            ;;
        atheros)
            printf 'Atheros ath9k/ath10k drivers have reliable AP support. ath10k may need firmware warmboot after restart.'
            ;;
        *)
            printf 'Verify AP support with: iw phy phyN info | grep -A10 "Supported interface modes"'
            ;;
    esac
}