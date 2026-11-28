#!/usr/bin/env bash
set -euo pipefail

# Self-contained Linux XFRM manager; only Python's standard library is used.
exec python3 - "$0" "$@" <<'PY'
import argparse
import fcntl
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import shlex
import secrets
import stat
import subprocess
import sys
import tempfile
import uuid


CONFIG_DIR = Path("/etc/ipsec-manager/tunnels")
RUNTIME_DIR = Path("/run/ipsec-manager")
INSTALL_PATH = Path("/usr/local/sbin/ipsec-manager")
SERVICE_FILE = Path("/etc/systemd/system/ipsec-manager.service")
MODULE_FILE = Path("/etc/modules-load.d/ipsec-manager.conf")
FIELDS = {"version", "name", "local_public", "remote_public", "local_cidr",
          "remote_tun_ip", "if_id", "psk", "mtu", "enabled", "owner"}


class ManagerError(Exception):
    pass


def run(*args, input_text=None, redact=None):
    command = [str(arg) for arg in args]
    result = subprocess.run(command, input=input_text, text=True, capture_output=True,
                            env={**os.environ, "LC_ALL": "C"})
    if result.returncode:
        detail = result.stderr.strip() or result.stdout.strip()
        if redact:
            detail = detail.replace(redact, "[redacted]")
        raise ManagerError(f"{' '.join(shlex.quote(arg) for arg in command)}: {detail}")
    return result.stdout


def ip_json(*args):
    try:
        value = json.loads(run("ip", "-j", *args))
    except ValueError as error:
        raise ManagerError("iproute2 must support JSON output for link, address and route commands.") from error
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
    if not re.fullmatch(r"[1-9][0-9]{0,9}", str(raw)) or not minimum <= int(raw) <= maximum:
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
        raise ManagerError("Local tunnel address must include an IPv4 prefix, e.g. 10.80.0.1/30.")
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
    for key in ("if_id", "mtu"):
        if type(config[key]) is not int:
            raise ManagerError(f"{key} must be an integer.")
    decimal(config["if_id"], "XFRM interface ID", 1, 4294967295)
    decimal(config["mtu"], "MTU", 576, 65000)
    if not isinstance(config["psk"], str) or not re.fullmatch(r"[0-9a-f]{64}", config["psk"]):
        raise ManagerError("The authentication key must contain exactly 64 hexadecimal characters (32 bytes).")
    if type(config["enabled"]) is not bool:
        raise ManagerError("enabled must be true or false.")
    if not isinstance(config["owner"], str) or not re.fullmatch(r"[0-9a-f]{32}", config["owner"]):
        raise ManagerError("Invalid interface ownership token.")
    return config


def config_path(name):
    return CONFIG_DIR / f"{valid_name(name)}.json"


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


def read_key(path):
    # Do not follow symlinks or block on FIFOs, and never put key data in errors.
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o077:
            raise ManagerError("The key file must be a regular file owned by the current user, with mode 0600 or 0400.")
        raw = stream.read(66)
    if not re.fullmatch(rb"[0-9a-fA-F]{64}\n?", raw):
        raise ManagerError("The key file must contain 64 hexadecimal characters and an optional final newline.")
    return raw.decode("ascii").strip().lower()


def keygen(path):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as stream:
        stream.write(secrets.token_hex(32) + "\n")
    print(f"Created key file: {path}. Securely copy the same file to the other peer.")


def identifier(text):
    # Identifiers are public labels, not cryptographic keys. Bit 8 excludes
    # reserved SPI values 0-255; reversing endpoints gives the reverse SPI.
    return int.from_bytes(hashlib.sha256(text.encode("ascii")).digest()[:4], "big") | 0x100


def reqid(config):
    return identifier("ipsec-manager-owner:" + config["owner"])


def states(config):
    local, remote = config["local_public"], config["remote_public"]
    return [{"src": src, "dst": dst, "proto": "esp",
             "spi": identifier(f"ipsec-manager-esp:{src}>{dst}"),
             "reqid": reqid(config), "mode": "tunnel", "if_id": config["if_id"]}
            for src, dst in ((local, remote), (remote, local))]


def policies(config):
    local = str(ipaddress.IPv4Interface(config["local_cidr"]).ip) + "/32"
    remote = config["remote_tun_ip"] + "/32"
    forward, reverse = states(config)
    # Linux reserves the low three index bits for the policy direction.
    base = (reqid(config) & 0x1fffffff) << 3
    return [{"src": src, "dst": dst, "dir": direction, "index": base | number,
             "if_id": config["if_id"], "template": state}
            for direction, number, src, dst, state in (
                ("out", 1, local, remote, forward),
                ("in", 0, remote, local, reverse),
                ("fwd", 2, remote, local, reverse))]


def xfrm_rows(kind):
    # iproute2's XFRM commands do not consistently implement -j. Each -o row
    # is one object. 'nokeys' prevents keys from entering diagnostics at all.
    output = run("ip", "-s", "-o", "xfrm", kind, "list", "nokeys" if kind == "state" else "nosock")
    rows = []
    for line in output.splitlines():
        if not line.strip():
            continue
        raw = line.replace("\\", " ")
        row = {"raw": raw}
        for field in ("src", "dst", "proto", "mode", "dir", "action", "level"):
            match = re.search(r"\b" + field + r" (\S+)", raw)
            if match:
                row[field] = match[1]
        for field in ("spi", "reqid", "if_id", "index"):
            match = re.search(r"\b" + field + r" (0x[0-9a-fA-F]+|[0-9]+)", raw)
            if match:
                row[field] = int(match[1], 0)
        match = re.search(r"\btmpl src (\S+) dst (\S+)", raw)
        if match:
            row["tmpl_src"], row["tmpl_dst"] = match.groups()
        if "src" not in row or "dst" not in row:
            raise ManagerError("Cannot parse iproute2 XFRM output; refusing to change resources.")
        rows.append(row)
    return rows


def state_id(state):
    # Kernel SA lookup is by destination, protocol and SPI, not by source.
    return state.get("dst"), state.get("proto"), state.get("spi")


def state_matches(row, expected):
    return (all(row.get(key) == value for key, value in expected.items())
            and "enc ecb(cipher_null) <<Keys hidden>>" in row["raw"]
            and "auth-trunc hmac(sha256) <<Keys hidden>> 128" in row["raw"]
            and re.search(r"\breplay-window 0\b", row["raw"]) is not None
            and "oseq-may-wrap" in row["raw"])


def policy_matches(row, expected):
    template = expected["template"]
    return (all(row.get(key) == value for key, value in expected.items() if key != "template")
            and all(row.get(key) == template[key] for key in ("proto", "spi", "reqid", "mode"))
            and row.get("tmpl_src") == template["src"] and row.get("tmpl_dst") == template["dst"]
            and row.get("action") == "allow" and row.get("level") == "required"
            and len(re.findall(r"\btmpl\b", row["raw"])) == 1)


def runtime_snapshot(config, links, state_rows, policy_rows):
    link = owned_link(config, links)
    owned_states, owned_policies = [], []
    for expected in states(config):
        matching = [row for row in state_rows if state_id(row) == state_id(expected)]
        if matching and (len(matching) != 1 or not state_matches(matching[0], expected)):
            raise ManagerError("ESP state identity is occupied by different or unmanaged settings.")
        owned_states.extend(matching)
    for expected in policies(config):
        matching = [row for row in policy_rows if row.get("index") == expected["index"]]
        if matching and (len(matching) != 1 or not policy_matches(matching[0], expected)):
            raise ManagerError("XFRM policy index is occupied by different or unmanaged settings.")
        owned_policies.extend(matching)
    if any(row.get("if_id") == config["if_id"] and row not in owned_states + owned_policies
           for row in state_rows + policy_rows):
        raise ManagerError("The XFRM interface ID is used by additional unmanaged states or policies.")
    return link, owned_states, owned_policies


def check_xfrm_conflicts(config, state_rows, policy_rows, snapshot):
    ids = {state_id(state) for state in states(config)}
    indices = {policy["index"] for policy in policies(config)}
    for row in state_rows:
        if row not in snapshot[1] and (state_id(row) in ids or row.get("if_id") == config["if_id"]):
            raise ManagerError("An ESP SPI or XFRM ID is already used by another state.")
    for row in policy_rows:
        if row not in snapshot[2] and (row.get("index") in indices or row.get("if_id") == config["if_id"]):
            raise ManagerError("An XFRM policy index or interface ID is already in use.")


def state_args(state):
    return ("src", state["src"], "dst", state["dst"], "proto", "esp", "spi", hex(state["spi"]))


def add_state(config, state):
    command = ("xfrm", "state", "add", *state_args(state), "reqid", state["reqid"], "mode", "tunnel",
               "if_id", config["if_id"], "replay-window", 0, "extra-flag", "oseq-may-wrap",
               "enc", "ecb(cipher_null)", "", "auth-trunc", "hmac(sha256)", "0x" + config["psk"], 128)
    # ip's batch parser accepts an empty quoted NULL-cipher key. The real HMAC
    # key goes through stdin, never argv, and is redacted from any batch error.
    line = " ".join('""' if word == "" else str(word) for word in command) + "\n"
    run("ip", "-batch", "-", input_text=line, redact=config["psk"])


def add_policy(policy):
    state = policy["template"]
    run("ip", "xfrm", "policy", "add", "src", policy["src"], "dst", policy["dst"],
        "dir", policy["dir"], "index", policy["index"], "if_id", policy["if_id"],
        "tmpl", *state_args(state), "reqid", state["reqid"], "mode", "tunnel", "level", "required")


def link_matches(link, config):
    info = link.get("linkinfo", {})
    value = info.get("info_data", {}).get("if_id", 0)
    if isinstance(value, str):
        value = int(value, 0)
    return (info.get("info_kind") == "xfrm" and value == config["if_id"]
            and link.get("ifalias") == f"ipsec-manager:{config['owner']}")


def owned_link(config, links):
    link = next((row for row in links if row["ifname"] == config["name"]), None)
    if link is not None and not link_matches(link, config):
        raise ManagerError(f"Refusing to change '{config['name']}': XFRM type, ID or ownership differs.")
    return link


def preflight(config, old, links, active):
    network = ipaddress.IPv4Interface(config["local_cidr"]).network
    for path in sorted(CONFIG_DIR.glob("*.json")):
        if path.stem == config["name"]:
            continue
        try:
            other = load_config(path.stem)
        except ManagerError as error:
            print(f"Warning: {error}", file=sys.stderr)
            continue
        if other["if_id"] == config["if_id"]:
            raise ManagerError(f"XFRM ID is reserved by '{other['name']}', including when disabled.")
        if (other["local_public"], other["remote_public"]) == (config["local_public"], config["remote_public"]):
            raise ManagerError(f"Endpoint pair is already configured by '{other['name']}'.")
        if network.overlaps(ipaddress.IPv4Interface(other["local_cidr"]).network):
            raise ManagerError(f"Tunnel subnet overlaps '{other['name']}'.")
    for link in links:
        if old and link["ifname"] == old["name"]:
            owned_link(old, [link])
            continue
        if link["ifname"] == config["name"]:
            raise ManagerError(f"Interface '{config['name']}' already exists.")
        info = link.get("linkinfo", {})
        value = info.get("info_data", {}).get("if_id", 0)
        if isinstance(value, str):
            value = int(value, 0)
        if info.get("info_kind") == "xfrm" and value == config["if_id"]:
            raise ManagerError(f"XFRM ID is already used by '{link['ifname']}'.")
    if not active:
        return
    addresses = ip_json("-4", "addr", "show")
    assigned = False
    for link in addresses:
        # Rebuilding this interface removes its addresses. They cannot serve
        # as the new tunnel's outer source, even though route lookup works now.
        if old and link["ifname"] == old["name"]:
            continue
        for address in link.get("addr_info", []):
            assigned |= address.get("local") == config["local_public"]
            subnet = ipaddress.IPv4Network(f"{address['local']}/{address['prefixlen']}", strict=False)
            if network.overlaps(subnet):
                raise ManagerError(f"Tunnel subnet overlaps an address on '{link['ifname']}'.")
    if not assigned:
        raise ManagerError("The local outer IPv4 address must already be assigned outside this tunnel.")
    routes = ip_json("-4", "route", "get", config["remote_public"], "from", config["local_public"])
    if not routes or any(row.get("dev") == config["name"] for row in routes):
        raise ManagerError("The remote outer address must be reachable outside this tunnel.")


def create_link(config):
    name = config["name"]
    run("ip", "link", "add", "name", name, "type", "xfrm", "if_id", config["if_id"])
    try:
        run("ip", "link", "set", "dev", name, "alias", f"ipsec-manager:{config['owner']}")
        run("ip", "-4", "addr", "add", config["local_cidr"], "dev", name)
        run("ip", "link", "set", "dev", name, "mtu", config["mtu"], "up")
    except BaseException:
        run("ip", "link", "del", "dev", name)
        raise


def start(config):
    create_link(config)
    for state in states(config):
        add_state(config, state)
    for policy in policies(config):
        add_policy(policy)


def stop(config):
    link, state_rows, policy_rows = runtime_snapshot(config, ip_json("-d", "link", "show"),
                                                    xfrm_rows("state"), xfrm_rows("policy"))
    for policy in policy_rows:
        run("ip", "xfrm", "policy", "delete", "index", policy["index"], "dir", policy["dir"], "if_id", config["if_id"])
    for state in state_rows:
        run("ip", "xfrm", "state", "delete", *state_args(state))
    if link:
        run("ip", "link", "del", "dev", config["name"])


def transition(old, new, active, persist=True):
    links = ip_json("-d", "link", "show")
    state_rows, policy_rows = xfrm_rows("state"), xfrm_rows("policy")
    snapshot = runtime_snapshot(old, links, state_rows, policy_rows) if old else (None, [], [])
    previous = any(snapshot)
    if new:
        preflight(new, old, links, active)
        check_xfrm_conflicts(new, state_rows, policy_rows, snapshot)
    temporary = None
    if persist and new:
        temporary = stage_file(config_path(new["name"]), json.dumps(new, indent=2) + "\n")
    new_attempted = False
    try:
        if old:
            stop(old)
        if new and active:
            new_attempted = True
            start(new)
        if persist:
            if new:
                os.replace(temporary, config_path(new["name"]))
            else:
                config_path(old["name"]).unlink()
    except BaseException:
        print("Change failed; restoring previous runtime settings. Saved configuration was not changed.", file=sys.stderr)
        try:
            if new_attempted or old:
                stop(new if new_attempted else old)
            if previous:
                start(old)
        except (ManagerError, OSError) as error:
            print(f"Error: rollback failed: {error}. Run restore after fixing the cause.", file=sys.stderr)
        raise
    finally:
        if temporary:
            temporary.unlink(missing_ok=True)


def settings(args, old=None):
    if not old and not args.psk_file:
        raise ManagerError("add requires --key-file. Create one with ipsec-manager keygen <path>.")
    return validate({
        "version": 1, "name": args.name, "local_public": args.local_public,
        "remote_public": args.remote_public, "local_cidr": args.local_cidr,
        "remote_tun_ip": args.remote_tun_ip,
        "if_id": decimal(args.if_id if args.if_id is not None else
                         (old["if_id"] if old else secrets.randbelow(2147483647) + 1), "XFRM ID", 1, 4294967295),
        "mtu": decimal(args.mtu if args.mtu is not None else (old["mtu"] if old else 1400), "MTU", 576, 65000),
        "psk": read_key(args.psk_file) if args.psk_file else old["psk"],
        "enabled": old["enabled"] if old else True, "owner": old["owner"] if old else uuid.uuid4().hex,
    })


def runtime_state(config):
    snapshot = runtime_snapshot(config, ip_json("-d", "link", "show"), xfrm_rows("state"), xfrm_rows("policy"))
    link, state_rows, policy_rows = snapshot
    if not config["enabled"]:
        return "disabled" if not any(snapshot) else "unexpected"
    return "up" if link and "UP" in link.get("flags", []) and len(state_rows) == 2 and len(policy_rows) == 3 else "down"


def setup(source):
    run("systemctl", "show", "--property=Version", "--value")
    atomic_write(INSTALL_PATH, source.read_text(), 0o755)
    atomic_write(MODULE_FILE, "xfrm_interface\n", 0o644)
    atomic_write(SERVICE_FILE, f"""[Unit]
Description=Restore static Layer 3 ESP-NULL tunnels
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart={INSTALL_PATH} restore
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
""", 0o644)
    run("systemctl", "daemon-reload")
    run("systemctl", "reenable", "ipsec-manager.service")
    print(f"Installed: {INSTALL_PATH}\nEnabled boot persistence: ipsec-manager.service\nConfigurations: {CONFIG_DIR}")


def dispatch(args, source):
    command = args.command
    if command == "setup":
        setup(source)
    elif command == "uninstall-service":
        run("systemctl", "disable", "--now", "ipsec-manager.service")
        # setup enables without starting; stop tunnels even if the unit was inactive.
        dispatch(argparse.Namespace(command="stop-all"), source)
        SERVICE_FILE.unlink(missing_ok=True)
        MODULE_FILE.unlink(missing_ok=True)
        run("systemctl", "daemon-reload")
        print("Persistence removed and managed tunnels stopped. Saved configurations and the command were kept.")
    elif command in {"add", "edit"}:
        old = load_config(args.name) if command == "edit" else None
        if command == "add" and config_path(args.name).exists():
            raise ManagerError(f"Tunnel '{args.name}' already exists. Use edit.")
        new = settings(args, old)
        transition(old, new, new["enabled"])
        print(f"Saved: {new['name']} ({'up; use test to check the peer' if new['enabled'] else 'disabled'})")
    elif command in {"up", "restart", "down", "enable", "disable", "delete"}:
        old = load_config(args.name)
        if command in {"up", "restart"} and not old["enabled"]:
            print(f"{old['name']} is disabled. Use: ipsec-manager enable {old['name']}")
            return
        new = None if command == "delete" else dict(old)
        if command in {"enable", "disable"}:
            new["enabled"] = command == "enable"
        transition(old, new, command in {"up", "restart", "enable"},
                   persist=command in {"enable", "disable", "delete"})
        print(f"{command}: {old['name']}")
    elif command in {"restore", "stop-all"}:
        failed = []
        for path in sorted(CONFIG_DIR.glob("*.json")):
            try:
                config = load_config(path.stem)
                if command == "stop-all" or config["enabled"]:
                    transition(config, config, command == "restore", persist=False)
            except (ManagerError, OSError) as error:
                print(f"Error: {path.stem}: {error}", file=sys.stderr)
                failed.append(path.stem)
        if failed:
            raise ManagerError("Some tunnels need attention: " + ", ".join(failed))
    elif command == "list":
        print(f"{'NAME':15} {'STATE':12} {'LOCAL OUTER':15} {'REMOTE OUTER':15} {'TUNNEL':18} MTU")
        failed = False
        for path in sorted(CONFIG_DIR.glob("*.json")):
            try:
                config = load_config(path.stem)
                print(f"{config['name']:15} {runtime_state(config):12} {config['local_public']:15} "
                      f"{config['remote_public']:15} {config['local_cidr']:18} {config['mtu']}")
            except (ManagerError, OSError) as error:
                print(f"{path.stem:15} error: {error}")
                failed = True
        if failed:
            raise ManagerError("Some configurations or runtime resources need attention.")
    elif command == "status":
        config = load_config(args.name)
        print(json.dumps({key: value for key, value in config.items() if key not in {"psk", "owner"}}, indent=2))
        print("Configured ESP: NULL encryption; HMAC-SHA-256 integrity")
        print("Key management: manual; IKE and IPsec anti-replay are disabled")
        print("Runtime state: " + runtime_state(config).upper())
        print("ESP states (keys hidden):")
        for row in xfrm_rows("state"):
            if row.get("reqid") == reqid(config):
                print(row["raw"])
    elif command == "test":
        config = load_config(args.name)
        state = runtime_state(config)
        if state != "up":
            raise ManagerError("Bring up the enabled tunnel before testing.")
        print(run("ping", "-4", "-I", config["name"], "-c", 4, "-W", 2, config["remote_tun_ip"]), end="")


def parser():
    result = argparse.ArgumentParser(prog="ipsec-manager", description="Layer 3 IPv4 tunnels using static Linux ESP-NULL and SHA-256 integrity. No IKE daemon, data encryption, or IPsec anti-replay.")
    commands = result.add_subparsers(dest="command", required=True)
    for command in ("add", "edit"):
        sub = commands.add_parser(command)
        for argument in ("name", "local_public", "remote_public", "local_cidr", "remote_tun_ip"):
            sub.add_argument(argument)
        sub.add_argument("--key-file", "--psk-file", dest="psk_file", type=Path,
                         help="Protected file containing a 64-character hex authentication key; required for add")
        sub.add_argument("--if-id", help="Unique local XFRM ID (default: generated; need not match the peer)")
        sub.add_argument("--mtu", help="Inner MTU (default: 1400); edit preserves omitted settings")
    aliases = {"delete": ["del", "remove"], "test": ["ping"], "list": ["ls"]}
    for command in ("up", "down", "restart", "enable", "disable", "delete", "status", "test"):
        sub = commands.add_parser(command, aliases=aliases.get(command, []))
        sub.add_argument("name", type=valid_name)
    for command in ("setup", "list", "restore", "stop-all", "uninstall-service", "help"):
        commands.add_parser(command, aliases=aliases.get(command, []))
    commands.add_parser("keygen").add_argument("path", type=Path)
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
        if args.command == "keygen":
            keygen(args.path)
            return 0
        for directory in (CONFIG_DIR, RUNTIME_DIR):
            directory.mkdir(parents=True, exist_ok=True)
            directory.chmod(0o700)
        with (RUNTIME_DIR / "manager.lock").open("a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                raise ManagerError("Another ipsec-manager command is running.") from error
            if args.command in {"setup", "add", "edit", "up", "restart", "enable", "restore"}:
                run("modprobe", "xfrm_interface")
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
