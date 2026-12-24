# Sourced by the tests, from the repository's root: a k3s server in a virtax machine, and what the tests say and time.
export PATH="$HOME/.local/bin:$PATH"
if [ -z "${VIRTAX_API:-}" ]; then
  VIRTAX_API=$(sed -nE 's/^at = "(.*)"/\1/p' cluster.toml | head -1)
  VIRTAX_API_KEY=$(cat .virtax-state/api-key)
  export VIRTAX_API VIRTAX_API_KEY
fi
[ -z "${GITHUB_ACTIONS:-}" ] || echo "::add-mask::$VIRTAX_API_KEY"

image=${K3S_IMAGE:-docker.io/rancher/k3s:v1.37.4-k3s1}
server_at=10.64.7.10
# The guest's kernel has no nf_tables log expression, which the network policy rules need. See guest/node.sh.
iptables_mode=${IPTABLES_MODE:-legacy}
declare -A machine
mkdir -p results
: > results/times.tsv

# Milliseconds since the host started: the wall clock of a CI runner can step back.
now() { awk '{ printf "%d", $1 * 1000 }' /proc/uptime; }
say() { printf '\n== %s\n' "$*"; }
took() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" | tee -a results/times.tsv; }
inside() { local m=$1; shift; vx machine exec "${machine[$m]}" -- "$@"; }
kube() { inside server sh -c 'KUBECONFIG=/etc/rancher/k3s/k3s.yaml exec kubectl "$@"' kubectl "$@"; }

ready() { # name: until the node is Ready
  kube wait --for=create "node/$1" --timeout=90s > /dev/null
  kube wait --for=condition=Ready "node/$1" --timeout=90s > /dev/null
}

apply() { # a manifest from stdin
  vx machine exec "${machine[server]}" --input -- sh -c 'KUBECONFIG=/etc/rancher/k3s/k3s.yaml exec kubectl apply -f -'
}

# from-pod address: the answer, or nothing. No answer is no error here: a failure would run the ERR trap in "$(fetch)".
fetch() { { kube exec "$1" -- wget -qO- -T 2 "http://$2:8080/" 2> /dev/null || true; } | tr -d '\r\n'; }

only_from() { # app friend: only pods of the app "friend" may reach pods of the app
  apply <<J
{ "apiVersion": "networking.k8s.io/v1", "kind": "NetworkPolicy", "metadata": { "name": "only-$2" }, "spec": {
  "podSelector": { "matchLabels": { "app": "$1" } }, "policyTypes": ["Ingress"],
  "ingress": [{ "from": [{ "podSelector": { "matchLabels": { "app": "$2" } } }] }] } }
J
}

start_server() { # more arguments for the k3s server; sets net, base and machine[server]
  local disk start
  say "the server"
  net=$(vx network create --name warmfork --json | jq -r .id)
  base=$(vx disk from-image "$image" --name k3s --json | jq -r .id)
  vx disk wait "$base"
  disk=$(vx disk copy "$base" --name server-boot --json | jq -r .id)
  vx disk wait "$disk" > /dev/null
  start=$(now)
  machine[server]=$(vx machine create "$disk" --name server --cpus 2 --memory 2G --net "eth0=$net:$server_at" --wait --json \
    --command /bin/sh --command -c -- 'mount -t cgroup2 cgroup2 /sys/fs/cgroup
      xtables-set-mode.sh -m '"$iptables_mode"'
      exec k3s server --node-name server --node-ip '"$server_at"' --disable traefik,metrics-server,servicelb,local-storage \
        --disable-helm-controller '"$*" | jq -r .id)
  # Not kubectl yet: it is k3s too, and would choose the build of iptables if it came first.
  for _ in $(seq 300); do inside server test -s /etc/rancher/k3s/k3s.yaml 2> /dev/null && break; sleep 0.1; done
  for _ in $(seq 60); do kube get --raw /readyz > /dev/null 2>&1 && break; sleep 1; done
  kube get --raw /readyz > /dev/null
  ready server
  # Until the controllers have made it, every pod is refused.
  kube wait --for=create serviceaccount/default --timeout=60s > /dev/null
  took server ready_ms $(($(now) - start))
}
