# Takes a node's identity away and keeps what makes it warm: images, unpacked layers and the page cache. Then waits until
# containerd runs again and the next agent waits for its configuration, which is the moment to capture.
set -u
run=/run/warmfork
pods=/sys/fs/cgroup/kubepods
# The API forgets a pod before its containers are gone. A fork that finds their cgroups spends 20 seconds on them.
crictl rmp -f -a > /dev/null
agent=$(cat $run/pid)
kill "$agent"
i=0
while kill -0 "$agent" 2>/dev/null && [ $i -lt 200 ]; do sleep 0.1; i=$((i + 1)); done
for p in /proc/[0-9]*; do
  case "$(cat "$p/comm" 2>/dev/null)" in
    containerd*) kill -9 "${p#/proc/}" ;;
  esac
done
[ ! -e $pods/cgroup.kill ] || echo 1 > $pods/cgroup.kill
sleep 0.5
[ ! -d $pods ] || find $pods -depth -type d -exec rmdir {} +
grep -E ' (/run/k3s|/var/lib/kubelet|/run/netns)[^ ]*' /proc/mounts | cut -d' ' -f2 | sort -r | while read -r m; do
  umount -l "$m"
done
# The rules for the template's pods would hold for a fork's pods with the same addresses, until its first full sync.
PATH=$PATH:/bin/aux
iptables-save | grep -vE 'KUBE-(ROUTER|NWPLCY|POD-FW)' | iptables-restore
ipset list -n | while read -r set; do ipset destroy "$set"; done
[ -z "$(iptables-save | grep -E 'KUBE-(ROUTER|NWPLCY|POD-FW)'; ipset list -n)" ] || { echo "network policy rules are still here"; exit 1; }
for link in flannel.1 cni0; do ip link delete "$link" 2>/dev/null; done
state=/var/lib/rancher/k3s/agent
find $state -maxdepth 1 -type f -exec rm -f {} +
rm -rf /etc/rancher/node $state/etc/*.json /var/lib/kubelet/* /var/lib/cni/* /run/flannel /run/k3s /etc/machine-id
sync
left=$(find $state /etc/rancher /var/lib/kubelet \( -name '*.key' -o -name '*.kubeconfig' -o -name password \) 2>/dev/null)
[ ! -d $pods ] || left="$left $pods"
[ -z "$left" ] || { echo "still here: $left"; exit 1; }
touch $run/left
i=0
until crictl info > /dev/null 2>&1 && next=$(cat $run/pid) && [ "$next" != "$agent" ] &&
  cat /proc/"$next"/task/*/wchan 2>/dev/null | grep -q wait_for_partner; do
  i=$((i + 1))
  [ $i -lt 100 ] || { echo "containerd and the next agent are not waiting"; cat /proc/"$(cat $run/pid)"/task/*/wchan; crictl info; exit 1; }
  sleep 0.1
done
echo "the node has left"
