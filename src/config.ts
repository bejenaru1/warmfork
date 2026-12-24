import { readFileSync } from "node:fs";
import { id, type NetworkId, type PointId } from "virtax";

export interface GroupConfig {
  readonly id: string;
  readonly point: PointId;
  readonly min: number;
  readonly max: number;
}

export interface Config {
  /** Where the autoscaler reaches this service. */
  readonly listen: string;
  /** Mutual TLS, as paths to PEM files. Without it, anyone who reaches `listen` can add and remove nodes. */
  readonly tls?: { readonly cert: string; readonly key: string; readonly ca: string };
  /** The k3s server as the nodes reach it. */
  readonly server: string;
  readonly network: NetworkId;
  readonly groups: readonly GroupConfig[];
}

// A group's id becomes part of node names and is written into a file that a shell reads.
const groupId = /^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$/;

export function parse(text: string): Config {
  const given = JSON.parse(text);
  const need = (what: boolean, why: string) => {
    if (!what) throw new Error(`config: ${why}`);
  };
  need(/^https:\/\/[\w.:[\]-]+$/.test(given.server ?? ""), "server must be an https URL, such as https://10.64.7.10:6443");
  need(Array.isArray(given.groups) && given.groups.length > 0, "groups must name at least one group");
  const groups = given.groups.map((group: Record<string, unknown>): GroupConfig => {
    const { min, max } = group as { min: number; max: number };
    need(typeof group["id"] === "string" && groupId.test(group["id"]), `not a group id: ${group["id"]}`);
    need(Number.isInteger(min) && Number.isInteger(max) && min >= 0 && max >= min, `${group["id"]}: min and max must be whole numbers, 0 <= min <= max`);
    return { id: group["id"] as string, point: id.point(String(group["point"])), min, max };
  });
  need(new Set(groups.map((group: GroupConfig) => group.id)).size === groups.length, "two groups have the same id");
  const { tls } = given;
  need(tls === undefined || [tls.cert, tls.key, tls.ca].every((path) => typeof path === "string"), "tls needs cert, key and ca");
  return { listen: given.listen ?? "127.0.0.1:8086", ...(tls ? { tls } : {}), server: given.server, network: id.network(String(given.network)), groups };
}

export const load = (path: string): Config => parse(readFileSync(path, "utf8"));
