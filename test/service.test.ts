import assert from "node:assert/strict";
import { afterEach, beforeEach, test } from "node:test";
import { setTimeout as sleep } from "node:timers/promises";
import * as grpc from "@grpc/grpc-js";
import protobuf from "protobufjs";
import { connect, GiB, VirtaxError, type Client, type OciMachine } from "virtax";
import { control, type Control, type ControlOptions } from "virtax/testing";
import { tokenSecret, type Cluster, type ClusterNode } from "../src/cluster.ts";
import { parse, type Config } from "../src/config.ts";
import { groupLabel } from "../src/group.ts";
import { definition, listen, service } from "../src/service.ts";

const room = { "warmfork/cpu": "2", "warmfork/memory": "1482912Ki", "warmfork/ephemeral-storage": "10Gi", "warmfork/pods": "110" };

class FakeCluster implements Cluster {
  objects: ClusterNode[] = [];
  joinToken = async (node: string) => `K10aa::${node.slice(-6)}.secret`;
  nodes = async () => [...this.objects];
  forget = async (name: string) => void (this.objects = this.objects.filter((node) => node.name !== name));
  add(name: string, providerID: string, ready: boolean, group = "small") {
    this.objects.push({ name, providerID, ready, labels: { [groupLabel]: group }, allocatable: {} });
  }
}

let virtax: Control;
let client: Client;
let cluster: FakeCluster;
let config: Config;
let joins: string[];
let closers: (() => unknown)[];

async function start(options: ControlOptions = {}) {
  joins = [];
  virtax = await control({
    exec: ({ input }) => (joins.push(new TextDecoder().decode(input)), { code: 0 }),
    ...options,
  });
  client = await connect({ endpoint: "api.virtax.example", apiKey: "key-1" });
  closers.push(() => client.close(), () => virtax.close());
  const network = await client.network.create({});
  const template = (await client.machine.create({ cpus: 2, memory: GiB(1), from: await client.image.oci("docker.io/rancher/k3s:v1") })) as OciMachine;
  await client.machine.until(template, "running");
  const point = await client.machine.capture(template, { labels: room }, { wait: true });
  config = { listen: "127.0.0.1:0", server: "https://10.64.7.10:6443", network: network.id, groups: [{ id: "small", point: point.id, min: 0, max: 3 }] };
}

/** The service as the autoscaler sees it: over gRPC, with its default limit of five seconds a call. */
async function serve() {
  const { server, groups } = service(config, { client, cluster, network: config.network, server: config.server, log: () => {} });
  const port = await listen(server, config);
  const stub = new definition(`127.0.0.1:${port}`, grpc.credentials.createInsecure()) as any;
  closers.unshift(() => stub.close(), () => server.forceShutdown());
  const call = (name: string, request: object = {}): Promise<any> =>
    new Promise((resolve, reject) => stub[name](request, { deadline: Date.now() + 5000 }, (error: unknown, answer: unknown) => (error ? reject(error) : resolve(answer))));
  return { call, group: groups.get("small")! };
}

const mine = () => client.machine.list({ labels: { [groupLabel]: "small" } });
const disks = () => client.disk.list({ labels: { [groupLabel]: "small" } });
const refused = { code: grpc.status.FAILED_PRECONDITION };

beforeEach(() => {
  closers = [];
  cluster = new FakeCluster();
});
afterEach(async () => {
  for (const close of closers) await close();
});

test("a group grows by forks, each told its own name, address, id and token", async () => {
  await start();
  const { call, group } = await serve();
  await call("NodeGroupIncreaseSize", { id: "small", delta: 2 });
  assert.deepEqual(await call("NodeGroupTargetSize", { id: "small" }), { targetSize: 2 }, "counted at once");
  await group.settled();

  const machines = await mine();
  assert.equal(machines.length, 2);
  assert.equal(joins.length, 2);
  for (const machine of machines) {
    const net = machine.devices.find((device) => device.kind === "net")!;
    const told = joins.find((join) => join.includes(`WF_NAME=${machine.name}\n`));
    assert.ok(told, "each machine is told its name");
    assert.match(told, new RegExp(`WF_ADDRESS=${net.ip.replaceAll(".", "\\.")}\n`));
    assert.match(told, new RegExp(`WF_PROVIDER_ID=virtax://${machine.id}\n`));
    assert.match(told, /WF_GROUP=small\n/);
  }
  assert.equal(new Set(joins.map((join) => /WF_TOKEN=(.*)/.exec(join)![1])).size, 2);
  const { instances } = await call("NodeGroupNodes", { id: "small" });
  assert.deepEqual(instances.map((instance: any) => instance.id).sort(), machines.map(({ id }) => `virtax://${id}`).sort());
  assert.ok(instances.every((instance: any) => instance.status.instanceState === "instanceRunning" || instance.status.instanceState === 1));
});

test("a group does not grow past its most, nor by nothing, and an unknown group is refused", async () => {
  await start();
  const { call, group } = await serve();
  await call("NodeGroupIncreaseSize", { id: "small", delta: 2 });
  await assert.rejects(call("NodeGroupIncreaseSize", { id: "small", delta: 2 }), refused);
  await assert.rejects(call("NodeGroupIncreaseSize", { id: "small", delta: 0 }), refused);
  await assert.rejects(call("NodeGroupTargetSize", { id: "other" }), refused);
  await group.settled();
  assert.equal((await mine()).length, 2);
});

test("a removed node takes its machine, disk and Node object with it, and only its own", async () => {
  await start();
  const { call, group } = await serve();
  await call("NodeGroupIncreaseSize", { id: "small", delta: 2 });
  await group.settled();
  const [gone, stays] = await mine();
  for (const machine of [gone!, stays!]) cluster.add(machine.name!, `virtax://${machine.id}`, true);
  await call("NodeGroupDeleteNodes", { id: "small", nodes: [{ name: gone!.name, providerID: `virtax://${gone!.id}` }] });
  assert.deepEqual((await mine()).map(({ id }) => id), [stays!.id]);
  assert.equal((await disks()).length, 1);
  assert.deepEqual(cluster.objects.map(({ name }) => name), [stays!.name]);
  assert.deepEqual(await call("NodeGroupTargetSize", { id: "small" }), { targetSize: 1 });
});

test("when one of the nodes to remove is a stranger, none is removed", async () => {
  await start();
  const { call, group } = await serve();
  await call("NodeGroupIncreaseSize", { id: "small", delta: 1 });
  await group.settled();
  const [machine] = await mine();
  const nodes = [{ name: machine!.name, providerID: `virtax://${machine!.id}` }, { name: "server", providerID: "k3s://server" }];
  await assert.rejects(call("NodeGroupDeleteNodes", { id: "small", nodes }), refused);
  assert.equal((await mine()).length, 1);
});

test("a fork that cannot be made leaves nothing behind, says why, and can be given up", async () => {
  await start();
  const { call, group } = await serve();
  const { create } = client.machine;
  client.machine.create = async () => {
    throw new VirtaxError({ class: "exhausted", code: "no-room", message: "no worker has room" });
  };
  await call("NodeGroupIncreaseSize", { id: "small", delta: 1 });
  await group.settled();
  client.machine.create = create;
  const { instances } = await call("NodeGroupNodes", { id: "small" });
  assert.equal(instances.length, 1);
  assert.equal(instances[0].status.errorInfo.errorCode, "no-room");
  assert.equal(instances[0].status.errorInfo.instanceErrorClass, 1, "out of resources");
  assert.equal((await disks()).length, 0, "its disk is gone");
  await call("NodeGroupDeleteNodes", { id: "small", nodes: [{ name: instances[0].id, providerID: instances[0].id }] });
  assert.deepEqual(await call("NodeGroupTargetSize", { id: "small" }), { targetSize: 0 });
});

test("a machine that cannot be told to join is removed again", async () => {
  await start({ exec: () => ({ code: 1, errors: "read-only file system" }) });
  const { call, group } = await serve();
  await call("NodeGroupIncreaseSize", { id: "small", delta: 1 });
  await group.settled();
  assert.equal((await mine()).length, 0);
  assert.equal((await disks()).length, 0);
  const { instances } = await call("NodeGroupNodes", { id: "small" });
  assert.match(instances[0].status.errorInfo.errorMessage, /read-only file system/);
  await assert.rejects(call("NodeGroupDecreaseTargetSize", { id: "small", delta: -2 }), refused);
  await call("NodeGroupDecreaseTargetSize", { id: "small", delta: -1 });
  assert.deepEqual(await call("NodeGroupTargetSize", { id: "small" }), { targetSize: 0 });
});

test("real nodes are not given up by lowering the target", async () => {
  await start();
  const { call, group } = await serve();
  await call("NodeGroupIncreaseSize", { id: "small", delta: 1 });
  await group.settled();
  await assert.rejects(call("NodeGroupDecreaseTargetSize", { id: "small", delta: -1 }), refused);
  assert.equal((await mine()).length, 1);
});

test("a service that starts again knows its nodes", async () => {
  await start();
  const first = await serve();
  await first.call("NodeGroupIncreaseSize", { id: "small", delta: 2 });
  await first.group.settled();
  const second = await serve();
  assert.deepEqual(await second.call("NodeGroupTargetSize", { id: "small" }), { targetSize: 2 });
  const [machine] = await mine();
  const { nodeGroup } = await second.call("NodeGroupForNode", { node: { name: machine!.name, providerID: `virtax://${machine!.id}` } });
  assert.deepEqual([nodeGroup.id, nodeGroup.minSize, nodeGroup.maxSize], ["small", 0, 3]);
});

test("a node of no group is left alone", async () => {
  await start();
  const { call } = await serve();
  const { nodeGroup } = await call("NodeGroupForNode", { node: { name: "server", providerID: "k3s://server" } });
  assert.equal(nodeGroup.id, "");
});

test("a sweep removes stopped machines, unused disks and Node objects without a machine, and nothing else", async () => {
  await start();
  const { call, group } = await serve();
  await call("NodeGroupIncreaseSize", { id: "small", delta: 2 });
  await group.settled();
  const [stopped, runs] = await mine();
  await client.machine.stop(stopped!, { force: true, wait: true });
  const boot = (await client.point.get(config.groups[0]!.point)).disks["boot"]!;
  await client.disk.copy(boot, { name: "small-orphan", labels: { [groupLabel]: "small" } }, { wait: true });
  const other = await client.disk.copy(boot, { name: "someone-elses" }, { wait: true });
  cluster.add("small-lost", "virtax://mch_lost", false);
  cluster.add("small-ready", "virtax://mch_unlisted", true);
  cluster.add("other-lost", "virtax://mch_lost2", false, "other");
  cluster.add(runs!.name!, `virtax://${runs!.id}`, false);

  await call("Refresh");
  for (const end = Date.now() + 5000; Date.now() < end && (await disks()).length > 1; ) await sleep(20);
  await group.sweep();

  assert.deepEqual((await mine()).map(({ id }) => id), [runs!.id]);
  assert.equal((await disks()).length, 1);
  assert.equal((await client.disk.get(other)).id, other.id);
  assert.deepEqual(cluster.objects.map(({ name }) => name).sort(), [runs!.name, "other-lost", "small-ready"].sort());
});

test("the node a group would grow by is what the template measured, in the bytes Kubernetes reads", async () => {
  await start();
  const { call } = await serve();
  const { nodeBytes } = await call("NodeGroupTemplateNodeInfo", { id: "small" });
  // Read back by field number alone, as another program would: metadata 1, spec 2, status 3.
  const reader = protobuf.Reader.create(nodeBytes);
  const fields = new Map<number, Uint8Array>();
  while (reader.pos < reader.len) fields.set(reader.uint32() >>> 3, reader.bytes());
  assert.deepEqual([...fields.keys()], [1, 2, 3]);
  const text = (at: number) => new TextDecoder().decode(fields.get(at));
  assert.match(text(1), /warmfork\/group/);
  assert.match(text(3), /1482912Ki/);
});

test("what is not implemented is said to be so", async () => {
  await start();
  const { call } = await serve();
  await assert.rejects(call("NodeGroupGetOptions", { id: "small" }), { code: grpc.status.UNIMPLEMENTED });
  await assert.rejects(call("PricingNodePrice", {}), { code: grpc.status.UNIMPLEMENTED });
});

test("a join token has the shape Kubernetes asks for and ends", () => {
  const { token, body } = tokenSecret("small-1", Date.UTC(2026, 11, 24, 12));
  assert.match(token, /^[a-z0-9]{6}\.[a-z0-9]{16}$/);
  assert.equal(body.metadata.name, `bootstrap-token-${token.slice(0, 6)}`);
  assert.equal(body.stringData.expiration, "2026-12-24T12:10:00Z");
});

test("a config that could do harm is refused", () => {
  const good = { server: "https://10.64.7.10:6443", network: "net_a", groups: [{ id: "small", point: "pnt_a", min: 0, max: 3 }] };
  const bad = (change: object) => assert.throws(() => parse(JSON.stringify({ ...good, ...change })), /./);
  assert.equal(parse(JSON.stringify(good)).listen, "127.0.0.1:8086");
  bad({ server: "http://10.64.7.10:6443" });
  bad({ server: "https://a;reboot" });
  bad({ groups: [] });
  bad({ groups: [{ ...good.groups[0], id: "Small; x" }] });
  bad({ groups: [{ ...good.groups[0], min: 4 }] });
  bad({ groups: [good.groups[0], good.groups[0]] });
  bad({ tls: { cert: "a" } });
});
