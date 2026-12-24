import { createHash, randomInt } from "node:crypto";
import { readFileSync } from "node:fs";
import { CoreV1Api, KubeConfig, type V1Node } from "@kubernetes/client-node";

export interface ClusterNode {
  readonly name: string;
  readonly providerID: string;
  readonly ready: boolean;
  readonly labels: Readonly<Record<string, string>>;
  readonly allocatable: Readonly<Record<string, string>>;
}

/** What warmfork needs of Kubernetes. */
export interface Cluster {
  /** A token with which one node can join. It ends by itself after ten minutes. */
  joinToken(node: string): Promise<string>;
  nodes(): Promise<ClusterNode[]>;
  /** Removes the Node object. One that is already gone is fine. */
  forget(node: string): Promise<void>;
}

const letters = "abcdefghijklmnopqrstuvwxyz0123456789";
const random = (length: number) => Array.from({ length }, () => letters[randomInt(letters.length)]).join("");

/** The same Secret `k3s token create` makes, which the token cleaner of Kubernetes removes once it has expired. */
export function tokenSecret(node: string, now = Date.now()) {
  const [tokenId, secret] = [random(6), random(16)];
  return {
    token: `${tokenId}.${secret}`,
    body: {
      metadata: { name: `bootstrap-token-${tokenId}`, namespace: "kube-system" },
      type: "bootstrap.kubernetes.io/token",
      stringData: {
        "token-id": tokenId,
        "token-secret": secret,
        description: `warmfork: ${node}`,
        expiration: new Date(now + 10 * 60_000).toISOString().replace(/\.\d+Z$/, "Z"),
        "usage-bootstrap-authentication": "true",
        "usage-bootstrap-signing": "true",
        "auth-extra-groups": "system:bootstrappers:k3s:default-node-token",
      },
    },
  };
}

const read = (node: V1Node): ClusterNode => ({
  name: node.metadata?.name ?? "",
  providerID: node.spec?.providerID ?? "",
  ready: node.status?.conditions?.some((condition) => condition.type === "Ready" && condition.status === "True") ?? false,
  labels: node.metadata?.labels ?? {},
  allocatable: node.status?.allocatable ?? {},
});

export function kubernetes(): Cluster {
  const config = new KubeConfig();
  config.loadFromDefault();
  const api = config.makeApiClient(CoreV1Api);
  const { caData, caFile } = config.getCurrentCluster() ?? {};
  const ca = caData ? Buffer.from(caData, "base64") : caFile ? readFileSync(caFile) : undefined;
  if (!ca) throw new Error("the kubeconfig names no CA, which nodes need to know the server by");
  // With the CA's hash in the token, a node joins no other server than this one.
  const prefix = `K10${createHash("sha256").update(ca).digest("hex")}::`;

  return {
    async joinToken(node) {
      const { token, body } = tokenSecret(node);
      await api.createNamespacedSecret({ namespace: "kube-system", body });
      return prefix + token;
    },
    nodes: async () => (await api.listNode()).items.map(read),
    async forget(node) {
      await api.deleteNode({ name: node }).catch((error) => {
        if (error?.code !== 404) throw error;
      });
    },
  };
}
