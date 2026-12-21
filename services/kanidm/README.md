# Kanidm on home-auth01

This is a rootful system Quadlet with an automatically allocated user namespace. Its persistent `/data` directory is `/opt/quadlet/kanidm` on `home-auth01` (`10.6.13.12`). The `:U` mount option adjusts ownership for the container's user namespace; do not share this directory with another service.

Before running any rootful `UserNS=auto` container on a rebuilt host, reserve an unused subordinate UID and GID range for Podman's `containers` account in both `/etc/subuid` and `/etc/subgid`. Check the existing entries first. The example below reserves 1,048,576 IDs starting at 2,000,000; use different values if that range overlaps any existing allocation. Do not add a second `containers` entry if one already exists.

```bash
sudo cat /etc/subuid /etc/subgid
sudo awk -F: '$2 < 3048576 && ($2 + $3) > 2000000 { print FILENAME ":" $0 }' /etc/subuid /etc/subgid
# Only if there is no containers entry and the overlap check prints nothing:
echo 'containers:2000000:1048576' | sudo tee -a /etc/subuid
echo 'containers:2000000:1048576' | sudo tee -a /etc/subgid
```

Create `/opt/quadlet/kanidm` and copy `files/server.toml` there. Kanidm requires TLS even when a reverse proxy terminates public HTTPS. Keep the private key and Cloudflare API token out of Git. Kanidm's `cert-generate` creates a five-day evaluation certificate and does not renew it; use the Cloudflare DNS-01 and Let's Encrypt setup below for this host.

## Certificate issuance and renewal

On `home-auth01`, enable EPEL if it is not already installed, then install `certbot` and `python3-certbot-dns-cloudflare`. These EPEL setup commands are for RHEL 10; use the matching EPEL release package if the host runs a different major version. Create a Cloudflare API token limited to the `gormantech.com` zone with `Zone:DNS:Edit`. Store it only on the host, in a root-readable file:

```bash
sudo subscription-manager repos --enable "codeready-builder-for-rhel-10-$(uname -m)-rpms"
sudo dnf install https://dl.fedoraproject.org/pub/epel/epel-release-latest-10.noarch.rpm
sudo dnf install certbot python3-certbot-dns-cloudflare
sudo install -d -m 0700 /etc/letsencrypt/credentials
sudoedit /etc/letsencrypt/credentials/cloudflare.ini
# Put this single line in the file: dns_cloudflare_api_token = YOUR_TOKEN
sudo chmod 0600 /etc/letsencrypt/credentials/cloudflare.ini

sudo install -d -m 0700 /opt/quadlet/kanidm
sudo install -m 0644 services/kanidm/files/server.toml /opt/quadlet/kanidm/server.toml
sudo install -d -m 0755 /etc/letsencrypt/renewal-hooks/deploy
sudo install -m 0755 services/kanidm/files/deploy-cert.sh \
  /etc/letsencrypt/renewal-hooks/deploy/kanidm.sh
sudo certbot certonly --dns-cloudflare \
  --dns-cloudflare-credentials /etc/letsencrypt/credentials/cloudflare.ini \
  --dns-cloudflare-propagation-seconds 60 \
  --cert-name auth.gormantech.com -d auth.gormantech.com
sudo openssl x509 -in /opt/quadlet/kanidm/chain.pem -noout -subject -dates
```

The deploy hook copies the issued `fullchain.pem` and `privkey.pem` to Kanidm's configured paths. It also restarts Kanidm after a successful renewal if the service is running. Certbot records the Cloudflare authenticator for future renewals.

If the certificate was issued before the hook was installed, install the hook and run it once with Certbot's lineage path. This copies the existing certificate without requesting another one:

```bash
sudo install -d -m 0755 /etc/letsencrypt/renewal-hooks/deploy
sudo install -m 0755 services/kanidm/files/deploy-cert.sh \
  /etc/letsencrypt/renewal-hooks/deploy/kanidm.sh
sudo env RENEWED_LINEAGE=/etc/letsencrypt/live/auth.gormantech.com \
  /etc/letsencrypt/renewal-hooks/deploy/kanidm.sh
sudo openssl x509 -in /opt/quadlet/kanidm/chain.pem -noout -subject -dates
```

Then enable automatic renewal and test the DNS challenge:

```bash
sudo systemctl enable --now certbot-renew.timer
systemctl list-timers certbot-renew.timer
sudo certbot renew --cert-name auth.gormantech.com --dry-run
```

Install `quadlets/kanidm.container` as `/etc/containers/systemd/kanidm.container`, reload systemd, and start `kanidm.service`:

```bash
sudo install -m 0644 services/kanidm/quadlets/kanidm.container /etc/containers/systemd/kanidm.container
sudo systemctl daemon-reload
sudo systemctl start kanidm.service
```

The unit publishes host port 8443 for the `auth.gormantech.com` reverse proxy. In OPNsense, configure **Services → Caddy Web Server → Reverse Proxy**:

| Section | Field | Value |
| --- | --- | --- |
| Domains | Protocol | `https://` |
| Domains | Domain | `auth.gormantech.com` |
| Domains | Port | Empty (public HTTPS uses 443) |
| Handlers | Domain | `auth.gormantech.com` |
| Handlers | Upstream Protocol | `https://` |
| Handlers | Upstream Domain | `10.6.13.12` |
| Handlers | Upstream Port | `8443` |
| Handlers → Transport | TLS Server Name | `auth.gormantech.com` |
| Handlers → Transport | TLS Insecure Skip Verify | Off |

Edit the existing `auth.gormantech.com` domain and handler if they still point at Keycloak. If the frontend uses a wildcard domain, use its `auth.gormantech.com` subdomain instead. Leave the handler path empty so all Kanidm routes, including OIDC discovery and callbacks, reach the server. Leave TLS Trust Pool unset for the publicly trusted Let's Encrypt certificate. Start without a custom Host header; Kanidm's configured `origin` is the public URL, and Caddy forwards the original host in `X-Forwarded-Host`. Caddy can obtain its own public frontend certificate or use one already configured on OPNsense; the Kanidm VM certificate is for the HTTPS hop from Caddy to Kanidm. The deploy hook restarts Kanidm after renewal so the `:U` mount adjusts file ownership for the new user namespace.

From the OPNsense shell, test the upstream before applying the handler:

```bash
curl --resolve auth.gormantech.com:8443:10.6.13.12 \
  https://auth.gormantech.com:8443/status
```

The response should be `true` without a certificate error. Permit OPNsense to reach TCP/8443 on `home-auth01`.

After applying the handler, test the Caddy route from a local client and load the login page. If the upstream test succeeds but the Caddy route fails, check the Caddy access and error logs and its generated Caddyfile under **Services → Caddy Web Server → Diagnostics** before changing headers.

## Public and private routes

Keep the OPNsense Caddy route for local clients through the firewall's DNS override. Split DNS for Tailscale clients is still to be configured. The public `auth.gormantech.com` route on edge01 uses Traefik with CrowdSec and forwards through the `home2oci` WireGuard tunnel to `10.6.13.12:8443`. Traefik verifies Kanidm's certificate with SNI `auth.gormantech.com` and forwards the original Host header. Both proxies use the same hostname so Kanidm's configured origin and OIDC issuer stay consistent.

In Cloudflare DNS, a DNS-only `*` CNAME may point to the DNS-only `headscale.gormantech.com` record. This sends otherwise unmatched public subdomains to edge01, but Traefik serves only configured hostnames. An explicit `auth` record takes precedence over the wildcard: update it to edge01 or remove it when ready to use the wildcard. Keep Cloudflare proxying off so Traefik's TLS-ALPN-01 certificate challenge reaches edge01. OPNsense Caddy uses a Cloudflare DNS challenge or wildcard certificate, so its renewal does not depend on public traffic reaching home.

Before configuring Tailscale split DNS, test Caddy from a Tailscale client using OPNsense's Tailscale IP `100.64.0.2`:

```bash
curl -fsS -o /dev/null -w 'HTTP %{http_code}\n' \
  --resolve auth.gormantech.com:443:100.64.0.2 \
  https://auth.gormantech.com/status
```

If the test returns HTTP 200, let OPNsense Unbound listen on the Tailscale interface, configure it to answer `auth.gormantech.com` with `100.64.0.2` for Tailscale clients, and add this Headscale split DNS entry under `dns.nameservers` in `services/headscale/files/config.yaml`:

```yaml
split:
  auth.gormantech.com:
    - 100.64.0.2
```

Allow only the intended Tailscale clients to reach OPNsense TCP/443 and UDP/TCP 53 on its Tailscale interface. Local clients continue using the firewall's existing DNS override; Tailscale clients will use Caddy after split DNS is configured. Public DNS continues to reach edge01.

If Kanidm already has data under `/srv/quadlet/kanidm`, stop `kanidm.service` and copy the entire directory to `/opt/quadlet/kanidm` before installing this updated Quadlet. Keep its existing database, certificate, and key together; skip `cert-generate` when migrating existing data. Start the service only after the copy is complete and the new mount path is installed.

If LDAPS is needed later, enable `ldapbindaddress` in `server.toml` and add `PublishPort=3636:3636` to the Quadlet, then limit access with the host firewall.

Kanidm's online backups go to `/opt/quadlet/kanidm/backups`. Copy them off the VM, along with `server.toml` and the TLS material, and test a restore. Backups must be restored with the same Kanidm version. Before an image update, review Kanidm's upgrade instructions and take a backup.
