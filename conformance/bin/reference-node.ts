#!/usr/bin/env node
// The reference node behind the node adapter contract: `reference-node.ts sync --home DIR
// --device-seed-file FILE [--encryption-seed-file FILE] [--hybrid-seed-file FILE] --relay URL...`, and
// `reference-node.ts seal --plaintext-file FILE --recipients-file FILE`. Stateless, so --home is
// accepted and unused. `--break RULE`
// makes it get one rule wrong, which is how the self-test proves the node cases can fail.
import { readFileSync } from "node:fs";
import { parseArgs } from "node:util";
import { fromB64url } from "../src/encoding.ts";
import { Signer } from "../src/keys.ts";
import type { Json } from "../src/encoding.ts";
import { sealCommand, sync, type NodeBreak } from "../src/reference-node.ts";
import { EncryptionKey, HybridKey, type PublishedRecipient } from "../src/sealing.ts";

const { positionals, values } = parseArgs({
  allowPositionals: true,
  options: {
    home: { type: "string" },
    "device-seed-file": { type: "string" },
    "encryption-seed-file": { type: "string" },
    "hybrid-seed-file": { type: "string" },
    relay: { type: "string", multiple: true },
    "plaintext-file": { type: "string" },
    "recipients-file": { type: "string" },
    break: { type: "string", multiple: true },
  },
});
const breaks = new Set((values.break ?? []) as NodeBreak[]);
if (positionals[0] === "seal") {
  const plaintextFile = values["plaintext-file"];
  const recipientsFile = values["recipients-file"];
  if (plaintextFile === undefined || recipientsFile === undefined) {
    process.stderr.write("usage: reference-node.ts seal --plaintext-file FILE --recipients-file FILE\n");
    process.exit(2);
  }
  const plaintext = JSON.parse(readFileSync(plaintextFile, "utf8")) as Json;
  const recipients = JSON.parse(readFileSync(recipientsFile, "utf8")) as PublishedRecipient[];
  try {
    process.stdout.write(`${JSON.stringify(sealCommand(plaintext, recipients, breaks))}\n`);
  } catch (error) {
    process.stderr.write(`${String(error)}\n`);
    process.exit(1);
  }
  process.exit(0);
}
if (positionals[0] !== "sync" || values["device-seed-file"] === undefined || (values.relay ?? []).length === 0) {
  process.stderr.write("usage: reference-node.ts sync --home DIR --device-seed-file FILE [--encryption-seed-file FILE] [--hybrid-seed-file FILE] --relay URL [--relay URL...]\n");
  process.exit(2);
}
const device = Signer.fromSeed(readFileSync(values["device-seed-file"], "utf8").trim());
const encryptionFile = values["encryption-seed-file"];
const encryption = encryptionFile === undefined ? undefined : new EncryptionKey(fromB64url(readFileSync(encryptionFile, "utf8").trim()));
const hybridFile = values["hybrid-seed-file"];
const hybrid = hybridFile === undefined ? undefined : new HybridKey(fromB64url(readFileSync(hybridFile, "utf8").trim()));
process.stdout.write(`${JSON.stringify(await sync(device, values.relay ?? [], breaks, encryption, hybrid))}\n`);
