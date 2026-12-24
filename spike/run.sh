#!/usr/bin/env bash
# Can forks of one warm virtax machine be separate Kubernetes nodes? README.md lists the questions.
set -Eeuo pipefail
cd "$(dirname "$0")/.."
. scripts/server.sh

busybox=docker.io/library/busybox:1.37
clones=${CLONES:-3}

failed() {
  local code=$?
  trap - ERR
  echo "FAILED with $code at line $1"
  set +e
  say "inside the server"
  inside server sh -c 'ps | head -40; cat /proc/mounts | cut -c1-160; ls /sys/fs/cgroup; ip addr; free'
  kube get nodes,pods -A -o wide || true
  kube get events -A --sort-by=.lastTimestamp | tail -30 || true
  for m in "${!machine[@]}"; do
    say "machine $m"
    vx machine get "${machine[$m]}" || true
    vx machine logs "${machine[$m]}" --tail 120 || true
  done
  exit "$code"
}
trap 'failed $LINENO' ERR

boot_node() { # name address: a node machine booted from the image
  local disk
  disk=$(vx disk copy "$base" --name "$1-boot" --json | jq -r .id)
  vx disk wait "$disk" > /dev/null
  machine[$1]=$(vx machine create "$disk" --name "$1" --cpus 2 --memory 1536M --net "eth0=$net:$2" --wait --json \
    --command /bin/sh --command -c -- "$(cat guest/node.sh)" | jq -r .id)
}

join() { # name address: tells a machine which node it is, with a token of its own
  local token
  token=$(kube_token)
  printf 'WF_NAME=%s\nWF_ADDRESS=%s\nWF_SERVER=https://%s:6443\nWF_TOKEN=%s\n' "$1" "$2" "$server_at" "$token" |
    vx machine exec "${machine[$1]}" --input -- sh -c 'umask 077; cat > /run/warmfork/new && mv /run/warmfork/new /run/warmfork/join'
}
kube_token() { inside server k3s token create --ttl 1h | tr -d '\r\n'; }

pod() { # node: a web server pod on that node, until it answers its probe
  kube run "web-$1" --image="$busybox" --labels="app=web-$1" \
    --overrides="{\"spec\":{\"nodeName\":\"$1\",\"terminationGracePeriodSeconds\":0}}" \
    --command -- sh -c 'mkdir /www; hostname > /www/index.html; exec httpd -f -p 8080 -h /www' > /dev/null
  kube wait --for=condition=Ready "pod/web-$1" --timeout=90s > /dev/null
}

start_server

cold() { # name address: a node booted from the image, timed
  say "$1: a node booted from the image"
  start=$(now)
  boot_node "$1" "$2"
  took "$1" machine_ms $(($(now) - start))
  join "$1" "$2"
  ready "$1"
  took "$1" ready_ms $(($(now) - start))
  pod "$1"
  took "$1" pod_ms $(($(now) - start))
}
cold cold-1 10.64.7.21

say "the template: warm it, take its identity away, capture it"
boot_node template 10.64.7.22
join template 10.64.7.22
ready template
pod template
kube delete pod web-template --wait=true > /dev/null
kube delete node template > /dev/null
inside template sh -c "$(cat guest/leave.sh)"
start=$(now)
point=$(vx machine capture "${machine[template]}" --name warm-node --json | jq -r .id)
vx point wait "$point"
took template capture_ms $(($(now) - start))
warm=$(vx point get "$point" --json | jq -r '.disks[] | select(.name == "boot") | .disk')

for n in $(seq "$clones"); do
  say "fork $n"
  name=fork-$n
  start=$(now)
  disk=$(vx disk copy "$warm" --name "$name-boot" --json | jq -r .id)
  vx disk wait "$disk" > /dev/null
  machine[$name]=$(vx machine create "$disk" --point "$point" --name "$name" --net "eth0=$net:10.64.7.3$n" --wait --json | jq -r .id)
  took "$name" machine_ms $(($(now) - start))
  join "$name" "10.64.7.3$n"
  ready "$name"
  took "$name" ready_ms $(($(now) - start))
  pod "$name"
  took "$name" pod_ms $(($(now) - start))
done

# Again at the end, so that the order of the runs does not decide the comparison.
cold cold-2 10.64.7.23

for m in "${!machine[@]}"; do vx machine logs "${machine[$m]}" --tail 2000 > "results/$m.log" 2>&1 || true; done

say "is each fork a node of its own?"
kube get nodes -o wide
kube get nodes -o json > results/nodes.json
jq -r '.items[] | [.metadata.name, .spec.podCIDR, .status.nodeInfo.machineID,
  (.status.addresses[] | select(.type == "InternalIP") | .address)] | @tsv' results/nodes.json | tee results/identity.tsv
[ "$(wc -l < results/identity.tsv)" = $((clones + 3)) ]
for column in 1 2 3 4; do
  [ "$(cut -f$column results/identity.tsv | sort -u | wc -l)" = $((clones + 3)) ] || {
    echo "column $column of the identities is not unique"; false; }
done

say "did each fork draw secrets of its own?"
# The agent of a fork had started before the capture. What it draws at random must still differ from fork to fork.
for file in /etc/rancher/node/password /var/lib/rancher/k3s/agent/client-kubelet.key /var/lib/rancher/k3s/agent/serving-kubelet.key; do
  for n in $(seq "$clones"); do inside "fork-$n" sha256sum "$file" | cut -d' ' -f1; done > results/sums
  [ "$(grep -cE '^[0-9a-f]{64}$' results/sums)" = "$clones" ]
  [ "$(sort -u results/sums | wc -l)" = "$clones" ] || { echo "two forks have the same $file"; false; }
  echo "$file: $clones forks, $clones values"
done
rm results/sums

say "do pods on two forks reach each other, and does DNS answer?"
other=$(kube get pod web-fork-2 -o 'jsonpath={.status.podIP}')
[ "$(kube exec web-fork-1 -- wget -qO- -T 10 "http://$other:8080/" | tr -d '\r\n')" = web-fork-2 ]
echo "fork-1 reached the pod on fork-2 at $other"
kube expose pod web-fork-2 --port=80 --target-port=8080 > /dev/null
kube wait --for=condition=Available -n kube-system deployment/coredns --timeout=90s
# A node learns of a new service within about a second. A connection from before that never gets through: ask anew.
for _ in $(seq 10); do
  answer=$({ kube exec web-fork-1 -- wget -qO- -T 3 http://web-fork-2.default.svc.cluster.local/ 2> /dev/null || true; } | tr -d '\r\n')
  [ -z "$answer" ] || break
done
[ "$answer" = web-fork-2 ]
echo "fork-1 reached the service of fork-2 by its name"

say "does a network policy hold on a fork?"
[ "$(fetch web-fork-3 "$other")" = web-fork-2 ]
only_from web-fork-2 web-fork-3
for _ in $(seq 30); do [ -n "$(fetch web-fork-1 "$other")" ] || break; sleep 1; done
for _ in 1 2 3; do [ -z "$(fetch web-fork-1 "$other")" ]; done
echo "fork-1, which the policy does not name, no longer reaches the pod on fork-2"
[ "$(fetch web-fork-3 "$other")" = web-fork-2 ]
echo "fork-3, which it names, still does"
for m in "${!machine[@]}"; do
  vx machine logs "${machine[$m]}" --tail 5000 > "results/$m.log" 2>&1
  [ "$(inside "$m" iptables --version | tr -d '\r\n')" = 'iptables v1.8.11 (legacy)' ]
  [ "$(grep -c 'sync of network policies failed' "results/$m.log")" = 0 ] || { echo "$m failed to load its rules"; false; }
done
echo "every node loaded its rules"

say "times in ms, each from the first call"
column -t results/times.tsv
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  { echo '| machine | until | ms |'; echo '| - | - | - |'
    awk -F'\t' '{print "| " $1 " | " $2 " | " $3 " |"}' results/times.tsv; } >> "$GITHUB_STEP_SUMMARY"
fi
echo "PASS: forks of one warm machine are separate Kubernetes nodes"
