# The command of every node machine. It waits to be told who it is, then runs the k3s agent as that node.
grep -q ' /sys/fs/cgroup cgroup2 ' /proc/mounts || mount -t cgroup2 cgroup2 /sys/fs/cgroup
mkdir -p /run/warmfork
while :; do
  if [ -f /run/warmfork/join ]; then
    . /run/warmfork/join
    rm -f /run/warmfork/join
    until ip -4 addr show eth0 | grep -q "inet $WF_ADDRESS/"; do sleep 0.02; done
    tr -d - < /proc/sys/kernel/random/uuid > /etc/machine-id
    K3S_TOKEN=$WF_TOKEN k3s agent --server "$WF_SERVER" --node-name "$WF_NAME" --node-ip "$WF_ADDRESS" &
    unset WF_TOKEN
    echo $! > /run/warmfork/pid
    wait $!
    echo "the agent of $WF_NAME ended with $?"
    rm -f /run/warmfork/pid
  fi
  sleep 0.05
done
