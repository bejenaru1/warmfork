# warmfork

Kubernetes nodes that are forked, not booted, on [virtax](https://virtax.dev).

A virtax *point* is a snapshot of a running machine, memory included. warmfork prepares one k3s node, captures it, and
starts every further node from that point. The goal is a Cluster Autoscaler provider whose new nodes come from a fork.

**State: feasibility test.** Entry for the virtax holiday hackathon, December 2026. Everything here was written during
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

## How a fork gets its own identity

The prepared machine never holds a joined node. After it has warmed up, it leaves the cluster, and its node password,
certificates, kubelet state and pod network state are removed. Only then is it captured. A fork is told its name and is
given a join token of its own after it has started.
