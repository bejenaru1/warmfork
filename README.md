# warmfork

Kubernetes nodes that are forked, not booted, on [virtax](https://virtax.dev).

A virtax *point* is a snapshot of a running machine, memory included. warmfork prepares one k3s node, captures it, and
starts every further node from that point. The goal is a Cluster Autoscaler provider whose new nodes come from a fork.

**State: feasibility test, passed on 24 December 2026.** Entry for the virtax holiday hackathon, December 2026. Everything here was written during
the hackathon. There is no autoscaler provider yet.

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

## How a fork gets its own identity

The prepared machine never holds a joined node. After it has warmed up, it leaves the cluster, and its node password,
certificates, kubelet state and pod network state are removed. Only then is it captured. A fork is told its name and is
given a join token of its own after it has started.
