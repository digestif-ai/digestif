// The home circle's move from the relay's D1 into its own store (docs/protocol.md, Hosted circles,
// "Moving the home circle's log"), run by the store's alarm in bounded, resumable steps so no
// request's limits and no day's write allowance are crossed.
//
// - copying: each alarm copies the next batch of envelopes by relay_id and records the last copied
//   id in the same transaction; a step cut off rolls back whole, and a row already held is skipped
//   by its relay_id. At most rows_per_day rows a day; past that the alarm waits for the next UTC day.
//   D1 serves the circle the whole time (store `moving`) and the copy chases its tail.
//   A row is a row Cloudflare counts as written (SqlStorageCursor.rowsWritten, D1's rows_written):
//   the table's row and an entry in each of its indexes, so one envelope is five or six. Each batch
//   is sized by its table's worst case per row, its own bookkeeping (move_state, move_tables)
//   reserved beside it, and the day is charged what the statements wrote.
// - draining: once a batch comes back short, the registry row goes `draining`. From then on D1's
//   triggers (migrations/0006_hosted_circles.sql) abort every append, mailed link and mailed digest
//   that would land in its tables, and the relay answers those 503 moving; reads keep answering
//   from D1. The alarm copies what arrived before the switch, then the circle's other tables a
//   batch at a time by rowid, each batch and its cursor in one transaction, and sets the row
//   `object`: every route answers from the store from then on. Every row the drain writes, the
//   tail's, each table's, the invite index's and the bodies a late retract drops, counts against
//   the same daily allowance as the copy's, each batch sized to the room left before it writes, so
//   the drain waits for the next UTC day like the copy. A step that writes index rows besides its
//   own reserves them too: a dropped decision body is its envelope and its decision_item index
//   entry (migrations/0005_decision_item.sql). A day of MOVE_MIN_ROWS_PER_DAY rows always has room
//   for the move's largest step, a decision envelope copied with the step's two saves of its state
//   (move.test.ts holds every per-row worst case to a measured write).
//
// Every row keeps its relay_id, received_at and judged_at, so every node's cursor and the admission
// cutover keep their positions, and the next append takes the next relay_id.
import { isoTime } from "../../conformance/src/encoding.ts";
import { ENVELOPE_COLUMNS, type EnvelopeRow } from "./db.ts";
import { MOVE_MIN_ROWS_PER_DAY } from "./env.ts";

/** Rows one alarm copies at most. */
export const MOVE_BATCH = 500;

/**
 * The most rows copying one envelope writes: its row, the hash's unique index, envelopes_author_seq,
 * envelopes_kind_relay_id, sqlite_sequence's row for relay_id's AUTOINCREMENT, and for a decision its
 * envelopes_decision_item entry.
 */
export const ENVELOPE_ROWS = 6;

/** The rows saving the move's progress writes: move_state's one row, which no index besides its key holds. */
export const STATE_ROWS = 1;

/** The rows saving the drain's table cursor writes: move_tables' one row. */
export const CURSOR_ROWS = 1;

/** The rows one open invite's entry in the relay's invite index writes in D1: its row and its key's index. */
export const INVITE_INDEX_ROWS = 2;

/**
 * The most rows dropping one retracted body writes: the envelope, and for a decision its
 * decision_item index entry, whose expression reads the body.
 */
export const DROP_ROWS = 2;

/** The rows the cutover's last write takes: the circle row, which no index besides its key holds. */
const FINISH_ROWS = 1;

/** The move's progress, kept in the store beside the circle's tables. */
const STATE_TABLE =
  "CREATE TABLE IF NOT EXISTS move_state (id INTEGER PRIMARY KEY CHECK (id = 1), root TEXT NOT NULL, phase TEXT NOT NULL, " +
  "last_relay_id INTEGER NOT NULL, day TEXT NOT NULL, rows_today INTEGER NOT NULL, rows_per_day INTEGER NOT NULL, batch INTEGER NOT NULL)";

export interface MoveState {
  root: string;
  phase: "copying" | "draining" | "done";
  last_relay_id: number;
  day: string;
  rows_today: number;
  rows_per_day: number;
  batch: number;
}

export function moveState(storage: DurableObjectStorage): MoveState | undefined {
  storage.sql.exec(STATE_TABLE);
  return storage.sql.exec<Record<string, SqlStorageValue>>("SELECT root, phase, last_relay_id, day, rows_today, rows_per_day, batch FROM move_state WHERE id = 1").toArray()[0] as unknown as
    | MoveState
    | undefined;
}

/** Saves the move's progress, charging the day the STATE_ROWS the save itself writes. */
function save(storage: DurableObjectStorage, state: MoveState): void {
  state.rows_today += STATE_ROWS;
  storage.sql.exec(
    "INSERT OR REPLACE INTO move_state (id, root, phase, last_relay_id, day, rows_today, rows_per_day, batch) VALUES (1, ?, ?, ?, ?, ?, ?, ?)",
    state.root,
    state.phase,
    state.last_relay_id,
    state.day,
    state.rows_today,
    state.rows_per_day,
    state.batch,
  );
}

/**
 * Begins the move of [root] into this store, or takes the newer pace for one already under way, and
 * makes sure an alarm will drive it. A move that is done stays done.
 */
export async function beginMove(storage: DurableObjectStorage, root: string, rowsPerDay: number, batch: number, now: Date): Promise<void> {
  if (!Number.isInteger(rowsPerDay) || rowsPerDay < MOVE_MIN_ROWS_PER_DAY) throw new Error(`a move copies at least ${MOVE_MIN_ROWS_PER_DAY} rows a day, not ${rowsPerDay}`);
  const state = moveState(storage);
  if (state?.phase === "done") return;
  if (state !== undefined && state.root === root && state.rows_per_day === rowsPerDay && state.batch === batch) {
    if ((await storage.getAlarm()) === null) await storage.setAlarm(now.getTime());
    return;
  }
  save(storage, {
    root,
    phase: state?.phase ?? "copying",
    last_relay_id: state?.last_relay_id ?? 0,
    day: state?.day ?? isoTime(now).slice(0, 10),
    rows_today: state?.rows_today ?? 0,
    rows_per_day: rowsPerDay,
    batch,
  });
  if ((await storage.getAlarm()) === null) await storage.setAlarm(now.getTime());
}

/** Waits for the next UTC day's allowance. */
async function wait(storage: DurableObjectStorage, now: Date): Promise<"waiting"> {
  await storage.setAlarm(nextDay(now));
  return "waiting";
}

/** Midnight UTC after [now]: when a day's copy allowance starts again. */
function nextDay(now: Date): number {
  return Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate() + 1);
}

/** The envelopes after a relay_id in D1, in relay order. */
async function envelopesAfter(d1: D1Database, after: number, limit: number): Promise<EnvelopeRow[]> {
  const { results } = await d1.prepare(`SELECT ${ENVELOPE_COLUMNS} FROM envelopes WHERE relay_id > ? ORDER BY relay_id LIMIT ?`).bind(after, limit).all<EnvelopeRow>();
  return results;
}

/** The rows left in today's allowance. */
function room(state: MoveState): number {
  return state.rows_per_day - state.rows_today;
}

/**
 * Writes copied envelopes and the new cursor in one transaction, charging the day what the inserts
 * wrote; a row already held is skipped, and writes nothing.
 */
function copyEnvelopes(storage: DurableObjectStorage, state: MoveState, rows: EnvelopeRow[]): void {
  storage.transactionSync(() => {
    let written = 0;
    for (const r of rows) {
      written += storage.sql.exec(
        "INSERT OR IGNORE INTO envelopes (relay_id, hash, author, seq, kind, epoch, created_at, received_at, judged_at, envelope, body) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        r.relay_id,
        r.hash,
        r.author,
        r.seq,
        r.kind,
        r.epoch,
        r.created_at,
        r.received_at,
        r.judged_at,
        r.envelope,
        r.body,
      ).rowsWritten;
    }
    const last = rows[rows.length - 1];
    if (last !== undefined) state.last_relay_id = last.relay_id;
    state.rows_today += written;
    save(storage, state);
  });
}

/**
 * One alarm's step of the move. Answers what it did, for the tests: `waiting` when the day's
 * allowance is spent, `copied` after a batch, `draining` when it switched the circle to draining,
 * `done` once the store serves it, `idle` when there is no move.
 */
export async function moveStep(storage: DurableObjectStorage, d1: D1Database, now: Date): Promise<"idle" | "waiting" | "copied" | "draining" | "done"> {
  const state = moveState(storage);
  if (state === undefined || state.phase === "done") return "idle";
  const today = isoTime(now).slice(0, 10);
  // A pace saved under a lower minimum leaves no day room for the largest step, and a draining move
  // is never started again to take a newer one (circles.ts homeRow): it resumes at the least pace.
  const lifted = state.rows_per_day < MOVE_MIN_ROWS_PER_DAY;
  if (lifted) state.rows_per_day = MOVE_MIN_ROWS_PER_DAY;
  const newDay = state.day !== today;
  if (newDay) {
    state.day = today;
    state.rows_today = 0;
  }
  if (lifted || newDay) save(storage, state);
  if (state.phase === "copying") {
    // The batch's save, and the switch's when the batch comes back short.
    const take = Math.min(state.batch, Math.floor((room(state) - 2 * STATE_ROWS) / ENVELOPE_ROWS));
    if (take <= 0) return wait(storage, now);
    const rows = await envelopesAfter(d1, state.last_relay_id, take);
    copyEnvelopes(storage, state, rows);
    if (rows.length === take) {
      await storage.setAlarm(now.getTime());
      return "copied";
    }
    // Caught up: from here on D1 takes no more writes for this circle.
    await d1.prepare("UPDATE hosted_circles SET store = 'draining' WHERE root = ? AND store IN ('d1', 'moving')").bind(state.root).run();
    state.phase = "draining";
    save(storage, state);
    await storage.setAlarm(now.getTime());
    return "draining";
  }
  // draining: the tail that arrived before the switch, then the rest of the circle, then the cutover.
  // Each step saves its progress once, so the room for its writes leaves that save's rows.
  const left = room(state) - STATE_ROWS;
  const take = Math.min(state.batch, Math.floor(left / ENVELOPE_ROWS));
  if (take <= 0) return wait(storage, now);
  const tail = await envelopesAfter(d1, state.last_relay_id, take);
  if (tail.length > 0) {
    copyEnvelopes(storage, state, tail);
    await storage.setAlarm(now.getTime());
    return "copied";
  }
  const tables = await copyTableBatch(storage, d1, state, left, now);
  if (tables === "waiting") return wait(storage, now);
  if (tables === "copied") {
    await storage.setAlarm(now.getTime());
    return "copied";
  }
  const dropped = dropRetractedBatch(storage, state, Math.min(state.batch, Math.floor(left / DROP_ROWS)));
  if (dropped === "waiting") return wait(storage, now);
  if (dropped === "copied") {
    await storage.setAlarm(now.getTime());
    return "copied";
  }
  // The drop's last batch may have spent the room the step began with: the cutover's rows, and the
  // two saves around the registry's switch, wait for it.
  if (room(state) < FINISH_ROWS + 2 * STATE_ROWS) return wait(storage, now);
  await finishTables(storage, d1, state);
  await d1.prepare("UPDATE hosted_circles SET store = 'object' WHERE root = ? AND store = 'draining'").bind(state.root).run();
  state.phase = "done";
  save(storage, state);
  return "done";
}

/**
 * A table of the circle's own, the columns copied, which rows (only what still matters), and the most
 * rows copying one of them writes in the store: its row and an entry in each of its indexes.
 */
interface Copied {
  table: string;
  columns: string;
  rows: number;
  where?: string;
  binds?: (now: Date) => unknown[];
}

/**
 * The circle's tables besides its log. The fold's output (admitted_keys, the circle row's epoch and
 * cutover) and the invites are D1's as the log stands, which no write changes any more; nonces and
 * daily counts only while they still count; mail leases are left to expire.
 */
export const TABLES: readonly Copied[] = [
  { table: "admitted_keys", columns: "key, role, identity, admitted_at, join_epoch, revoked_at, after_seq, mail_read", rows: 2 },
  { table: "invites", columns: "key, dinner, expires_at, spent", rows: 2 },
  { table: "mailed_digests", columns: "digest, sent_at", rows: 2 },
  { table: "links", columns: "id, digest, ask, expires_at, used_at", rows: 3 },
  { table: "daily_appends", columns: "author, day, count", where: "day >= ?", binds: (now) => [isoTime(now).slice(0, 10)], rows: 2 },
  { table: "nonces", columns: "key, nonce, expires_at", where: "expires_at >= ?", binds: (now) => [now.getTime()], rows: 3 },
];

/** The most rows copying one row of [copied] writes, an open invite's entry in the relay's index included. */
function rowsPerCopy(copied: Copied): number {
  return copied.rows + (copied.table === "invites" ? INVITE_INDEX_ROWS : 0);
}

/**
 * The rows the move's largest step writes, its saves included: what a day must hold beyond the save
 * that starts it for the move to finish (MOVE_MIN_ROWS_PER_DAY, which move.test.ts holds to this).
 */
export const LARGEST_STEP_ROWS = Math.max(
  ENVELOPE_ROWS + 2 * STATE_ROWS,
  ...TABLES.map((copied) => rowsPerCopy(copied) + CURSOR_ROWS + STATE_ROWS),
  DROP_ROWS + STATE_ROWS,
  FINISH_ROWS + 2 * STATE_ROWS,
);

/** Which of TABLES the drain is copying and the last rowid of it copied, kept beside move_state. */
const TABLES_STATE =
  "CREATE TABLE IF NOT EXISTS move_tables (id INTEGER PRIMARY KEY CHECK (id = 1), table_index INTEGER NOT NULL, last_rowid INTEGER NOT NULL)";

interface TableCursor {
  table_index: number;
  last_rowid: number;
}

function tableCursor(storage: DurableObjectStorage): TableCursor {
  storage.sql.exec(TABLES_STATE);
  const row = storage.sql.exec<Record<string, SqlStorageValue>>("SELECT table_index, last_rowid FROM move_tables WHERE id = 1").toArray()[0];
  return row === undefined ? { table_index: 0, last_rowid: 0 } : (row as unknown as TableCursor);
}

/** Saves the table cursor, answering the rows it wrote. */
function saveCursor(storage: DurableObjectStorage, cursor: TableCursor): number {
  return storage.sql.exec("INSERT OR REPLACE INTO move_tables (id, table_index, last_rowid) VALUES (1, ?, ?)", cursor.table_index, cursor.last_rowid).rowsWritten;
}

/**
 * Copies the next batch of the circle's other tables, by rowid, and answers whether there was one:
 * the rows, the table cursor and the day's count land in one transaction, so a step cut off rolls
 * back whole and repeats only its own batch. The batch is as many rows as [left] holds at the table's
 * worst case per row (rowsPerCopy) beside the cursor's save, at most the move's batch; the day is
 * charged what the statements wrote. A table's batch that comes back short moves the cursor to the
 * next table. The open invites of a batch go into the relay's invite index first: an insert that is
 * skipped when it repeats, charged its D1 rows_written. Answers `done` once every table is copied,
 * `waiting` when the day has no room for one row of the next table.
 */
async function copyTableBatch(storage: DurableObjectStorage, d1: D1Database, state: MoveState, left: number, now: Date): Promise<"copied" | "waiting" | "done"> {
  const cursor = tableCursor(storage);
  const copied = TABLES[cursor.table_index];
  if (copied === undefined) return "done";
  const take = Math.min(state.batch, Math.floor((left - CURSOR_ROWS) / rowsPerCopy(copied)));
  if (take <= 0) return "waiting";
  const where = copied.where === undefined ? "" : ` AND ${copied.where}`;
  const fetched = await d1
    .prepare(`SELECT rowid, ${copied.columns} FROM ${copied.table} WHERE rowid > ?${where} ORDER BY rowid LIMIT ?`)
    .bind(cursor.last_rowid, ...(copied.binds?.(now) ?? []), take)
    .raw<SqlStorageValue[]>();
  let indexed = 0;
  if (copied.table === "invites") {
    // invites: key, dinner, expires_at, spent; an unspent one is the relay's to find by its key.
    const open = fetched.filter((row) => row[4] === 0).map((row) => row[1]);
    if (open.length > 0) {
      const results = await d1.batch(open.map((key) => d1.prepare("INSERT OR IGNORE INTO invite_index (key, root) VALUES (?, ?)").bind(key, state.root)));
      indexed = results.reduce((sum, result) => sum + result.meta.rows_written, 0);
    }
  }
  const marks = copied.columns
    .split(",")
    .map(() => "?")
    .join(", ");
  storage.transactionSync(() => {
    let written = indexed;
    for (const row of fetched) written += storage.sql.exec(`INSERT OR REPLACE INTO ${copied.table} (${copied.columns}) VALUES (${marks})`, ...row.slice(1)).rowsWritten;
    const last = fetched[fetched.length - 1];
    written += saveCursor(storage, fetched.length < take ? { table_index: cursor.table_index + 1, last_rowid: 0 } : { table_index: cursor.table_index, last_rowid: last?.[0] as number });
    state.rows_today += written;
    save(storage, state);
  });
  return "copied";
}

/**
 * Drops the bodies of at most [targets] envelopes a retract that arrived while the copy ran names, the
 * writes and the day's count in one transaction, and answers whether there were any. Each target is
 * sized at DROP_ROWS, its worst case (test/move.test.ts holds the statement to it), so the batch
 * never writes past the room it was sized to; the day is charged what the statement wrote. A dropped body no longer matches, so the next step takes
 * the next ones with no cursor, and a step cut off repeats only its own. Answers `done` once a batch
 * comes back short (no retracted body is left), `waiting` when the day has no room for one target.
 */
function dropRetractedBatch(storage: DurableObjectStorage, state: MoveState, targets: number): "copied" | "waiting" | "done" {
  if (targets === 0) return "waiting";
  return storage.transactionSync(() => {
    const written = storage.sql.exec(
      "UPDATE envelopes SET body = NULL WHERE relay_id IN (SELECT relay_id FROM envelopes WHERE body IS NOT NULL AND hash IN " +
        "(SELECT json_extract(body, '$.target') FROM envelopes WHERE kind = 'retract' AND body IS NOT NULL) ORDER BY relay_id LIMIT ?)",
      targets,
    ).rowsWritten;
    const dropped = storage.sql.exec<{ n: number }>("SELECT changes() AS n").one().n;
    state.rows_today += written;
    save(storage, state);
    return dropped < targets ? "done" : "copied";
  });
}

/**
 * The cutover's last write in the store: the circle row's epoch and cutover as D1's fold left them,
 * FINISH_ROWS and the save counted against the day, which moveStep checked the room for after the drop.
 */
async function finishTables(storage: DurableObjectStorage, d1: D1Database, state: MoveState): Promise<void> {
  const circle = await d1.prepare("SELECT root, epoch, admission_cutover FROM circle WHERE id = 1").first<{ root: string; epoch: number; admission_cutover: number }>();
  storage.transactionSync(() => {
    if (circle !== null && circle.root === state.root) {
      storage.sql.exec(
        "INSERT INTO circle (id, root, epoch, admission_cutover) VALUES (1, ?, ?, ?) ON CONFLICT (id) DO UPDATE SET epoch = excluded.epoch, admission_cutover = excluded.admission_cutover",
        state.root,
        circle.epoch,
        circle.admission_cutover,
      );
    }
    state.rows_today += FINISH_ROWS;
    save(storage, state);
  });
}
