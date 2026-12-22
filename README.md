# Homelab infrastructure

This repo manages the configuration for my RHEL VMs and their Podman Quadlet services. Ansible deploys the files; application data and generated state stay on the hosts and need separate backups.

Rootful Quadlets using `UserNS=auto` require an unused `containers` range in both `/etc/subuid` and `/etc/subgid` on each RHEL VM that runs them. Check existing ranges before allocating IDs. New service data belongs under `/opt/quadlet/<service>`; existing services still using `/srv/quadlet` should have their data copied while stopped before their mounts are changed.

## RHEL SSH baseline

### Local administrator and automation accounts

`ansible/playbooks/bootstrap-access.yml` creates local `ryan` and `ansible` accounts on `home-auth01`, `home-apps01`, and `oci-edge01`, one host at a time. It installs the public keys from `ansible/files/keys/` without removing other authorized keys. `ryan` is in `wheel` and must enter his local password for sudo; `ansible` uses its SSH key and has passwordless sudo. The playbook does not set Ryan's password or store it in this repository. It stops if either name still resolves only through a directory service, so remove the old FreeIPA identity from NSS first.

Run the bootstrap using an existing administrator login with sudo access. Override the default `ansible` SSH user and key while that account is being created:

```bash
ansible-playbook -u EXISTING_ADMIN --private-key /path/to/existing-admin-key -K \
  --vault-id homelab@prompt \
  ansible/playbooks/bootstrap-access.yml
```

Omit `-K` if the existing administrator already has passwordless sudo. On each host, set Ryan's local password with `sudo passwd ryan`. Then test both access paths before retiring the existing administrator login:

```bash
ssh -t -i ~/.ssh/id_ed25519_ryan ryan@home-auth01.internal.gormantech.com 'sudo -v'
ssh -i ~/.ssh/id_ed25519_ansible ansible@home-auth01.internal.gormantech.com 'sudo -n true'
```

Repeat the tests for `home-apps01.internal.gormantech.com` and `oci-edge01.internal.gormantech.com`. The `ansible.cfg` default uses the existing Ansible key and account for later playbooks. Ryan's sudo password remains separate from SSH authentication, which the baseline below keeps key only.

### SSH policy

`ansible/playbooks/rhel-baseline.yml` uses the RHEL `redhat.rhel_system_roles.sshd` role to manage `/etc/ssh/sshd_config.d/00-ssh-baseline.conf` on each host, one at a time. It disables password and keyboard-interactive authentication, direct root login, and X11 forwarding. The role validates the configuration and reloads SSH. Install the `rhel-system-roles` RPM on a RHEL host and copy its `redhat/rhel_system_roles` collection from `/usr/share/ansible/collections/ansible_collections/` into the same path under `~/.ansible/collections/ansible_collections/` on the controller. Then run:

```bash
ansible-playbook --vault-id homelab@prompt -i ansible/inventory/hosts.yml ansible/playbooks/rhel-baseline.yml
```

## Headscale on edge01

The limited WireGuard route from edge01 to home Kanidm is documented in `services/home-wireguard/README.md` and deployed separately by `ansible/playbooks/deploy-home-wireguard.yml` after the OPNsense peer is configured. Public `auth.gormantech.com` traffic reaches edge01 Traefik, passes through CrowdSec, then crosses WireGuard to Kanidm. OPNsense overrides DNS for local clients so they reach its Caddy route; Headscale configures split DNS for tailnet clients. Caddy remains active. A DNS-only wildcard CNAME can point otherwise unmatched public subdomains at `headscale.gormantech.com`; Traefik serves only hostnames with configured routers.

`ansible/playbooks/deploy-headscale.yml` manages Headscale, Headplane, Traefik, and CrowdSec on `oci-edge01.internal.gormantech.com`. All four services live under `services/headscale`; the proxy and security units are named `traefik.service` and `crowdsec.service`. The playbook installs their configuration and Quadlets, applies changes, and checks the public Headscale and Headplane routes.

For a replacement host, restore the named Podman data volumes and the host firewall bouncer key before deploying. Restore `/etc/wireguard/home2oci.key` too, or update the OPNsense peer with the replacement host's new public key. The Headplane API key in Vault belongs to the Headscale database; it will not authenticate against a new empty database. The host also needs Podman, `/var/log/secure` from rsyslog, and the working `home2oci` WireGuard tunnel to Kanidm before Headscale starts with OIDC. Use the bootstrap sequence below when creating a new Headscale database.

`services/headscale/quadlets/` holds the Podman units, `files/` holds configuration copied as is, and `templates/` holds the rendered firewall bouncer configuration.

The VPS containers use fixed addresses on the `headscale` Podman network (`10.89.0.0/24`): Headscale `.50`, Headplane `.51`, CrowdSec `.52`, and Traefik `.53`. The fixed Traefik address keeps its CrowdSec bouncer identity stable across container restarts. Before applying this change to an existing deployment, check `sudo podman network inspect headscale` and confirm its subnet is `10.89.0.0/24` and `.50` through `.53` are free. The playbook stops before changing services if the subnet differs. Podman cannot change an existing network's subnet in place; if it differs, stop the stack, remove only the `headscale` network, then let its Quadlet recreate it during a maintenance window. Keep the named data volumes.

The service uses `headscale.gormantech.com` and public TCP/443 and UDP/3478 ports. Keep that record DNS-only and pointed at edge01. Tailscale clients should use `https://headscale.gormantech.com` as their Headscale coordination URL. Traefik owns public TCP/443, obtains a certificate with the TLS-ALPN-01 challenge, and forwards Headscale traffic over the private Podman network. Headscale's embedded DERP server shares that HTTPS endpoint, while STUN uses UDP/3478. MagicDNS names use `mesh.gormantech.com`. CrowdSec applies its WAF, IP decisions, and country blocks to both the separate Headplane hostname and the Headscale coordination and embedded DERP route. The UDP/3478 STUN port does not pass through Traefik or CrowdSec.

At boot, CrowdSec starts before Traefik, then Headscale starts after Traefik so its Kanidm OIDC issuer is reachable during initialization. Headplane starts after Headscale. Traefik can serve the public Headscale route even when Headplane is down. Headscale uses weak dependencies so it can still start if Traefik fails; in that case OIDC remains unavailable until Headscale is restarted after Traefik and Kanidm recover.

The Traefik bouncer uses `vault_crowdsec_bouncer_api_key` from Vault. The playbook stores it as a Podman secret mounted into both CrowdSec and Traefik. CrowdSec reads Traefik access logs and runs AppSec on port 7422 for the entire HTTPS hostname. The starting country block list in `services/headscale/files/crowdsec/appsec-configs/geoblock.yaml` is CN, IR, KP, and RU. Edit that file to change the list, then apply the playbook. GeoIP country matches can be inaccurate; unknown countries are allowed, and clients using foreign VPN exits or roaming in blocked countries will lose access to the HTTPS endpoint. WAF false positives can interrupt Headscale coordination or embedded DERP traffic; inspect CrowdSec alerts and Traefik logs if clients fail to connect after deployment.

CrowdSec also installs `crowdsecurity/http-dos` and `crowdsecurity/sshd`. The four HTTP DoS scenarios start in simulation mode through `services/headscale/files/crowdsec/simulation.yaml.local`: they generate simulated decisions but do not ban clients until their entries are removed from that file and the playbook is applied again. CrowdSec reads `/var/log/secure` from an idmapped, read-only mount of the host's `/var/log` directory. The directory mount follows log rotation; it exposes other host logs read-only to CrowdSec. `SecurityLabelType=container_logreader_t` grants log access without relabeling host files or disabling SELinux separation. The host firewall bouncer uses a separate key stored at `/etc/crowdsec/bouncers/firewall-api-key`, connects to CrowdSec over TCP/8080 bound only to host loopback, and enforces CrowdSec ban decisions with nftables on the host INPUT path for IPv4 and IPv6. SSH bans are active after deployment; the firewall bouncer can also block other host-bound traffic from a banned IP. Traefik continues to enforce CrowdSec decisions for HTTPS traffic forwarded to its container.

After deployment, check `sudo podman exec crowdsec cscli collections list`, `sudo podman exec crowdsec cscli metrics`, `sudo podman exec crowdsec cscli simulation status`, and `sudo systemctl status crowdsec-firewall-bouncer`. Confirm SSH log acquisition is receiving and parsing events before relying on SSH bans. The firewall bouncer's key and configuration are root-readable only; back up the key file with other host secrets.

Headscale's SQLite database, access policy, and generated private keys live in the `headscale-data` Podman volume. Back up the volume before upgrades. Policy mode is `database`: edit the ACL in Headplane or use `sudo podman exec headscale headscale policy get` to export it. The initial policy permits communication among all enrolled nodes; restrict it before enrolling devices you do not trust. New device registration requires approval by the Headscale administrator. Enroll each device with the Tailscale client.

## Deploy

From the repository root, install the required collection and review the proposed changes:

```bash
ansible-galaxy collection install -r ansible/requirements.yml
ansible-playbook --syntax-check -i ansible/inventory/hosts.yml ansible/playbooks/deploy-headscale.yml
ansible-playbook --check --diff --vault-id homelab@prompt -i ansible/inventory/hosts.yml ansible/playbooks/deploy-headscale.yml
```

Back up the Headscale data volume before upgrades, then deploy:

```bash
ansible-playbook --vault-id homelab@prompt -i ansible/inventory/hosts.yml ansible/playbooks/deploy-headscale.yml
```

For a fresh host with an empty Headscale database, first set up the Kanidm OAuth2 client described below, add `vault_headscale_oidc_client_secret` and `vault_crowdsec_bouncer_api_key` to Vault, and establish the `home2oci` tunnel. Then run the first stage from the repository root:

```bash
ansible-playbook --vault-id homelab@prompt -i ansible/inventory/hosts.yml \
  -e headscale_bootstrap_only=true ansible/playbooks/deploy-headscale.yml
```

That stage starts CrowdSec, Traefik, and Headscale, without starting Headplane. Create an API key on the VPS and copy its one-time output into Vault:

```bash
ssh ansible@oci-edge01.internal.gormantech.com \
  'sudo podman exec headscale headscale apikeys create --expiration 365d'
ansible-vault edit --vault-id homelab@prompt ansible/inventory/group_vars/all/vault.yml
```

In the Vault editor, set `vault_headplane_headscale_api_key` to the new key. Complete the deployment without the bootstrap flag:

```bash
ansible-playbook --vault-id homelab@prompt -i ansible/inventory/hosts.yml \
  ansible/playbooks/deploy-headscale.yml
```

If the Headscale database was restored, its existing API key in Vault remains valid and the bootstrap stage is unnecessary.

Verify `https://headscale.gormantech.com/health`, then inspect the `ryan` user created during the initial migration and enroll clients:

```bash
ssh ansible@oci-edge01.internal.gormantech.com
sudo podman exec headscale headscale users list
sudo podman exec headscale headscale nodes list
```

On a desktop or Linux client run `tailscale up --login-server https://headscale.gormantech.com`, then approve the pending node using the registration command shown by Headscale. On Apple TV, set **Settings → Apps → Tailscale → Alternate coordination server URL** to `https://headscale.gormantech.com` before signing in. [Tailscale's tvOS instructions](https://tailscale.com/docs/how-to/set-up-custom-coordination-server?tab=tvos) describe this setting.

### Headplane admin UI

The Headscale playbook also installs Headplane as a Quadlet. Traefik reaches its port 3000 over the private Podman network and serves it at `https://headplane.gormantech.com/admin/`; port 3000 is not published on the host. Headplane 0.8.3 has a built-in `/admin` prefix, so use the `/admin/` URL directly. The Headplane router accepts only tailnet clients (`100.64.0.0/10`), while CrowdSec remains enabled. On edge01, keep Tailscale subnet-route SNAT disabled (`sudo tailscale set --snat-subnet-routes=false`) so Traefik sees each tailnet client's address; with SNAT enabled it sees the Podman bridge gateway `10.89.0.1` and denies the request. If edge01 later advertises subnet routes, review return routing before relying on this setting. The public Headscale coordination hostname stays separate and reachable without the tailnet. The playbook stores Headplane's session secret in a Podman secret and persists its database in the `headplane-data` volume. Headplane has read-only access to Headscale's configuration so it can display settings. It has no Podman socket or write access to that file; make DNS and other configuration changes in Git and apply the Headscale playbook.

The existing DNS-only `*.gormantech.com` CNAME covers `headplane.gormantech.com` and lets Traefik obtain its certificate with TLS-ALPN-01. Remove the OPNsense Unbound override for `headplane.gormantech.com` that points to the VPS WireGuard address `10.255.251.1`; home admin devices must connect to Tailscale to access Headplane. Headscale's `dns.extra_records` answers `headplane.gormantech.com` with the VPS Tailscale address `100.64.0.6` on the tested clients. Other split DNS hostnames still go to Unbound at `10.6.13.251`, so tailnet clients need access to that DNS service on port 53 for those names. The public wildcard alone resolves to the VPS public IP and will be denied. Keep `headscale.gormantech.com` out of split DNS: coordination must remain reachable before the tailnet is established. Headscale's MagicDNS base domain is unrelated to the Headplane URL.

From a tailnet device at home and again while away, test `https://headplane.gormantech.com/admin/` and confirm Traefik's access log shows that device's `100.64.x.x` source. Verify that the private Headplane URL redirects to its login page over Tailscale and returns HTTP 403 without Tailscale. The old public `https://headscale.gormantech.com/admin/` route is removed.

### Kanidm OIDC for Headscale and Headplane

Create one confidential Kanidm OAuth2 client named `headscale` and one access group named `headscale_users`. On a machine with an authenticated Kanidm CLI, run the following, replacing `YOUR_KANIDM_USERNAME` with your Kanidm account name:

```bash
kanidm group create headscale_users
kanidm group add-members headscale_users YOUR_KANIDM_USERNAME
kanidm system oauth2 create headscale "Headscale Admin UI" https://headplane.gormantech.com/admin/
kanidm system oauth2 add-redirect-url headscale https://headscale.gormantech.com/oidc/callback
kanidm system oauth2 add-redirect-url headscale https://headplane.gormantech.com/admin/oidc/callback
kanidm system oauth2 update-scope-map headscale headscale_users openid profile email groups
kanidm system oauth2 show-basic-secret headscale
```

For the existing Kanidm client, add the new Headplane callback and update its Apps tile before deploying; do not recreate the client:

```bash
kanidm system oauth2 add-redirect-url headscale https://headplane.gormantech.com/admin/oidc/callback
kanidm system oauth2 set-landing-url headscale https://headplane.gormantech.com/admin/
```

Keep Kanidm's PKCE requirement enabled. Both services use the same client ID, issuer (`https://auth.gormantech.com/oauth2/openid/headscale`), and client secret so their user identities match. The `headscale_users@auth.gormantech.com` OIDC group limits Headscale enrollment, while Kanidm's scope map limits both login flows to members of that group. Add future users to `headscale_users` to grant sign-in access. Headplane gives the first OIDC user the owner role; later users start with its `member` role until the owner grants UI permissions. Sign in with your account first.

Add the value from `show-basic-secret` to `ansible/inventory/group_vars/all/vault.yml` as `vault_headscale_oidc_client_secret`. Create a dedicated Headscale API key for Headplane on edge01 with `sudo podman exec headscale headscale apikeys create --expiration 365d`, then save it in Vault as `vault_headplane_headscale_api_key`. This API key is for Headplane's server-side calls, not for a browser login. Record its expiration and rotate it before it expires. The playbook mounts both values as Podman secrets. It preserves existing Podman secrets, so updating Vault alone does not rotate them; replace the matching Podman secret during a planned service restart.

Before applying OIDC, back up the `headscale-data` volume and inspect `sudo podman exec headscale headscale users list` and `sudo podman exec headscale headscale nodes list`. The existing `ryan` user and its nodes were created without OIDC. Kanidm normally sends an account name such as `ryan@auth.gormantech.com`, so OIDC may create a separate Headscale user while the old nodes stay attached to `ryan`. Do not delete the old user or move nodes until the new OIDC login and ownership are verified. Headplane may offer to link the existing local user during onboarding. Keep API-key login available during this transition.

Apply the playbook manually after the Kanidm callback and DNS answers are ready. Then sign in to `https://headplane.gormantech.com/admin/` with Kanidm and test a fresh Tailscale login against `https://headscale.gormantech.com`. Check the Headscale user and node lists again. Traefik terminates HTTPS; the Headscale and Headplane containers use HTTP only on their private Podman network.

The Headplane agent is enabled. It joins the tailnet as a node, uses the dedicated Headscale API key to generate its own registration key, and stores its state in the persistent `headplane-data` volume. It periodically syncs node details such as OS and Tailscale version. Check that the agent appears as a node and that its access follows your Headscale policy. If the policy still allows all nodes to reach all nodes, it also grants that access to the agent.

For future users, add them to `headscale_users`, then have them enroll a Tailscale device through Headscale OIDC before signing into Headplane. Headscale creates the OIDC user during device registration; a Headplane-only login does not create a Headscale user. Headplane links matching OIDC identities automatically and saves the link. If a user signs into Headplane first, they may see an onboarding prompt to claim an existing local Headscale user; they should only select one that actually belongs to them. The prompt is not repeated after onboarding and linking are complete.

Public hostnames need a Traefik router before edge01 can serve them. The OPNsense Caddy routes remain separate from this playbook.

Renovate finds Quadlet image updates and creates pull requests. Review and merge a change, pull it locally, then run the playbook manually. There is no automatic deployment yet. I may setup a workflow for that once everything is done.

Quadlet pulls a missing image when starting a service. The services allow five minutes for startup so a fresh host has time to pull them. A changed `Image=` line restarts the corresponding service; rerunning with an unchanged tag does not replace a running container just because the registry republished that tag.


## Apps on home-apps01

Homebridge, Immich, and OpenCloud Quadlets live under `services/` and have separate `deploy-*.yml` playbooks targeting `home-apps01.internal.gormantech.com`. Use the same inventory and Vault ID when checking or deploying each playbook.

Immich and OpenCloud need their existing Podman secret values in Vault. Preserve their application data separately; OpenCloud's `opencloud_config` volume and `/mnt/opencloud/data` must be backed up and restored together.

### Collabora Online for OpenCloud

`deploy-opencloud.yml` also installs Collabora Online on `home-apps01` and enables OpenCloud's built-in collaboration service. The editor uses `https://collabora.gormantech.com`; OpenCloud serves WOPI through its existing `https://cloud.gormantech.com/wopi` and `/collaboration` routes. No separate WOPI container or hostname is needed.

Before deploying, add a `collabora.gormantech.com` domain with TLS in **Services → Caddy Web Server → Reverse Proxy → Domains** on OPNsense. Point its handler/upstream at `http://home-apps01.internal.gormantech.com:9980`. Add DNS for that name and permit OPNsense to reach port 9980 on `home-apps01`. Caddy passes WebSocket upgrades through `reverse_proxy` by default. Keep the existing `cloud.gormantech.com` route forwarding all paths to OpenCloud on port 9200. Both containers must resolve and reach their public HTTPS names.

After deploying, check `https://collabora.gormantech.com/hosting/discovery` and then open, edit, save, and reopen a disposable document in OpenCloud. The Collabora CODE image is intended for small deployments; review its limits before using it for a larger group. The playbook generates `/srv/quadlet/opencloud/proof_key` once and mounts it into Collabora so WOPI requests carry proof headers. Back up this key with the OpenCloud configuration and keep it across Collabora restarts; changing it can interrupt editing until OpenCloud refreshes the key from Collabora discovery.

`services/opencloud/files/app-registry.yaml` enables ODT, ODS, ODP, DOCX, XLSX, and PPTX in OpenCloud's **New** menu, with Collabora as the default editor. The playbook mounts this file over the generated app registry configuration without deleting the copy in the `opencloud_config` volume. Review any existing custom MIME type entries before deploying, since the managed list takes their place.

The Collabora Quadlet reads fonts installed on `home-apps01` under `/usr/share/fonts` and mounts them into both the container font path and its document jail. It also mounts `/srv/quadlet/opencloud/fonts` for additional `.ttf` or `.otf` files without a host package. Restart `collabora.service` after adding fonts.

For **RHEL 10**, adapt the [OPSWAT Microsoft Core Fonts guide](https://www.opswat.com/docs/mdcore/knowledge-base/how-to-install-msttcore-fonts-on-linux-systems-) as follows. Its `--nodeps` workaround is for RHEL 9; RHEL 10 includes `xorg-x11-font-utils` in AppStream. `cabextract` comes from EPEL 10. Run these commands on `home-apps01` after reviewing the [installer project](https://mscorefonts2.sourceforge.net/) and Microsoft's font license:

```bash
sudo dnf install curl fontconfig xorg-x11-font-utils
sudo subscription-manager repos --enable "codeready-builder-for-rhel-10-$(uname -m)-rpms"
sudo dnf install https://dl.fedoraproject.org/pub/epel/epel-release-latest-10.noarch.rpm
sudo dnf install cabextract
curl --fail --location --output /tmp/msttcore-fonts-installer-2.6-1.noarch.rpm \
  https://downloads.sourceforge.net/project/mscorefonts2/rpms/msttcore-fonts-installer-2.6-1.noarch.rpm
rpm -qpi /tmp/msttcore-fonts-installer-2.6-1.noarch.rpm
rpm -qp --scripts /tmp/msttcore-fonts-installer-2.6-1.noarch.rpm
sudo dnf install /tmp/msttcore-fonts-installer-2.6-1.noarch.rpm
sudo fc-cache -f
fc-match -f '%{family}: %{file}\n' Arial
sudo systemctl restart collabora.service
```

Check that `fc-match` points to an Arial file from the installed package, rather than a substitute. The SourceForge RPM is a third-party installer that downloads the classic Microsoft Core Fonts; it does not provide newer Office fonts such as Calibri or Aptos. If DNF rejects the old RPM or a required package is unavailable for the host's RHEL 10 minor release, stop and inspect the package/repository error instead of bypassing dependency or signature checks. No font package or license acceptance is automated by the playbook.
