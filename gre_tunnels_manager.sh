#!/usr/bin/env bash
set -euo pipefail

CONFIG_DIR="/etc/gre-manager/tunnels"
INSTALL_PATH="/usr/local/sbin/gre-manager"
SERVICE_FILE="/etc/systemd/system/gre-manager.service"
MODULE_FILE="/etc/modules-load.d/gre.conf"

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
    [[ "$name" != "gre0" && "$name" != "gretap0" && "$name" != "erspan0" ]] || \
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
    valid_ipv4 "$2"
    valid_ipv4 "$3"
    [[ "$4" == */* ]] || die "Local tunnel address must include an IPv4 prefix, e.g. 10.77.0.1/30."
    valid_ipv4 "${4%/*}"
    local prefix="${4##*/}"
    [[ "$prefix" =~ ^([0-9]|[12][0-9]|3[0-2])$ ]] || die "IPv4 prefix must be between 0 and 32."
    valid_ipv4 "$5"
    [[ "$6" =~ ^[1-9][0-9]{2,4}$ ]] || die "MTU must be a decimal number between 576 and 65511."
    (( $6 >= 576 && $6 <= 65511 )) || die "MTU must be between 576 and 65511."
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
    source "$file"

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

    local file
    file="$(config_file "$name")"

    {
        printf 'NAME=%q\n' "$name"
        printf 'LOCAL_PUBLIC=%q\n' "$local_public"
        printf 'REMOTE_PUBLIC=%q\n' "$remote_public"
        printf 'LOCAL_CIDR=%q\n' "$local_cidr"
        printf 'REMOTE_TUN_IP=%q\n' "$remote_tun_ip"
        printf 'MTU=%q\n' "$mtu"
        printf 'ENABLED=%q\n' "$enabled"
    } > "$file"

    chmod 600 "$file"
}

runtime_delete() {
    local name="$1"

    if ip link show dev "$name" >/dev/null 2>&1; then
        [[ -n "$(ip -o link show dev "$name" type gre)" ]] || \
            die "Refusing to delete '$name': the existing interface is not GRE."
        ip link set dev "$name" down
        ip tunnel del "$name"
    fi
}

runtime_is_up() {
    [[ -n "$(ip -o link show dev "$1" up type gre 2>/dev/null)" ]]
}

tunnel_up() {
    local name="$1"
    valid_name "$name"
    load_config "$name"

    if [[ "$ENABLED" != "yes" ]]; then
        echo "$name is disabled. Use: gre-manager enable $name"
        return 0
    fi

    modprobe ip_gre

    # Recreate to guarantee the saved configuration is applied.
    runtime_delete "$NAME"

    ip tunnel add "$NAME" \
        mode gre \
        local "$LOCAL_PUBLIC" \
        remote "$REMOTE_PUBLIC" \
        ttl 255

    ip addr add "$LOCAL_CIDR" dev "$NAME"
    ip link set "$NAME" mtu "$MTU"
    ip link set "$NAME" up

    echo "UP: $NAME"
    echo "  Public: $LOCAL_PUBLIC -> $REMOTE_PUBLIC"
    echo "  Tunnel: $LOCAL_CIDR -> $REMOTE_TUN_IP"
    echo "  MTU:    $MTU"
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
    local mtu="${6:-1476}"

    validate_settings "$name" "$local_public" "$remote_public" "$local_cidr" "$remote_tun_ip" "$mtu"

    local file
    file="$(config_file "$name")"
    [[ ! -f "$file" ]] || die "Tunnel '$name' already exists. Delete it first or use 'edit'."
    if ip link show dev "$name" >/dev/null 2>&1; then
        die "Interface '$name' already exists. Choose an unused name."
    fi

    save_config \
        "$name" \
        "$local_public" \
        "$remote_public" \
        "$local_cidr" \
        "$remote_tun_ip" \
        "$mtu" \
        "yes"

    tunnel_up "$name"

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
    local mtu="${6:-1476}"

    validate_settings "$name" "$local_public" "$remote_public" "$local_cidr" "$remote_tun_ip" "$mtu"
    [[ -f "$(config_file "$name")" ]] || die "Tunnel '$name' does not exist."

    local old_enabled="yes"
    load_config "$name"
    old_enabled="$ENABLED"

    save_config \
        "$name" \
        "$local_public" \
        "$remote_public" \
        "$local_cidr" \
        "$remote_tun_ip" \
        "$mtu" \
        "$old_enabled"

    if [[ "$old_enabled" == "yes" ]]; then
        tunnel_up "$name"
    fi

    echo "Updated: $name"
}

cmd_delete() {
    [[ $# -eq 1 ]] || die "Usage: gre-manager delete <name>"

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
    [[ $# -eq 1 ]] || die "Usage: gre-manager enable <name>"

    local name="$1"
    load_config "$name"

    save_config \
        "$NAME" \
        "$LOCAL_PUBLIC" \
        "$REMOTE_PUBLIC" \
        "$LOCAL_CIDR" \
        "$REMOTE_TUN_IP" \
        "$MTU" \
        "yes"

    tunnel_up "$name"
}

cmd_disable_tunnel() {
    [[ $# -eq 1 ]] || die "Usage: gre-manager disable <name>"

    local name="$1"
    load_config "$name"

    save_config \
        "$NAME" \
        "$LOCAL_PUBLIC" \
        "$REMOTE_PUBLIC" \
        "$LOCAL_CIDR" \
        "$REMOTE_TUN_IP" \
        "$MTU" \
        "no"

    runtime_delete "$name"
    echo "Disabled: $name"
}

cmd_list() {
    ensure_dirs

    printf "%-15s %-8s %-15s %-15s %-18s %-15s %-5s\n" \
        "NAME" "STATE" "LOCAL-PUBLIC" "REMOTE-PUBLIC" "LOCAL-TUNNEL" "REMOTE-TUN" "MTU"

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

        printf "%-15s %-8s %-15s %-15s %-18s %-15s %-5s\n" \
            "$NAME" "$state" "$LOCAL_PUBLIC" "$REMOTE_PUBLIC" \
            "$LOCAL_CIDR" "$REMOTE_TUN_IP" "$MTU"
    done
}

cmd_status() {
    [[ $# -eq 1 ]] || die "Usage: gre-manager status <name>"

    local name="$1"
    load_config "$name"

    echo "Name:          $NAME"
    echo "Enabled:       $ENABLED"
    echo "Local public:  $LOCAL_PUBLIC"
    echo "Remote public: $REMOTE_PUBLIC"
    echo "Local tunnel:  $LOCAL_CIDR"
    echo "Remote tunnel: $REMOTE_TUN_IP"
    echo "MTU:           $MTU"
    echo

    if runtime_is_up "$NAME"; then
        echo "Runtime state: UP"
        echo
        ip -d tunnel show "$NAME" || true
        ip addr show "$NAME" || true
        echo
        echo "Route to remote tunnel IP:"
        ip route get "$REMOTE_TUN_IP" || true
    else
        echo "Runtime state: DOWN"
    fi
}

cmd_test() {
    [[ $# -eq 1 ]] || die "Usage: gre-manager test <name>"

    local name="$1"
    load_config "$name"

    echo "Pinging $REMOTE_TUN_IP through $NAME ..."
    ping -I "$NAME" -c 4 "$REMOTE_TUN_IP"
}

cmd_restore() {
    ensure_dirs
    modprobe ip_gre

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

    echo "ip_gre" > "$MODULE_FILE"

    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Restore GRE tunnels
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
    systemctl enable gre-manager.service

    echo "Installed: $INSTALL_PATH"
    echo "Enabled persistence service: gre-manager.service"
    echo
    echo "Existing enabled tunnels will be restored automatically after reboot."
}

cmd_uninstall_service() {
    need_root

    systemctl disable --now gre-manager.service 2>/dev/null || true
    rm -f "$SERVICE_FILE"
    rm -f "$MODULE_FILE"
    systemctl daemon-reload

    echo "Persistence service removed."
    echo "Tunnel configuration files were kept in $CONFIG_DIR"
}

usage() {
    cat <<'EOF'
GRE Tunnel Manager

Usage:
  gre-manager setup

  gre-manager add <name> <local-public> <remote-public> <local-cidr> <remote-tun-ip> [mtu]
  gre-manager edit <name> <local-public> <remote-public> <local-cidr> <remote-tun-ip> [mtu]
  gre-manager delete <name>

  gre-manager up <name>
  gre-manager down <name>
  gre-manager restart <name>

  gre-manager enable <name>
  gre-manager disable <name>

  gre-manager list
  gre-manager status <name>
  gre-manager test <name>
  gre-manager restore

  gre-manager uninstall-service

Examples on HUB:

  gre-manager add vps1 \
    203.0.113.10 \
    198.51.100.20 \
    10.77.0.1/30 \
    10.77.0.2

  gre-manager add vps2 \
    203.0.113.10 \
    198.51.100.21 \
    10.77.0.5/30 \
    10.77.0.6

Examples on remote VPS1:

  gre-manager add hub \
    198.51.100.20 \
    203.0.113.10 \
    10.77.0.2/30 \
    10.77.0.1

Examples on remote VPS2:

  gre-manager add hub \
    198.51.100.21 \
    203.0.113.10 \
    10.77.0.6/30 \
    10.77.0.5

Notes:
  - Interface names are limited to 15 characters; choose an unused name.
  - Public endpoints and tunnel addresses must be IPv4.
  - Default MTU is 1476 (1500 minus 20 bytes IPv4 and 4 bytes GRE).
  - This manager creates GRE tunnels without keys, checksums or sequencing.
  - GRE uses IP protocol 47.
  - GRE does not encrypt traffic.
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
    umask 077

    case "$command" in
        setup|list|ls|restore|uninstall-service)
            [[ $# -eq 0 ]] || die "Usage: gre-manager $command"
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
            [[ $# -eq 1 ]] || die "Usage: gre-manager up <name>"
            tunnel_up "$1"
            ;;
        down)
            [[ $# -eq 1 ]] || die "Usage: gre-manager down <name>"
            tunnel_down "$1"
            ;;
        restart)
            [[ $# -eq 1 ]] || die "Usage: gre-manager restart <name>"
            tunnel_down "$1"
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
