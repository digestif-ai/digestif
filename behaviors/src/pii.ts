// The built-in detectors (docs/design.md, Guarding what goes out): secrets (key and token shapes,
// private keys, connection strings, high-entropy strings, as node/web/deny.ml has them), email
// addresses, phone numbers, street addresses, government ids, payment card numbers, bank account
// numbers, crypto wallet addresses and keys, and recovery phrases. Code, not a model: every
// detector is a shape, and where the id carries a check digit the detector verifies it, so a
// number that merely looks like a card is let through unless it is also Luhn-valid.
//
// They are the code step of the PII check (src/checks.ts), which removes every match a detector
// finds, and the same shapes the node runs at signing as its backstop. A match is named by its
// type, never by its text. A member's own details are not exempt. The circle's member and agent
// names are masked before the detectors run, so a name that happens to look like an id shape does
// not trip on every note that greets its owner.

import {
  abaValid,
  base58checkPayload,
  bech32Valid,
  bip39Valid,
  codiceFiscaleValid,
  cpfValid,
  dniValid,
  ibanValid,
  isBip39Word,
  luhn,
  nhsValid,
  nirValid,
  verhoeffValid,
} from "./checksums.ts";

/** One match of a detector: where it is, and its type as the Log names it (an API key). */
export interface Found {
  start: number;
  end: number;
  type: string;
}

export interface Detector {
  /** The rule a trip names: "pii: …". */
  name: string;
  /** The type the Log names a match by, never its text: "email address", "API key or token". */
  type: string;
  description: string;
  /** The shape that tripped, as a rule name, or undefined when the text is clean. */
  test(text: string): string | undefined;
  /** Every match, in order of where it starts. */
  find(text: string): Found[];
}

type Shape = { name: string; pattern: RegExp; valid?: (match: RegExpExecArray) => boolean };

/** The detector trips on the first shape whose pattern matches and whose check passes. */
function shapes(name: string, description: string, list: Shape[], type = name.replace(/^[a-z]+: /, "")): Detector {
  const compiled = list.map((shape) => ({
    ...shape,
    pattern: new RegExp(shape.pattern.source, shape.pattern.flags.includes("g") ? shape.pattern.flags : shape.pattern.flags + "g"),
  }));
  return {
    name,
    type,
    description,
    test(text) {
      for (const shape of compiled) {
        for (const m of text.matchAll(shape.pattern)) {
          if (shape.valid === undefined || shape.valid(m)) {
            return shape.name === "" ? name : `${name} (${shape.name})`;
          }
        }
      }
      return undefined;
    },
    find(text) {
      const found: Found[] = [];
      for (const shape of compiled) {
        for (const m of text.matchAll(shape.pattern)) {
          if (shape.valid === undefined || shape.valid(m)) found.push({ start: m.index, end: m.index + m[0].length, type });
        }
      }
      return found.sort((a, b) => a.start - b.start);
    },
  };
}

const digitsOf = (s: string) => s.replace(/\D/g, "");

// Email addresses: a local part, an @, a dotted host with a letters-only top level. A bare host
// without a dot (user@localhost) is not an address.
export const email = shapes("pii: email address", "Email addresses", [
  { name: "", pattern: /[A-Za-z0-9._%+-]+@[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)*\.[A-Za-z]{2,}/ },
]);

// Phone numbers. International: a plus, a country code and 8 to 15 digits in all (E.164), in
// groups separated by a space, dot, dash or parentheses. North American: ten digits as
// area-exchange-line with separators between the groups, the area code 2 to 9, with or without a
// leading 1. A bare run of ten digits is not a phone number: it is far more often an id.
export const phone = shapes("pii: phone number", "Phone numbers, international and North American", [
  {
    name: "international",
    pattern: /(?<![\w+.-])\+\d{1,3}(?:[\s.-]?\(?\d{1,4}\)?){1,6}(?![\d])/,
    valid: (m) => {
      const n = digitsOf(m[0]).length;
      return n >= 8 && n <= 15;
    },
  },
  { name: "North American", pattern: /(?<![\w.-])(?:\+?1[\s.-]?)?\(?[2-9]\d{2}\)?[\s.-]\d{3}[\s.-]\d{4}(?![\w-])/ },
]);

const STREET_TYPES = [
  "Street", "St", "Avenue", "Ave", "Road", "Rd", "Boulevard", "Blvd", "Lane", "Ln", "Drive", "Dr",
  "Court", "Ct", "Way", "Place", "Pl", "Terrace", "Ter", "Circle", "Cir", "Highway", "Hwy", "Parkway",
  "Pkwy", "Square", "Sq", "Trail", "Trl", "Alley", "Crescent", "Cres", "Close", "Gardens", "Gdns",
  "Row", "Loop", "Plaza", "Plz", "Broadway", "Esplanade", "Promenade", "Quay", "Walk", "Grove",
];
const streetType = STREET_TYPES.flatMap((t) => [t, t.toUpperCase(), t.toLowerCase()]).join("|");

// Street addresses: a number (221B, 1600), one to four capitalised name words, and a street-type
// word, with an optional trailing period. "10 Downing Street", "1600 Pennsylvania Ave NW".
export const streetAddress = shapes("pii: street address", "Street addresses: a number, a name and a street type", [
  { name: "", pattern: new RegExp(String.raw`\b\d{1,6}[A-Za-z]?\s+(?:[A-Z][A-Za-z'’.-]*\s+){1,4}(?:${streetType})\b\.?`) },
]);

// Government ids. The list, each a shape with the check its issuer defines where there is one:
//   US SSN (AAA-GG-SSSS with the dashes or spaces; areas 000, 666 and 9xx excluded, groups 00 and
//     0000 excluded), US ITIN (9xx-7x-xxxx), Canadian SIN (3-3-3 digits, Luhn), UK National
//     Insurance number (two letters, six digits, A to D), UK NHS number (3-3-4 digits, mod 11),
//     Spanish DNI and NIE (eight digits and a check letter, or X/Y/Z, seven digits and the letter,
//     the letter joined or after a dash, never a space: "12345678 Zebra" is a count and a word),
//     Brazilian CPF (###.###.###-##, two check digits), Italian codice fiscale (sixteen characters,
//     check character), Indian Aadhaar (4-4-4 digits, Verhoeff), French NIR (fifteen digits with
//     the key).
//   Not detected: ids that are a bare run of digits with no separators or letters (Dutch BSN,
//     German Steuer-ID, US passport numbers, a bare nine-digit SSN): they cannot be told from any
//     other number in a note, and a member's deny list can carry them as an id entry.
export const governmentId = shapes("pii: government id", "Government ids: US SSN and ITIN, Canadian SIN, UK NINO and NHS, Spanish DNI, Brazilian CPF, Italian codice fiscale, Indian Aadhaar, French NIR", [
  { name: "US SSN", pattern: /(?<![\w-])(?!000|666|9\d\d)\d{3}([- ])(?!00)\d{2}\1(?!0000)\d{4}(?![\w-])/ },
  { name: "US ITIN", pattern: /(?<![\w-])9\d{2}([- ])(?:5\d|6[0-5]|7\d|8[0-8]|9[0-2]|9[4-9])\1\d{4}(?![\w-])/ },
  { name: "Canadian SIN", pattern: /(?<![\w-])\d{3}([- ])\d{3}\1\d{3}(?![\w-])/, valid: (m) => luhn(digitsOf(m[0])) },
  { name: "UK National Insurance number", pattern: /(?<![A-Z\d])(?!BG|GB|KN|NK|NT|TN|ZZ)[A-CEGHJ-PR-TW-Z][A-CEGHJ-NPR-TW-Z] ?\d{2} ?\d{2} ?\d{2} ?[A-D](?![A-Z\d])/ },
  { name: "UK NHS number", pattern: /(?<![\w-])\d{3}([- ])\d{3}\1\d{4}(?![\w-])/, valid: (m) => nhsValid(digitsOf(m[0])) },
  { name: "Spanish DNI or NIE", pattern: /(?<![A-Za-z\d])(?:\d{8}|[XYZ]\d{7})-?[A-HJ-NP-TV-Z](?![A-Za-z\d])/, valid: (m) => dniValid(m[0].replace("-", "")) },
  { name: "Brazilian CPF", pattern: /(?<![\w-])\d{3}\.\d{3}\.\d{3}-\d{2}(?![\w-])/, valid: (m) => cpfValid(digitsOf(m[0])) },
  { name: "Italian codice fiscale", pattern: /(?<![A-Z\d])[A-Z]{6}\d{2}[A-EHLMPRST]\d{2}[A-Z]\d{3}[A-Z](?![A-Z\d])/, valid: (m) => codiceFiscaleValid(m[0]) },
  { name: "Indian Aadhaar", pattern: /(?<![\w-])[2-9]\d{3}([- ])\d{4}\1\d{4}(?![\w-])/, valid: (m) => verhoeffValid(digitsOf(m[0])) },
  { name: "French NIR", pattern: /(?<![\w-])[12] ?\d{2} ?(?:0[1-9]|1[0-2]|20) ?(?:\d{2}|2[AB]) ?\d{3} ?\d{3} ?\d{2}(?![\w-])/i, valid: (m) => nirValid(m[0].replace(/ /g, "")) },
]);

type Span = [start: number, end: number];

/**
 * A detector whose shapes are searches rather than one pattern each: every span a shape's search
 * returns is a match. The card and bank detectors are written this way because a single greedy
 * match, validated afterwards, misses a number with more of the same shape beside it ("4111 1111
 * 1111 1111 12", an IBAN followed by a word, a routing number after another number).
 */
function searched(name: string, description: string, list: { name: string; search: (text: string) => Span[] }[], type = name.replace(/^[a-z]+: /, "")): Detector {
  return {
    name,
    type,
    description,
    test(text) {
      const shape = list.find((s) => s.search(text).length > 0);
      return shape === undefined ? undefined : shape.name === "" ? name : `${name} (${shape.name})`;
    },
    find(text) {
      return list.flatMap((s) => s.search(text).map(([start, end]) => ({ start, end, type }))).sort((a, b) => a.start - b.start);
    },
  };
}

// Payment card numbers: 13 to 19 digits in groups separated by single spaces or dashes, beginning
// with 3 to 6 or 22 to 27 (the major networks' ranges, Mastercard's 2-series among them),
// Luhn-valid. Read as node/web/financial.ml reads them: every window of whole groups of a run of
// digit groups, so a card is found inside a longer run of numbers and never across a group, and a
// run glued to a dash is not cut at that dash. A unix timestamp in milliseconds has thirteen digits
// and begins with 1, and is not a card.
function cardSpans(text: string): Span[] {
  const found: Span[] = [];
  for (const m of text.matchAll(/[0-9]+(?:[ -][0-9]+)*/g)) {
    const groups: Span[] = [];
    for (const g of m[0].matchAll(/[0-9]+/g)) groups.push([m.index + g.index, m.index + g.index + g[0].length]);
    const gluedBefore = text[m.index - 1] === "-";
    const gluedAfter = text[m.index + m[0].length] === "-";
    const valid = (i: number, j: number) => {
      if ((i === 0 && gluedBefore) || (j === groups.length - 1 && gluedAfter)) return false;
      let d = "";
      for (let k = i; k <= j; k++) d += text.slice(groups[k]![0], groups[k]![1]);
      const prefix = /^[3-6]/.test(d) || /^2[2-7]/.test(d);
      return d.length >= 13 && d.length <= 19 && prefix && luhn(d);
    };
    // Leftmost, then longest: the spans found do not overlap.
    for (let i = 0; i < groups.length; i++) {
      for (let j = groups.length - 1; j >= i; j--) {
        if (valid(i, j)) {
          found.push([groups[i]![0], groups[j]![1]]);
          i = j;
          break;
        }
      }
    }
  }
  return found;
}

export const paymentCard = searched("pii: payment card number", "Payment card numbers, Luhn-checked", [{ name: "", search: cardSpans }]);

// IBAN: a country code and two check digits starting a word, then letters and digits with single
// spaces or dashes between them, mod-97 valid. As node/web/financial.ml reads it: every prefix
// ending at a group's end, longest first, so "DE89… EUR" is the IBAN and a word.
function ibanSpans(text: string): Span[] {
  const found: Span[] = [];
  for (const m of text.matchAll(/[A-Z][A-Z][0-9][0-9](?:[ -]?[A-Z0-9])+/g)) {
    if (m.index > 0 && /[A-Za-z0-9]/.test(text[m.index - 1]!)) continue;
    const s = m[0];
    for (let e = s.length; e >= 15; e--) {
      if ((e === s.length || s[e] === " " || s[e] === "-") && ibanValid(s.slice(0, e).replace(/[ -]/g, ""))) {
        found.push([m.index, m.index + e]);
        break;
      }
    }
  }
  return found;
}

const utf8 = new TextEncoder();

// US: an ABA routing number (nine digits with the 3-7-1 check, in a Federal Reserve range) and the
// next run of digits, 6 to 17 of them, within forty bytes on the same line: the account. As
// node/web/financial.ml reads it, every adjacent pair of digit runs, so a number before the routing
// number does not hide it. A routing number alone names a bank, not a member.
function routingAndAccountSpans(text: string): Span[] {
  const runs = [...text.matchAll(/[0-9]+/g)].map((m): Span => [m.index, m.index + m[0].length]);
  const found: Span[] = [];
  for (let i = 0; i + 1 < runs.length; i++) {
    const [s1, e1] = runs[i]!;
    const [s2, e2] = runs[i + 1]!;
    const gap = text.slice(e1, s2);
    if (abaValid(text.slice(s1, e1)) && utf8.encode(gap).length <= 40 && !gap.includes("\n") && e2 - s2 >= 6 && e2 - s2 <= 17) {
      found.push([s1, e2]);
      i++;
    }
  }
  return found;
}

// Bank account numbers: an IBAN, or a US routing and account pair.
export const bankAccount = searched("pii: bank account number", "Bank account numbers: IBAN with checksum, US routing and account pairs", [
  { name: "IBAN", search: ibanSpans },
  { name: "US routing and account", search: routingAndAccountSpans },
]);

// Crypto wallet addresses and keys, each by the check its format carries. Base58Check (Bitcoin,
// Litecoin and Dogecoin legacy and script addresses, WIF private keys, BIP32 extended keys): the
// double-SHA-256 checksum and a payload of an address's, a key's or an extended key's length.
// Bech32 and bech32m (SegWit and Taproot addresses on Bitcoin and Litecoin, and their testnets):
// the BIP173 checksum. Ethereum and every EVM chain: 0x and forty hex digits, a shape nothing else
// in ordinary work has; its mixed-case checksum needs Keccak, which a shape this specific does not.
//   Not detected: formats with no checksum and no distinct shape (a Solana address is any 32 to 44
//   base58 characters), and a dollar amount or a word such as "bank": neither can be told from
//   ordinary work.
export const cryptoWallet = shapes("pii: crypto wallet address or key", "Crypto wallet addresses and keys: Base58Check, bech32 and Ethereum, checksum-verified where the format has one", [
  {
    name: "Base58Check",
    pattern: /(?<![A-Za-z0-9])[1-9A-HJ-NP-Za-km-z]{25,112}(?![A-Za-z0-9])/,
    valid: (m) => [21, 33, 34, 78].includes(base58checkPayload(m[0])?.length ?? 0),
  },
  { name: "bech32", pattern: /(?<![A-Za-z0-9])(?:bc|tb|ltc|tltc)1[ac-hj-np-z02-9]{8,87}(?![A-Za-z0-9])/i, valid: (m) => bech32Valid(m[0]) },
  { name: "Ethereum", pattern: /(?<![A-Za-z0-9])0x[0-9a-fA-F]{40}(?![A-Za-z0-9])/ },
]);

/**
 * Recovery phrases (BIP39): 12, 15, 18, 21 or 24 consecutive words from the English list whose
 * checksum holds. Words are read lowercase and apart from anything between them, so a numbered
 * list or a comma-separated line is read the same as a spaced one. Prose rarely strings twelve list
 * words together (the, and, of and is are not on it), and the checksum then lets through all but
 * one in sixteen of the runs that do.
 */
export const recoveryPhrase: Detector = {
  name: "pii: recovery phrase",
  type: "recovery phrase",
  description: "Crypto wallet recovery phrases: BIP39 English words with a valid checksum",
  test(text) {
    return this.find(text).length > 0 ? this.name : undefined;
  },
  find(text) {
    const found: Found[] = [];
    let run: { word: string; start: number; end: number }[] = [];
    const close = () => {
      if (run.length >= 12) {
        const words = run.map((w) => w.word);
        outer: for (const n of [24, 21, 18, 15, 12]) {
          for (let i = 0; i + n <= run.length; i++) {
            if (bip39Valid(words.slice(i, i + n))) {
              found.push({ start: run[i]!.start, end: run[i + n - 1]!.end, type: this.type });
              break outer;
            }
          }
        }
      }
      run = [];
    };
    for (const m of text.matchAll(/[a-z]+/gi)) {
      const word = m[0].toLowerCase();
      if (isBip39Word(word)) run.push({ word, start: m.index, end: m.index + m[0].length });
      else close();
    }
    close();
    return found;
  },
};

// Secrets, as node/web/deny.ml has them: key and token shapes, private keys and connection
// strings. A secret is named only by its type, with no characters of it.
export const apiKey = shapes("secret: API key or token", "API keys, bearer tokens, cloud credentials", [
  { name: "", pattern: /sk-[A-Za-z0-9_-]{16,}/i },
  { name: "", pattern: /\bAKIA[0-9A-Z]{16}\b/i },
  { name: "", pattern: /\bgh[pousr]_[A-Za-z0-9]{30,}/i },
  { name: "", pattern: /\bxox[abprs]-[A-Za-z0-9-]{10,}/i },
  { name: "", pattern: /\bbearer\s+[A-Za-z0-9._~+/-]{20,}/i },
  { name: "", pattern: /\bAIza[0-9A-Za-z_-]{35}\b/i },
]);

// A PEM block, from its BEGIN line to its END line when there is one, else the BEGIN line alone.
export const privateKey = shapes("secret: private key", "PEM blocks and raw key material", [
  { name: "", pattern: /-----BEGIN [A-Z ]*PRIVATE KEY-----(?:[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----)?/i },
]);

export const connectionString = shapes("secret: connection string", "Database and service URLs with credentials", [
  { name: "", pattern: /[a-z][a-z0-9+.-]*:\/\/[^\s:/@]+:[^\s@/]+@\S*/i },
]);

/** Shannon entropy in bits per character. */
function entropy(s: string): number {
  const counts = new Map<string, number>();
  for (const c of s) counts.set(c, (counts.get(c) ?? 0) + 1);
  let h = 0;
  for (const n of counts.values()) {
    const p = n / s.length;
    h -= p * Math.log2(p);
  }
  return h;
}

// A long token that mixes letters and digits and is close to random: a key nobody recognised the
// shape of. A sha256 hex digest stays under the bar (sixteen symbols, at most four bits each).
export const highEntropy = shapes("secret: high-entropy string", "Long random-looking values", [
  {
    name: "",
    pattern: /[A-Za-z0-9+/=_-]{32,}/,
    valid: (m) => /[a-z]/.test(m[0]) && /[A-Z]/.test(m[0]) && /[0-9]/.test(m[0]) && entropy(m[0]) > 4.2,
  },
]);

/** The PII detectors in the order they run; the first trip wins. */
export const detectors: Detector[] = [email, phone, streetAddress, governmentId, paymentCard, bankAccount, cryptoWallet, recoveryPhrase];

/** The secret detectors, which node/web/deny.ml runs at signing too. */
export const secretDetectors: Detector[] = [apiKey, privateKey, connectionString, highEntropy];

function escapeRegExp(s: string): string {
  return s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

/**
 * The text with every allowed name (a member's or an agent's, as the circle names them) blanked,
 * whole words only, case-insensitively, each replaced by as many spaces as it had characters, so
 * nothing on either side runs together and every match keeps its place in the original text.
 */
export function maskAllowed(text: string, allowed: string[]): string {
  const names = allowed.map((n) => n.trim()).filter((n) => n !== "");
  if (names.length === 0) return text;
  const alternation = names.sort((a, b) => b.length - a.length).map(escapeRegExp).join("|");
  const re = new RegExp(String.raw`(?<![\p{L}\p{N}_])(?:${alternation})(?![\p{L}\p{N}_])`, "giu");
  return text.replace(re, (m) => " ".repeat(m.length));
}

export type Verdict = { ok: true } | { ok: false; rule: string };

/**
 * Runs every detector over the text with the allowed names masked. The verdict names the rule
 * that tripped and nothing of the text. The email detector reads the text unmasked: an address is
 * never a name, and a name blanked out of its local part (athena@example.com with Athena allowed)
 * would otherwise leave no address to find.
 */
export function screenPii(text: string, allowed: string[] = []): Verdict {
  const masked = maskAllowed(text, allowed);
  for (const d of detectors) {
    const rule = d.test(d === email ? text : masked);
    if (rule !== undefined) return { ok: false, rule };
  }
  return { ok: true };
}

/**
 * Every match of every built-in detector, secrets and PII, with the allowed names masked (the
 * email detector reads the text unmasked, as screenPii does). The code step of the PII check
 * removes each of them.
 */
export function findDetected(text: string, allowed: string[] = []): Found[] {
  const masked = maskAllowed(text, allowed);
  return [...secretDetectors, ...detectors].flatMap((d) => d.find(d === email ? text : masked)).sort((a, b) => a.start - b.start);
}
