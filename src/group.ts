import { randomBytes } from "node:crypto";
import { failed, type Client, type DiskId, type Machine, type MachineId, type NetworkId, type OciPoint } from "virtax";
import type { Cluster } from "./cluster.ts";
import type { GroupConfig } from "./config.ts";
import { join } from "./guest.ts";

export const groupLabel = "warmfork/group";
const scheme = "virtax://";
export const providerID = (machine: MachineId) => `${scheme}${machine}`;

export interface Instance {
  readonly id: string;
  readonly state: "running" | "creating" | "deleting";
  readonly error?: { readonly code: string; readonly message: string; readonly exhausted: boolean };
}

/** A request that does not fit the group as it is. */
export class Refused extends Error {}

const missing = (error: unknown) => {
  if (!failed(error, "missing")) throw error;
};
const words = (error: unknown) => (error instanceof Error ? error.message : String(error));

export interface Surroundings {
  readonly client: Client;
  readonly cluster: Cluster;
  readonly network: NetworkId;
  readonly server: string;
  readonly log: (line: string) => void;
}

/**
 * Nodes forked from one point. Virtax holds the truth: a machine belongs to the group by its label, from the call that
 * creates it. Kept here is only what is under way, so the service can be restarted at any time.
 */
export class Group {
  readonly config: GroupConfig;
  readonly #at: Surroundings;
  readonly #labels: Readonly<Record<string, string>>;
  /** Forks under way, by name. */
  readonly #creating = new Map<string, Promise<void>>();
  /** Forks that came to nothing, kept until the autoscaler has seen why. */
  readonly #failures = new Map<string, NonNullable<Instance["error"]>>();
  readonly #removing = new Set<MachineId>();

  constructor(config: GroupConfig, at: Surroundings) {
    this.config = config;
    this.#at = at;
    this.#labels = { [groupLabel]: config.id };
  }

  async point(): Promise<OciPoint> {
    const point = await this.#at.client.point.get(this.config.point);
    if (point.kind !== "oci") throw new Error(`${point.id} is not of an oci machine`);
    if (point.failed) throw new Error(`${point.id} can start no machine: ${point.failed}`);
    return point;
  }

  async machines(): Promise<Machine[]> {
    const machines = await this.#at.client.machine.list({ labels: this.#labels });
    return machines.filter((machine) => !this.#removing.has(machine.id));
  }

  async #members(): Promise<Set<string>> {
    // Those under way are read first: one that finishes meanwhile is then in both, and counts once by its name.
    const underWay = [...this.#creating.keys()];
    const machines = await this.machines();
    return new Set([...underWay, ...this.#creating.keys(), ...this.#failures.keys(), ...machines.map((machine) => machine.name ?? machine.id)]);
  }

  async target(): Promise<number> {
    return (await this.#members()).size;
  }

  async instances(): Promise<Instance[]> {
    const underWay = new Set(this.#creating.keys());
    const machines = await this.#at.client.machine.list({ labels: this.#labels });
    const made = new Set(machines.map((machine) => machine.name));
    return [
      ...machines.map((machine): Instance => ({
        id: providerID(machine.id),
        state: this.#removing.has(machine.id) ? "deleting" : underWay.has(machine.name ?? "") ? "creating" : "running",
      })),
      ...[...underWay].filter((name) => !made.has(name)).map((name): Instance => ({ id: scheme + name, state: "creating" })),
      ...[...this.#failures].map(([name, error]): Instance => ({ id: scheme + name, state: "creating", error })),
    ];
  }

  /** Answers once the forks are counted. They are made behind it, since the autoscaler waits only a few seconds. */
  async increase(delta: number): Promise<void> {
    if (delta <= 0) throw new Refused("a group grows by at least one node");
    const target = await this.target();
    if (target + delta > this.config.max) throw new Refused(`${this.config.id} has ${target} nodes and may have ${this.config.max}: no room for ${delta} more`);
    for (let n = 0; n < delta; n++) {
      const name = `${this.config.id}-${randomBytes(4).toString("hex")}`;
      this.#creating.set(name, this.#make(name));
    }
  }

  async #make(name: string): Promise<void> {
    const start = performance.now();
    try {
      await this.#fork(name);
      this.#at.log(`${name}: forked and told to join in ${Math.round(performance.now() - start)} ms`);
    } catch (error) {
      this.#at.log(`${name}: no fork: ${words(error)}`);
      this.#failures.set(name, { code: failed(error) ? error.failure.code : "fork-failed", message: words(error), exhausted: failed(error, "exhausted") });
    } finally {
      this.#creating.delete(name);
    }
  }

  async #fork(name: string): Promise<void> {
    const { client, cluster, network, server } = this.#at;
    const [point, token] = await Promise.all([this.point(), cluster.joinToken(name)]);
    const from = point.disks["boot"];
    if (!from) throw new Error(`${point.id} has no boot disk`);
    const disk = await client.disk.copy(from, { name, labels: this.#labels }, { wait: true, signal: AbortSignal.timeout(60_000) });
    let machine: Machine | undefined;
    try {
      machine = await client.machine.create({
        name,
        labels: this.#labels,
        from: await client.image.point(point, { disk }),
        devices: [client.machine.device.net({ name: "eth0", network })],
      });
      machine = await client.machine.until(machine, "running", { signal: AbortSignal.timeout(60_000) });
      const net = machine.devices.find((device) => device.kind === "net");
      if (!net) throw new Error(`${machine.id} has no net`);
      await join(client, machine.id, { name, address: net.ip, server, token, providerID: providerID(machine.id), group: this.config.id });
    } catch (error) {
      const left = machine ? this.#destroy(machine.id) : client.disk.remove(disk);
      await left.catch((later) => this.#at.log(`${name}: left behind for the next sweep: ${words(later)}`));
      throw error;
    }
  }

  async #destroy(machine: MachineId): Promise<void> {
    const { client } = this.#at;
    this.#removing.add(machine);
    try {
      await client.machine.stop(machine, { force: true, wait: true, signal: AbortSignal.timeout(60_000) }).catch(missing);
      await client.machine.remove(machine, { disks: "boot" }).catch(missing);
    } finally {
      this.#removing.delete(machine);
    }
  }

  /** Removes these nodes: machine, boot disk and Node object. All that can go do, and the first failure is told. */
  async remove(nodes: readonly { name: string; providerID: string }[]): Promise<void> {
    const machines = new Map((await this.machines()).map((machine) => [providerID(machine.id), machine]));
    // All are looked at before any is touched.
    const steps = nodes.map(({ name, providerID: given }) => {
      const label = given.slice(scheme.length);
      if (this.#failures.has(label)) return async () => void this.#failures.delete(label);
      const machine = machines.get(given);
      if (!machine) throw new Refused(`${name || given} is no node of ${this.config.id}`);
      if (this.#creating.has(machine.name ?? "")) throw new Refused(`${machine.name} is still being made`);
      return async () => {
        await this.#destroy(machine.id);
        await this.#at.cluster.forget(machine.name ?? name);
        this.#at.log(`${machine.name}: removed`);
      };
    });
    const results = await Promise.allSettled(steps.map((step) => step()));
    const bad = results.find((result) => result.status === "rejected");
    if (bad) throw bad.reason;
  }

  /** Gives up nodes that never came to be. Real ones are only removed by name. */
  decrease(delta: number): void {
    const names = [...this.#failures.keys()];
    if (delta >= 0) throw new Refused("the target is decreased by a negative number");
    if (names.length < -delta) throw new Refused(`${this.config.id} has only ${names.length} nodes that were asked for and do not exist`);
    for (const name of names.slice(0, -delta)) this.#failures.delete(name);
  }

  /** Clears what a crash can leave: machines that stopped, disks no machine has, and Node objects without a machine. */
  async sweep(): Promise<void> {
    const { client, cluster, log } = this.#at;
    // The Node objects come first, so that a machine made after them cannot look like it is missing.
    const nodes = await cluster.nodes();
    const machines = await this.machines();
    for (const machine of machines) {
      if (machine.phase !== "stopped" || machine.wanted !== "stopped" || this.#creating.has(machine.name ?? "")) continue;
      await this.#destroy(machine.id);
      log(`${machine.name}: had stopped, removed`);
    }
    const known = new Set((await client.machine.list({ labels: this.#labels })).map((machine) => providerID(machine.id)));
    for (const node of nodes) {
      // A node that is Ready has a machine, whatever the list says: then the list is not to be trusted.
      if (node.ready || node.labels[groupLabel] !== this.config.id || !node.providerID.startsWith(scheme) || known.has(node.providerID)) continue;
      await cluster.forget(node.name);
      log(`${node.name}: has no machine, its Node object is removed`);
    }
    const unused = await client.disk.list({ unused: true, labels: this.#labels });
    for (const disk of unused.filter((disk) => !this.#creating.has(disk.name ?? ""))) await this.#drop(disk.id);
  }

  async #drop(disk: DiskId): Promise<void> {
    await this.#at.client.disk.remove(disk).catch(missing);
    this.#at.log(`${disk}: no machine has it, removed`);
  }

  /** Until nothing is being forked. */
  async settled(): Promise<void> {
    await Promise.all(this.#creating.values());
  }
}
