#!/usr/bin/env bash
# Can forks of one warm virtax machine be separate Kubernetes nodes? README.md lists the questions.
set -Eeuo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.local/bin:$PATH"
if [ -z "${VIRTAX_API:-}" ]; then
  VIRTAX_API=$(sed -nE 's/^at = "(.*)"/\1/p' cluster.toml | head -1)
  VIRTAX_API_KEY=$(cat .virtax-state/api-key)
  export VIRTAX_API VIRTAX_API_KEY
fi
[ -z "${GITHUB_ACTIONS:-}" ] || echo "::add-mask::$VIRTAX_API_KEY"

image=${K3S_IMAGE:-docker.io/rancher/k3s:v1.37.4-k3s1}
busybox=docker.io/library/busybox:1.37
clones=${CLONES:-3}
server_at=10.64.7.10
declare -A machine
mkdir -p results
: > results/times.tsv

now() { date +%s%3N; }
say() { printf '\n== %s\n' "$*"; }
took() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" | tee -a results/times.tsv; }
inside() { local m=$1; shift; vx machine exec "${machine[$m]}" -- "$@"; }
kube() { inside server sh -c 'KUBECONFIG=/etc/rancher/k3s/k3s.yaml exec kubectl "$@"' kubectl "$@"; }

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

ready() { # name: until the node is Ready
  kube wait --for=create "node/$1" --timeout=90s > /dev/null
  kube wait --for=condition=Ready "node/$1" --timeout=90s > /dev/null
}

pod() { # node: a web server pod on that node, until it answers its probe
  kube run "web-$1" --image="$busybox" --labels="app=web-$1" \
    --overrides="{\"spec\":{\"nodeName\":\"$1\",\"terminationGracePeriodSeconds\":0}}" \
    --command -- sh -c 'mkdir /www; hostname > /www/index.html; exec httpd -f -p 8080 -h /www' > /dev/null
  kube wait --for=condition=Ready "pod/web-$1" --timeout=90s > /dev/null
}

say "the server"
net=$(vx network create --name warmfork --json | jq -r .id)
base=$(vx disk from-image "$image" --name k3s --json | jq -r .id)
vx disk wait "$base"
disk=$(vx disk copy "$base" --name server-boot --json | jq -r .id)
vx disk wait "$disk" > /dev/null
start=$(now)
machine[server]=$(vx machine create "$disk" --name server --cpus 2 --memory 2G --net "eth0=$net:$server_at" --wait --json \
  --command /bin/sh --command -c -- 'mount -t cgroup2 cgroup2 /sys/fs/cgroup
    exec k3s server --node-name server --node-ip '"$server_at"' --disable traefik,metrics-server,servicelb,local-storage \
      --disable-helm-controller --disable-network-policy' | jq -r .id)
for _ in $(seq 60); do kube get --raw /readyz > /dev/null 2>&1 && break; sleep 1; done
kube get --raw /readyz > /dev/null
ready server
took server ready_ms $(($(now) - start))
inside server uname -r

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

for m in cold-1 template fork-1 fork-2; do vx machine logs "${machine[$m]}" --tail 2000 > "results/$m.log" 2>&1 || true; done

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

say "do pods on two forks reach each other, and does DNS answer?"
other=$(kube get pod web-fork-2 -o 'jsonpath={.status.podIP}')
[ "$(kube exec web-fork-1 -- wget -qO- -T 10 "http://$other:8080/" | tr -d '\r\n')" = web-fork-2 ]
echo "fork-1 reached the pod on fork-2 at $other"
kube expose pod web-fork-2 --port=80 --target-port=8080 > /dev/null
kube wait --for=condition=Available -n kube-system deployment/coredns --timeout=90s
[ "$(kube exec web-fork-1 -- wget -qO- -T 10 http://web-fork-2.default.svc.cluster.local/ | tr -d '\r\n')" = web-fork-2 ]
echo "fork-1 reached the service of fork-2 by its name"

say "times in ms, each from the first call"
column -t results/times.tsv
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  { echo '| machine | until | ms |'; echo '| - | - | - |'
    awk -F'\t' '{print "| " $1 " | " $2 " | " $3 " |"}' results/times.tsv; } >> "$GITHUB_STEP_SUMMARY"
fi
echo "PASS: forks of one warm machine are separate Kubernetes nodes"
