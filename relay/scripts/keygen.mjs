// Prints a fresh X25519 keypair and a fresh X-Wing key for a mailing relay:
//   RELAY_SEALING_KEY  the raw 32-byte X25519 private key, base64url: the value of the Worker secret
//   public             the x25519: form for the `relay` message's encryption_key
//   RELAY_HYBRID_KEY   the raw 32-byte X-Wing secret, base64url: the value of the Worker secret
//   hybrid_public      the xwing: form for the `relay` message's hybrid_key
// Keep the private lines out of the repository and out of logs; the public lines are not secret.
// `--hybrid` prints only the X-Wing lines, for a relay that already holds its X25519 key.
import { generate } from "../../node/mail/webcrypto/xwing.mjs";

const b64url = (bytes) => Buffer.from(bytes).toString("base64url");
const hybridOnly = process.argv.includes("--hybrid");

const { privateKey, publicKey } = await crypto.subtle.generateKey({ name: "X25519" }, true, ["deriveBits"]);
const pkcs8 = new Uint8Array(await crypto.subtle.exportKey("pkcs8", privateKey));
const publicRaw = new Uint8Array(await crypto.subtle.exportKey("raw", publicKey));

if (!hybridOnly) {
  console.log(`RELAY_SEALING_KEY=${b64url(pkcs8.slice(-32))}`);
  console.log(`public=x25519:${b64url(publicRaw)}`);
}
const hybrid = await generate();
console.log(`RELAY_HYBRID_KEY=${b64url(hybrid.secret)}`);
console.log(`hybrid_public=xwing:${b64url(hybrid.public)}`);
