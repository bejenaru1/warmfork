# The command of every node machine. It waits to be told who it is, then has the k3s agent run as that node.
#
# The agent is started before that. It reads its configuration once, first of all, and here from a pipe that nothing has
# been written to yet: so a point can hold an agent that has started and does not know which node it is.
run=/run/warmfork
# k3s brings two builds of iptables and picks the nf_tables one here. That one turns the NFLOG rule of the network policy
# controller into an nf_tables log expression, which the kernel of a virtax guest is built without (CONFIG_NFT_LOG), and
# then none of the controller's rules load. The legacy build uses xt_NFLOG, which the kernel has.
# Before anything of k3s runs: each of its commands, kubectl too, calls iptables as it starts, and the first call decides.
xtables-set-mode.sh -m legacy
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

keep_containerd() {
  while :; do
    containerd -c /var/lib/rancher/k3s/agent/etc/containerd/config.toml >> /var/lib/rancher/k3s/agent/containerd/containerd.log 2>&1
    echo "containerd ended with $?"
    sleep 1
  done
}

runtime=
while :; do
  rm -f $run/config
  mkfifo -m 600 $run/config
  K3S_CONFIG_FILE=$run/config k3s agent &
  agent=$!
  echo $agent > $run/pid
  until [ -f $run/join ]; do sleep 0.02; done
  . $run/join
  rm -f $run/join
  until ip -4 addr show eth0 | grep -q "inet $WF_ADDRESS/"; do sleep 0.02; done
  tr -d - < /proc/sys/kernel/random/uuid > /etc/machine-id
  {
    echo "server: '$WF_SERVER'"
    echo "token: '$WF_TOKEN'"
    echo "node-name: '$WF_NAME'"
    echo "node-ip: '$WF_ADDRESS'"
    [ -z "${WF_PROVIDER_ID:-}" ] || echo "kubelet-arg: ['provider-id=$WF_PROVIDER_ID']"
    [ -z "${WF_GROUP:-}" ] || echo "node-label: ['warmfork/group=$WF_GROUP']"
    [ -z "${WF_TAINT:-}" ] || echo "node-taint: ['$WF_TAINT']"
    [ -z "$runtime" ] || echo "container-runtime-endpoint: '$runtime'"
  } > $run/config
  rm -f $run/config
  unset WF_TOKEN
  wait $agent
  echo "the agent of $WF_NAME ended with $?"
  # Only leave.sh makes this file. An agent that ended for another reason stays down, and its node becomes NotReady.
  until [ -f $run/left ]; do sleep 0.1; done
  rm -f $run/left
  # The first agent wrote containerd's configuration. From here on containerd runs by itself, and is in the point too.
  runtime=unix:///run/k3s/containerd/containerd.sock
  keep_containerd &
done
