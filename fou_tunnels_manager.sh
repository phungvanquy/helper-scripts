#!/usr/bin/env bash
set -euo pipefail

# Keep installation self-contained, like the other tunnel managers. Python's
# standard library handles JSON, validation, locking, and transactional changes.
exec python3 - "$0" "$@" <<'PY'
import argparse
import fcntl
import ipaddress
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import uuid


CONFIG_DIR = Path("/etc/fou-manager/tunnels")
RUNTIME_DIR = Path("/run/fou-manager")
INSTALL_PATH = Path("/usr/local/sbin/fou-manager")
SERVICE_FILE = Path("/etc/systemd/system/fou-manager.service")
MODULE_FILE = Path("/etc/modules-load.d/fou-manager.conf")
FIELDS = {"version", "name", "local_public", "remote_public", "local_cidr",
          "remote_tun_ip", "local_port", "remote_port", "mtu", "enabled", "owner"}


class ManagerError(Exception):
    pass


def run(*args):
    command = [str(arg) for arg in args]
    result = subprocess.run(command, text=True, capture_output=True,
                            env={**os.environ, "LC_ALL": "C"})
    if result.returncode:
        detail = result.stderr.strip() or result.stdout.strip()
        raise ManagerError(f"{' '.join(shlex.quote(arg) for arg in command)}: {detail}")
    return result.stdout


def ip_json(*args):
    try:
        value = json.loads(run("ip", "-j", *args))
    except ValueError as error:
        raise ManagerError("iproute2 must support JSON output for link, address, route and fou commands.") from error
    if not isinstance(value, list) or any(not isinstance(row, dict) for row in value):
        raise ManagerError("Unexpected iproute2 JSON output.")
    return value


def valid_name(name):
    if not isinstance(name, str) or not re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9._-]{0,14}", name):
        raise ManagerError("Use an interface name of 1-15 letters, numbers, ., _, -; start with a letter, number or _.")
    if name in {"lo", "tunl0", "gre0", "gretap0", "erspan0", "sit0", "ip6tnl0"}:
        raise ManagerError(f"'{name}' is a reserved interface name.")
    return name


def ipv4(raw):
    if not isinstance(raw, str):
        raise ManagerError("IPv4 addresses must be strings.")
    try:
        address = ipaddress.IPv4Address(raw)
    except ValueError as error:
        raise ManagerError(f"Invalid IPv4 address: {raw}") from error
    # Early Python 3.8 accepted leading zeros. Keep validation consistent with
    # iproute2 and with the canonical addresses used for ownership comparisons.
    if str(address) != raw:
        raise ManagerError(f"Use dotted-decimal IPv4 without leading zeros: {raw}")
    if (address.is_unspecified or address.is_loopback or address.is_multicast
            or address.is_link_local or address.is_reserved or int(address) >> 24 == 0):
        raise ManagerError(f"Use a unicast IPv4 address: {raw}")
    return address


def decimal(raw, label, minimum, maximum):
    if not re.fullmatch(r"[1-9][0-9]{0,4}", str(raw)) or not minimum <= int(raw) <= maximum:
        raise ManagerError(f"{label} must be a decimal number between {minimum} and {maximum}.")
    return int(raw)


def validate(config):
    if not isinstance(config, dict) or set(config) != FIELDS:
        raise ManagerError("Invalid or incomplete configuration fields.")
    if type(config["version"]) is not int or config["version"] != 1:
        raise ManagerError("Unsupported configuration version.")
    valid_name(config["name"])
    local, remote = (ipv4(config[field]) for field in ("local_public", "remote_public"))
    if local == remote:
        raise ManagerError("Local and remote endpoints must be different.")
    raw_cidr = config["local_cidr"]
    if not isinstance(raw_cidr, str) or not re.fullmatch(r"[0-9.]+/([0-9]|[12][0-9]|3[0-2])", raw_cidr):
        raise ManagerError("Local tunnel address must include an IPv4 prefix, e.g. 10.79.0.1/30.")
    try:
        inner = ipaddress.IPv4Interface(raw_cidr)
    except ValueError as error:
        raise ManagerError(f"Invalid tunnel CIDR: {raw_cidr}") from error
    if str(inner) != raw_cidr:
        raise ManagerError(f"Use a tunnel CIDR without leading zeros: {raw_cidr}")
    ipv4(str(inner.ip))
    peer = ipv4(config["remote_tun_ip"])
    if peer == inner.ip or peer not in inner.network:
        raise ManagerError("Tunnel peers must be different addresses in the same subnet (/31 is supported).")
    if inner.network.prefixlen < 31 and any(
            address in (inner.network.network_address, inner.network.broadcast_address)
            for address in (inner.ip, peer)):
        raise ManagerError("Tunnel addresses cannot be the subnet's network or broadcast address.")
    if local in inner.network or remote in inner.network:
        raise ManagerError("The tunnel subnet must not contain either outer endpoint.")
    for key in ("local_port", "remote_port", "mtu"):
        if type(config[key]) is not int:
            raise ManagerError(f"{key} must be an integer.")
    decimal(config["local_port"], "Local UDP port", 1, 65535)
    decimal(config["remote_port"], "Remote UDP port", 1, 65535)
    decimal(config["mtu"], "MTU", 576, 65507)
    if type(config["enabled"]) is not bool:
        raise ManagerError("enabled must be true or false.")
    if not isinstance(config["owner"], str) or not re.fullmatch(r"[0-9a-f]{32}", config["owner"]):
        raise ManagerError("Invalid interface ownership token.")
    return config


def config_path(name):
    return CONFIG_DIR / f"{valid_name(name)}.json"


def state_path(config):
    return RUNTIME_DIR / f"{config['name']}.json"


def load_config(name):
    path = config_path(name)
    try:
        config = validate(json.loads(path.read_text()))
    except (OSError, ValueError, ManagerError) as error:
        raise ManagerError(f"Cannot load {path}: {error}") from error
    if config["name"] != name:
        raise ManagerError(f"Tunnel name in {path} does not match its filename.")
    return config


def stage_file(path, content, mode=0o600):
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    temporary = Path(temporary)
    try:
        with os.fdopen(fd, "w") as stream:
            os.fchmod(stream.fileno(), mode)
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
    except BaseException:
        temporary.unlink(missing_ok=True)
        raise
    return temporary


def atomic_write(path, content, mode=0o600):
    temporary = stage_file(path, content, mode)
    try:
        os.replace(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)


def receiver_key(config):
    return {"port": config["local_port"], "ipproto": 4, "family": "inet",
            "local": config["local_public"], "peer": config["remote_public"],
            "peer_port": config["remote_port"]}


def receiver_args(config):
    return ("port", config["local_port"], "local", config["local_public"],
            "peer", config["remote_public"], "peer_port", config["remote_port"])


def receiver_matches(row, config):
    return (all(row.get(key) == value for key, value in receiver_key(config).items())
            and not row.get("dev") and not row.get("ifindex") and not row.get("gue"))


def link_matches(link, config):
    info = link.get("linkinfo", {})
    data = info.get("info_data", {})
    encap = data.get("encap", {})
    return (link.get("ifalias") == f"fou-manager:{config['owner']}"
            and info.get("info_kind") == "ipip" and data.get("proto") == "ipip"
            and data.get("local") == config["local_public"]
            and data.get("remote") == config["remote_public"]
            and encap.get("type") == "fou" and encap.get("sport") == config["local_port"]
            and encap.get("dport") == config["remote_port"])


def runtime_snapshot(config, links, receivers):
    link = next((row for row in links if row["ifname"] == config["name"]), None)
    if link is not None and not link_matches(link, config):
        raise ManagerError(f"Refusing to change '{config['name']}': interface ownership or FOU settings differ.")
    rows = [row for row in receivers if row.get("family") == "inet"
            and row.get("port") == config["local_port"]]
    receiver = None
    if rows:
        if len(rows) != 1 or not receiver_matches(rows[0], config):
            raise ManagerError(f"UDP receive port {config['local_port']} is used by another FOU/GUE receiver.")
        try:
            state = json.loads(state_path(config).read_text())
        except (OSError, ValueError) as error:
            raise ManagerError(f"UDP receive port {config['local_port']} has no valid ownership record; leaving it untouched.") from error
        if state != {"owner": config["owner"], "receiver": receiver_key(config)}:
            raise ManagerError(f"UDP receive port {config['local_port']} is not owned by this configuration.")
        receiver = rows[0]
    return link, receiver


def check_conflicts(config, old, links, receivers, snapshot):
    for path in sorted(CONFIG_DIR.glob("*.json")):
        if path.stem == config["name"]:
            continue
        try:
            other = load_config(path.stem)
        except ManagerError as error:
            print(f"Warning: {error}", file=sys.stderr)
            continue
        if (other["local_public"], other["remote_public"]) == (config["local_public"], config["remote_public"]):
            raise ManagerError(f"Endpoint pair is already configured by '{other['name']}', including when disabled.")
        if other["local_port"] == config["local_port"]:
            raise ManagerError(f"Local UDP port is already reserved by '{other['name']}', including when disabled.")
    for link in links:
        if old and link == snapshot[0]:
            continue
        if link["ifname"] == config["name"]:
            raise ManagerError(f"Interface '{config['name']}' already exists. Choose an unused name.")
        info = link.get("linkinfo", {})
        data = info.get("info_data", {})
        if (info.get("info_kind") == "ipip"
                and (data.get("local"), data.get("remote")) == (config["local_public"], config["remote_public"])):
            raise ManagerError(f"IPIP endpoint pair is already used by interface '{link['ifname']}'. UDP ports do not distinguish IPIP tunnels.")
    for row in receivers:
        if old and row == snapshot[1]:
            continue
        if row.get("family") == "inet" and row.get("port") == config["local_port"]:
            raise ManagerError(f"Local UDP port {config['local_port']} already has a FOU/GUE receiver; leaving it untouched.")


def check_underlay(config):
    addresses = ip_json("-4", "addr", "show")
    if not any(address.get("local") == config["local_public"]
               for link in addresses for address in link.get("addr_info", [])):
        raise ManagerError(f"Local endpoint {config['local_public']} must already be assigned to this host.")
    routes = ip_json("-4", "route", "get", config["remote_public"], "from", config["local_public"])
    if not routes or any(route.get("dev") == config["name"] for route in routes):
        raise ManagerError("The outer endpoint route must not use this tunnel.")


def create_receiver(config):
    run("ip", "-4", "fou", "add", *receiver_args(config), "ipproto", 4)
    try:
        atomic_write(state_path(config), json.dumps({"owner": config["owner"], "receiver": receiver_key(config)}) + "\n")
    except BaseException:
        run("ip", "-4", "fou", "del", *receiver_args(config))
        raise


def delete_receiver(config):
    run("ip", "-4", "fou", "del", *receiver_args(config))


def prune_state(config):
    # A failed add/enable must not leave a lease that could later be used to
    # adopt somebody else's identical receiver. Keep records for live sockets,
    # including those left behind if rollback itself failed.
    path = state_path(config)
    if not path.exists():
        return
    try:
        state = json.loads(path.read_text())
        receivers = ip_json("-4", "fou", "show")
        expected = state.get("receiver", {})
        if state.get("owner") == config["owner"] and not any(
                expected and all(row.get(key) == value for key, value in expected.items())
                for row in receivers):
            path.unlink()
    except (ManagerError, OSError, ValueError, AttributeError) as error:
        print(f"Warning: could not clean runtime ownership record {path}: {error}", file=sys.stderr)


def create_link(config, up=True):
    name = config["name"]
    run("ip", "link", "add", "name", name, "type", "ipip", "mode", "ipip",
        "local", config["local_public"], "remote", config["remote_public"], "ttl", 64,
        "encap", "fou", "encap-sport", config["local_port"], "encap-dport", config["remote_port"], "encap-csum")
    try:
        run("ip", "link", "set", "dev", name, "alias", f"fou-manager:{config['owner']}")
        run("ip", "-4", "addr", "add", config["local_cidr"], "dev", name)
        run("ip", "link", "set", "dev", name, "mtu", config["mtu"])
        if up:
            run("ip", "link", "set", "dev", name, "up")
    except BaseException:
        run("ip", "link", "del", "dev", name)
        raise


def transition(old, new, active, persist=True):
    """Preflight, change both runtime resources, then commit; undo on failure."""
    config = new or old
    links = ip_json("-d", "link", "show")
    receivers = ip_json("-4", "fou", "show")
    snapshot = runtime_snapshot(old, links, receivers) if old else (None, None)
    if new:
        check_conflicts(new, old, links, receivers, snapshot)
        if active:
            check_underlay(new)
    temporary = None
    if persist and new:
        temporary = stage_file(config_path(new["name"]), json.dumps(new, indent=2) + "\n")
    undo = []
    try:
        if snapshot[0]:
            run("ip", "link", "del", "dev", old["name"])
            undo.append(lambda: create_link(old, up="UP" in snapshot[0].get("flags", [])))
        if snapshot[1]:
            delete_receiver(old)
            undo.append(lambda: create_receiver(old))
        if new and active:
            create_receiver(new)
            undo.append(lambda: delete_receiver(new))
            create_link(new)
            undo.append(lambda: run("ip", "link", "del", "dev", new["name"]))
        if persist:
            if new:
                os.replace(temporary, config_path(new["name"]))
            else:
                config_path(old["name"]).unlink()
    except BaseException:
        print("Change failed; restoring previous runtime state. Saved configuration was not changed.", file=sys.stderr)
        for action in reversed(undo):
            try:
                action()
            except (ManagerError, OSError) as error:
                print(f"Error: rollback failed: {error}", file=sys.stderr)
        raise
    finally:
        if temporary:
            temporary.unlink(missing_ok=True)
        prune_state(config)


def settings(args, old=None):
    local_port = decimal(args.local_port if args.local_port is not None else (old["local_port"] if old else 5555), "Local UDP port", 1, 65535)
    remote_port = decimal(args.remote_port if args.remote_port is not None else (old["remote_port"] if old else local_port), "Remote UDP port", 1, 65535)
    mtu = decimal(args.mtu if args.mtu is not None else (old["mtu"] if old else 1472), "MTU", 576, 65507)
    return validate({"version": 1, "name": args.name, "local_public": args.local_public,
                     "remote_public": args.remote_public, "local_cidr": args.local_cidr,
                     "remote_tun_ip": args.remote_tun_ip, "local_port": local_port,
                     "remote_port": remote_port, "mtu": mtu,
                     "enabled": old["enabled"] if old else True,
                     "owner": old["owner"] if old else uuid.uuid4().hex})


def runtime_state(config, links, receivers):
    link, receiver = runtime_snapshot(config, links, receivers)
    if not config["enabled"]:
        return "disabled" if link is None and receiver is None else "unexpected"
    return "up" if link and receiver and "UP" in link.get("flags", []) else "down"


def setup(source):
    if not shutil.which("systemctl"):
        raise ManagerError("systemd/systemctl is required for setup.")
    # Verify a running systemd manager before installing persistent files.
    run("systemctl", "show", "--property=Version", "--value")
    atomic_write(INSTALL_PATH, source.read_text(), 0o755)
    atomic_write(MODULE_FILE, "fou\nipip\n", 0o644)
    atomic_write(SERVICE_FILE, f"""[Unit]
Description=Restore IPv4-over-FOU tunnels and UDP receivers
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart={INSTALL_PATH} restore
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
""", 0o644)
    run("systemctl", "daemon-reload")
    run("systemctl", "enable", "fou-manager.service")
    print(f"Installed: {INSTALL_PATH}\nEnabled boot persistence: fou-manager.service\nConfigurations: {CONFIG_DIR}")


def dispatch(args, source):
    command = args.command
    if command == "setup":
        setup(source)
    elif command == "uninstall-service":
        run("systemctl", "disable", "--now", "fou-manager.service")
        SERVICE_FILE.unlink(missing_ok=True)
        MODULE_FILE.unlink(missing_ok=True)
        run("systemctl", "daemon-reload")
        print("Persistence removed. Installed command, saved configurations, and running tunnels were kept.")
    elif command in {"add", "edit"}:
        old = load_config(args.name) if command == "edit" else None
        new = settings(args, old)
        if command == "add" and config_path(new["name"]).exists():
            raise ManagerError(f"Tunnel '{new['name']}' already exists. Use edit.")
        transition(old, new, new["enabled"])
        print(f"Saved: {new['name']} ({'up' if new['enabled'] else 'disabled'})")
    elif command in {"up", "restart", "down", "enable", "disable", "delete"}:
        old = load_config(args.name)
        if command in {"up", "restart"} and not old["enabled"]:
            print(f"{old['name']} is disabled. Use: fou-manager enable {old['name']}")
            return
        if command == "delete":
            new = None
        else:
            new = dict(old)
            if command in {"enable", "disable"}:
                new["enabled"] = command == "enable"
        active = command in {"up", "restart", "enable"}
        transition(old, new, active, persist=command not in {"up", "restart", "down"})
        print(f"{command}: {old['name']}")
    elif command == "restore":
        failures = []
        for path in sorted(CONFIG_DIR.glob("*.json")):
            try:
                config = load_config(path.stem)
                if config["enabled"]:
                    transition(config, config, True, persist=False)
                    print(f"Restored: {config['name']}")
            except (ManagerError, OSError) as error:
                print(f"Error restoring {path.stem}: {error}", file=sys.stderr)
                failures.append(path.stem)
        if failures:
            raise ManagerError("Could not restore: " + ", ".join(failures))
    elif command == "list":
        print(f"{'NAME':15} {'STATE':10} {'LOCAL ENDPOINT':22} {'REMOTE ENDPOINT':22} {'TUNNEL':18} MTU")
        links, receivers = ip_json("-d", "link", "show"), ip_json("-4", "fou", "show")
        paths = sorted(CONFIG_DIR.glob("*.json"))
        failed = False
        for path in paths:
            try:
                config = load_config(path.stem)
                state = runtime_state(config, links, receivers)
                local = f"{config['local_public']}:{config['local_port']}"
                remote = f"{config['remote_public']}:{config['remote_port']}"
                print(f"{config['name']:15} {state:10} {local:22} {remote:22} {config['local_cidr']:18} {config['mtu']}")
            except ManagerError as error:
                print(f"{path.stem:15} error      {error}")
                failed = True
        if not paths:
            print("No tunnels configured.")
        if failed:
            raise ManagerError("Some configurations or runtime resources need attention.")
    elif command == "status":
        config = load_config(args.name)
        print(json.dumps({key: value for key, value in config.items() if key != "owner"}, indent=2))
        print("Runtime state: " + runtime_state(config, ip_json("-d", "link", "show"), ip_json("-4", "fou", "show")).upper())
        print("Outer route:")
        print(run("ip", "-4", "route", "get", config["remote_public"], "from", config["local_public"]), end="")
    elif command == "test":
        config = load_config(args.name)
        if runtime_state(config, ip_json("-d", "link", "show"), ip_json("-4", "fou", "show")) != "up":
            raise ManagerError("The managed interface and UDP receiver must both be up before testing.")
        print(run("ping", "-4", "-I", config["name"], "-c", 4, "-W", 2, config["remote_tun_ip"]), end="")


def parser():
    result = argparse.ArgumentParser(prog="fou-manager", description="Manage IPv4 over FOU (IPIP over UDP). No encryption or firewall changes.")
    commands = result.add_subparsers(dest="command", required=True)
    for command in ("add", "edit"):
        sub = commands.add_parser(command, help=f"{command.capitalize()} a tunnel")
        for argument in ("name", "local_public", "remote_public", "local_cidr", "remote_tun_ip"):
            sub.add_argument(argument)
        for argument in ("local_port", "remote_port", "mtu"):
            sub.add_argument(argument, nargs="?")
        sub.epilog = "Add defaults: local port 5555, remote port = local port, MTU 1472. Edit preserves omitted ports/MTU."
    aliases = {"delete": ["del", "remove"], "test": ["ping"], "list": ["ls"]}
    for command in ("up", "down", "restart", "enable", "disable", "delete", "status", "test"):
        sub = commands.add_parser(command, aliases=aliases.get(command, []))
        sub.add_argument("name", type=valid_name)
    for command in ("setup", "list", "restore", "uninstall-service", "help"):
        commands.add_parser(command, aliases=aliases.get(command, []))
    return result


def main(argv, source):
    try:
        cli = parser()
        args = cli.parse_args(argv or ["help"])
        if args.command == "help":
            cli.print_help()
            return 0
        args.command = {"ls": "list", "del": "delete", "remove": "delete", "ping": "test"}.get(args.command, args.command)
        if os.geteuid() != 0:
            raise ManagerError("Please run with sudo/root.")
        os.umask(0o077)
        for directory in (CONFIG_DIR, RUNTIME_DIR):
            directory.mkdir(parents=True, exist_ok=True)
            directory.chmod(0o700)
        with (RUNTIME_DIR / "manager.lock").open("a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                raise ManagerError("Another fou-manager command is running. Try again when it finishes.") from error
            if args.command != "uninstall-service":
                for command in ("ip", "modprobe"):
                    if not shutil.which(command):
                        raise ManagerError(f"Required command is missing: {command}")
                run("modprobe", "fou")
                run("modprobe", "ipip")
                # Check API support before setup installs anything.
                ip_json("-4", "fou", "show")
            dispatch(args, source)
        return 0
    except (ManagerError, OSError) as error:
        print(f"Error: {error}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print("Interrupted.", file=sys.stderr)
        return 130


if __name__ == "__main__":
    sys.exit(main(sys.argv[2:], Path(sys.argv[1]).resolve()))
PY
