#!/usr/bin/env bash
# A look at why services stop answering across nodes: which path fails, from which node, and what the rules counted.
set -Eeuo pipefail
cd "$(dirname "$0")/.."
. scripts/server.sh
busybox=docker.io/library/busybox:1.37
eval "$(sed -n '/^boot_node()/,/^start_server$/p' spike/run.sh | sed '$d')"
sed -i "s/xtables-set-mode.sh -m legacy/xtables-set-mode.sh -m $iptables_mode/" guest/node.sh

rules() { inside "$1" sh -c 'PATH=$PATH:/bin/aux; iptables-save -c'; }
look() {
  trap - ERR
  set +e
  echo "stopped at line $1"
  kube get pods -A -o wide; kube get events -A --sort-by=.lastTimestamp | tail -25
  for m in "${!machine[@]}"; do rules "$m" > "results/$m.rules"; vx machine logs "${machine[$m]}" --tail 5000 > "results/$m.log" 2>&1; done
  exit 1
}
trap 'look $LINENO' ERR
start_server $SERVER_FLAGS
kube wait --for=create -n kube-system deployment/coredns --timeout=60s > /dev/null
kube wait --for=condition=Available -n kube-system deployment/coredns --timeout=90s
boot_node cold 10.64.7.21; join cold 10.64.7.21; ready cold; pod cold
boot_node template 10.64.7.22; join template 10.64.7.22; ready template; pod template
kube delete pod web-template --wait=true > /dev/null
kube delete node template > /dev/null
inside template sh -c "$(cat guest/leave.sh)"
point=$(vx machine capture "${machine[template]}" --name warm-node --json | jq -r .id)
vx point wait "$point" > /dev/null
warm=$(vx point get "$point" --json | jq -r '.disks[] | select(.name == "boot") | .disk')
disk=$(vx disk copy "$warm" --name fork-boot --json | jq -r .id)
vx disk wait "$disk" > /dev/null
machine[fork]=$(vx machine create "$disk" --point "$point" --name fork --net "eth0=$net:10.64.7.31" --wait --json | jq -r .id)
join fork 10.64.7.31; ready fork; pod fork; pod server
kube expose pod web-cold --port=80 --target-port=8080 > /dev/null
kube expose pod web-server --port=80 --target-port=8080 > /dev/null
sleep 5
set +e
dns=$(kube get pod -n kube-system -l k8s-app=kube-dns -o 'jsonpath={.items[0].status.podIP}')
at() { kube get "$1" -o "jsonpath={$2}"; }
try() { # from what command...
  local from=$1 what=$2; shift 2
  kube exec "web-$from" -- "$@" > /dev/null 2>&1 && echo "$from	$what	ok" || echo "$from	$what	FAILS"
}
{
for from in server cold fork; do
  try $from "pod on cold, by address" wget -qO- -T 3 "http://$(at pod/web-cold .status.podIP):8080/"
  try $from "pod on server, by address" wget -qO- -T 3 "http://$(at pod/web-server .status.podIP):8080/"
  try $from "service on cold" wget -qO- -T 3 "http://$(at svc/web-cold .spec.clusterIP)/"
  try $from "service on server" wget -qO- -T 3 "http://$(at svc/web-server .spec.clusterIP)/"
  try $from "DNS, coredns pod" nslookup kubernetes.default.svc.cluster.local "$dns"
  try $from "DNS, service" nslookup kubernetes.default.svc.cluster.local 10.43.0.10
  try $from "service by name" wget -qO- -T 10 http://web-cold.default.svc.cluster.local/
done
} | tee results/paths.tsv
# Which rules count the packets of a request that fails? The rest of the cluster is quiet in these seconds.
for from in cold fork; do
  for m in server $from; do rules $m > results/$m.before; done
  kube exec web-$from -- nslookup kubernetes.default.svc.cluster.local 10.43.0.10 2>&1 | tail -4
  for m in server $from; do
    rules $m > results/$m.after
    say "$from asks DNS by the service: rules of $m that counted"
    diff <(grep '^\[' results/$m.before) <(grep '^\[' results/$m.after) | grep '^>' | grep -E 'KUBE-(ROUTER|POD-FW|NWPLCY|SVC|SEP|FORWARD|POSTROUTING|SERVICES)|DROP|REJECT' | cut -c1-230
  done
done
for m in server cold fork; do
  say "$m"
  inside $m iptables --version
  inside $m sh -c 'PATH=$PATH:/bin/aux; iptables-save -c; ip -d link show flannel.1; ip route; cat /proc/net/stat/nf_conntrack | head -3; sysctl net.bridge.bridge-nf-call-iptables net.ipv4.ip_forward' > "results/$m.rules" 2>&1
  vx machine logs "${machine[$m]}" --tail 5000 > "results/$m.log" 2>&1
done
exit 0
