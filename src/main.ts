#!/usr/bin/env node
import { parseArgs } from "node:util";
import { connect, id } from "virtax";
import { kubernetes } from "./cluster.ts";
import { load } from "./config.ts";
import { listen, service } from "./service.ts";
import { prepare } from "./template.ts";

const usage = `warmfork prepare --server URL --network NET [--image IMAGE] [--cpus N] [--memory MIB] [--pull IMAGE]...
    boots a k3s node, warms it, captures it, and prints the id of the point
warmfork serve CONFIG
    serves the point's forks to Cluster Autoscaler

VIRTAX_API and VIRTAX_API_KEY name the virtax cluster, KUBECONFIG the Kubernetes one.`;

const log = (line: string) => console.error(`${new Date().toISOString()} ${line}`);

async function main([command, ...rest]: string[]): Promise<void> {
  if (command === "prepare") {
    const { values } = parseArgs({
      args: rest,
      options: {
        server: { type: "string" },
        network: { type: "string" },
        image: { type: "string", default: "docker.io/rancher/k3s:v1.37.4-k3s1" },
        cpus: { type: "string", default: "2" },
        memory: { type: "string", default: "1536" },
        pull: { type: "string", multiple: true, default: [] },
      },
    });
    if (!values.server || !values.network) throw new Error(usage);
    const client = await connect();
    const wanted = { image: values.image, network: id.network(values.network), server: values.server, cpus: Number(values.cpus), memoryMiB: Number(values.memory), images: values.pull };
    console.log((await prepare(client, kubernetes(), wanted, log)).id);
    await client.close();
  } else if (command === "serve" && rest[0]) {
    const config = load(rest[0]);
    const client = await connect();
    const { server, groups } = service(config, { client, cluster: kubernetes(), network: config.network, server: config.server, log });
    // A point that is not there most likely means the wrong virtax cluster: better to stop than to act on it.
    for (const group of groups.values()) await group.point();
    if (!config.tls) log("no tls: whoever reaches this service can add and remove nodes");
    log(`serving ${groups.size} group(s) on ${config.listen}, port ${await listen(server, config)}`);
    const stop = async () => {
      await new Promise<void>((done) => server.tryShutdown(() => done()));
      await Promise.all([...groups.values()].map((group) => group.settled()));
      await client.close();
    };
    process.once("SIGTERM", stop).once("SIGINT", stop);
  } else {
    throw new Error(usage);
  }
}

await main(process.argv.slice(2)).catch((error) => {
  console.error(error instanceof Error ? error.message : error);
  process.exit(1);
});
