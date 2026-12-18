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

After applying the handler, check `https://auth.gormantech.com/status` and load the login page. If the upstream test succeeds but the public route fails, check the Caddy access and error logs and its generated Caddyfile under **Services → Caddy Web Server → Diagnostics** before changing headers.

## Move the public route to NetBird Reverse Proxy

Kanidm already serves HTTPS on `home-auth01` (`10.6.13.12:8443`) with a Let's Encrypt certificate for `auth.gormantech.com`. Publish it as a NetBird **TLS (L4) passthrough** service. The browser's TLS connection reaches Kanidm unchanged, so Kanidm presents its own certificate and the configured `origin` stays `https://auth.gormantech.com`. Do not add NetBird SSO in front of the identity provider, and leave the NetBird service's PROXY Protocol option off; Kanidm is not configured to parse PROXY Protocol.

1. Confirm the backend works from a machine on the home network:

   ```bash
   curl --resolve auth.gormantech.com:8443:10.6.13.12 \
     https://auth.gormantech.com:8443/status
   ```

   The result should be `true` with no TLS error. Keep the current OPNsense Caddy route in place until the NetBird route is ready.

2. In **NetBird → Networking → Network Routing → Networks → home**, use an existing Host resource for `10.6.13.12/32`, or create one with OPNsense as its routing peer. Ensure the routing peer can reach TCP/8443 on `home-auth01` and that a NetBird policy allows the proxy to reach this resource. The resource must appear in the reverse proxy target picker.

3. In **Networking → Reverse Proxy → Custom Domains**, register `gormantech.com` on the self-hosted proxy cluster. NetBird verifies `validation.gormantech.com` by CNAME lookup against the selected cluster hostname. Its documented setup uses a DNS-only `*.gormantech.com` CNAME pointing to `netbird.gormantech.com`; existing explicit DNS records take precedence over the wildcard. Verify the custom domain before creating the service. Review the effect on otherwise undefined subdomains before adding the wildcard.

4. In **Networking → Reverse Proxy → Services**, create a service with mode **TLS**, subdomain `auth`, base domain `gormantech.com`, and listen port **8443**. The NetBird proxy's main listener is `:8443` inside its container; Traefik publishes it on public TCP/443. Choosing listen port `443` here would create a different, unpublished container listener. Select the `10.6.13.12/32` Host resource as the target and set its target port to **8443**. Leave PROXY Protocol off. TLS mode has no HTTP authentication settings.

5. Before changing DNS, test the new route directly against edge01's public IP while preserving the `auth.gormantech.com` SNI and Host name:

   ```bash
   curl --resolve auth.gormantech.com:443:EDGE01_PUBLIC_IP \
     https://auth.gormantech.com/status
   ```

   After that returns `true` without a TLS error, change the explicit `auth.gormantech.com` DNS record to a DNS-only CNAME targeting `netbird.gormantech.com`. Cloudflare's HTTP proxy must be off so the TLS ClientHello and SNI reach Traefik and the NetBird proxy. Remove any conflicting A/AAAA records for `auth`. Keep the `netbird.gormantech.com` record pointing to edge01's public address.

6. Test the public route:

   ```bash
   curl -fsS https://auth.gormantech.com/status
   curl -fsS https://auth.gormantech.com/oauth2/openid/immich/.well-known/openid-configuration
   ```

   The first result should be `true`, and the second should return Kanidm's OIDC discovery JSON. Then test Immich sign-in and NetBird sign-in in private browser windows. Remove the old OPNsense Caddy route for `auth.gormantech.com` only after these checks succeed.

NetBird's [Reverse Proxy guide](https://docs.netbird.io/manage/reverse-proxy) documents TLS passthrough and the main-listener port behavior; its [Custom Domains guide](https://docs.netbird.io/manage/reverse-proxy/custom-domains) documents the CNAME verification. No Kanidm Quadlet or `server.toml` change is needed for this route.

If Kanidm already has data under `/srv/quadlet/kanidm`, stop `kanidm.service` and copy the entire directory to `/opt/quadlet/kanidm` before installing this updated Quadlet. Keep its existing database, certificate, and key together; skip `cert-generate` when migrating existing data. Start the service only after the copy is complete and the new mount path is installed.

If LDAPS is needed later, enable `ldapbindaddress` in `server.toml` and add `PublishPort=3636:3636` to the Quadlet, then limit access with the host firewall.

Kanidm's online backups go to `/opt/quadlet/kanidm/backups`. Copy them off the VM, along with `server.toml` and the TLS material, and test a restore. Backups must be restored with the same Kanidm version. Before an image update, review Kanidm's upgrade instructions and take a backup.
