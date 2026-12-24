#!/usr/bin/env bash
# How long does a fork take to become a node, with what in the point? Forks of two points take turns on one worker:
#   files  the node was stopped before the capture, so the point has its images and page cache (the scripts of 956811c)
#   live   containerd runs in the point, and an agent waits for its configuration
set -Eeuo pipefail
cd "$(dirname "$0")/.."
. scripts/server.sh
busybox=docker.io/library/busybox:1.37
rounds=${ROUNDS:-5}
declare -A point disk

failed() {
  local code=$?
  trap - ERR
  echo "FAILED with $code at line $1"
  set +e
  kube get nodes,pods -A -o wide
  for m in "${!machine[@]}"; do [ "$m" = server ] || { say "machine $m"; vx machine logs "${machine[$m]}" --tail 70; }; done
  exit "$code"
}
trap 'failed $LINENO' ERR

# Every line the agent says gets the guest's uptime in front, so that a start can be taken apart afterwards.
stamped() { # directory: its node.sh, with stamps
  python3 - "$1/node.sh" <<'P'
import re, sys
text = open(sys.argv[1]).read()
text, n = re.subn(r'^(.*k3s agent.*?) &$', r'\1 > /run/warmfork/said 2>\&1 &'.replace('\\&', '&'), text, flags=re.M)
assert n == 1
stamp = '''
mkfifo /run/warmfork/said
while :; do while IFS= read -r line; do read -r up rest < /proc/uptime; echo "@$up $line"; done < /run/warmfork/said; done &
said() { read -r up rest < /proc/uptime; echo "@$up warmfork: $*"; }
'''
text = re.sub(r'^(mkdir -p /run/warmfork.*)$', lambda m: m[1] + stamp, text, count=1, flags=re.M)
text, n = re.subn(r'^( *)(rm -f (?:/run/warmfork|\$run)/join)$', r'\1\2\n\1said told', text, flags=re.M)
assert n == 1
print(text)
P
}
join() { # name address token
  printf 'WF_NAME=%s\nWF_ADDRESS=%s\nWF_SERVER=https://%s:6443\nWF_TOKEN=%s\n' "$1" "$2" "$server_at" "$3" |
    vx machine exec "${machine[$1]}" --input -- sh -c 'umask 077; cat > /run/warmfork/new && mv /run/warmfork/new /run/warmfork/join'
}
# What the host did meanwhile: share of its processors in use, and share of the time in which something waited for a
# processor, for the disk or for memory.
usage() { awk '/^cpu /{ busy = $2 + $3 + $4 + $7 + $8 + $9; print busy, busy + $5 + $6 }' /proc/stat; cat /proc/uptime
  for what in cpu io memory; do sed -n 's/^some.*total=//p' /proc/pressure/$what 2> /dev/null || echo 0; done; }
used() { # name, before: a line for results/host.tsv
  { echo "$2"; usage; } | paste -sd' ' | awk -v name="$1" '{ us = ($10 - $3) * 1e4
    printf "%s\t%d%% of the processors\twaiting for cpu %d%%, io %d%%, memory %d%%\n", name, 100 * ($8 - $1) / ($9 - $2),
      ($12 - $5) / us, ($13 - $6) / us, ($14 - $7) / us }' | tee -a results/host.tsv
}
token() { inside server k3s token create --ttl 1h | tr -d '\r\n'; }
pod() { # node
  kube run "web-$1" --image="$busybox" --overrides="{\"spec\":{\"nodeName\":\"$1\",\"terminationGracePeriodSeconds\":0}}" \
    --command -- sleep 1000 > /dev/null
  kube wait --for=condition=Ready "pod/web-$1" --timeout=60s > /dev/null
}
template() { # variant address
  local name=template-$1 boot
  boot=$(vx disk copy "$base" --name "$name" --json | jq -r .id)
  vx disk wait "$boot" > /dev/null
  machine[$name]=$(vx machine create "$boot" --name "$name" --cpus 2 --memory 1536M --net "eth0=$net:$2" --wait --json \
    --command /bin/sh --command -c -- "$(stamped "variants/$1")" | jq -r .id)
  until inside "$name" test -d /run/warmfork; do sleep 0.2; done
  join "$name" "$2" "$(token)"
  ready "$name"
  pod "$name"
  kube delete pod "web-$name" --wait=true > /dev/null
  kube delete node "$name" > /dev/null
  inside "$name" sh -c "$(cat "variants/$1/leave.sh")"
  point[$1]=$(vx machine capture "${machine[$name]}" --name "$name" --json | jq -r .id)
  vx point wait "${point[$1]}"
  disk[$1]=$(vx point get "${point[$1]}" --json | jq -r '.disks[] | select(.name == "boot") | .disk')
  vx machine logs "${machine[$name]}" --tail 3000 > "results/$name.log" 2>&1
  vx machine stop "${machine[$name]}" --force > /dev/null
}

rm -rf variants && mkdir -p variants/files variants/live
for f in node.sh leave.sh; do git show "956811c:guest/$f" > "variants/files/$f"; cp "guest/$f" variants/live/; done
start_server
nproc; head -3 /proc/meminfo; grep -m1 "model name" /proc/cpuinfo
: > results/host.tsv
say "the two points"
template files 10.64.7.21
template live 10.64.7.22

say "forks in turns"
for n in $(seq "$rounds"); do
  for variant in files live; do
    name=$variant-$n address=10.64.7.$((30 + n * 2 + (${#variant} % 2)))
    secret=$(token)
    boot=$(vx disk copy "${disk[$variant]}" --name "$name" --json | jq -r .id)
    vx disk wait "$boot" > /dev/null
    start=$(now)
    before=$(usage)
    machine[$name]=$(vx machine create "$boot" --point "${point[$variant]}" --name "$name" --net "eth0=$net:$address" --wait --json | jq -r .id)
    join "$name" "$address" "$secret"
    ready "$name"
    took "$name" ready_ms $(($(now) - start))
    pod "$name"
    took "$name" pod_ms $(($(now) - start))
    used "$name" "$before"
    vx machine logs "${machine[$name]}" --tail 3000 > "results/$name.log" 2>&1
    kube delete pod "web-$name" --wait=false > /dev/null
    kube delete node "$name" > /dev/null
    vx machine stop "${machine[$name]}" --force > /dev/null
  done
done

one_of_three() { # variant name address token
  local boot
  boot=$(vx disk copy "${disk[$1]}" --name "$2" --json | jq -r .id)
  vx disk wait "$boot" > /dev/null
  machine[$2]=$(vx machine create "$boot" --point "${point[$1]}" --name "$2" --net "eth0=$net:$3" --wait --json | jq -r .id)
  echo "${machine[$2]}" > "variants/$2"
  join "$2" "$3" "$4"
  ready "$2"
  pod "$2"
}
say "three forks at once, in turns"
for n in $(seq "${TOGETHER:-4}"); do
  for variant in files live; do
    secrets=(); for _ in 1 2 3; do secrets+=("$(token)"); done
    pids=(); before=$(usage); start=$(now)
    for k in 1 2 3; do
      one_of_three "$variant" "$variant-three-$n-$k" "10.64.7.$((60 + n * 10 + k + 5 * (${#variant} % 2)))" "${secrets[k - 1]}" & pids+=($!)
    done
    for pid in "${pids[@]}"; do wait "$pid"; done
    took "$variant-three-$n" three_ms $(($(now) - start))
    used "$variant-three-$n" "$before"
    for k in 1 2 3; do
      name=$variant-three-$n-$k
      kube delete pod "web-$name" --wait=false > /dev/null
      kube delete node "$name" > /dev/null
      vx machine stop "$(cat "variants/$name")" --force > /dev/null
    done
  done
done

say "inside a fork, in ms from being told which node it is"
python3 spike/start.py results | tee results/start.md
[ -z "${GITHUB_STEP_SUMMARY:-}" ] || cat results/start.md >> "$GITHUB_STEP_SUMMARY"
