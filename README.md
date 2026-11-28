# Helper scripts

Reusable server scripts. Deployment guides live in
[Usefull_Resources/VPN](https://github.com/phungvanquy/Usefull_Resources/tree/main/VPN).

| Script | Purpose | Installed command in the examples |
| --- | --- | --- |
| [UDP manager](relays/port-forwarding/udp-manager.sh) | UDP port forwarding for WireGuard, AmneziaWG, and other UDP services | `relay-udp-manager` |
| [TCP/UDP manager](relays/port-forwarding/tcp-udp-manager.sh) | Applies every mapping to both TCP and UDP | `relay-tcp-udp-manager` |
| [IPIP manager](ipip_tunnels_manager.sh) | IPIP tunnels with systemd persistence | `ipip-manager` |
| [IPv4-over-IPv6 manager](ipip6_tunnels_manager.sh) | IPv4 traffic over IPv6 (IPIP6 / 4in6), with systemd persistence | `ipip6-manager` |
| [GRE manager](gre_tunnels_manager.sh) | IPv4 GRE tunnels with systemd persistence | `gre-manager` |
| [FOU manager](fou_tunnels_manager.sh) | IPv4 over UDP, with managed FOU receivers and systemd persistence | `fou-manager` |
| [IPsec manager](ipsec_tunnels_manager.sh) | Layer 3 IPv4 with static ESP-NULL, SHA-256 integrity, and systemd persistence; no IKE or encryption | `ipsec-manager` |

## Quick relay setup

Run on the relay server. These commands need Bash, curl, sudo/root, and a Linux
host with iptables support. The forwarding managers install persistence tooling
through a supported package manager if needed and enable IPv4 forwarding. This
initialization runs even for `help` and `list`.

Create the configuration in your current working directory using the command
for your protocol below. Each command writes a sample file, replacing it if it
already exists. Use one mapping per line.

For UDP, create `port.conf`:

```bash
cat > port.conf <<'EOF'
# Format: NAME|RELAY_PORT|DST_IP|DST_PORT
vpn-origin|51820|198.51.100.20|51820
vpn-backup|51822|198.51.100.20|51820
EOF
```

For TCP/UDP, create `tcp-udp.conf`:

```bash
cat > tcp-udp.conf <<'EOF'
# Format: NAME|RELAY_PORT|DST_IP|DST_PORT
proxy-origin|443|198.51.100.20|443
proxy-backup|8443|198.51.100.20|443
EOF
```

Edit the values before importing, for example with `nano port.conf` or
`nano tcp-udp.conf`.

Edit the names, origin addresses, and ports for your servers. For a tunnel, use
the origin's tunnel address. Either manager accepts either filename or another
path; the manager determines the protocols.

**Import replaces the selected manager's existing mappings.** Include every
mapping you want to keep. For an existing installation, export a backup first
using the commands below.

### WireGuard / AmneziaWG (UDP)

```bash
curl -fL https://raw.githubusercontent.com/phungvanquy/helper-scripts/main/relays/port-forwarding/udp-manager.sh -o udp-manager.sh &&
sudo install -m 0755 udp-manager.sh /usr/local/sbin/relay-udp-manager &&
sudo /usr/local/sbin/relay-udp-manager import ./port.conf
```

### Both TCP and UDP

This manager creates rules for both protocols for every mapping.

```bash
curl -fL https://raw.githubusercontent.com/phungvanquy/helper-scripts/main/relays/port-forwarding/tcp-udp-manager.sh -o tcp-udp-manager.sh &&
sudo install -m 0755 tcp-udp-manager.sh /usr/local/sbin/relay-tcp-udp-manager &&
sudo /usr/local/sbin/relay-tcp-udp-manager import ./tcp-udp.conf
```

The commands above download the current `main` version. The
[deployment guide](https://github.com/phungvanquy/Usefull_Resources/blob/main/VPN/relays/port-forwarding/README.md)
provides downloads pinned to a checked revision.

The managers configure NAT rules. If the server's `FORWARD` chain or cloud
firewall restricts traffic, also allow the service traffic and replies. Configure
VPN clients with the relay's public address and relay port.

## Manage existing mappings

Export a backup, edit your configuration, and import it again:

```bash
sudo /usr/local/sbin/relay-udp-manager export /root/wg-forwards-backup.conf
nano ./port.conf
sudo /usr/local/sbin/relay-udp-manager import ./port.conf
sudo /usr/local/sbin/relay-udp-manager list
```

For both protocols, substitute `/usr/local/sbin/relay-tcp-udp-manager` and your
`tcp-udp.conf` file. Remove a line and import again to remove a mapping. UDP state lives
in `/etc/wg-forward/forwards.conf`; TCP/UDP state lives in
`/etc/port-forward/forwards.conf`. Installing the script does not replace these
files. `import` replaces the selected manager's mappings; export before importing
if you need to keep the current configuration.

Verify mappings and traffic on the relay:

```bash
sudo iptables -t nat -L PREROUTING -n -v --line-numbers
sudo iptables -t nat -L POSTROUTING -n -v --line-numbers
sudo iptables -L FORWARD -n -v --line-numbers
```

## IPIP tunnels

Install on both endpoints (requires systemd and kernel IPIP support):

```bash
curl -fL https://raw.githubusercontent.com/phungvanquy/helper-scripts/main/ipip_tunnels_manager.sh -o ipip-manager.sh &&
sudo bash ipip-manager.sh setup
```

Then follow the
[IPIP guide](https://github.com/phungvanquy/Usefull_Resources/blob/main/VPN/relays/tunnels/ipip/README.md)
to add both endpoints, allow IP protocol 4, and verify peer connectivity before
forwarding traffic through the tunnel.

Edit a saved tunnel interactively with either of these commands. Running
`edit` without a name presents a numbered tunnel list; press Enter at any field
to keep its current value.

```bash
sudo ipip-manager edit
sudo ipip-manager edit vps1
```

## IPv4 over IPv6 (IPIP6)

Install on **both** Linux endpoints with Bash, curl, sudo/root, iproute2,
Python 3, kmod (`modprobe`), systemd, and kernel `ip6_tunnel` support. Install
`ping` for the peer tests. Python uses only its standard library.

```bash
curl -fL https://raw.githubusercontent.com/phungvanquy/helper-scripts/main/ipip6_tunnels_manager.sh -o ipip6-manager.sh && sudo bash ipip6-manager.sh setup
```

This installs `/usr/local/sbin/ipip6-manager` and enables
`ipip6-manager.service` to restore enabled tunnels after reboot. Saved
configurations live in `/etc/ipip6-manager/tunnels/`.

Replace the documentation IPv6 addresses below with your servers' reachable
IPv6 addresses. The local endpoint must already be assigned to the host.
Choose unused interface names and an IPv4 subnet that does not overlap
existing routes. On the relay:

```bash
sudo ipip6-manager add origin6 \
  2001:db8:1::10 2001:db8:2::20 10.78.0.1/30 10.78.0.2
```

On the origin:

```bash
sudo ipip6-manager add relay6 \
  2001:db8:2::20 2001:db8:1::10 10.78.0.2/30 10.78.0.1
```

Permit IPv6 Next Header 4, ICMPv6, and the inner IPv4 traffic in host/provider
firewalls. Then run `sudo ipip6-manager test origin6` on the relay and
`sudo ipip6-manager test relay6` on the origin. Forward client traffic to the
origin's private IPv4 tunnel address, `10.78.0.2`.

The manager configures tunnel interfaces and persistence. It does not configure
firewall rules or IP forwarding, and the tunnel provides no encryption or
authentication. The default inner MTU is 1460 for a 1500-byte IPv6 path, with
`encaplimit none`; lower it on both ends for a smaller path MTU.

The installer above downloads the current `main` version. The
[IPv4-over-IPv6 guide](https://github.com/phungvanquy/Usefull_Resources/blob/main/VPN/relays/tunnels/ipip6/README.md)
provides a pinned download, manual setup, firewall/forwarding examples, and
diagnostics.

## GRE tunnels

Install on **both** Linux endpoints with Bash, curl, sudo/root, iproute2,
kmod (`modprobe`), systemd, and kernel `ip_gre` support. Install `ping` for
peer tests.

```bash
curl -fL https://raw.githubusercontent.com/phungvanquy/helper-scripts/main/gre_tunnels_manager.sh -o gre-manager.sh && sudo bash gre-manager.sh setup
```

This installs `/usr/local/sbin/gre-manager` and enables `gre-manager.service`
to restore enabled tunnels after reboot. Saved configurations live in
`/etc/gre-manager/tunnels/`.

Replace the documentation addresses with your servers' reachable IPv4
addresses; the local outer address must already be assigned to the host.
Choose unused interface names and an inner subnet, especially if also running
IPIP. On the relay:

```bash
sudo gre-manager add origin \
  203.0.113.10 198.51.100.20 10.77.0.1/30 10.77.0.2
```

On the origin:

```bash
sudo gre-manager add relay \
  198.51.100.20 203.0.113.10 10.77.0.2/30 10.77.0.1
```

Allow **IP protocol 47 (GRE)** between the outer addresses in host/provider
firewalls, plus the required inner traffic. GRE has no TCP or UDP port. Then
run `sudo gre-manager test origin` on the relay and `sudo gre-manager test relay`
on the origin before forwarding traffic to `10.77.0.2`. The manager does not
change firewall rules or IP forwarding, and GRE provides no encryption.

The installer above downloads the current `main` version. The
[GRE guide](https://github.com/phungvanquy/Usefull_Resources/blob/main/VPN/relays/tunnels/gre/README.md)
provides a pinned download, management commands, firewall/forwarding examples,
MTU guidance, and diagnostics.

## FOU tunnels (IPv4 over UDP)

Install on **both** Linux endpoints with Bash, curl, sudo/root, Python 3.8 or
newer, iproute2 with JSON support for `ip fou show`, kmod (`modprobe`), systemd,
and kernel `fou` and `ipip` support. Install `ping` for peer tests. Python uses
only its standard library.

```bash
curl -fL https://raw.githubusercontent.com/phungvanquy/helper-scripts/main/fou_tunnels_manager.sh -o fou-manager.sh && sudo bash fou-manager.sh setup
```

This installs `/usr/local/sbin/fou-manager` and enables `fou-manager.service`
to restore enabled tunnels and their UDP receivers after reboot. Saved
configurations live in `/etc/fou-manager/tunnels/`.

Replace the documentation addresses with your servers' reachable IPv4
addresses; the local outer address must already be assigned to the host.
Choose unused interface names, UDP ports, and an inner subnet. On the relay:

```bash
sudo fou-manager add originf \
  203.0.113.10 198.51.100.20 10.79.0.1/30 10.79.0.2 5555 6666
```

On the origin, reverse the addresses and ports:

```bash
sudo fou-manager add relayf \
  198.51.100.20 203.0.113.10 10.79.0.2/30 10.79.0.1 6666 5555
```

Allow UDP from the peer to port 5555 on the relay and port 6666 on the origin,
plus the required inner traffic. Then run `sudo fou-manager test originf` on
the relay and `sudo fou-manager test relayf` on the origin before forwarding
traffic to `10.79.0.2`. The manager does not change firewall rules or IP
forwarding. FOU provides no encryption or authentication.

The installer above downloads the current `main` version. The
[FOU guide](https://github.com/phungvanquy/Usefull_Resources/blob/main/VPN/relays/tunnels/fou/README.md)
provides a pinned download, management commands, firewall/forwarding examples,
MTU guidance, and diagnostics.

## Raw IPsec tunnels (Layer 3 only)

Install on **both** Linux endpoints with Bash, curl, sudo/root, Python 3.8 or
newer, iproute2, kmod (`modprobe`), systemd, and Linux 5.1+ with XFRM interfaces,
ESP-NULL, and HMAC-SHA-256 support. Install `ping` for peer tests. Python uses
only its standard library.

```bash
curl -fL https://raw.githubusercontent.com/phungvanquy/helper-scripts/main/ipsec_tunnels_manager.sh -o ipsec-manager.sh && sudo bash ipsec-manager.sh setup
```

This installs `/usr/local/sbin/ipsec-manager` and enables
`ipsec-manager.service` to restore enabled tunnels after reboot. Saved
configurations, including authentication keys, live in the root-only directory
`/etc/ipsec-manager/tunnels/`.

Generate one authentication key on the relay:

```bash
sudo ipsec-manager keygen /root/ipsec-peer.key
```

Securely copy that same file to `/root/ipsec-peer.key` on the origin. Keep it
owned by root with mode 0600 on both hosts. Replace the documentation addresses
below with your servers' reachable IPv4 addresses; the local outer address
must already be assigned outside the managed tunnel. Choose unused interface
names and an inner subnet. On the relay:

```bash
sudo ipsec-manager add origin \
  203.0.113.10 198.51.100.20 10.80.0.1/30 10.80.0.2 \
  --key-file /root/ipsec-peer.key
```

On the origin, reverse the addresses:

```bash
sudo ipsec-manager add relay \
  198.51.100.20 203.0.113.10 10.80.0.2/30 10.80.0.1 \
  --key-file /root/ipsec-peer.key
```

Allow **IP protocol 50 (ESP)** between the outer addresses in host/provider
firewalls, plus the required inner traffic. Then run `sudo ipsec-manager test origin`
on the relay and `sudo ipsec-manager test relay` on the origin. The manager
does not change firewall rules or IP forwarding. Forwarded clients
must be SNATed to the relay's tunnel address to match the protected addresses.

ESP-NULL authenticates packets without encrypting their contents. Keys are
managed manually, and IPsec anti-replay is disabled. There is no IKE daemon,
UDP encapsulation, or NAT traversal; UDP ports 500/4500 are not needed.

The installer above downloads the current `main` version. The
[IPsec guide](https://github.com/phungvanquy/Usefull_Resources/blob/main/VPN/relays/tunnels/ipsec/README.md)
provides a pinned download, management commands, firewall/forwarding examples,
MTU guidance, and diagnostics.

## Maintenance

The forwarding scripts were copied without behavior changes from
Usefull_Resources commit `41dbdcb5a6d684b6a83472e302389ab979399980`. When updating them,
also update the matching copies and pinned download revision in its VPN guide.

The IPIP6 manager was copied without behavior changes from Usefull_Resources
commit `574a518131a2b821e73cb9ded4ce8ad325c70b96`. Keep it synchronized with
`VPN/relays/tunnels/ipip6/manager.sh` and update the pinned download revision in
the IPv4-over-IPv6 guide when changing it.

The FOU manager was copied without behavior changes from Usefull_Resources
commit `900ce5ca0ecee1324220dfbaf083fbd00ebe3ede`. Keep it synchronized with
`VPN/relays/tunnels/fou/manager.sh` and update the pinned download revision in
the FOU guide when changing it.

The GRE manager was copied without behavior changes from Usefull_Resources
commit `09c11f799326591ba7408e3c3028f66eecdc4704`. Keep it synchronized with
`VPN/relays/tunnels/gre/manager.sh` and update the pinned download revision in
the GRE guide when changing it.

The IPsec manager was copied without behavior changes from Usefull_Resources
commit `63211c3ebd259a13bd851383189a6c1103934163`. Keep it synchronized with
`VPN/relays/tunnels/ipsec/manager.sh` and update the pinned download revision in
the IPsec guide when changing it.
