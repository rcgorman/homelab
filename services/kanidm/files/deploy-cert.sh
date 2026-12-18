#!/bin/sh
set -eu

# Certbot runs every deploy hook for every renewed certificate on this host.
lineage=/etc/letsencrypt/live/auth.gormantech.com
[ "${RENEWED_LINEAGE:-}" = "$lineage" ] || exit 0

data_dir=/opt/quadlet/kanidm
[ -d "$data_dir" ] || {
  echo "Kanidm data directory is missing: $data_dir" >&2
  exit 1
}

staging_dir=$(mktemp -d "$data_dir/.certbot.XXXXXX")
trap 'rm -rf "$staging_dir"' EXIT HUP INT TERM

install -m 0644 "$lineage/fullchain.pem" "$staging_dir/chain.pem"
install -m 0600 "$lineage/privkey.pem" "$staging_dir/key.pem"
openssl x509 -in "$staging_dir/chain.pem" -noout -checkend 86400

cert_pub=$(openssl x509 -in "$staging_dir/chain.pem" -pubkey -noout |
  openssl pkey -pubin -outform DER | sha256sum | cut -d ' ' -f 1)
key_pub=$(openssl pkey -in "$staging_dir/key.pem" -pubout -outform DER |
  sha256sum | cut -d ' ' -f 1)
[ "$cert_pub" = "$key_pub" ] || {
  echo 'Kanidm certificate and private key do not match' >&2
  exit 1
}

mv -f "$staging_dir/chain.pem" "$data_dir/chain.pem"
mv -f "$staging_dir/key.pem" "$data_dir/key.pem"

if systemctl is-active --quiet kanidm.service; then
  systemctl restart kanidm.service
fi
