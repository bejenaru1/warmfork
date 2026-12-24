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
- **A fork continues where the template stopped.** The point holds a running containerd and a k3s agent that has started
  and does not know yet which node it is. See [below](#what-is-running-in-the-point).
- **Growing from zero uses measured numbers.** `prepare` writes what the template node really had room for on the point.

## Tests

`npm test` runs the service over gRPC against the fake control plane of the virtax SDK.
[`e2e/autoscale.sh`](e2e/autoscale.sh) runs all of it with the real virtax, k3s and Cluster Autoscaler 1.37.0, on
GitHub's hosted runners: three pods that need a node each bring three forks, warmfork is killed and starts again, and
with the pods gone the nodes, machines and disks go too. In three runs of 24 December 2026
([1](https://github.com/bejenaru1/warmfork/actions/runs/51573587038), [2](https://github.com/bejenaru1/warmfork/actions/runs/51574229787), [3](https://github.com/bejenaru1/warmfork/actions/runs/51577244408)), all
three pods were Ready 7.4 to 12.0 s after they were asked for, much as before the
[change below](#what-is-running-in-the-point) (8.3 to 11.4 s). [A run](https://github.com/bejenaru1/warmfork/actions/runs/51613292572)
with network policy turned on took 10.8 and 11.8 s. All of this includes 2 to 3 s until the autoscaler decides, with a
scan every 2 seconds in place of its usual 10.

## What is running in the point

An agent of k3s takes its time to start: its process loads, and it starts containerd, looks whether it answers, and
sleeps for a second before it looks again. None of that depends on which node it is, so it can be done before the
capture:

- **containerd keeps running.** After the template has left the cluster, `guest/node.sh` runs it apart from k3s, with the
  configuration k3s wrote, and agents are told to use it.
- **The next agent is started too, and is held at its first step.** k3s reads its configuration file once, before all
  else. Here that file is a named pipe nobody has written to. `guest/leave.sh` waits until the agent blocks on it, and
  that is the moment to capture. A fork writes its name, address and token into the pipe, and its agent goes on.

A virtax fork gets a new generation id, on which its kernel reseeds its random numbers. The feasibility test checks that
the node passwords and kubelet keys of all forks differ.

[`spike/start.sh`](spike/start.sh) has forks of both kinds of point take turns on one machine: *files*, where the node was
stopped before the capture, and *live*, as above. Medians in seconds, from
[one run](https://github.com/bejenaru1/warmfork/actions/runs/51576378049) on two of GitHub's 4-processor runners:

| | Intel Xeon 6975P-C, files | live | AMD EPYC 9V74, files | live |
| - | - | - | - | - |
| told its name, until the node is Ready | 2.7 | 1.1 | 3.0 | 1.6 |
| one fork, until its first pod is Ready | 4.2 | 2.7 | 4.7 | 4.0 |
| three forks at once, until all three pods are Ready | 5.3 | 4.2 | 6.9 | 7.7 |

One fork at a time gained in all four runs. Three at once gained only where processors were left: on the slower runner
they were 93% busy, and a live fork needed about a quarter more processor time than one of files. In two earlier runs
three at once came out even, within 0.3 s.

These runs were made with network policy off.

What is left of the pod's time is mostly flannel, which first sleeps for a second before it looks whether it knows its
own node.

## The feasibility test

[`spike/run.sh`](spike/run.sh) asks five questions on a real single-node virtax:

1. Does k3s run in a virtax `oci` machine?
2. Do forks of one prepared machine join as separate nodes, each with its own name, address, pod range and machine id?
3. Do pods on two forks reach each other, and does cluster DNS answer?
4. Is a network policy enforced between pods on two forks?
5. How long does a fork take to become a Ready node, next to a machine booted from the image?

It runs on GitHub's hosted runners, see [`.github/workflows/spike.yml`](.github/workflows/spike.yml). To run it
yourself, use an x86-64 Linux server you can throw away, with KVM and kernel 6.17 or later:

```sh
bash scripts/install-virtax.sh
bash spike/run.sh
```

### Result

Seconds from the first call, in [one run](https://github.com/bejenaru1/warmfork/actions/runs/51613298417) with two
booted nodes and three forks on each system:

| | Ubuntu 24.04, booted | Ubuntu 24.04, forked | Ubuntu 26.04, booted | Ubuntu 26.04, forked |
| - | - | - | - | - |
| machine runs | 1.3 to 1.4 | 0.1 | 1.5 to 1.6 | 0.1 to 0.2 |
| node is Ready | 4.3 to 4.9 | 1.6 to 1.8 | 4.7 to 5.5 | 2.8 to 2.9 |
| first pod is Ready | 8.2 to 8.5 | 2.9 to 3.1 | 6.9 to 7.5 | 4.5 to 4.6 |

Every fork was a node of its own, and pods on two forks reached each other by address and by service name.
With a policy for a pod on one fork, the pod it names still got through from another fork, and one it does not name did
not.

A fork saves the machine's boot, the pull of an image the template already holds, and most of the start of the k3s agent.

### What it took

- The template's containers and cgroups must be gone before the capture. Otherwise each fork's kubelet spends about
  20 seconds looking for them.
- k3s calls a node Ready moments before flannel has written its subnet. A pod that lands in between waits some 13 seconds
  for its second try, on booted nodes too. `guest/node.sh` has the flannel plugin wait for the file.
- Network policy needs the legacy build of iptables. k3s brings two builds and picks the nf_tables one here. That one
  turns the `NFLOG` rule, with which k3s logs what a policy blocks, into an nf_tables log expression, and the guest's
  kernel 6.18.66 is built without that (`CONFIG_NFT_LOG`). The rules load all or none, so no policy was enforced.
  [`spike/netpol.sh`](spike/netpol.sh) tries the rules one by one with both builds
  ([run](https://github.com/bejenaru1/warmfork/actions/runs/51613303691)).
- That choice has to be on disk before anything of k3s runs. Each k3s command, `kubectl` too, calls `iptables-restore`
  as it starts, and the first call decides for the whole machine. With only an environment variable for the k3s
  server, a `kubectl` of the test got there first. `guest/node.sh` runs `xtables-set-mode.sh -m legacy` first. If your k3s server is a virtax machine
  too, do the same there.

### Known limits

- k3s loads a node's network policy rules after the node is Ready. The first pods on a new node can run for a moment
  without them, as on any k3s node.
- One virtax worker and one k3s server, on a shared CI runner. The times are for comparing, not for quoting.
- Forks use containerd as it was configured when the point was made. After a change to the registries, prepare a new
  point.
- Treat a point like a secret. The template's credentials are deleted before the capture, but its memory is captured, and
  what the deleted ones left in free memory is not wiped.
- Run one warmfork per virtax cluster and group. Two would remove each other's disks while they fork.
- A fork that was never told to join, because warmfork was killed at that moment, stays until the autoscaler's
  `--max-node-provision-time` is over and it asks for the machine to be removed.
- Mutual TLS and the sweep's handling of real crashes are not covered by the end-to-end test.

## How a fork gets its own identity

The prepared machine never holds a joined node. After it has warmed up, it leaves the cluster, and its node password,
certificates, kubelet state and pod network state are removed. Only then is it captured. A fork is told its name and is
given a join token of its own after it has started.
