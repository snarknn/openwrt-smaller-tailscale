#!/bin/sh

# Exit on error
set -e

KEEP_FILE=/lib/upgrade/keep.d/openwrt-smaller-tailscale
STATE=/etc/config/tailscaled.state
INIT=/etc/init.d/tailscale
BIN=/usr/bin/tailscale.combined
PRESERVE=1
ROLLBACK=0
WORK=""

keep_paths() {
    printf '%s\n' "$BIN" /usr/bin/tailscale /usr/bin/tailscaled "$INIT" \
        /etc/rc.d/S99tailscale /etc/rc.d/K1tailscale "$STATE" /etc/tailscale "$KEEP_FILE"
}

check_layout() {
    local name
    [ -x "$BIN" ] && [ -x "$INIT" ] && [ -s "$STATE" ] || {
        echo "Missing combined binary, service or persistent identity" >&2
        return 1
    }
    for name in /usr/bin/tailscale /usr/bin/tailscaled; do
        [ "$(readlink -f "$name")" = "$BIN" ] || {
            echo "Unexpected link: $name" >&2
            return 1
        }
    done
    for name in /etc/rc.d/S99tailscale /etc/rc.d/K1tailscale; do
        [ -L "$name" ] && [ "$(readlink -f "$name")" = "$INIT" ] || {
            echo "Missing autostart link: $name" >&2
            return 1
        }
    done
}

check_keep() {
    local list path
    check_layout || return 1
    [ -f "$KEEP_FILE" ] && [ "$(cat "$KEEP_FILE")" = "$(keep_paths)" ] || {
        echo "Missing or outdated $KEEP_FILE" >&2
        return 1
    }
    list=$(sysupgrade -l) || return 1
    for path in $(keep_paths); do
        [ "$path" = /etc/tailscale ] && continue
        printf '%s\n' "$list" | grep -Fxq "$path" || {
            echo "Not in sysupgrade backup: $path" >&2
            return 1
        }
    done
    if [ -d /etc/tailscale ]; then
        find /etc/tailscale \( -type f -o -type l \) | while IFS= read -r path; do
            printf '%s\n' "$list" | grep -Fxq "$path" || {
                echo "Not in sysupgrade backup: $path" >&2
                exit 1
            }
        done || return 1
    fi
    if [ ! -c /dev/net/tun ]; then
        echo "No TUN support detected" >&2
        return 1
    fi
    echo "Tailscale files present in sysupgrade -l"
}

enable_keep() {
    local tmp
    check_layout
    mkdir -p /lib/upgrade/keep.d
    if [ ! -f "$KEEP_FILE" ] || [ "$(cat "$KEEP_FILE")" != "$(keep_paths)" ]; then
        tmp=$(mktemp "$KEEP_FILE.XXXXXX")
        keep_paths > "$tmp"
        chmod 644 "$tmp"
        mv -f "$tmp" "$KEEP_FILE"
    fi
    check_keep
}

check_manifest() {
    local manifest="$1" pkg
    [ -s "$manifest" ] || { echo "Missing owut manifest" >&2; return 1; }
    pkg=$(jsonfilter -i "$manifest" -e '@.manifest["kmod-tun"]' 2>/dev/null) || pkg=""
    [ -n "$pkg" ] && [ "$pkg" != null ] || {
        echo "Cannot confirm kmod-tun in target manifest" >&2
        return 1
    }
    if jsonfilter -i "$manifest" -e '@.manifest.tailscale' -e '@.manifest.tailscaled' 2>/dev/null | grep -q .; then
        echo "Target contains a conflicting Tailscale package" >&2
        return 1
    fi
    echo "Target kmod-tun: $pkg"
}

rollback() {
    echo "Restoring previous installation..." >&2
    "$INIT" stop >/dev/null 2>&1 || true
    tar -xzf "$WORK/previous.tar.gz" -C / || return 1
    "$INIT" start || return 1
    wait_for_daemon || return 1
}

cleanup() {
    local rc=$?
    trap - EXIT
    if [ "$ROLLBACK" = 1 ]; then
        rc=1
        if ! rollback; then
            echo "Rollback failed. Recovery files retained in $WORK" >&2
            exit 1
        fi
    fi
    [ -z "$WORK" ] || rm -rf "$WORK"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# Helper to extract data from release JSON via jsonfilter
json_query() {
    jsonfilter -i "$RELEASE_INFO_FILE" -e "$1" 2>/dev/null
}

find_asset_by_name() {
    local needle="$1" name
    ASSET_INDEX=0
    while name=$(json_query "@.assets[$ASSET_INDEX].name"); do
        [ -n "$name" ] || break
        [ "$name" != "$needle" ] || return 0
        ASSET_INDEX=$((ASSET_INDEX + 1))
    done
    return 1
}

# Normalize version string (remove 'v' prefix)
normalize_version() { echo "${1#v}"; }

tailscale_zone_exists() {
    local z sections
    sections=$(uci show firewall | sed -n 's/^firewall\.\([^=]*\)=zone$/\1/p')
    for z in $sections; do
        [ "$(uci -q get "firewall.$z.name")" = tailscale ] && return 0
    done
    return 1
}

# Check if running on OpenWRT
if [ ! -f /etc/openwrt_version ]; then
    echo "Error: This script must be run on OpenWRT"
    exit 1
fi

case "$*" in
    --enable-sysupgrade) enable_keep; exit 0 ;;
    --disable-sysupgrade) rm -f "$KEEP_FILE"; exit 0 ;;
    --check-sysupgrade) check_keep; echo "Target image not checked (supply owut manifest)"; exit 0 ;;
    --check-sysupgrade\ *)
        [ "$#" = 2 ] || exit 2
        check_keep
        check_manifest "$2"
        exit 0 ;;
    --no-preserve) PRESERVE=0 ;;
    "") ;;
    *) echo "Usage: sh install.sh [--enable-sysupgrade | --disable-sysupgrade | --check-sysupgrade [manifest.json] | --no-preserve]" >&2; exit 2 ;;
esac

# Detect the package manager. OpenWRT 25.05+ ships `apk` (Alpine's package
# manager); older releases use `opkg`. We pick whichever binary is available
# so the script stays correct across versions without hardcoding a cutoff.
PKG_MANAGER=""
if command -v apk >/dev/null 2>&1; then
    PKG_MANAGER="apk"
elif command -v opkg >/dev/null 2>&1; then
    PKG_MANAGER="opkg"
else
    echo "Error: No supported package manager found (expected 'apk' or 'opkg')" >&2
    exit 1
fi
echo "Using package manager: $PKG_MANAGER"

# Wrapper: refresh the package lists
pkg_update() {
    if [ "$PKG_MANAGER" = "apk" ]; then
        apk update
    else
        opkg update
    fi
}

# Wrapper: return success (0) if the given package is installed
pkg_is_installed() {
    if [ "$PKG_MANAGER" = "apk" ]; then
        apk info -e "$1" >/dev/null 2>&1
    else
        opkg list-installed | grep -q "^$1 - "
    fi
}

# Wrapper: install the given package
pkg_install() {
    if [ "$PKG_MANAGER" = "apk" ]; then
        apk add "$1"
    else
        opkg install "$1"
    fi
}

get_arch() {
    case $(uname -m) in
        x86_64) echo "amd64";;
        aarch64|armv8*) echo "arm64";;
        armv7*) echo "arm_7";;
        armv6*) echo "arm_6";;
        i?86) echo "386";;
        mips) echo "mips";;
        mipsel) echo "mipsle";;
        *) echo "unknown";;
    esac
}

install_dependencies() {
    echo "Updating packages..." && pkg_update
    echo "Checking and installing dependencies..."
    for pkg in kmod-tun iptables-nft curl jsonfilter ca-bundle ca-certificates; do
        if pkg_is_installed "$pkg"; then
            echo "$pkg is already installed"
            continue
        fi
        echo "Installing $pkg..."
        if pkg_install "$pkg"; then
            echo "$pkg installed"
        else
            # Some packages may be unavailable (e.g. iptables-nft was dropped in
            # OpenWRT 25.05+ where fw4/nftables is the default firewall) or built
            # into the kernel (e.g. kmod-tun on some targets). Tailscale runs with
            # --netfilter-mode=off, so a missing iptables-nft is not fatal.
            echo "Warning: failed to install $pkg (it may be unavailable or built-in for this OpenWRT version/target); continuing" >&2
        fi
    done

    if ! pkg_is_installed kmod-tun && [ ! -c /dev/net/tun ]; then
        echo "TUN support is required" >&2
        return 1
    fi
    if ! command -v curl >/dev/null 2>&1; then
        echo "Error: curl is required to download Tailscale" >&2
        return 1
    fi
}

configure_network() {
    if uci -q get network.tailscale >/dev/null; then
        # Older installers wrote the LuCI label instead of the UCI protocol.
        # netifd already treats it as none. Avoid bouncing a live interface.
        if [ "$(uci -q get network.tailscale.proto)" = unmanaged ] &&
           [ "$(uci -q get network.tailscale.device)" = tailscale0 ]; then
            uci set network.tailscale.proto=none
            uci commit network
        fi
        return 0
    fi
    echo "Configuring network..."
    uci set network.tailscale=interface
    uci set network.tailscale.proto=none
    uci set network.tailscale.device=tailscale0
    uci commit network
    /etc/init.d/network reload
}

forwarding_rule_exists() {
    local fwd sections
    sections=$(uci show firewall | sed -n 's/^firewall\.\([^=]*\)=forwarding$/\1/p')
    for fwd in $sections; do
        [ "$(uci -q get firewall.$fwd.src 2>/dev/null)" = "$1" ] && \
        [ "$(uci -q get firewall.$fwd.dest 2>/dev/null)" = "$2" ] && return 0
    done; return 1
}

add_forwarding() {
    forwarding_rule_exists "$1" "$2" || {
        uci add firewall forwarding
        uci set firewall.@forwarding[-1].src="$1"
        uci set firewall.@forwarding[-1].dest="$2"
        uci set firewall.@forwarding[-1].name="tailscale_${1}_to_${2}"
    }
}

configure_firewall() {
    if ! tailscale_zone_exists; then
        echo "Configuring firewall..."
        uci add firewall zone
        uci set firewall.@zone[-1].name='tailscale'
        uci set firewall.@zone[-1].input='ACCEPT'
        uci set firewall.@zone[-1].output='ACCEPT'
        uci set firewall.@zone[-1].forward='ACCEPT'
        uci set firewall.@zone[-1].masq='1'
        uci set firewall.@zone[-1].mtu_fix='1'
        uci add_list firewall.@zone[-1].network='tailscale'
    fi
    add_forwarding 'tailscale' 'lan'
    add_forwarding 'tailscale' 'wan'
    add_forwarding 'lan' 'tailscale'
    uci commit firewall
}

verify_archive() {
    local digest="$1" file="$2" actual
    case "$digest" in
        sha256:*) digest=${digest#sha256:} ;;
        *) echo "Missing SHA-256 digest in release metadata" >&2; return 1 ;;
    esac
    actual=$(sha256sum "$file") || return 1
    [ "${actual%% *}" = "$digest" ] || {
        echo "Release SHA-256 mismatch" >&2
        return 1
    }
}

download_release() {
    local arch="$1" current_version="$2" version url digest
    RELEASE_INFO_FILE="$WORK/release.json"
    curl -fsSL --retry 3 --connect-timeout 15 \
        -H "Accept: application/vnd.github.v3+json" \
        -o "$RELEASE_INFO_FILE" https://api.github.com/repos/snarknn/openwrt-smaller-tailscale/releases/latest
    version=$(json_query '@.tag_name')
    version=$(normalize_version "$version")
    [ -n "$version" ] || { echo "Missing release version" >&2; return 1; }
    echo "Latest version: $version"
    if [ "$current_version" = "$version" ] && [ -x "$BIN" ] && [ -x "$INIT" ] &&
        [ "$(readlink /usr/bin/tailscale)" = tailscale.combined ] &&
        [ "$(readlink /usr/bin/tailscaled)" = tailscale.combined ]; then
        echo "Latest version already installed."
        return 0
    fi

    find_asset_by_name "tailscale_${version}_${arch}.tar.gz" || {
        echo "No exact release asset for $arch" >&2
        return 1
    }
    url=$(json_query "@.assets[$ASSET_INDEX].browser_download_url")
    digest=$(json_query "@.assets[$ASSET_INDEX].digest") || return 1
    curl -fsSL --retry 3 --connect-timeout 15 -o "$WORK/release.tar.gz" "$url"
    verify_archive "$digest" "$WORK/release.tar.gz"
    mkdir "$WORK/staging"
    tar -xzf "$WORK/release.tar.gz" -C "$WORK/staging"
    [ -x "$WORK/staging$BIN" ] && [ -x "$WORK/staging$INIT" ] &&
        [ "$(readlink "$WORK/staging/usr/bin/tailscale")" = tailscale.combined ] &&
        [ "$(readlink "$WORK/staging/usr/bin/tailscaled")" = tailscale.combined ] || {
            echo "Invalid archive layout" >&2
            return 1
        }
}

wait_for_daemon() {
    local i=0
    while [ "$i" -lt 15 ]; do
        if tailscale debug prefs >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    echo "Tailscale did not respond" >&2
    return 1
}

# The daemon can retain its assigned IP after netifd removes it from the TUN.
wait_for_running() {
    local i=0 addr="" stable=0
    while [ "$i" -lt 30 ]; do
        addr=""
        if [ "$(tailscale status --json 2>/dev/null | jsonfilter -e '@.BackendState')" = Running ]; then
            addr=$(tailscale ip -4 2>/dev/null | head -n1)
        fi
        if [ -n "$addr" ] && ip -4 addr show dev tailscale0 2>/dev/null |
            awk -v want="$addr" '$1 == "inet" { split($2, a, "/"); if (a[1] == want) found=1 } END { exit !found }'; then
            stable=$((stable + 1))
            if [ "$stable" -ge 3 ]; then return 0; fi
        else
            stable=0
        fi
        i=$((i + 1))
        if [ "$i" -lt 30 ]; then sleep 1; fi
    done
    if [ -z "$addr" ]; then
        echo "Tailscale did not reach Running with an assigned IPv4 address" >&2
        return 1
    fi
    if [ "$stable" -gt 0 ]; then
        echo "IPv4 appeared too late to confirm stability" >&2
        return 1
    fi
    echo "Expected IPv4 $addr did not stabilize on tailscale0" >&2
    return 2
}

verify_connection() {
    # Retry only a daemon/kernel mismatch, never a pending login.
    local result=0
    wait_for_running || result=$?
    case "$result" in
        0) return 0 ;;
        2) ;; # Running, but the assigned IPv4 is missing on tailscale0.
        *) return "$result" ;;
    esac
    echo "Restarting Tailscale once to restore the interface address" >&2
    "$INIT" restart
    wait_for_daemon
    wait_for_running
}

main() {
    local arch current_version="" existing=0 login_server path
    login_server="${TAILSCALE_LOGIN_SERVER:-}"
    arch=$(get_arch)
    [ "$arch" != unknown ] || { echo "Unsupported architecture" >&2; exit 1; }
    WORK=$(mktemp -d /tmp/smaller-tailscale.XXXXXX)
    if pkg_is_installed tailscale || pkg_is_installed tailscaled; then
        echo "Refusing to overwrite package-managed Tailscale" >&2
        exit 1
    fi
    if [ -s "$STATE" ]; then
        existing=1
    fi
    if [ -x /usr/bin/tailscale ]; then
        current_version=$(/usr/bin/tailscale version | head -n1)
        current_version=$(normalize_version "$current_version")
    fi
    install_dependencies
    download_release "$arch" "$current_version"

    if [ -d "$WORK/staging" ]; then
        if [ -x "$INIT" ] && [ -x /usr/bin/tailscaled ]; then
            # Preserve the actual combined executable, links and identity until validation.
            set -- etc/init.d/tailscale
            for path in "$BIN" /usr/bin/tailscale /usr/bin/tailscaled "$STATE" "$KEEP_FILE"; do
                if [ -e "$path" ] || [ -L "$path" ]; then
                    set -- "$@" "${path#/}"
                fi
            done
            tar -czf "$WORK/previous.tar.gz" -C / "$@"
            ROLLBACK=1
            "$INIT" stop
        fi
        for path in "$BIN" /usr/bin/tailscale /usr/bin/tailscaled "$INIT"; do
            cp -a "$WORK/staging$path" "$WORK/replacement"
            mv -f "$WORK/replacement" "$path"
        done
    fi

    # Finish netifd setup before tailscaled assigns addresses and routes.
    configure_network
    if ! tailscale_zone_exists || ! forwarding_rule_exists tailscale lan ||
       ! forwarding_rule_exists tailscale wan || ! forwarding_rule_exists lan tailscale; then
        configure_firewall
        /etc/init.d/firewall reload
    fi
    if [ -d "$WORK/staging" ] || ! "$INIT" running >/dev/null 2>&1; then
        "$INIT" start
    fi
    wait_for_daemon

    # Existing state already holds the Headscale URL and non-default preferences.
    # Never reset them by running a fresh 'up' after a firmware upgrade.
    if [ "$existing" = 0 ] || [ -n "$login_server" ]; then
        set -- --accept-dns=false --netfilter-mode=off
        if [ -n "$login_server" ]; then set -- "$@" "--login-server=$login_server"; fi
        tailscale up "$@"
    fi
    verify_connection
    "$INIT" enable
    if [ "$PRESERVE" = 1 ]; then enable_keep; else rm -f "$KEEP_FILE"; fi
    ROLLBACK=0
    echo "Installation complete!"
}

main
