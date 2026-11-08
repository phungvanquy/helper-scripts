#!/usr/bin/env bash
set -euo pipefail

CONFIG_DIR="/etc/ipip6-manager/tunnels"
INSTALL_PATH="/usr/local/sbin/ipip6-manager"
SERVICE_FILE="/etc/systemd/system/ipip6-manager.service"
MODULE_FILE="/etc/modules-load.d/ipip6.conf"

die() {
    echo "Error: $*" >&2
    exit 1
}

need_root() {
    [[ "${EUID}" -eq 0 ]] || die "Please run with sudo/root."
}

valid_name() {
    local name="$1"
    [[ "$name" =~ ^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,14}$ ]] || \
        die "Invalid tunnel name. Use 1-15 letters, numbers, ., _, -; start with a letter, number or _."
    [[ "$name" != "ip6tnl0" ]] || \
        die "'$name' is reserved for a kernel fallback interface."
}

valid_ipv4() {
    local address="$1"
    [[ "$address" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || \
        die "Invalid IPv4 address: $address"

    local octet
    local -a octets
    IFS=. read -r -a octets <<< "$address"
    for octet in "${octets[@]}"; do
        [[ "$octet" == "0" || "$octet" != 0* ]] || die "Invalid IPv4 address: $address"
        (( 10#$octet <= 255 )) || die "Invalid IPv4 address: $address"
    done
}

validate_settings() {
    valid_name "$1"
    # Use the standard library so compressed IPv6 addresses are validated fully.
    python3 - "$2" "$3" <<'PY' || exit 1
import ipaddress
import sys

endpoints = []
for raw in sys.argv[1:]:
    try:
        address = ipaddress.IPv6Address(raw)
    except ValueError:
        sys.exit(f"Error: Invalid IPv6 endpoint: {raw}")
    if ("%" in raw or address.is_unspecified or address.is_loopback
            or address.is_multicast or address.is_link_local
            or address.ipv4_mapped is not None):
        sys.exit(f"Error: Use an unscoped, routable IPv6 unicast endpoint: {raw}")
    endpoints.append(address)
if endpoints[0] == endpoints[1]:
    sys.exit("Error: Local and remote IPv6 endpoints must be different.")
PY
    [[ "$4" == */* ]] || die "Local tunnel address must include an IPv4 prefix, e.g. 10.78.0.1/30."
    valid_ipv4 "${4%/*}"
    local prefix="${4##*/}"
    [[ "$prefix" =~ ^([0-9]|[12][0-9]|3[0-2])$ ]] || die "IPv4 prefix must be between 0 and 32."
    valid_ipv4 "$5"
    [[ "$6" =~ ^[1-9][0-9]{2,4}$ ]] || die "MTU must be a decimal number between 576 and 65535."
    (( $6 >= 576 && $6 <= 65535 )) || die "MTU must be between 576 and 65535."
}

config_file() {
    echo "${CONFIG_DIR}/$1.conf"
}

ensure_dirs() {
    mkdir -p "$CONFIG_DIR"
    chmod 700 "$CONFIG_DIR"
}

load_config() {
    local name="$1"
    valid_name "$name"
    local file
    file="$(config_file "$name")"

    [[ -f "$file" ]] || die "Tunnel '$name' does not exist."

    # Do not reuse values from a previously loaded tunnel.
    unset NAME LOCAL_PUBLIC REMOTE_PUBLIC LOCAL_CIDR REMOTE_TUN_IP MTU ENABLED
    # Configurations are shell-escaped and stored in a root-only directory.
    # shellcheck disable=SC1090
    source "$file" || die "Cannot load '$file'."

    : "${NAME:?}"
    : "${LOCAL_PUBLIC:?}"
    : "${REMOTE_PUBLIC:?}"
    : "${LOCAL_CIDR:?}"
    : "${REMOTE_TUN_IP:?}"
    : "${MTU:?}"
    : "${ENABLED:?}"

    [[ "$NAME" == "$name" ]] || die "Tunnel name in '$file' does not match its filename."
    validate_settings "$NAME" "$LOCAL_PUBLIC" "$REMOTE_PUBLIC" "$LOCAL_CIDR" "$REMOTE_TUN_IP" "$MTU"
    [[ "$ENABLED" == "yes" || "$ENABLED" == "no" ]] || die "Invalid ENABLED value in '$file'."
}

save_config() {
    local name="$1"
    local local_public="$2"
    local remote_public="$3"
    local local_cidr="$4"
    local remote_tun_ip="$5"
    local mtu="$6"
    local enabled="${7:-yes}"

    validate_settings "$name" "$local_public" "$remote_public" "$local_cidr" "$remote_tun_ip" "$mtu"
    ensure_dirs

    local file temporary
    file="$(config_file "$name")"
    temporary="$(mktemp "$CONFIG_DIR/.${name}.XXXXXX")"
    if ! printf '%s=%q\n' \
        NAME "$name" LOCAL_PUBLIC "$local_public" REMOTE_PUBLIC "$remote_public" \
        LOCAL_CIDR "$local_cidr" REMOTE_TUN_IP "$remote_tun_ip" \
        MTU "$mtu" ENABLED "$enabled" > "$temporary"; then
        rm -f "$temporary"
        die "Cannot save configuration for '$name'."
    fi
    # mktemp creates a mode-600 file; rename only after the complete write.
    if ! mv -f -- "$temporary" "$file"; then
        rm -f "$temporary"
        die "Cannot replace configuration for '$name'."
    fi
}

canonical_endpoints() {
    python3 -c 'import ipaddress, sys; print(*(ipaddress.IPv6Address(x) for x in sys.argv[1:]))' "$@"
}

check_saved_endpoints() {
    local name="$1" requested file other existing
    requested="$(canonical_endpoints "$2" "$3")" || return
    for file in "$CONFIG_DIR"/*.conf; do
        [[ -f "$file" ]] || continue
        other="${file##*/}"
        other="${other%.conf}"
        [[ "$other" != "$name" ]] || continue
        if ! existing="$(
            load_config "$other"
            canonical_endpoints "$LOCAL_PUBLIC" "$REMOTE_PUBLIC"
        )"; then
            # A broken peer config is reported by load_config and by restore;
            # it must not prevent this otherwise valid tunnel from starting.
            continue
        fi
        [[ "$existing" != "$requested" ]] || \
            die "IPv6 endpoint pair is already configured by '$other'."
    done
}

runtime_preflight() {
    ip -d -j link show | python3 -c '
import ipaddress
import json
import sys

name, local, remote = sys.argv[1:]
pair = (ipaddress.IPv6Address(local), ipaddress.IPv6Address(remote))
for link in json.load(sys.stdin):
    info = link.get("linkinfo", {})
    data = info.get("info_data", {})
    if link["ifname"] == name:
        if info.get("info_kind") != "ip6tnl" or data.get("proto") != "ipip6":
            sys.exit(f"Error: Interface {name!r} exists and is not an ipip6 tunnel.")
        continue
    if info.get("info_kind") == "ip6tnl" and data.get("local") and data.get("remote"):
        # iproute2 prints wildcard endpoints (including ip6tnl0) as "any".
        existing = tuple(ipaddress.IPv6Address("::" if value == "any" else value)
                         for value in (data["local"], data["remote"]))
        if existing == pair:
            sys.exit("Error: IPv6 endpoint pair is already used by interface " + link["ifname"] + ".")
' "$1" "$2" "$3"
}

runtime_delete() {
    local name="$1"

    if ip link show dev "$name" >/dev/null 2>&1; then
        runtime_matches "$name" || \
            die "Refusing to delete '$name': the existing interface is not an ipip6 tunnel."
        ip link set dev "$name" down || return
        ip -6 tunnel del "$name"
    fi
}

runtime_matches() {
    # ip6ip6 uses the same link kind; check the encapsulated protocol as well.
    ip -d -j link show dev "$1" 2>/dev/null | python3 -c '
import json
import sys

try:
    links = json.load(sys.stdin)
except ValueError:
    sys.exit(1)
link = links[0] if links else {}
info = link.get("linkinfo", {})
matches = (info.get("info_kind") == "ip6tnl"
           and info.get("info_data", {}).get("proto") == "ipip6")
if len(sys.argv) > 1 and sys.argv[1] == "up":
    matches = matches and "UP" in link.get("flags", [])
sys.exit(0 if matches else 1)
' "${2:-}"
}

runtime_is_up() {
    runtime_matches "$1" up
}

runtime_create() {
    local name="$1" local_public="$2" remote_public="$3" local_cidr="$4" mtu="$5"
    ip -6 tunnel add "$name" \
        mode ipip6 \
        local "$local_public" \
        remote "$remote_public" \
        hoplimit 64 \
        encaplimit none || return

    if ! { ip -4 addr add "$local_cidr" dev "$name" &&
           ip link set "$name" mtu "$mtu" &&
           ip link set "$name" up; }; then
        ip -6 tunnel del "$name" || true
        return 1
    fi
}

apply_runtime() {
    local name="$1" had_interface=no
    check_saved_endpoints "$name" "$2" "$3" || return
    runtime_preflight "$name" "$2" "$3" || return
    modprobe ip6_tunnel || return
    if ip link show dev "$name" >/dev/null 2>&1; then
        had_interface=yes
    fi
    runtime_delete "$name" || return
    if ! runtime_create "$@"; then
        echo "Error: Cannot start '$name'; saved configuration was not changed." >&2
        if [[ "$had_interface" == yes && -f "$(config_file "$name")" ]]; then
            echo "Restoring the previous configuration for '$name' ..." >&2
            (
                load_config "$name"
                runtime_create "$NAME" "$LOCAL_PUBLIC" "$REMOTE_PUBLIC" "$LOCAL_CIDR" "$MTU"
            ) || echo "Error: Could not restore '$name'. Check the kernel error above." >&2
        fi
        return 1
    fi

    echo "UP: $name"
    echo "  IPv6:   $2 -> $3"
    echo "  IPv4:   $4"
    echo "  MTU:    $5"
}

tunnel_up() {
    local name="$1"
    load_config "$name"
    if [[ "$ENABLED" != "yes" ]]; then
        echo "$name is disabled. Use: ipip6-manager enable $name"
        return 0
    fi
    apply_runtime "$NAME" "$LOCAL_PUBLIC" "$REMOTE_PUBLIC" "$LOCAL_CIDR" "$MTU"
}

tunnel_down() {
    local name="$1"
    valid_name "$name"
    load_config "$name"
    runtime_delete "$name"
    echo "DOWN: $name"
}

cmd_add() {
    [[ $# -ge 5 && $# -le 6 ]] || {
        usage
        exit 1
    }

    local name="$1"
    local local_public="$2"
    local remote_public="$3"
    local local_cidr="$4"
    local remote_tun_ip="$5"
    local mtu="${6:-1460}"

    validate_settings "$name" "$local_public" "$remote_public" "$local_cidr" "$remote_tun_ip" "$mtu"

    local file
    file="$(config_file "$name")"
    [[ ! -f "$file" ]] || die "Tunnel '$name' already exists. Delete it first or use 'edit'."
    if ip link show dev "$name" >/dev/null 2>&1; then
        die "Interface '$name' already exists. Choose an unused name."
    fi

    apply_runtime "$name" "$local_public" "$remote_public" "$local_cidr" "$mtu"
    save_config \
        "$name" \
        "$local_public" \
        "$remote_public" \
        "$local_cidr" \
        "$remote_tun_ip" \
        "$mtu" \
        "yes"

    echo
    echo "Saved persistently in: $file"
}

cmd_edit() {
    [[ $# -ge 5 && $# -le 6 ]] || {
        usage
        exit 1
    }

    local name="$1"
    local local_public="$2"
    local remote_public="$3"
    local local_cidr="$4"
    local remote_tun_ip="$5"
    local mtu="${6:-1460}"

    validate_settings "$name" "$local_public" "$remote_public" "$local_cidr" "$remote_tun_ip" "$mtu"
    [[ -f "$(config_file "$name")" ]] || die "Tunnel '$name' does not exist."

    local old_enabled="yes"
    load_config "$name"
    old_enabled="$ENABLED"

    if [[ "$old_enabled" == "yes" ]]; then
        apply_runtime "$name" "$local_public" "$remote_public" "$local_cidr" "$mtu"
    else
        check_saved_endpoints "$name" "$local_public" "$remote_public"
        runtime_preflight "$name" "$local_public" "$remote_public"
    fi
    save_config \
        "$name" \
        "$local_public" \
        "$remote_public" \
        "$local_cidr" \
        "$remote_tun_ip" \
        "$mtu" \
        "$old_enabled"

    echo "Updated: $name"
}

cmd_delete() {
    [[ $# -eq 1 ]] || die "Usage: ipip6-manager delete <name>"

    local name="$1"
    valid_name "$name"

    local file
    file="$(config_file "$name")"
    [[ -f "$file" ]] || die "Tunnel '$name' does not exist."

    runtime_delete "$name"
    rm -f "$file"

    echo "Deleted: $name"
}

cmd_enable_tunnel() {
    [[ $# -eq 1 ]] || die "Usage: ipip6-manager enable <name>"

    local name="$1"
    load_config "$name"

    apply_runtime "$NAME" "$LOCAL_PUBLIC" "$REMOTE_PUBLIC" "$LOCAL_CIDR" "$MTU"
    save_config \
        "$NAME" \
        "$LOCAL_PUBLIC" \
        "$REMOTE_PUBLIC" \
        "$LOCAL_CIDR" \
        "$REMOTE_TUN_IP" \
        "$MTU" \
        "yes"
}

cmd_disable_tunnel() {
    [[ $# -eq 1 ]] || die "Usage: ipip6-manager disable <name>"

    local name="$1"
    load_config "$name"

    runtime_delete "$name"
    save_config \
        "$NAME" \
        "$LOCAL_PUBLIC" \
        "$REMOTE_PUBLIC" \
        "$LOCAL_CIDR" \
        "$REMOTE_TUN_IP" \
        "$MTU" \
        "no"

    echo "Disabled: $name"
}

cmd_list() {
    ensure_dirs

    printf "%-15s %-8s %-39s %-39s %-18s %-15s %-5s\n" \
        "NAME" "STATE" "LOCAL-IPV6" "REMOTE-IPV6" "LOCAL-TUNNEL" "REMOTE-TUN" "MTU"

    shopt -s nullglob
    local files=("$CONFIG_DIR"/*.conf)

    if (( ${#files[@]} == 0 )); then
        echo "No tunnels configured."
        return 0
    fi

    local file state
    for file in "${files[@]}"; do
        local name="${file##*/}"
        load_config "${name%.conf}"

        if [[ "$ENABLED" != "yes" ]]; then
            state="disabled"
        elif runtime_is_up "$NAME"; then
            state="up"
        else
            state="down"
        fi

        printf "%-15s %-8s %-39s %-39s %-18s %-15s %-5s\n" \
            "$NAME" "$state" "$LOCAL_PUBLIC" "$REMOTE_PUBLIC" \
            "$LOCAL_CIDR" "$REMOTE_TUN_IP" "$MTU"
    done
}

cmd_status() {
    [[ $# -eq 1 ]] || die "Usage: ipip6-manager status <name>"

    local name="$1"
    load_config "$name"

    echo "Name:          $NAME"
    echo "Enabled:       $ENABLED"
    echo "Local IPv6:    $LOCAL_PUBLIC"
    echo "Remote IPv6:   $REMOTE_PUBLIC"
    echo "Local tunnel:  $LOCAL_CIDR"
    echo "Remote tunnel: $REMOTE_TUN_IP"
    echo "MTU:           $MTU"
    echo

    if runtime_is_up "$NAME"; then
        echo "Runtime state: UP"
        echo
        ip -6 tunnel show "$NAME" || true
        echo
        ip -4 addr show "$NAME" || true
        echo
        echo "Route to remote tunnel IP:"
        ip -4 route get "$REMOTE_TUN_IP" || true
    else
        echo "Runtime state: DOWN"
    fi
    echo
    echo "IPv6 route to remote endpoint:"
    ip -6 route get "$REMOTE_PUBLIC" from "$LOCAL_PUBLIC" || true
}

cmd_test() {
    [[ $# -eq 1 ]] || die "Usage: ipip6-manager test <name>"

    local name="$1"
    load_config "$name"

    echo "Pinging $REMOTE_TUN_IP through $NAME ..."
    ping -4 -I "$NAME" -c 4 -W 2 "$REMOTE_TUN_IP"
}

cmd_restore() {
    ensure_dirs
    modprobe ip6_tunnel

    shopt -s nullglob
    local files=("$CONFIG_DIR"/*.conf)

    local file name
    for file in "${files[@]}"; do
        name="${file##*/}"
        load_config "${name%.conf}"

        if [[ "${ENABLED:-no}" == "yes" ]]; then
            echo "Restoring $NAME ..."
            tunnel_up "$NAME"
        fi
    done
}

cmd_setup() {
    need_root

    ensure_dirs

    # Install this script to a stable location.
    local source_script
    source_script="$(readlink -f "${BASH_SOURCE[0]}")"

    if [[ "$source_script" != "$INSTALL_PATH" ]]; then
        install -m 0755 "$source_script" "$INSTALL_PATH"
    else
        chmod 0755 "$INSTALL_PATH"
    fi

    echo "ip6_tunnel" > "$MODULE_FILE"

    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Restore IPv4-over-IPv6 tunnels
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$INSTALL_PATH restore
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable ipip6-manager.service

    echo "Installed: $INSTALL_PATH"
    echo "Enabled persistence service: ipip6-manager.service"
    echo
    echo "Existing enabled tunnels will be restored automatically after reboot."
}

cmd_uninstall_service() {
    need_root

    systemctl disable --now ipip6-manager.service 2>/dev/null || true
    rm -f "$SERVICE_FILE"
    rm -f "$MODULE_FILE"
    systemctl daemon-reload

    echo "Persistence service removed."
    echo "Tunnel configuration files were kept in $CONFIG_DIR"
}

usage() {
    cat <<'EOF'
IPv4-over-IPv6 Tunnel Manager

Usage:
  ipip6-manager setup

  ipip6-manager add <name> <local-ipv6> <remote-ipv6> <local-ipv4-cidr> <remote-tun-ipv4> [mtu]
  ipip6-manager edit <name> <local-ipv6> <remote-ipv6> <local-ipv4-cidr> <remote-tun-ipv4> [mtu]
  ipip6-manager delete <name>

  ipip6-manager up <name>
  ipip6-manager down <name>
  ipip6-manager restart <name>

  ipip6-manager enable <name>
  ipip6-manager disable <name>

  ipip6-manager list
  ipip6-manager status <name>
  ipip6-manager test <name>
  ipip6-manager restore

  ipip6-manager uninstall-service

Examples on HUB:

  ipip6-manager add vps1 \
    2001:db8:1::10 \
    2001:db8:2::20 \
    10.78.0.1/30 \
    10.78.0.2

  ipip6-manager add vps2 \
    2001:db8:1::10 \
    2001:db8:3::20 \
    10.78.0.5/30 \
    10.78.0.6

Examples on remote VPS1:

  ipip6-manager add hub \
    2001:db8:2::20 \
    2001:db8:1::10 \
    10.78.0.2/30 \
    10.78.0.1

Examples on remote VPS2:

  ipip6-manager add hub \
    2001:db8:3::20 \
    2001:db8:1::10 \
    10.78.0.6/30 \
    10.78.0.5

Notes:
  - Interface names are limited to 15 characters; choose an unused name.
  - Requires Linux, Bash, iproute2, Python 3, kmod, and systemd for setup.
  - Endpoints must be reachable IPv6 unicast addresses; inner addresses are IPv4.
  - The local IPv6 endpoint must already be assigned to this host.
  - Default MTU is 1460 (1500 minus the 40-byte outer IPv6 header).
  - Uses mode ipip6 with encaplimit none and hoplimit 64.
  - Allow IPv6 next-header 4 and ICMPv6 through host/provider firewalls.
  - This tunnel does not encrypt or authenticate traffic.
  - This script does NOT modify your firewall automatically.
EOF
}

main() {
    local command="${1:-help}"
    shift || true

    case "$command" in
        help|-h|--help)
            usage
            return 0
            ;;
    esac

    need_root
    command -v python3 >/dev/null || die "Python 3 is required for IPv6 validation and interface checks."
    umask 077

    case "$command" in
        setup|list|ls|restore|uninstall-service)
            [[ $# -eq 0 ]] || die "Usage: ipip6-manager $command"
            ;;
    esac

    case "$command" in
        setup)
            cmd_setup "$@"
            ;;
        add)
            cmd_add "$@"
            ;;
        edit)
            cmd_edit "$@"
            ;;
        delete|del|remove)
            cmd_delete "$@"
            ;;
        up)
            [[ $# -eq 1 ]] || die "Usage: ipip6-manager up <name>"
            tunnel_up "$1"
            ;;
        down)
            [[ $# -eq 1 ]] || die "Usage: ipip6-manager down <name>"
            tunnel_down "$1"
            ;;
        restart)
            [[ $# -eq 1 ]] || die "Usage: ipip6-manager restart <name>"
            tunnel_up "$1"
            ;;
        enable)
            cmd_enable_tunnel "$@"
            ;;
        disable)
            cmd_disable_tunnel "$@"
            ;;
        list|ls)
            cmd_list
            ;;
        status)
            cmd_status "$@"
            ;;
        test|ping)
            cmd_test "$@"
            ;;
        restore)
            cmd_restore
            ;;
        uninstall-service)
            cmd_uninstall_service
            ;;
        help|-h|--help)
            usage
            ;;
        *)
            usage
            exit 1
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
