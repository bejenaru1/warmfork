import { randomBytes } from "node:crypto";
import { setTimeout as sleep } from "node:timers/promises";
import protobuf from "protobufjs";
import { fileURLToPath } from "node:url";
import { MiB, type Client, type NetworkId, type OciPoint, type Point } from "virtax";
import type { Cluster, ClusterNode } from "./cluster.ts";
import { groupLabel, providerID } from "./group.ts";
import { join, leave, nodeScript, run } from "./guest.ts";

/** What a node of the point has room for, kept with the point as labels: measured on the template, not guessed. */
const resources = { cpu: "warmfork/cpu", memory: "warmfork/memory", "ephemeral-storage": "warmfork/ephemeral-storage", pods: "warmfork/pods" };

export interface Template {
  readonly image: string;
  readonly network: NetworkId;
  readonly server: string;
  readonly cpus: number;
  readonly memoryMiB: number;
  /** Images the forks have from the start. */
  readonly images: readonly string[];
}

/** Boots a node, lets it join once, pulls the images, has it leave, and captures it. */
export async function prepare(client: Client, cluster: Cluster, wanted: Template, log: (line: string) => void): Promise<OciPoint> {
  const name = `warmfork-template-${randomBytes(3).toString("hex")}`;
  const { network } = wanted;
  const machine = await client.machine.create({
    name,
    cpus: wanted.cpus,
    memory: MiB(wanted.memoryMiB),
    from: await client.image.oci(wanted.image, { name }),
    command: ["/bin/sh", "-c"],
    args: [nodeScript],
    devices: [client.machine.device.net({ name: "eth0", network })],
  });
  try {
    const running = await client.machine.until(machine, "running", { signal: AbortSignal.timeout(60_000) });
    const net = running.devices.find((device) => device.kind === "net");
    if (!net) throw new Error(`${machine.id} has no net`);
    // The taint keeps the cluster's pods away from a node that is about to go.
    const as = { name, address: net.ip, server: wanted.server, providerID: providerID(machine.id), group: "template", taint: "warmfork/template=true:NoSchedule" };
    await run(client, machine.id, ["sh", "-c", "i=0; until [ -d /run/warmfork ]; do i=$((i + 1)); [ $i -lt 500 ] || exit 1; sleep 0.02; done"]);
    await join(client, machine.id, { ...as, token: await cluster.joinToken(name) });
    const node = await ready(cluster, name);
    log(`${name}: joined`);
    // The image every pod's sandbox needs is named in containerd's configuration.
    const config = await run(client, machine.id, ["cat", "/var/lib/rancher/k3s/agent/etc/containerd/config.toml"]);
    const sandbox = /^\s*sandbox(?:_image)? = ["'](.+)["']/m.exec(config)?.[1];
    if (!sandbox) throw new Error("containerd's configuration names no sandbox image");
    await Promise.all([sandbox, ...wanted.images].map((image) => run(client, machine.id, ["crictl", "pull", image])));
    log(`${name}: has ${[sandbox, ...wanted.images].join(", ")}`);
    await cluster.forget(name);
    await leave(client, machine.id);
    const labels = Object.fromEntries(Object.entries(resources).map(([resource, label]) => [label, node.allocatable[resource] ?? "0"]));
    if (running.kind !== "oci") throw new Error(`${machine.id} is not an oci machine`);
    return await client.machine.capture(running, { name, labels }, { wait: true });
  } finally {
    await cluster.forget(name).catch((error) => log(`${name}: its Node object is still there: ${error}`));
    await client.machine.stop(machine, { force: true, wait: true });
    await client.machine.remove(machine, { disks: "boot" });
  }
}

async function ready(cluster: Cluster, name: string): Promise<ClusterNode> {
  for (const end = Date.now() + 90_000; Date.now() < end; await sleep(250)) {
    const node = (await cluster.nodes()).find((node) => node.name === name);
    if (node?.ready) return node;
  }
  throw new Error(`${name} did not become Ready within 90 seconds`);
}

const Node = protobuf.loadSync(fileURLToPath(new URL("../proto/node.proto", import.meta.url))).lookupType("warmfork.Node");

/** A node of the group before there is one, so that the autoscaler can grow a group from zero. */
export function templateNode(group: string, point: Point): Uint8Array {
  const room = Object.fromEntries(
    Object.entries(resources).map(([resource, label]) => {
      const amount = point.labels?.[label];
      if (!amount) throw new Error(`${point.id} does not say its ${resource}: capture it with warmfork prepare`);
      return [resource, { string: amount }];
    }),
  );
  const arch = point.needs.architecture === "arm64" ? "arm64" : "amd64";
  const labels = {
    [groupLabel]: group,
    "kubernetes.io/arch": arch,
    "kubernetes.io/os": "linux",
    "kubernetes.io/hostname": `${group}-template`,
    "node.kubernetes.io/instance-type": "k3s",
  };
  return Node.encode(
    Node.fromObject({
      metadata: { name: `${group}-template`, labels },
      spec: { providerID: `virtax://${group}-template` },
      status: { capacity: room, allocatable: room, conditions: [{ type: "Ready", status: "True" }] },
    }),
  ).finish();
}
