// How the suite drives a node: the node adapter contract (conformance/README.md, "Testing a node").
//
//   <node command> sync --home <empty dir> --device-seed-file <file> [--encryption-seed-file <file>]
//     [--hybrid-seed-file <file>] --relay <url> [--relay <url>...]
//   <node command> seal --plaintext-file <file> --recipients-file <file>
//
// The node starts from an empty home, signs its relay requests with the device key whose 32-byte
// Ed25519 seed (base64url) is in the file, opens sealed bodies with the X25519 key whose 32-byte
// secret (base64url) is in the encryption seed file when one is given, and with the X-Wing key whose
// 32-byte secret (base64url) is in the hybrid seed file when one is given, syncs every relay in the
// order given, prints one JSON NodeState on stdout and exits 0. `seal` seals the JSON plaintext in the
// first file to the recipients the second lists, as cards name them, the way the node seals a new
// body, and prints the sealed value; it exits nonzero, printing nothing, when it refuses a recipient.
import { execFile } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { promisify } from "node:util";
import type { Signer } from "./keys.ts";
import type { NodeState } from "./reference-node.ts";
import type { Json } from "./encoding.ts";
import type { EncryptionKey, HybridKey, PublishedRecipient } from "./sealing.ts";

const run = promisify(execFile);

export const REFERENCE_NODE = `${process.execPath} ${new URL("../bin/reference-node.ts", import.meta.url).pathname}`;

export class NodeRunner {
  readonly command: string[];

  constructor(command: string) {
    this.command = command.trim().split(/\s+/);
  }

  /**
   * `encryption` is the key the node opens sealed bodies with, and `hybrid` its X-Wing key beside it:
   * a Keep sealed to either is one the node can honour.
   */
  async sync(device: Signer, relays: string[], encryption?: EncryptionKey, hybrid?: HybridKey): Promise<NodeState> {
    const home = mkdtempSync(join(tmpdir(), "digestif-node-"));
    try {
      const seedFile = join(home, "device-seed");
      writeFileSync(seedFile, `${device.seedText}\n`, { mode: 0o600 });
      const encryptionArgs: string[] = [];
      if (encryption !== undefined) {
        const encryptionFile = join(home, "encryption-seed");
        writeFileSync(encryptionFile, `${encryption.secretText}\n`, { mode: 0o600 });
        encryptionArgs.push("--encryption-seed-file", encryptionFile);
      }
      if (hybrid !== undefined) {
        const hybridFile = join(home, "hybrid-seed");
        writeFileSync(hybridFile, `${hybrid.secretText}\n`, { mode: 0o600 });
        encryptionArgs.push("--hybrid-seed-file", hybridFile);
      }
      const nodeHome = join(home, "home");
      const [program, ...rest] = this.command;
      if (program === undefined) throw new Error("no node command");
      const args = [...rest, "sync", "--home", nodeHome, "--device-seed-file", seedFile, ...encryptionArgs, ...relays.flatMap((r) => ["--relay", r])];
      let stdout: string;
      try {
        ({ stdout } = await run(program, args, { timeout: 120_000, maxBuffer: 64 * 1024 * 1024 }));
      } catch (error) {
        const e = error as { code?: unknown; stderr?: string };
        throw new Error(`${this.command.join(" ")} sync exited ${String(e.code)}: ${(e.stderr ?? String(error)).slice(0, 2000)}`);
      }
      return normalize(JSON.parse(stdout) as NodeState);
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  }

  /** `plaintext` sealed by the node to `recipients`, as it seals a new body; a nonzero exit is a refusal. */
  async seal(plaintext: Json, recipients: PublishedRecipient[]): Promise<SealOutcome> {
    const home = mkdtempSync(join(tmpdir(), "digestif-seal-"));
    try {
      const plaintextFile = join(home, "plaintext.json");
      const recipientsFile = join(home, "recipients.json");
      writeFileSync(plaintextFile, JSON.stringify(plaintext));
      writeFileSync(recipientsFile, JSON.stringify(recipients));
      const [program, ...rest] = this.command;
      if (program === undefined) throw new Error("no node command");
      const args = [...rest, "seal", "--plaintext-file", plaintextFile, "--recipients-file", recipientsFile];
      try {
        const { stdout } = await run(program, args, { timeout: 120_000, maxBuffer: 64 * 1024 * 1024 });
        return { sealed: JSON.parse(stdout) as Json };
      } catch (error) {
        const e = error as { code?: unknown; stderr?: string };
        if (typeof e.code !== "number") throw error;
        return { refused: (e.stderr ?? "").slice(0, 2000) };
      }
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  }
}

/** What the node's `seal` answered: the sealed value it printed, or that it refused. */
export type SealOutcome = { sealed: Json } | { refused: string };

/** Sorts what the contract does not order, so states compare as text. The feed keeps its order. */
export function normalize(state: NodeState): NodeState {
  const cmp = (a: string, b: string) => (a < b ? -1 : a > b ? 1 : 0);
  return {
    epoch: state.epoch,
    keys: [...state.keys].map((k) => ({ key: k.key, role: k.role, identity: k.identity, revoked: k.revoked })).sort((a, b) => cmp(a.key, b.key)),
    feed: [...state.feed],
    faults: [...state.faults]
      .map((f) => ({ kind: f.kind, author: f.author, seq: f.seq, hashes: [...f.hashes].sort() }))
      .sort((a, b) => cmp(`${a.author}/${a.seq}/${a.kind}`, `${b.author}/${b.seq}/${b.kind}`)),
    gaps: [...state.gaps].map((g) => ({ author: g.author, missing: [...g.missing].sort((x, y) => x - y) })).sort((a, b) => cmp(a.author, b.author)),
    keeps: [...(state.keeps ?? [])].sort(),
  };
}
