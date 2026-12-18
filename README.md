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

## NetBird on edge01

The NetBird stack on `edge01.internal.gormantech.com` is the first service managed here. Its playbook has been run successfully and tested by restoring a changed Quadlet and starting stopped containers.

- `services/netbird/quadlets/` contains the system Quadlets, with image versions pinned in Git.
- `services/netbird/files/` contains configuration that can be copied as is.
- `services/netbird/templates/` contains files rendered with secrets from the encrypted `ansible/inventory/group_vars/all/vault.yml`.
- `ansible/playbooks/deploy-netbird.yml` installs the files, manages the Podman secret, and applies service changes.

Keep the Vault password outside the repository. Live configuration files containing credentials, Traefik logs, and Podman volumes do not belong in Git. The dashboard's `AUTH_CLIENT_SECRET` is empty because I haven't setup keycloak in netbird yet.

## Deploy

From the repository root, install the required collection and review the proposed changes:

```bash
ansible-galaxy collection install -r ansible/requirements.yml
ansible-playbook --syntax-check -i ansible/inventory/hosts.yml ansible/playbooks/deploy-netbird.yml
ansible-playbook --check --diff --vault-id homelab@prompt -i ansible/inventory/hosts.yml ansible/playbooks/deploy-netbird.yml
```

Confirm the named volumes have a backup, then deploy:

```bash
ansible-playbook --vault-id homelab@prompt -i ansible/inventory/hosts.yml ansible/playbooks/deploy-netbird.yml
```

When deploying NetBird over edge01's public IP, disconnect the NetBird client on the controller first. Restarting the stack can interrupt that connection.

Renovate finds Quadlet image updates and creates pull requests. Review and merge a change, pull it locally, then run the playbook manually. There is no automatic deployment yet. I may setup a workflow for that once everything is done.

The server's rendered `config.yaml` currently uses the host's existing `0644` mode even though it contains an encryption key. Its permissions should be tightened after confirming the container can still read it.

## Keycloak on auth01

The Keycloak Quadlets and IPA CA certificate bundle live in `services/keycloak/`. `ansible/playbooks/deploy-keycloak.yml` copies the certificate to `/srv/quadlet/keycloak/` before applying the Quadlets on `auth01.internal.gormantech.com`.

Add the existing `keycloak_db_password` value to the shared Vault file as `vault_keycloak_db_password`. Copy its value exactly. The playbook creates the Podman secret from Vault when missing and preserves the existing one on auth01.

Pass `--vault-id homelab@prompt` to Keycloak commands too. Ansible loads the shared encrypted `group_vars/all/vault.yml` for every host, even before the playbook uses a Vault variable.

## Apps on apps01

Homebridge, Immich, and OpenCloud Quadlets live under `services/` and have separate `deploy-*.yml` playbooks targeting `apps01.internal.gormantech.com`. Use the same inventory and Vault ID when checking or deploying each playbook.

Immich and OpenCloud need their existing Podman secret values in Vault. Preserve their application data separately; OpenCloud's `opencloud_config` volume and `/mnt/opencloud/data` must be backed up and restored together.

### Collabora Online for OpenCloud

`deploy-opencloud.yml` also installs Collabora Online on `apps01` and enables OpenCloud's built-in collaboration service. The editor uses `https://collabora.gormantech.com`; OpenCloud serves WOPI through its existing `https://cloud.gormantech.com/wopi` and `/collaboration` routes. No separate WOPI container or hostname is needed.

Before deploying, add a `collabora.gormantech.com` domain with TLS in **Services → Caddy Web Server → Reverse Proxy → Domains** on OPNsense. Point its handler/upstream at `http://apps01.internal.gormantech.com:9980`. Add DNS for that name and permit OPNsense to reach port 9980 on `apps01`. Caddy passes WebSocket upgrades through `reverse_proxy` by default. Keep the existing `cloud.gormantech.com` route forwarding all paths to OpenCloud on port 9200. Both containers must resolve and reach their public HTTPS names.

After deploying, check `https://collabora.gormantech.com/hosting/discovery` and then open, edit, save, and reopen a disposable document in OpenCloud. The Collabora CODE image is intended for small deployments; review its limits before using it for a larger group. The playbook generates `/srv/quadlet/opencloud/proof_key` once and mounts it into Collabora so WOPI requests carry proof headers. Back up this key with the OpenCloud configuration and keep it across Collabora restarts; changing it can interrupt editing until OpenCloud refreshes the key from Collabora discovery.

`services/opencloud/files/app-registry.yaml` enables ODT, ODS, ODP, DOCX, XLSX, and PPTX in OpenCloud's **New** menu, with Collabora as the default editor. The playbook mounts this file over the generated app registry configuration without deleting the copy in the `opencloud_config` volume. Review any existing custom MIME type entries before deploying, since the managed list takes their place.

The Collabora Quadlet reads fonts installed on `apps01` under `/usr/share/fonts` and mounts them into both the container font path and its document jail. It also mounts `/srv/quadlet/opencloud/fonts` for additional `.ttf` or `.otf` files without a host package. Restart `collabora.service` after adding fonts.

For **RHEL 10**, adapt the [OPSWAT Microsoft Core Fonts guide](https://www.opswat.com/docs/mdcore/knowledge-base/how-to-install-msttcore-fonts-on-linux-systems-) as follows. Its `--nodeps` workaround is for RHEL 9; RHEL 10 includes `xorg-x11-font-utils` in AppStream. `cabextract` comes from EPEL 10. Run these commands on `apps01` after reviewing the [installer project](https://mscorefonts2.sourceforge.net/) and Microsoft's font license:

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
