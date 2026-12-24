#!/usr/bin/env bash
# Why did the rules of k3s' network policy controller not load in a virtax guest? Tries them one by one with both builds
# of iptables that k3s brings, then has a real policy enforced with the one that IPTABLES_MODE names.
set -Eeuo pipefail
cd "$(dirname "$0")/.."
. scripts/server.sh
trap 'echo "FAILED at line $LINENO"; vx machine logs "${machine[server]:-}" --tail 60 || true' ERR

start_server
say "one rule at a time"
disk=$(vx disk copy "$base" --name probe-boot --json | jq -r .id)
vx disk wait "$disk" > /dev/null
machine[probe]=$(vx machine create "$disk" --name probe --cpus 1 --memory 512M --net "eth0=$net:10.64.7.11" --wait --json \
  --command /bin/sh --command -c -- 'sleep 100000' | jq -r .id)
vx machine exec "${machine[probe]}" --input -- sh -s <<'P' | tee results/rules.tsv
PATH=$PATH:/bin/aux
uname -r
[ ! -e /proc/config.gz ] || zcat /proc/config.gz | grep -E 'CONFIG_(NFT_LOG|NFT_COMPAT|NETFILTER_XT_TARGET_NFLOG)[ =]'
ipset create probe hash:ip
for build in nft legacy; do
  xtables-$build-multi iptables --version
  xtables-$build-multi iptables -N PROBE
  while read -r rule; do
    said=$(xtables-$build-multi iptables -A PROBE $rule 2>&1) && said=loads
    printf '%s\t%s\t%s\n' "$build" "$rule" "$(echo "$said" | tr '\n' ' ')"
  done <<'R'
-m conntrack --ctstate INVALID -j DROP
-m physdev --physdev-is-bridged -j ACCEPT
-m set --match-set probe src -j ACCEPT
-m addrtype --dst-type LOCAL -j ACCEPT
-m mark ! --mark 0x10000/0x10000 -j REJECT
-j MARK --set-mark 0x20000/0x20000
-m limit --limit 10/minute --limit-burst 10 -j ACCEPT
-j LOG
-j NFLOG
-m mark ! --mark 0x10000/0x10000 -m limit --limit 10/minute --limit-burst 10 -j NFLOG --nflog-group 100
R
  xtables-$build-multi iptables -F PROBE
  xtables-$build-multi iptables -X PROBE
done
P

say "a policy, with IPTABLES_MODE=$iptables_mode"
for name in web friend stranger; do
  kube run "$name" --image=docker.io/library/busybox:1.37 --labels="app=$name" --overrides='{"spec":{"terminationGracePeriodSeconds":0}}' \
    --command -- sh -c 'mkdir /www; hostname > /www/index.html; exec httpd -f -p 8080 -h /www' > /dev/null
done
kube wait --for=condition=Ready pod/web pod/friend pod/stranger --timeout=90s > /dev/null
web=$(kube get pod web -o 'jsonpath={.status.podIP}')
[ "$(fetch friend "$web")" = web ]
[ "$(fetch stranger "$web")" = web ]
echo "without a policy both reach the pod"
only_from web friend
sleep 10
friend=$(fetch friend "$web" || true) stranger=$(fetch stranger "$web" || true)
echo "with the policy: friend gets '$friend', stranger gets '$stranger'"
vx machine logs "${machine[server]}" --tail 5000 > results/server.log 2>&1
echo "failed syncs: $(grep -c 'sync of network policies failed' results/server.log || true)"
[ "$friend" = web ]
if [ "$iptables_mode" = nft ]; then
  echo "DONE: the nf_tables build $([ -z "$stranger" ] && echo enforces || echo 'does not enforce') the policy"
else
  [ -z "$stranger" ]
  echo "PASS: the policy is enforced"
fi
