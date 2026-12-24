# Takes a node's identity away and keeps what makes it warm: images, unpacked layers and the page cache.
set -u
[ -f /run/warmfork/pid ] && kill "$(cat /run/warmfork/pid)"
i=0
while [ -f /run/warmfork/pid ] && [ $i -lt 200 ]; do sleep 0.1; i=$((i + 1)); done
for p in /proc/[0-9]*; do
  case "$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null)" in
    *containerd*) kill -9 "${p#/proc/}" ;;
  esac
done
sleep 0.5
grep -E ' (/run/k3s|/var/lib/kubelet|/run/netns)[^ ]*' /proc/mounts | cut -d' ' -f2 | sort -r | while read -r m; do
  umount -l "$m"
done
for link in flannel.1 cni0; do ip link delete "$link" 2>/dev/null; done
agent=/var/lib/rancher/k3s/agent
find $agent -maxdepth 1 -type f -exec rm -f {} +
rm -rf /etc/rancher/node $agent/etc/*.json /var/lib/kubelet/* /var/lib/cni/* /run/flannel /run/k3s /etc/machine-id
sync
left=$(find $agent /etc/rancher /var/lib/kubelet \( -name '*.key' -o -name '*.kubeconfig' -o -name password \) 2>/dev/null)
[ -z "$left" ] || { echo "still here: $left"; exit 1; }
echo "the node has left"
