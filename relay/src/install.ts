// The hosted install script, https://digestif.io/install.sh (docs/releases.md, "The hosted install
// script"). The relay renders it: it reads the newest published node version off the channel (release/ on
// main, or the channel branch while main's release list names no version yet), checks
// that every key of the signer set the channel's signers/ chain leaves signed its manifest, and
// answers the install template (src/install-template.ts, ci/install-hosted.sh.in's copy) applied to that manifest. Anything it
// cannot read or verify is answered with a status `curl -f` stops on, never a script, so nothing
// a channel or release writer replaces reaches a member who did not see both signatures on it.
// The chain is folded from the set this build carries (node/update/release-signers.json, never the
// RELEASE_SIGNERS override, which only the conformance suite's top level sets), each link checked
// against the set before it with the channel's revocations applied, as a node's Policy.adopt_sets
// folds it (docs/releases.md, "Changing the signer set"); a set left holding a revoked key halts it.
// On SITE_HOST, the circle's bare domain, it answers this path and nothing else.
import "../../conformance/src/node-crypto.ts";
import {
  SignerSet,
  signaturesOf,
  signerKeysOf,
  validSigners,
  type SignedDocument,
} from "../../conformance/src/admission.ts";
import { bytesOf, type Json } from "../../conformance/src/encoding.ts";
import { parseUnique } from "../../conformance/src/strict-json.ts";
import built from "../../node/update/release-signers.json";
import { readCapped } from "./body.ts";
import { Code, Refusal } from "./errors.ts";
import { manifestPage, renderInstall, RenderError } from "./install-render.ts";
import { INSTALL_TEMPLATE } from "./install-template.ts";
import { builtLost } from "./signers.ts";

export const INSTALL_PATH = "/install.sh";

/** The node's default channel (docs/releases.md, The channel): release/ on main. */
export const CHANNEL =
  "https://raw.githubusercontent.com/digestif-ai/digestif/main/release/";

/**
 * The channel branch's root, read in the channel's place only while main's release list names no
 * version: until the first version that reads main is published, the branch is still what nodes read.
 */
export const BRANCH_CHANNEL =
  "https://raw.githubusercontent.com/digestif-ai/digestif/channel/";

const RELEASE_DOMAIN = "DIGESTIF-RELEASE-V0\n";
const RECALL_DOMAIN = "DIGESTIF-RECALL-V0\n";

/** Seconds a channel document and the rendered script are kept by Cloudflare and by the client. */
const MAX_AGE = 300;

/** The most of any channel document read, as a node bounds it. */
const MAX_DOCUMENT_BYTES = 1024 * 1024;

/** What stopped the script being rendered; logged, and answered as 502. */
class Unverified extends Error {}

/** The keys of the signer set this build carries: where the fold of the channel's signers/ chain starts. */
export function builtSigners(): string[] {
  const keys = signerKeysOf(built as unknown as Json);
  if (keys === undefined)
    throw new Unverified(
      "node/update/release-signers.json is not a digestif-signers-v0 of at least two keys",
    );
  return keys;
}

function isObject(value: Json | undefined): value is { [key: string]: Json } {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

/** An index entry's https url: a path relative to the channel [base] or an https url, never anything else. */
function channelUrl(entry: Json | undefined, base: string): string {
  if (typeof entry !== "string")
    throw new Unverified(
      `the index names ${JSON.stringify(entry)} where a document belongs`,
    );
  const url = new URL(entry, base);
  if (url.protocol !== "https:")
    throw new Unverified(`the index names ${entry}, which is not https`);
  return url.href;
}

/** A channel document's exact bytes, at most MAX_DOCUMENT_BYTES. */
async function read(url: string): Promise<Uint8Array> {
  const response = await fetch(url, {
    redirect: "follow",
    cf: { cacheTtl: MAX_AGE, cacheEverything: true },
  });
  if (!response.ok) throw new Unverified(`${url} answered ${response.status}`);
  return readCapped(
    response.body,
    response.headers.get("content-length"),
    MAX_DOCUMENT_BYTES,
    (max) => new Unverified(`${url} is larger than ${max} bytes`),
  );
}

function parse(bytes: Uint8Array, what: string): Json {
  try {
    return parseUnique(new TextDecoder().decode(bytes), what) as Json;
  } catch (error) {
    throw new Unverified(
      `${what} is not JSON holding each member once: ${error instanceof Error ? error.message : String(error)}`,
    );
  }
}

/**
 * The signatures a channel signatures document lists, read by signaturesOf as a node's
 * Release.signatures_of_string reads it: undefined when the list or any entry of it is malformed,
 * which counts the document as signed by nobody.
 */
async function signaturesAt(
  signaturesUrl: string,
  what: string,
): Promise<SignedDocument["signatures"] | undefined> {
  const body = parse(await read(signaturesUrl), `${what}'s signatures`);
  return isObject(body) ? signaturesOf(body["signatures"]) : undefined;
}

/** The keys whose signature over the domain line and [bytes] verifies. */
async function signedBy(
  domain: string,
  bytes: Uint8Array,
  signaturesUrl: string,
  what: string,
): Promise<Set<string>> {
  return validSigners(domain, {
    bytes,
    value: {},
    signatures: (await signaturesAt(signaturesUrl, what)) ?? [],
  });
}

/** Every document an index list (`signers`, `revocations`) names, with its signatures; an entry that cannot be read refuses the script, and one whose signature list is malformed is left out. */
async function signedDocuments(
  index: { [key: string]: Json },
  list: string,
  base: string,
): Promise<SignedDocument[]> {
  const out: SignedDocument[] = [];
  const entries = index[list];
  if (entries === undefined) return out;
  if (!Array.isArray(entries))
    throw new Unverified(`the index's ${list} is not a list`);
  for (const entry of entries) {
    if (!isObject(entry))
      throw new Unverified(
        `the index's ${list} holds ${JSON.stringify(entry)}`,
      );
    const url = channelUrl(entry["document"], base);
    const bytes = await read(url);
    const value = parse(bytes, url);
    if (!isObject(value)) throw new Unverified(`${url} is not a JSON object`);
    const signatures = await signaturesAt(
      channelUrl(entry["signatures"], base),
      url,
    );
    // A document whose signature list is malformed is one a node's channel read leaves out as a
    // problem (node/update/lib/feed.ml), so the chain is folded without it here too.
    if (signatures === undefined) continue;
    out.push({ bytes, value, signatures });
  }
  return out;
}

function sameBytes(a: Uint8Array, b: Uint8Array): boolean {
  return a.length === b.length && a.every((byte, i) => byte === b[i]);
}

/**
 * The signer set the channel's signers/ chain leaves, folded from [start] as node/update/lib/policy.ml's
 * adopt_sets folds it: each distinct change in created_at order, adopted when every key of the set
 * before it and of the new set signed it over DIGESTIF-SIGNERS-V0 and the new set has at least two
 * keys, none twice and none revoked; in passes until one adopts nothing, so the order the index lists
 * them in does not matter; the channel's revocations applied before the first link and after every
 * one, a revocation counting when a key of the set signed it. A change a node would skip as unreadable
 * (a created_at that is not a string) is skipped here too.
 */
export async function channelSigners(
  index: { [key: string]: Json },
  start: string[],
  base: string = CHANNEL,
  lost: readonly string[] = builtLost,
): Promise<SignerSet> {
  const set = new SignerSet(start, new Map(), lost);
  const revocations = await signedDocuments(index, "revocations", base);
  const revoke = () => {
    for (const r of revocations) set.revokeDocument(r);
  };
  revoke();
  const createdAt = (d: SignedDocument) => d.value["created_at"] ?? "";
  let pending: SignedDocument[] = [];
  for (const change of await signedDocuments(index, "signers", base)) {
    if (typeof createdAt(change) !== "string") continue;
    if (!pending.some((d) => sameBytes(d.bytes, change.bytes)))
      pending.push(change);
  }
  pending.sort((a, b) => {
    const x = createdAt(a) as string;
    const y = createdAt(b) as string;
    return x < y ? -1 : x > y ? 1 : 0;
  });
  for (let progress = true; progress;) {
    progress = false;
    const rest: SignedDocument[] = [];
    for (const change of pending) {
      if (set.adoptDocument(change)) {
        progress = true;
        revoke();
      } else rest.push(change);
    }
    pending = rest;
  }
  return set;
}

/** A version's numbers, or undefined for one that is not MAJOR.MINOR.PATCH. */
function versionOf(text: Json | undefined): number[] | undefined {
  if (typeof text !== "string" || !/^[0-9]+\.[0-9]+\.[0-9]+$/.test(text))
    return undefined;
  return text.split(".").map(Number);
}

function newer(a: number[], b: number[]): boolean {
  for (let i = 0; i < 3; i++) if (a[i] !== b[i]) return a[i]! > b[i]!;
  return false;
}

/**
 * The versions a recall the channel lists takes out, a recall counting when any key of [keys]
 * signed it, as a node's recall_of counts one (node/update/lib/policy.ml).
 */
async function recalled(
  index: { [key: string]: Json },
  keys: string[],
  base: string,
): Promise<Set<string>> {
  const out = new Set<string>();
  const recalls = index["recalls"];
  if (!Array.isArray(recalls)) return out;
  for (const entry of recalls) {
    if (!isObject(entry)) continue;
    const bytes = await read(channelUrl(entry["document"], base));
    const recall = parse(bytes, "a recall");
    if (
      !isObject(recall) ||
      recall["format"] !== "digestif-recall-v0" ||
      typeof recall["version"] !== "string"
    )
      continue;
    const valid = await signedBy(
      RECALL_DOMAIN,
      bytes,
      channelUrl(entry["signatures"], base),
      `the recall of ${recall["version"]}`,
    );
    if (keys.some((k) => valid.has(k))) out.add(recall["version"]);
  }
  return out;
}

/** The newest version the index publishes that no recall takes out. */
function newest(
  index: { [key: string]: Json },
  taken: Set<string>,
): { [key: string]: Json } {
  let best: { entry: { [key: string]: Json }; numbers: number[] } | undefined;
  const releases = index["releases"];
  for (const entry of Array.isArray(releases) ? releases : []) {
    if (!isObject(entry)) continue;
    const numbers = versionOf(entry["version"]);
    if (numbers === undefined || taken.has(entry["version"] as string))
      continue;
    if (best === undefined || newer(numbers, best.numbers))
      best = { entry, numbers };
  }
  if (best === undefined)
    throw new Unverified("the channel publishes no version");
  return best.entry;
}

/** The index.json at [base], refused unless it is a digestif-feed-v0. */
async function indexAt(base: string): Promise<{ [key: string]: Json }> {
  const index = parse(
    await read(new URL("index.json", base).href),
    `${base}index.json`,
  );
  if (!isObject(index) || index["format"] !== "digestif-feed-v0")
    throw new Unverified(`${base}index.json is not a digestif-feed-v0`);
  return index;
}

/**
 * The channel's index and the base its relative entries resolve against: main's release list, or
 * the channel branch's while main's lists no version (docs/releases.md, "How installed nodes move").
 * A main that cannot be read is refused, never answered from the branch.
 */
export async function publishedChannel(): Promise<{
  index: { [key: string]: Json };
  base: string;
}> {
  const main = await indexAt(CHANNEL);
  const releases = main["releases"];
  if (Array.isArray(releases) && releases.length === 0)
    return { index: await indexAt(BRANCH_CHANNEL), base: BRANCH_CHANNEL };
  return { index: main, base: CHANNEL };
}

/**
 * The newest published node version's install script, rendered only from a manifest every key of the
 * set the channel's signers/ chain leaves from [start] signed, and only while no key of that set is revoked
 * or lost.
 */
export async function renderedScript(
  start: string[],
  lost: readonly string[] = builtLost,
): Promise<string> {
  const { index, base } = await publishedChannel();
  const set = await channelSigners(index, start, base, lost);
  const halted = set.keys.filter((k) => set.revoked.has(k));
  if (halted.length > 0)
    throw new Unverified(
      `the signer set holds the revoked ${halted.join(", ")}`,
    );
  if (set.holdsLost)
    throw new Unverified("the signer set holds a lost key");
  const keys = set.keys;
  const entry = newest(index, await recalled(index, keys, base));
  const version = entry["version"] as string;
  const bytes = await read(channelUrl(entry["manifest"], base));
  const valid = await signedBy(
    RELEASE_DOMAIN,
    bytes,
    channelUrl(entry["signatures"], base),
    `${version}'s manifest`,
  );
  const missing = keys.filter((k) => !valid.has(k));
  if (missing.length > 0)
    throw new Unverified(
      `${version}'s manifest is not signed by ${missing.join(", ")}`,
    );
  const manifest = parse(bytes, `${version}'s manifest`);
  if (!isObject(manifest) || manifest["format"] !== "digestif-release-v1")
    throw new Unverified(`${version}'s manifest is not a digestif-release-v1`);
  if (manifest["version"] !== version)
    throw new Unverified(
      `the index lists ${version} at a manifest of ${JSON.stringify(manifest["version"])}`,
    );
  try {
    return renderInstall(INSTALL_TEMPLATE, manifest, manifestPage(version));
  } catch (error) {
    if (error instanceof RenderError)
      throw new Unverified(`${version}: ${error.message}`);
    throw error;
  }
}

export async function installScript(request: Request): Promise<Response> {
  if (request.method !== "GET" && request.method !== "HEAD")
    throw new Refusal(
      404,
      Code.malformed,
      `no route ${request.method} ${INSTALL_PATH}`,
    );
  let script: string;
  try {
    script = await renderedScript(builtSigners());
  } catch (error) {
    // A channel that cannot be reached is refused as one that does not verify.
    const reason = error instanceof Error ? error.message : String(error);
    console.error(`install script: ${reason}`);
    // curl -f stops on this status, so sh never runs the body.
    return new Response(
      `the install script could not be verified: ${reason}\n`,
      {
        status: 502,
        headers: {
          "content-type": "text/plain; charset=utf-8",
          "cache-control": "no-store",
        },
      },
    );
  }
  const headers = {
    "content-type": "text/x-shellscript; charset=utf-8",
    "cache-control": `public, max-age=${MAX_AGE}`,
  };
  return new Response(request.method === "HEAD" ? null : bytesOf(script), {
    status: 200,
    headers,
  });
}
