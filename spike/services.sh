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
set +e
trap - ERR
# How long until a new service answers on the fork? One request at once with 10 seconds of patience, as spike/run.sh
# had it, and beside it one request after the other with 1 second each.
for n in $(seq 8); do
  kube expose pod web-cold --name="new-$n" --port=80 --target-port=8080 > /dev/null
  ip=$(kube get "svc/new-$n" -o 'jsonpath={.spec.clusterIP}')
  kube exec web-fork -- sh -c '
    ms() { read -r up rest < /proc/uptime; echo "${up%.*}${up#*.}0"; }
    start=$(ms)
    (wget -qO- -T 10 "http://$1/" > /dev/null 2>&1 && echo ok > /tmp/one || echo FAILS > /tmp/one) &
    until wget -qO- -T 1 "http://$1/" > /dev/null 2>&1; do [ $(($(ms) - start)) -lt 20000 ] || break; done
    took=$(($(ms) - start)); wait
    echo "answers after $took ms; the one request at once: $(cat /tmp/one)"' sh "$ip"
done | tee results/new.txt
rules fork > results/fork.rules
for m in server cold fork; do vx machine logs "${machine[$m]}" --tail 5000 > "results/$m.log" 2>&1; done
exit 0
