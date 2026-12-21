# edge01 to home WireGuard tunnel

This tunnel lets the VPS reach Kanidm at `10.6.13.12:8443` through OPNsense. It does not advertise a home subnet to edge01. Traefik on edge01 serves public `auth.gormantech.com` through this tunnel. OPNsense Caddy serves local clients through the firewall's DNS override; split DNS for Tailscale clients is planned.

| Side | Tunnel address | Peer allowed IPs |
| --- | --- | --- |
| edge01 | `10.255.251.1/30` | `10.255.251.2/32`, `10.6.13.12/32` |
| OPNsense | `10.255.251.2/30` | `10.255.251.1/32` |

Confirm that `10.255.251.0/30` does not overlap any existing route or WireGuard tunnel before setup. OPNsense initiates the connection to edge01's public address on UDP/51820. Edge01 does not need to know the home WAN address. No port forward is required on the home WAN.

## OPNsense

1. Under **VPN → WireGuard → Instances**, create an enabled instance named `home2oci`, with listen port `51821` (or another unused local UDP port) and tunnel address `10.255.251.2/30`. Let OPNsense generate its key pair. Copy only its **public** key into Ansible Vault as `vault_home2oci_wireguard_public_key`.
2. Run `ansible/playbooks/deploy-home-wireguard.yml` yourself. It installs `wireguard-tools`, generates the edge01 key pair on edge01, opens UDP/51820 in its `public` firewalld zone, and starts `wg-quick@home2oci`. It does not change Traefik or Kanidm. Allow inbound UDP/51820 in the OCI VCN security list or network security group as well; the host firewall rule alone is insufficient.
3. Read edge01's public key with `sudo cat /etc/wireguard/home2oci.pub`. In OPNsense, create a WireGuard peer with that public key, endpoint set to edge01's **public IP or stable DNS name** and port `51820`, allowed IPs `10.255.251.1/32`, and keepalive `25` seconds. Attach it to the new instance. Do not add `0.0.0.0/0` or a home LAN subnet to either peer.
4. Enable WireGuard, assign its device under **Interfaces → Assignments**, and enable that interface with IPv4 and IPv6 configuration type set to `None` (the WireGuard instance supplies the tunnel address). Give it a distinct name such as `WG_HOME2OCI`.
5. On **Firewall → Rules → WG_HOME2OCI**, add one pass rule: IPv4 TCP, source `10.255.251.1/32`, destination `10.6.13.12/32`, destination port `8443`. Leave every other tunnel destination blocked by the interface's default deny. Do not add an `any` pass rule on the WireGuard group or assigned interface.
6. If `home-auth01` has its own inbound firewall rule for TCP/8443, allow source `10.255.251.1/32` there too. OPNsense is its default gateway, so replies to the VPS tunnel IP return through OPNsense; no home-side source NAT or additional route is needed.

Keep the edge01 private key at `/etc/wireguard/home2oci.key` and the OPNsense private key on OPNsense. Neither belongs in Git or Ansible Vault. A lost private key requires a new public key on the opposite peer.

## Verify before changing the public route

On edge01, check the handshake and exact route:

```bash
sudo wg show home2oci
ip route get 10.6.13.12
curl --resolve auth.gormantech.com:8443:10.6.13.12 \
  https://auth.gormantech.com:8443/status
```

The route should use `home2oci`, and Kanidm should return `true` with a valid certificate. On OPNsense, check **VPN → WireGuard → Status** for a recent handshake and nonzero received bytes, then inspect the `WG_HOME2OCI` firewall rule counters. If the peer sends bytes but receives none, capture UDP/51820 on edge01's WAN interface and verify the OCI ingress rule before troubleshooting the Kanidm firewall rule. Test another home address or port and confirm it is denied before deploying the public Traefik route. If a Traefik container test later fails while the host test works, check Podman's source NAT and OPNsense's rule logs before widening AllowedIPs or firewall rules.

When adding a second service, add only its host `/32` to edge01's WireGuard peer AllowedIPs and create a separate OPNsense firewall rule for its specific port. Review the service's own host firewall separately.
