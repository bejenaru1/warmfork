import { readFileSync } from "node:fs";
import type { Client, MachineId } from "virtax";

const script = (name: string) => readFileSync(new URL(`../guest/${name}`, import.meta.url), "utf8");
/** The command of a node's machine. */
export const nodeScript = script("node.sh");
const leaveScript = script("leave.sh");

const text = new TextDecoder();

export async function run(client: Client, machine: MachineId, command: readonly string[], input?: string): Promise<string> {
  const ran = await client.machine.exec(machine, command, { timeout: 120, ...(input === undefined ? {} : { input }) });
  if (ran.code !== 0) throw new Error(`${command[0]} ended with ${ran.code} in ${machine}: ${text.decode(ran.errors).trim() || text.decode(ran.output).trim()}`);
  return text.decode(ran.output);
}

export interface Join {
  readonly name: string;
  readonly address: string;
  readonly server: string;
  readonly token: string;
  readonly providerID: string;
  readonly group: string;
  readonly taint?: string;
}

/** Tells a waiting machine which node it is. The file appears whole, and only root can read it. */
export async function join(client: Client, machine: MachineId, as: Join): Promise<void> {
  const lines = {
    WF_NAME: as.name,
    WF_ADDRESS: as.address,
    WF_SERVER: as.server,
    WF_TOKEN: as.token,
    WF_PROVIDER_ID: as.providerID,
    WF_GROUP: as.group,
    WF_TAINT: as.taint ?? "",
  };
  const file = Object.entries(lines).map(([name, value]) => {
    if (!/^[\w.:/=[\]-]*$/.test(value)) throw new Error(`${name} holds what a shell could read as more than a value`);
    return `${name}=${value}\n`;
  });
  await run(client, machine, ["sh", "-c", "umask 077; cat > /run/warmfork/new && mv /run/warmfork/new /run/warmfork/join"], file.join(""));
}

export const leave = (client: Client, machine: MachineId): Promise<string> => run(client, machine, ["sh", "-c", leaveScript]);
