#!/usr/bin/env bash
# The whole of it with the real Cluster Autoscaler: pods with no room bring forks, and forks with no pods go away.
set -Eeuo pipefail
cd "$(dirname "$0")/.."
. scripts/server.sh

busybox=docker.io/library/busybox:1.37
autoscaler=registry.k8s.io/autoscaling/cluster-autoscaler:v1.37.0
want=3
# Holds a kubeconfig, so it is no part of the results.
run=$(mktemp -d)
pids=()

finish() {
  local code=$?
  trap - ERR EXIT
  set +e
  docker logs warmfork-autoscaler > results/autoscaler.log 2>&1
  if [ "$code" != 0 ]; then
    echo "FAILED with $code"
    kube get nodes,pods -A -o wide
    say "warmfork"; tail -60 results/warmfork.log
    say "autoscaler"; grep -vE 'reflector|Flag|flag' results/autoscaler.log | tail -60
    vx machine list; vx disk list
    for m in $(vx machine list --label warmfork/group=small --json | jq -r '.. | objects | .id? // empty | select(startswith("mch_"))' | head -2); do
      say "$m"; vx machine logs "$m" --tail 60
    done
  fi
  docker rm -f warmfork-autoscaler > /dev/null 2>&1
  kill "${pids[@]}" 2> /dev/null
  rm -rf "$run"
  exit "$code"
}
trap finish EXIT
trap 'echo "line $LINENO failed"' ERR

serve() {
  node src/main.ts serve "$run/warmfork.json" 2>> results/warmfork.log &
  service=$!
  pids+=("$service")
  for _ in $(seq 100); do (: < /dev/tcp/127.0.0.1/8086) 2> /dev/null && return; sleep 0.1; done
  echo "warmfork does not listen"; return 1
}
forks() { kube get nodes -l warmfork/group=small --no-headers 2> /dev/null | wc -l; }
machines() { vx machine list --label warmfork/group=small --json | grep -o 'mch_[0-9a-z]*' | sort -u | wc -l; }
disks() { vx disk list --label warmfork/group=small --json | grep -o 'dsk_[0-9a-z]*' | sort -u | wc -l; }
until_none() { # seconds command: until the command prints 0
  local end=$(($(date +%s) + $1))
  while [ "$($2)" != 0 ]; do [ "$(date +%s)" -lt "$end" ] || { echo "$2 is still $($2)"; return 1; }; sleep 1; done
}

docker pull -q "$autoscaler" > /dev/null &
pull=$!
# The server takes no pods of its own, so that each one needs a fork.
start_server --node-taint node-role.kubernetes.io/control-plane:NoSchedule
vx machine tunnel "${machine[server]}" 6443 --listen 6443 > /dev/null &
pids+=($!)
(umask 077; inside server cat /etc/rancher/k3s/k3s.yaml > "$run/kubeconfig")
export KUBECONFIG=$run/kubeconfig

say "the template"
start=$(now)
point=$(node src/main.ts prepare --server "https://$server_at:6443" --network "$net" --image "$image" --pull "$busybox")
took template prepare_ms $(($(now) - start))
[ "$(vx machine list --json | grep -o 'mch_[0-9a-z]*' | sort -u | wc -l)" = 1 ] || { echo "the template's machine is still there"; false; }

say "warmfork and the autoscaler"
cat > "$run/warmfork.json" <<J
{ "server": "https://$server_at:6443", "network": "$net", "groups": [{ "id": "small", "point": "$point", "min": 0, "max": 5 }] }
J
serve
echo 'address: "127.0.0.1:8086"' > "$run/cloud.yaml"
wait "$pull"
docker run -d --name warmfork-autoscaler --network host --user "$(id -u)" -v "$run:$run:ro" "$autoscaler" \
  ./cluster-autoscaler --cloud-provider=externalgrpc --cloud-config="$run/cloud.yaml" --kubeconfig="$run/kubeconfig" \
  --leader-elect=false --scan-interval=2s --scale-down-unneeded-time=10s --scale-down-delay-after-add=10s \
  --max-node-provision-time=2m --v=4 > /dev/null
for _ in $(seq 60); do kube get configmap -n kube-system cluster-autoscaler-status > /dev/null 2>&1 && break; sleep 0.5; done
kube get configmap -n kube-system cluster-autoscaler-status > /dev/null
[ "$(forks)" = 0 ]

say "$want pods that need a node each"
kube create deployment web --image="$busybox" --replicas=0 -- sh -c 'mkdir /www; hostname > /www/index.html; exec httpd -f -p 8080 -h /www' > /dev/null
kube set resources deployment web --requests=cpu=1200m > /dev/null
kube patch deployment web --patch '{"spec":{"template":{"spec":{"terminationGracePeriodSeconds":0}}}}' > /dev/null
start=$(now)
kube scale deployment web --replicas="$want" > /dev/null
kube wait --for=jsonpath='{.status.readyReplicas}'="$want" deployment/web --timeout=90s > /dev/null
took "$want-pods" ready_ms $(($(now) - start))
kube get nodes,pods -o json > results/objects.json
kube get events -A -o json > results/events.json
for m in $(vx machine list --label warmfork/group=small --json | grep -o 'mch_[0-9a-z]*' | sort -u); do
  vx machine logs "$m" --tail 2000 > "results/$m.log" 2>&1 || true
done
kube get nodes,pods -o wide
[ "$(forks)" = "$want" ]
[ "$(machines)" = "$want" ]
[ "$(kube get pods -l app=web -o 'jsonpath={range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u | grep -c '^small-')" = "$want" ]
kube get nodes -l warmfork/group=small -o 'jsonpath={range .items[*]}{.spec.providerID}{"\n"}{end}' | sort > results/ids
diff results/ids <(vx machine list --label warmfork/group=small --json | grep -o 'mch_[0-9a-z]*' | sort -u | sed 's,^,virtax://,')

say "warmfork is killed and starts again"
kill -9 "$service"; wait "$service" 2> /dev/null || true
serve
sleep 5
[ "$(forks)" = "$want" ]

say "no pods, so no forks"
start=$(now)
kube scale deployment web --replicas=0 > /dev/null
until_none 90 forks
until_none 20 machines
until_none 20 disks
took "$want-forks" gone_ms $(($(now) - start))

say "times in ms"
column -t results/times.tsv
grep -h 'told to join' results/warmfork.log
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  { echo '| what | until | ms |'; echo '| - | - | - |'
    awk -F'\t' '{print "| " $1 " | " $2 " | " $3 " |"}' results/times.tsv; } >> "$GITHUB_STEP_SUMMARY"
fi
echo "PASS: the autoscaler adds forks for pods and removes them again"
