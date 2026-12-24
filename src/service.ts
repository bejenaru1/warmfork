import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import * as grpc from "@grpc/grpc-js";
import { loadSync } from "@grpc/proto-loader";
import type { Config } from "./config.ts";
import { Group, Refused, type Instance, type Surroundings } from "./group.ts";
import { templateNode } from "./template.ts";

const loaded = loadSync(fileURLToPath(new URL("../proto/externalgrpc.proto", import.meta.url)), { longs: Number, defaults: true });
export const definition = (grpc.loadPackageDefinition(loaded) as any).clusterautoscaler.cloudprovider.v1.externalgrpc.CloudProvider as grpc.ServiceClientConstructor;

const states = { running: 1, creating: 2, deleting: 3 };
// The autoscaler's own classes: out of resources, which has it try another group, and any other.
const wire = ({ id, state, error }: Instance) => ({
  id,
  status: {
    instanceState: states[state],
    ...(error ? { errorInfo: { errorCode: error.code, errorMessage: error.message, instanceErrorClass: error.exhausted ? 1 : 99 } } : {}),
  },
});

/** The autoscaler's cloud provider. What is not here, such as prices, it is told is not implemented, and does without. */
export function service(config: Config, at: Surroundings): { server: grpc.Server; groups: ReadonlyMap<string, Group> } {
  const groups = new Map(config.groups.map((group) => [group.id, new Group(group, at)]));
  const group = (id: string): Group => {
    const found = groups.get(id);
    if (!found) throw new Refused(`no such group: ${id}`);
    return found;
  };
  const described = ({ config: { id, min, max, point } }: Group) => ({ id, minSize: min, maxSize: max, debug: `forks of ${point}` });

  let sweeping = false;
  const sweep = async () => {
    if (sweeping) return;
    sweeping = true;
    for (const group of groups.values()) await group.sweep().catch((error) => at.log(`${group.config.id}: sweep: ${error}`));
    sweeping = false;
  };

  const calls: Record<string, (request: any) => unknown> = {
    NodeGroups: () => ({ nodeGroups: [...groups.values()].map(described) }),
    // A node of no group is answered with an empty id, which has the autoscaler leave it alone.
    async NodeGroupForNode({ node }) {
      for (const group of groups.values()) {
        const instances = await group.instances();
        if (instances.some((instance) => instance.id === node.providerID)) return { nodeGroup: described(group) };
      }
      return { nodeGroup: { id: "" } };
    },
    GPULabel: () => ({ label: "warmfork/gpu" }),
    GetAvailableGPUTypes: () => ({ gpuTypes: {} }),
    Cleanup: () => ({}),
    Refresh() {
      void sweep();
      return {};
    },
    NodeGroupTargetSize: async ({ id }) => ({ targetSize: await group(id).target() }),
    NodeGroupIncreaseSize: async ({ id, delta }) => (await group(id).increase(delta), {}),
    NodeGroupDeleteNodes: async ({ id, nodes }) => (await group(id).remove(nodes), {}),
    NodeGroupDecreaseTargetSize: ({ id, delta }) => (group(id).decrease(delta), {}),
    NodeGroupNodes: async ({ id }) => ({ instances: (await group(id).instances()).map(wire) }),
    NodeGroupTemplateNodeInfo: async ({ id }) => ({ nodeBytes: templateNode(id, await group(id).point()) }),
  };

  const server = new grpc.Server();
  server.addService(
    definition.service,
    Object.fromEntries(
      Object.entries(calls).map(([name, answer]) => [
        name,
        async (call: grpc.ServerUnaryCall<unknown, unknown>, done: grpc.sendUnaryData<unknown>) => {
          try {
            done(null, await answer(call.request));
          } catch (error) {
            const details = error instanceof Error ? error.message : String(error);
            at.log(`${name}: ${details}`);
            done({ code: error instanceof Refused ? grpc.status.FAILED_PRECONDITION : grpc.status.INTERNAL, details });
          }
        },
      ]),
    ),
  );
  return { server, groups };
}

export async function listen(server: grpc.Server, { listen: address, tls }: Config): Promise<number> {
  const credentials = tls
    ? grpc.ServerCredentials.createSsl(readFileSync(tls.ca), [{ cert_chain: readFileSync(tls.cert), private_key: readFileSync(tls.key) }], true)
    : grpc.ServerCredentials.createInsecure();
  return new Promise((resolve, reject) => server.bindAsync(address, credentials, (error, port) => (error ? reject(error) : resolve(port))));
}
