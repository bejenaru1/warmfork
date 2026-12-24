# The command of every node machine. It waits to be told who it is, then runs the k3s agent as that node.
grep -q ' /sys/fs/cgroup cgroup2 ' /proc/mounts || mount -t cgroup2 cgroup2 /sys/fs/cgroup
mkdir -p /run/warmfork /opt/warmfork
# k3s calls a node Ready moments before flannel has written its subnet. A pod that lands in between fails, and is only
# tried again some 13 seconds later. Have the plugin wait for the file instead, for 10 seconds at most.
ln -sf /bin/cni /opt/warmfork/flannel
rm -f /var/lib/rancher/k3s/data/cni/flannel
cat > /var/lib/rancher/k3s/data/cni/flannel <<'PLUGIN'
#!/bin/sh
i=0
while [ ! -s /run/flannel/subnet.env ] && [ $i -lt 500 ]; do sleep 0.02; i=$((i + 1)); done
exec /opt/warmfork/flannel
PLUGIN
chmod +x /var/lib/rancher/k3s/data/cni/flannel
while :; do
  if [ -f /run/warmfork/join ]; then
    . /run/warmfork/join
    rm -f /run/warmfork/join
    until ip -4 addr show eth0 | grep -q "inet $WF_ADDRESS/"; do sleep 0.02; done
    tr -d - < /proc/sys/kernel/random/uuid > /etc/machine-id
    set -- --server "$WF_SERVER" --node-name "$WF_NAME" --node-ip "$WF_ADDRESS"
    [ -z "${WF_PROVIDER_ID:-}" ] || set -- "$@" --kubelet-arg "provider-id=$WF_PROVIDER_ID"
    [ -z "${WF_GROUP:-}" ] || set -- "$@" --node-label "warmfork/group=$WF_GROUP"
    [ -z "${WF_TAINT:-}" ] || set -- "$@" --node-taint "$WF_TAINT"
    K3S_TOKEN=$WF_TOKEN k3s agent "$@" &
    unset WF_TOKEN
    echo $! > /run/warmfork/pid
    wait $!
    echo "the agent of $WF_NAME ended with $?"
    rm -f /run/warmfork/pid
  fi
  sleep 0.05
done
