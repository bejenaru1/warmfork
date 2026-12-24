# warmfork

Kubernetes nodes that are forked, not booted, on [virtax](https://virtax.dev).

A virtax *point* is a snapshot of a running machine, memory included. warmfork prepares one k3s node, captures it, and
gives [Cluster Autoscaler](https://github.com/kubernetes/autoscaler/tree/master/cluster-autoscaler) forks of it as
nodes: pods with no room bring forks, and forks with no pods go away.

Entry for the virtax holiday hackathon, December 2026. Everything here was written during the hackathon.

**State:** works end to end with the real autoscaler on one virtax worker. See [the limits](#known-limits).

## Use it

You need a virtax cluster, a k3s server its machines can reach, and Node 24. `VIRTAX_API` and `VIRTAX_API_KEY` name the
virtax cluster and `KUBECONFIG` the Kubernetes one.

```sh
npm ci

# Boots a k3s node, pulls the images, has it leave the cluster, captures it. Prints the id of the point.
node src/main.ts prepare --server https://10.64.7.10:6443 --network net_... --pull docker.io/library/busybox:1.37

# Serves forks of that point.
node src/main.ts serve warmfork.json
```

```json
{
  "listen": "127.0.0.1:8086",
  "server": "https://10.64.7.10:6443",
  "network": "net_...",
  "groups": [{ "id": "small", "point": "pnt_...", "min": 0, "max": 5 }]
}
```

Run the autoscaler with `--cloud-provider=externalgrpc --cloud-config=cloud.yaml`, where `cloud.yaml` holds
`address: "127.0.0.1:8086"`. Whoever reaches the service can add and remove nodes: keep it on loopback, or give `tls`
with `cert`, `key` and `ca` for mutual TLS.

In Kubernetes, warmfork lists and deletes nodes, and creates secrets in `kube-system` for the join tokens.

## How it works

- **Virtax holds the state.** A machine belongs to a group by a label it has from the call that creates it. The target
  size is what is there plus what is being made, never a number of its own, so the service can be killed at any time.
- **Growing answers at once.** The autoscaler waits five seconds for an answer. The forks are made behind it, and one
  that fails is reported with the reason, so that the autoscaler can back off or try another group.
- **Removing is complete.** The machine, its boot disk and its Node object go together. The autoscaler leaves the Node
  object to the cloud, and here that is warmfork.
- **A sweep clears what a crash leaves:** stopped machines, disks no machine has, and Node objects whose machine is gone.
- **Growing from zero uses measured numbers.** `prepare` writes what the template node really had room for on the point.

## Tests

`npm test` runs the service over gRPC against the fake control plane of the virtax SDK.
[`e2e/autoscale.sh`](e2e/autoscale.sh) runs all of it with the real virtax, k3s and Cluster Autoscaler 1.37.0, on
GitHub's hosted runners: three pods that need a node each bring three forks, warmfork is killed and starts again, and
with the pods gone the nodes, machines and disks go too. In
[one run](https://github.com/bejenaru1/warmfork/actions/runs/51571476488) of 24 December 2026, all
three pods were Ready 8.3 s (Ubuntu 24.04) and 10.1 s (26.04) after they were asked for. That includes the autoscaler's
own decision, with a scan every 2 seconds in place of its usual 10.

## The feasibility test

[`spike/run.sh`](spike/run.sh) asks four questions on a real single-node virtax:

1. Does k3s run in a virtax `oci` machine?
2. Do forks of one prepared machine join as separate nodes, each with its own name, address, pod range and machine id?
3. Do pods on two forks reach each other, and does cluster DNS answer?
4. How long does a fork take to become a Ready node, next to a machine booted from the image?

It runs on GitHub's hosted runners, see [`.github/workflows/spike.yml`](.github/workflows/spike.yml). To run it
yourself, use an x86-64 Linux server you can throw away, with KVM and kernel 6.17 or later:

```sh
bash scripts/install-virtax.sh
bash spike/run.sh
```

### Result

Seconds from the first call, in [one run](https://github.com/bejenaru1/warmfork/actions/runs/51567584138) with two
booted nodes and three forks on each system:

| | Ubuntu 24.04, booted | Ubuntu 24.04, forked | Ubuntu 26.04, booted | Ubuntu 26.04, forked |
| - | - | - | - | - |
| machine runs | 1.4 | 0.1 | 1.1 | 0.1 to 0.4 |
| node is Ready | 4.9 to 5.1 | 4.2 to 4.3 | 4.1 to 4.2 | 3.6 to 3.7 |
| first pod is Ready | 8.7 to 9.4 | 5.4 to 5.5 | 6.4 to 7.2 | 4.9 to 5.0 |

Every fork was a node of its own, and pods on two forks reached each other by address and by service name.

A fork saves the machine's boot and the pull of an image the template already holds. It does not yet save the start of
the k3s agent, which is most of what is left.

### What it took

- The template's containers and cgroups must be gone before the capture. Otherwise each fork's kubelet spends about
  20 seconds looking for them.
- k3s calls a node Ready moments before flannel has written its subnet. A pod that lands in between waits some 13 seconds
  for its second try, on booted nodes too. `guest/node.sh` has the flannel plugin wait for the file.

### Known limits

- The network policy controller of k3s is off: its iptables rules did not load in the guest. The cause is not known yet.
- One virtax worker and one k3s server, on a shared CI runner. The times are for comparing, not for quoting.
- Run one warmfork per virtax cluster and group. Two would remove each other's disks while they fork.
- A fork that was never told to join, because warmfork was killed at that moment, stays until the autoscaler's
  `--max-node-provision-time` is over and it asks for the machine to be removed.
- Mutual TLS and the sweep's handling of real crashes are not covered by the end-to-end test.

## How a fork gets its own identity

The prepared machine never holds a joined node. After it has warmed up, it leaves the cluster, and its node password,
certificates, kubelet state and pod network state are removed. Only then is it captured. A fork is told its name and is
given a join token of its own after it has started.
