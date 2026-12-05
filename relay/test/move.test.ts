// The home circle's move from the relay's D1 into its own store (src/move.ts): batches by relay_id
// within the day's allowance, a batch interrupted mid-way rolled back whole and resumed from its
// recorded cursor, appends during the copy landing in D1 and copied, appends during the drain
// answered 503 moving while reads keep answering, and the store, once it serves, holding D1's log,
// relay ids and fold exactly. Every step runs with a clock days ahead, so no alarm the steps set
// fires on its own during the test: the test drives each step itself.
import { env, runInDurableObject, SELF } from "cloudflare:test";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { type SignedEnvelope } from "../../conformance/src/envelope.ts";
import { Signer } from "../../conformance/src/keys.ts";
import { World, type Member } from "../../conformance/src/world.ts";
import circleFile from "../../conformance/fixtures/test-circle.json";
import { forgetMemos, hostedRow, startMove } from "../src/circles.ts";
import { circleEpoch, ENVELOPE_COLUMNS, foldLog, forgetKeptFold, keyJson, loadKeys } from "../src/db.ts";
import { ConfigError, hostingOf, MOVE_MIN_ROWS_PER_DAY } from "../src/env.ts";
import { beginMove, ENVELOPE_ROWS, INVITE_INDEX_ROWS, LARGEST_STEP_ROWS, moveState, moveStep, STATE_ROWS, TABLES } from "../src/move.ts";
import { circleDatabase, type CircleStore } from "../src/store.ts";
import { RELAY } from "./helpers.ts";
import { HOME, TEST_ROOT } from "./root.ts";

const realFetch = globalThis.fetch;
const DAY_MS = 24 * 60 * 60 * 1000;
/** The steps' clock: days ahead of the wall clock, so the alarms they set never fire during the test. */
let clock = Date.now() + 30 * DAY_MS;

/**
 * The home circle's daily allowance in the first cases: two batches of four envelopes, each five or
 * six rows with its indexes, and their saves fit, and a third does not.
 */
const ALLOWANCE = 50;

let world: World;
let member: Member;

function stub(): DurableObjectStub<CircleStore> {
  return env.CIRCLE_STORE.get(env.CIRCLE_STORE.idFromName(TEST_ROOT));
}

/** A native object's member, a method bound to it: the runtime refuses one called on a proxy. */
function bound(target: object, name: string | symbol): unknown {
  const value = Reflect.get(target, name, target) as unknown;
  return typeof value === "function" ? (value as (...args: unknown[]) => unknown).bind(target) : value;
}

/** One move step on the home circle's store, with [storage] wrapped when a case interrupts it. */
async function step(wrap?: (storage: DurableObjectStorage) => DurableObjectStorage): Promise<string> {
  return runInDurableObject(stub(), (_instance, state) => moveStep(wrap === undefined ? state.storage : wrap(state.storage), env.DB, new Date(clock)));
}

async function store(): Promise<string | undefined> {
  return (await hostedRow(env.DB, TEST_ROOT))?.store;
}

async function rows(db: D1Database, table: string, order: string): Promise<unknown[]> {
  return (await db.prepare(`SELECT * FROM ${table} ORDER BY ${order}`).all()).results;
}

/** A summary by the member, appended at the home circle's address. */
async function summary(text: string): Promise<{ status: number; body: unknown; text: string }> {
  return world.client(HOME, member.device).append(await world.summary(member.device, text));
}

beforeAll(async () => {
  forgetMemos();
  globalThis.fetch = async (input: string | URL | Request, init?: RequestInit): Promise<Response> => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    if (url.startsWith(RELAY)) return SELF.fetch(url, init);
    return realFetch(input, init);
  };
  world = new World(
    { hostIdentity: Signer.fromSeed(circleFile.host_identity_seed), hostDevice: Signer.fromSeed(circleFile.host_device_seed), root: circleFile.root as SignedEnvelope, rootHash: circleFile.root_hash },
    [HOME],
  );
  await world.setup();
  [member] = (await world.members(["mover", "stayer"])) as [Member, Member];
  for (let i = 0; i < 12; i++) await world.publish([HOME], member.device, await world.summary(member.device, `before the move ${i}`));
});

afterAll(() => {
  globalThis.fetch = realFetch;
});

describe("the home circle's move into its store", () => {
  it("starts with the home circle on D1, its registry row made on its first request", async () => {
    expect(await store()).toBe("d1");
    // What startMove does, on the steps' clock: the row goes moving, and the store takes the move.
    // The steps below drive it, so the alarm it sets is dropped and never runs beside them.
    await env.DB.prepare("UPDATE hosted_circles SET store = 'moving' WHERE root = ? AND store = 'd1'").bind(TEST_ROOT).run();
    await runInDurableObject(stub(), (_instance, state) => beginMove(state.storage, TEST_ROOT, ALLOWANCE, 4, new Date(clock)));
    await runInDurableObject(stub(), (_instance, state) => state.storage.deleteAlarm());
    expect(await store()).toBe("moving");
    expect(await runInDurableObject(stub(), (_instance, state) => moveState(state.storage))).toMatchObject({ root: TEST_ROOT, phase: "copying", last_relay_id: 0, rows_per_day: ALLOWANCE, batch: 4 });
  });

  it("rolls back a batch interrupted mid-way, and resumes from the recorded cursor", async () => {
    expect(await step()).toBe("copied");
    const moved = await runInDurableObject(stub(), (_i, state) => moveState(state.storage));
    const cursor = moved?.last_relay_id;
    expect(cursor).toBe(4);
    // Each envelope is charged the rows its insert wrote, its indexes' entries included, not one.
    expect(moved?.rows_today).toBeGreaterThanOrEqual(STATE_ROWS + 4 * 5 + STATE_ROWS);
    let inserts = 0;
    const interrupted = step((storage) =>
      new Proxy(storage, {
        get(target, property) {
          if (property !== "sql") return bound(target, property);
          return new Proxy(target.sql, {
            get(sql, name) {
              if (name !== "exec") return bound(sql, name);
              return (query: string, ...binds: SqlStorageValue[]) => {
                if (query.startsWith("INSERT OR IGNORE INTO envelopes") && ++inserts === 3) throw new Error("the step was cut off");
                return sql.exec(query, ...binds);
              };
            },
          });
        },
      }),
    );
    await expect(interrupted).rejects.toThrow(/cut off/);
    const after = await runInDurableObject(stub(), (_i, state) => ({
      cursor: moveState(state.storage)?.last_relay_id,
      held: state.storage.sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM envelopes").one().n,
    }));
    expect(after).toEqual({ cursor: 4, held: 4 });
    expect(await step()).toBe("copied");
  });

  it("copies no more than the day's allowance, counting every index entry, and goes on the next UTC day", async () => {
    let result: string;
    do result = await step();
    while (result === "copied");
    expect(result).toBe("waiting");
    const today = (await runInDurableObject(stub(), (_i, state) => moveState(state.storage)))?.rows_today ?? 0;
    expect(today).toBeLessThanOrEqual(ALLOWANCE);
    // It waited only because the next envelope and its saves would cross the day.
    expect(today).toBeGreaterThan(ALLOWANCE - (ENVELOPE_ROWS + 2 * STATE_ROWS));
    clock += DAY_MS;
    expect(await step()).toBe("copied");
  });

  it("holds each copy's per-row worst case to what the insert writes", async () => {
    const root = `sha256:${"e".repeat(64)}`;
    const measured = await runInDurableObject(env.CIRCLE_STORE.get(env.CIRCLE_STORE.idFromName(root)), (_i, state) => {
      const { sql } = state.storage;
      const insert = "INSERT OR IGNORE INTO envelopes (relay_id, hash, author, seq, kind, epoch, created_at, received_at, judged_at, envelope, body) VALUES (?, ?, 'a', ?, ?, 0, 'x', 'x', NULL, '{}', ?)";
      const envelopes = [
        sql.exec(insert, 1, "sha256:summary", 1, "summary", "{}").rowsWritten,
        sql.exec(insert, 7, "sha256:decision", 2, "decision", JSON.stringify({ item: "sha256:item" })).rowsWritten,
      ];
      const tables = TABLES.map(({ table, columns, rows }) => {
        const values = columns.split(",").map((_c, i) => (i === 0 ? "k" : 1));
        const replace = `INSERT OR REPLACE INTO ${table} (${columns}) VALUES (${values.map(() => "?").join(", ")})`;
        return { table, rows, fresh: sql.exec(replace, ...values).rowsWritten, again: sql.exec(replace, ...values).rowsWritten };
      });
      return { envelopes, tables };
    });
    expect(measured.envelopes).toEqual([ENVELOPE_ROWS - 1, ENVELOPE_ROWS]);
    for (const { table, rows, fresh, again } of measured.tables) {
      expect(fresh, table).toBeLessThanOrEqual(rows);
      expect(again, table).toBeLessThanOrEqual(rows);
    }
    const indexed = await env.DB.prepare("INSERT OR IGNORE INTO invite_index (key, root) VALUES (?, ?)").bind("measured-invite", root).run();
    expect(indexed.meta.rows_written).toBeLessThanOrEqual(INVITE_INDEX_ROWS);
    await env.DB.prepare("DELETE FROM invite_index WHERE key = ?").bind("measured-invite").run();
    expect(MOVE_MIN_ROWS_PER_DAY).toBe(STATE_ROWS + LARGEST_STEP_ROWS);
  });

  it("lands an append made during the copy in D1, and copies it", async () => {
    const appended = await summary("during the copy");
    expect(appended.status).toBe(201);
    let result = "";
    for (let i = 0; i < 50; i++) {
      result = await step();
      if (result === "waiting") clock += DAY_MS;
      else if (result !== "copied") break;
    }
    expect(result).toBe("draining");
    expect(await store()).toBe("draining");
  });

  it("answers an append 503 moving while the copy drains, and keeps answering reads from D1", async () => {
    const refused = await world.client(HOME, member.device).append(await world.summary(member.device, "during the drain"));
    expect(refused.status).toBe(503);
    expect((refused.body as { code: string }).code).toBe("moving");
    expect((await world.client(HOME, member.device).circle()).status).toBe(200);
    // A write that reaches D1's tables behind the router's back is refused by D1 itself.
    await expect(env.DB.prepare("INSERT INTO mailed_digests (digest, sent_at) VALUES ('x', 'y')").run()).rejects.toThrow(/circle_moving/);
  });

  it("copies the circle's other tables in batches within the day's allowance, counting every row it writes", async () => {
    // Enough mailed digests and links that the tables alone pass a day's allowance.
    await env.DB.prepare("UPDATE hosted_circles SET store = 'moving' WHERE root = ?").bind(TEST_ROOT).run();
    for (let i = 0; i < 40; i++) {
      await env.DB.batch([
        env.DB.prepare("INSERT INTO mailed_digests (digest, sent_at) VALUES (?, ?)").bind(`sha256:digest-${i}`, "2026-01-01T00:00:00Z"),
        env.DB.prepare("INSERT INTO links (id, digest, ask, expires_at) VALUES (?, ?, ?, ?)").bind(`link-${i}`, `sha256:digest-${i}`, "sha256:ask", "2027-01-01T00:00:00Z"),
      ]);
    }
    await env.DB.prepare("UPDATE hosted_circles SET store = 'draining' WHERE root = ?").bind(TEST_ROOT).run();
    const results: string[] = [];
    for (let i = 0; i < 100; i++) {
      const result = await step();
      results.push(result);
      const today = (await runInDurableObject(stub(), (_i, state) => moveState(state.storage)))?.rows_today ?? 0;
      expect(today).toBeLessThanOrEqual(ALLOWANCE);
      if (result === "waiting") clock += DAY_MS;
      else if (result !== "copied") break;
    }
    expect(results).toContain("waiting");
    expect(results.at(-1)).toBe("done");
    for (const [table, by] of [["mailed_digests", "digest"], ["links", "id"]] as const) {
      expect(await rows(circleDatabase(env.CIRCLE_STORE, TEST_ROOT), table, by), table).toEqual(await rows(env.DB, table, by));
    }
  });

  it("cuts over once drained: the store holds D1's log, relay ids and fold, and serves the next append after them", async () => {
    expect(await store()).toBe("object");
    const object = circleDatabase(env.CIRCLE_STORE, TEST_ROOT);
    const order = "relay_id";
    expect(await object.prepare(`SELECT ${ENVELOPE_COLUMNS} FROM envelopes ORDER BY ${order}`).all().then((r) => r.results)).toEqual(
      await env.DB.prepare(`SELECT ${ENVELOPE_COLUMNS} FROM envelopes ORDER BY ${order}`).all().then((r) => r.results),
    );
    for (const [table, by] of [["admitted_keys", "key"], ["invites", "key"]] as const) {
      expect(await rows(object, table, by), table).toEqual(await rows(env.DB, table, by));
    }
    expect(await object.prepare("SELECT root, epoch, admission_cutover FROM circle WHERE id = 1").first()).toEqual(await env.DB.prepare("SELECT root, epoch, admission_cutover FROM circle WHERE id = 1").first());
    forgetKeptFold();
    const fold = await foldLog(object, TEST_ROOT, { all: true });
    expect((await loadKeys(object)).map(keyJson)).toEqual(fold.admittedKeys().map(keyJson));
    expect(await circleEpoch(object)).toBe(fold.epoch);

    const held = (await env.DB.prepare("SELECT MAX(relay_id) AS last FROM envelopes").first<{ last: number }>())!.last;
    const next = await world.client(HOME, member.device).append(await world.summary(member.device, "after the move"));
    expect(next.status, next.text).toBe(201);
    expect((next.body as { relay_id: number }).relay_id).toBe(held + 1);
    expect(await env.DB.prepare("SELECT COUNT(*) AS n FROM envelopes WHERE relay_id > ?").bind(held).first("n")).toBe(0);
    const page = await world.client(HOME, member.device).fetchAll();
    expect(page.map((e) => e.relay_id)).toEqual([...page.map((e) => e.relay_id)].sort((a, b) => a - b));
    expect(page[page.length - 1]?.relay_id).toBe(held + 1);
  });

  it("stays done: a later start and a later alarm change nothing", async () => {
    forgetMemos();
    await startMove(env, TEST_ROOT, 10, 4);
    expect(await step()).toBe("idle");
    expect(await store()).toBe("object");
  });
});

describe("the drain's last writes", () => {
  it("drops the bodies late retracts name a batch at a time within the day's allowance, a decision's index entry and the circle row's included", async () => {
    const root = `sha256:${"d".repeat(64)}`;
    // The least pace: a day holds three targets' drops beside its saves, not all ten.
    const PACE = MOVE_MIN_ROWS_PER_DAY;
    const other = env.CIRCLE_STORE.get(env.CIRCLE_STORE.idFromName(root));
    const run = (now: number) => runInDurableObject(other, (_i, state) => moveStep(state.storage, env.DB, new Date(now)));
    let now = clock;
    await runInDurableObject(other, async (_i, state) => {
      const { sql } = state.storage;
      const insert = "INSERT INTO envelopes (relay_id, hash, author, seq, kind, epoch, created_at, received_at, envelope, body) VALUES (?, ?, 'a', ?, ?, 0, 'x', 'x', '{}', ?)";
      // Ten bodies copied before the retracts that name them arrived, and the retracts. A decision's
      // body is also its decision_item index entry, so dropping it writes two rows.
      for (let i = 1; i <= 10; i++) {
        const decision = i % 2 === 1;
        sql.exec(insert, i, `sha256:body-${i}`, i, decision ? "decision" : "summary", decision ? JSON.stringify({ item: `sha256:item-${i}` }) : "{}");
      }
      for (let i = 1; i <= 10; i++) sql.exec(insert, 100 + i, `sha256:retract-${i}`, 100 + i, "retract", JSON.stringify({ target: `sha256:body-${i}` }));
      await beginMove(state.storage, root, PACE, 500, new Date(now));
      // Caught up and every table copied: only the retracts' bodies and the cutover are left.
      sql.exec("UPDATE move_state SET phase = 'draining', last_relay_id = 1000000000 WHERE id = 1");
      sql.exec("CREATE TABLE IF NOT EXISTS move_tables (id INTEGER PRIMARY KEY CHECK (id = 1), table_index INTEGER NOT NULL, last_rowid INTEGER NOT NULL)");
      sql.exec("INSERT OR REPLACE INTO move_tables (id, table_index, last_rowid) VALUES (1, 99, 0)");
    });
    const results: string[] = [];
    for (let i = 0; i < 40; i++) {
      const result = await run(now);
      results.push(result);
      const today = (await runInDurableObject(other, (_i, state) => moveState(state.storage)))?.rows_today ?? 0;
      expect(today).toBeLessThanOrEqual(PACE);
      if (result === "waiting") now += DAY_MS;
      else if (result !== "copied") break;
    }
    expect(results).toContain("waiting");
    expect(results.at(-1)).toBe("done");
    const bodies = await runInDurableObject(other, (_i, state) =>
      state.storage.sql.exec<{ kind: string; n: number }>("SELECT kind, COUNT(*) AS n FROM envelopes WHERE body IS NOT NULL GROUP BY kind").toArray(),
    );
    expect(bodies).toEqual([{ kind: "retract", n: 10 }]);
  });

  it("drops a decision's body and its index entry within DROP_ROWS, and the least pace finishes", async () => {
    const root = `sha256:${"f".repeat(64)}`;
    const other = env.CIRCLE_STORE.get(env.CIRCLE_STORE.idFromName(root));
    let now = clock;
    await runInDurableObject(other, async (_i, state) => {
      const { sql } = state.storage;
      const insert = "INSERT INTO envelopes (relay_id, hash, author, seq, kind, epoch, created_at, received_at, envelope, body) VALUES (?, ?, 'a', ?, ?, 0, 'x', 'x', '{}', ?)";
      sql.exec(insert, 1, "sha256:decision", 1, "decision", JSON.stringify({ item: "sha256:item" }));
      sql.exec(insert, 2, "sha256:retract", 2, "retract", JSON.stringify({ target: "sha256:decision" }));
      await beginMove(state.storage, root, MOVE_MIN_ROWS_PER_DAY, 500, new Date(now));
      sql.exec("UPDATE move_state SET phase = 'draining', last_relay_id = 1000000000 WHERE id = 1");
      sql.exec("CREATE TABLE IF NOT EXISTS move_tables (id INTEGER PRIMARY KEY CHECK (id = 1), table_index INTEGER NOT NULL, last_rowid INTEGER NOT NULL)");
      sql.exec("INSERT OR REPLACE INTO move_tables (id, table_index, last_rowid) VALUES (1, 99, 0)");
    });
    const results: string[] = [];
    for (let i = 0; i < 10 && results.at(-1) !== "done"; i++) {
      const result = await runInDurableObject(other, (_i, state) => moveStep(state.storage, env.DB, new Date(now)));
      results.push(result);
      const today = (await runInDurableObject(other, (_i, state) => moveState(state.storage)))?.rows_today ?? 0;
      expect(today).toBeLessThanOrEqual(MOVE_MIN_ROWS_PER_DAY);
      if (result === "waiting") now += DAY_MS;
    }
    expect(results.at(-1)).toBe("done");
    const body = await runInDurableObject(other, (_i, state) => state.storage.sql.exec<{ body: string | null }>("SELECT body FROM envelopes WHERE relay_id = 1").one().body);
    expect(body).toBeNull();
  });

  it("finishes a move already draining at a pace saved under a lower minimum, at the least pace", async () => {
    const root = `sha256:${"9".repeat(64)}`;
    const other = env.CIRCLE_STORE.get(env.CIRCLE_STORE.idFromName(root));
    let now = clock;
    await runInDurableObject(other, async (_i, state) => {
      const { sql } = state.storage;
      const insert = "INSERT INTO envelopes (relay_id, hash, author, seq, kind, epoch, created_at, received_at, envelope, body) VALUES (?, ?, 'a', ?, ?, 0, 'x', 'x', '{}', ?)";
      sql.exec(insert, 1, "sha256:decision", 1, "decision", JSON.stringify({ item: "sha256:item" }));
      sql.exec(insert, 2, "sha256:retract", 2, "retract", JSON.stringify({ target: "sha256:decision" }));
      await beginMove(state.storage, root, MOVE_MIN_ROWS_PER_DAY, 500, new Date(now));
      // The prior version's least pace, two rows a day, saved on a move that already switched to draining.
      sql.exec("UPDATE move_state SET phase = 'draining', last_relay_id = 1000000000, rows_per_day = 2 WHERE id = 1");
      sql.exec("CREATE TABLE IF NOT EXISTS move_tables (id INTEGER PRIMARY KEY CHECK (id = 1), table_index INTEGER NOT NULL, last_rowid INTEGER NOT NULL)");
      sql.exec("INSERT OR REPLACE INTO move_tables (id, table_index, last_rowid) VALUES (1, 99, 0)");
    });
    const results: string[] = [];
    for (let i = 0; i < 10 && results.at(-1) !== "done"; i++) {
      const result = await runInDurableObject(other, (_i, state) => moveStep(state.storage, env.DB, new Date(now)));
      results.push(result);
      const saved = await runInDurableObject(other, (_i, state) => moveState(state.storage));
      expect(saved?.rows_per_day).toBe(MOVE_MIN_ROWS_PER_DAY);
      expect(saved?.rows_today ?? 0).toBeLessThanOrEqual(MOVE_MIN_ROWS_PER_DAY);
      if (result === "waiting") now += DAY_MS;
    }
    expect(results.at(-1)).toBe("done");
  });

  it("refuses a pace no move can finish at: a decision envelope is copied with its indexes and two saves", async () => {
    const least = MOVE_MIN_ROWS_PER_DAY;
    expect(() => hostingOf({ MOVE_ROWS_PER_DAY: String(least - 1) } as Env)).toThrow(ConfigError);
    expect(hostingOf({ MOVE_ROWS_PER_DAY: "0" } as Env).move_rows_per_day).toBe(0);
    expect(hostingOf({ MOVE_ROWS_PER_DAY: String(least) } as Env).move_rows_per_day).toBe(least);
    await expect(runInDurableObject(stub(), (_i, state) => beginMove(state.storage, TEST_ROOT, least - 1, 500, new Date(clock)))).rejects.toThrow(new RegExp(`at least ${least} rows a day`));
  });
});
