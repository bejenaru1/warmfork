#!/usr/bin/env bash
# Installs a single-node virtax on this host. Use a machine you can throw away.
set -euo pipefail
releases=https://storage.googleapis.com/virtax-releases

uname -r; nproc; free -h; df -h /
[ -e /dev/kvm ] || { echo "no /dev/kvm on this host" >&2; exit 1; }

route=$(ip -4 route get 1.1.1.1)
card=$(sed -nE 's/.* dev ([^ ]+).*/\1/p' <<<"$route" | head -1)
address=$(sed -nE 's/.* src ([^ ]+).*/\1/p' <<<"$route" | head -1)

# The installer works over SSH, also when the server is this host.
install -d -m 700 ~/.ssh
[ -f ~/.ssh/id_ed25519 ] || ssh-keygen -q -t ed25519 -N '' -f ~/.ssh/id_ed25519
cat ~/.ssh/id_ed25519.pub >> ~/.ssh/authorized_keys
chmod 600 ~/.ssh/authorized_keys
chmod go-w ~
sudo systemctl start ssh
ssh-keyscan -H "$address" >> ~/.ssh/known_hosts 2>/dev/null

# Docker's FORWARD policy drops what machines send out.
sudo sysctl -qw net.ipv4.conf.all.rp_filter=2
sudo iptables -I FORWARD -s 10.64.0.0/10 -j ACCEPT
sudo iptables -I FORWARD -d 10.64.0.0/10 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT

curl -fsSLO "$releases/latest/virtax-install-linux-x86_64"
curl -fsSLO "$releases/latest/SHA256SUMS"
grep ' virtax-install-linux-x86_64$' SHA256SUMS | sha256sum -c
chmod +x virtax-install-linux-x86_64
rm -f cluster.toml
./virtax-install-linux-x86_64 init --example single-node
sed -i -e "s/ubuntu@192\.0\.2\.10/$USER@$address/" -e "s/192\.0\.2\.10/$address/g" \
  -e "s/^outside = .*/outside = \"$card\"/" cluster.toml
./virtax-install-linux-x86_64 up cluster.toml
curl -fsSL "$releases/install-vx.sh" | sh
