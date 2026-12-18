// Refusals and the relay_error shape of spec/digestif-relay.json.
import { Code, type SpecErrorCode } from "./spec.ts";

export { Code };

export type ErrorCode = SpecErrorCode | "mail_failed";

export class Refusal extends Error {
  readonly status: number;
  readonly code: ErrorCode;
  readonly headers: Record<string, string>;

  constructor(status: number, code: ErrorCode, message: string, headers: Record<string, string> = {}) {
    super(message);
    this.status = status;
    this.code = code;
    this.headers = headers;
  }

  /** 422 answers a list of relay_error; every other status answers one. */
  response(): Response {
    const payload = { code: this.code, message: this.message };
    return json(this.status, this.status === 422 ? [payload] : payload, this.headers);
  }
}

/**
 * The home circle's copy is cutting over (src/move.ts): a write answers this, and a node retries it as
 * any transient failure.
 */
export function moving(): Refusal {
  return new Refusal(503, Code.moving, "this circle is moving into its own store; retry in a few seconds", { "retry-after": "5" });
}

/**
 * A circle route reached without a circle's address (docs/protocol.md, Hosted circles): the home
 * circle's routes live only at [address] now, which the answer names in its message and its
 * Location header.
 */
export function circleMoved(address: string): Refusal {
  return new Refusal(410, Code.circle_moved, `this circle's routes are at ${address}`, { location: address });
}

/** A write the home circle's moved-tables triggers aborted (migrations/0006_hosted_circles.sql). */
export function isMovingAbort(error: unknown): boolean {
  return error instanceof Error && /circle_moving/.test(error.message);
}

export function json(status: number, payload: unknown, headers: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(payload), { status, headers: { "content-type": "application/json", ...headers } });
}

export function empty(status: number): Response {
  return new Response(null, { status });
}
