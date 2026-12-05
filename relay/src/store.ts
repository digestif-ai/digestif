// One circle's store: a SQLite-backed Durable Object (CircleStore), named by the circle's root and
// reached through an adapter that presents the D1Database handle the relay's query sites already
// use, so src/ runs unchanged against it (docs/releases.md, Relay releases; DIG-319 measured it with
// the whole suite). Every hosted circle's routes answer from its store (src/circles.ts); the home
// circle's store also runs the move of its log out of the relay's D1 (src/move.ts) on its alarm.
//
// The adapter sends each prepared statement, or each batch, to the object as one RPC. The object
// runs a batch inside transactionSync, so a statement that throws rolls back every statement before
// it, as a D1 batch does. A Durable Object's input gate holds other events while a synchronous
// call runs, so each RPC is atomic against every other request on the object; between two RPCs
// another request may commit, as between two D1 round trips.
import { DurableObject } from "cloudflare:workers";
import { beginMove, MOVE_BATCH, moveState, moveStep, type MoveState } from "./move.ts";
import { SCHEMA, type SchemaMigration } from "./schema.ts";

/** One statement as it crosses the RPC: the SQL and its bind values, already normalised. */
export interface Statement {
  sql: string;
  params: SqlStorageValue[];
}

/** What the object answers for one statement: the rows, as arrays, and D1's meta. */
export interface Answer {
  columns: string[];
  rows: SqlStorageValue[][];
  meta: D1Meta & Record<string, unknown>;
}

/**
 * A refusal crosses the RPC as a value, not a throw: a throw inside the object is logged by the
 * runtime as an uncaught exception on every expected refusal (a lost race, a replayed nonce,
 * link_used), and the adapter rethrows the text on the caller's side, where the relay matches it.
 */
export type Outcome<T> = { ok: T } | { refused: string };

function attempt<T>(work: () => T): Outcome<T> {
  try {
    return { ok: work() };
  } catch (error) {
    return { refused: error instanceof Error ? error.message : String(error) };
  }
}

function settled<T>(outcome: Outcome<T>): T {
  if ("refused" in outcome) throw new Error(outcome.refused);
  return outcome.ok;
}

/**
 * The table `wrangler d1 migrations apply` keeps, made as wrangler makes it, so the object and a
 * D1 database record their schema the same way and either tool can read which migrations a store
 * holds.
 */
const MIGRATIONS_TABLE = "CREATE TABLE IF NOT EXISTS d1_migrations(id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE, applied_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP NOT NULL)";

/**
 * Applies to [sql] every migration of [schema] it lacks, in order, each with its d1_migrations row in
 * one transaction, and answers the names it applied. A migration that fails rolls back alone and
 * throws, so the next request tries it again.
 */
export function applySchema(storage: DurableObjectStorage, schema: readonly SchemaMigration[] = SCHEMA): string[] {
  const { sql } = storage;
  sql.exec(MIGRATIONS_TABLE);
  const applied = new Set(sql.exec<{ name: string }>("SELECT name FROM d1_migrations").toArray().map((row) => row.name));
  const added: string[] = [];
  for (const migration of schema) {
    if (applied.has(migration.name)) continue;
    storage.transactionSync(() => {
      for (const query of migration.queries) sql.exec(query);
      sql.exec("INSERT INTO d1_migrations (name) VALUES (?)", migration.name);
    });
    added.push(migration.name);
  }
  return added;
}

/**
 * The mark a discarded store keeps until a founding reopens it: the founding identity of the registry
 * row whose founding was undone (src/circles.ts, foundingMark), in the first column, `founding`,
 * beside that row's opened_at in `opened_at`. It is the only table a closed store holds. Every
 * earlier reader still reads it, so a rollback leaves a closed store reopenable: a Worker that keeps
 * no founding identity reads `opened_at` by name and clears the row by its time, and one that reads
 * the mark by position reads `founding`. A store an earlier Worker closed holds one of the two
 * columns alone, and that column is the mark. DIG-784
 */
const CLOSED_TABLE = "store_closed";

/** The refusal a closed store answers every statement with, naming the undone founding's mark. */
export const CLOSED = "circle_closed";

/** The founding mark a closed store's refusal names, or undefined for any other error. */
export function closedFounding(error: unknown): string | undefined {
  if (!(error instanceof Error)) return undefined;
  return new RegExp(`${CLOSED} (\\S+)`).exec(error.message)?.[1];
}

export class CircleStore extends DurableObject<Env> {
  /** discardIfEmpty() deleted the schema with everything else: the next statement applies it again. */
  private discarded = false;
  /** The mark of the founding a discard undid, while the store stays closed. */
  private closed: string | undefined;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.closed = readClosed(ctx.storage);
    // The schema, on first use: every relay migration the object lacks, before any statement runs.
    // SQL storage is synchronous, so the constructor finishes it before the first call is delivered;
    // a failure throws here, and the next call constructs the object and tries again. A closed store
    // takes it only once a founding reopens it.
    if (this.closed === undefined) applySchema(ctx.storage);
    else this.discarded = true;
  }

  /**
   * The schema again after a discard, before a statement runs against the emptied object. A closed
   * store refuses the statement instead: a request that read the registry row before the founding was
   * undone must not write into the store the undoing emptied.
   */
  private ready(): void {
    if (this.closed !== undefined) throw new Error(`${CLOSED} ${this.closed} (the founding of this circle was undone)`);
    if (!this.discarded) return;
    applySchema(this.ctx.storage);
    this.discarded = false;
  }

  /**
   * Opens the store for the founding that has just made its registry row (src/circles.ts, found): a
   * store closed by an earlier founding's undoing takes statements again. A store never closed is
   * unchanged.
   */
  reopen(): void {
    if (this.closed === undefined) return;
    this.ctx.storage.sql.exec(`DROP TABLE IF EXISTS ${CLOSED_TABLE}`);
    this.closed = undefined;
  }

  /** One statement, outside any explicit transaction: the object's implicit write coalescing applies. */
  run(statement: Statement): Outcome<Answer> {
    return attempt(() => {
      this.ready();
      return this.execute(statement);
    });
  }

  /** Statements in order, all or none, as D1's batch(). */
  batch(statements: Statement[]): Outcome<Answer[]> {
    return attempt(() => {
      this.ready();
      return this.ctx.storage.transactionSync(() => statements.map((statement) => this.execute(statement)));
    });
  }

  /**
   * Deletes everything this store holds, its schema included, when it holds no envelope: a founding
   * whose root the store refused leaves no storage behind (src/circles.ts, unfound). The check and
   * the delete run in one call, which no other request interleaves, so a store another request has
   * appended to is kept. A discarded store stays closed, marked with [mark], the undone founding's
   * (src/circles.ts, foundingMark), until a later founding reopens it: every statement until then is refused, so no request that read
   * the row before its delete can append to the store after the discard. [openedAt] is the undone
   * row's opened_at, kept beside the mark for a Worker that reads only that (CLOSED_TABLE). Answers
   * whether it was discarded; a store already closed was.
   */
  async discardIfEmpty(mark: string, openedAt: string = mark): Promise<boolean> {
    if (this.closed !== undefined) return true;
    this.ready();
    const held = this.ctx.storage.sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM envelopes").one().n;
    if (held > 0) return false;
    await this.ctx.storage.deleteAll();
    this.ctx.storage.transactionSync(() => {
      this.ctx.storage.sql.exec(`CREATE TABLE ${CLOSED_TABLE} (founding TEXT NOT NULL, opened_at TEXT NOT NULL)`);
      this.ctx.storage.sql.exec(`INSERT INTO ${CLOSED_TABLE} (founding, opened_at) VALUES (?, ?)`, mark, openedAt);
    });
    this.closed = mark;
    this.discarded = true;
    return true;
  }

  /** Begins (or re-paces) the move of the home circle [root]'s log from the relay's D1 into this store (src/move.ts). */
  async startMove(root: string, rowsPerDay: number, batch: number = MOVE_BATCH): Promise<void> {
    await beginMove(this.ctx.storage, root, rowsPerDay, batch, new Date());
  }

  /** The move's progress, for the tests and the operator. */
  move(): MoveState | undefined {
    return moveState(this.ctx.storage);
  }

  /** One step of the move per alarm; each step sets the next alarm itself. */
  override async alarm(): Promise<void> {
    await moveStep(this.ctx.storage, this.env.DB, new Date());
  }

  /** D1's exec(): the text split on newlines, each line one statement, no bindings. */
  exec(query: string): Outcome<D1ExecResult> {
    return attempt(() => {
      this.ready();
      const started = Date.now();
      const lines = query
        .split("\n")
        .map((line) => line.trim())
        .filter((line) => line !== "");
      for (const line of lines) this.ctx.storage.sql.exec(line);
      return { count: lines.length, duration: Date.now() - started };
    });
  }

  private execute({ sql, params }: Statement): Answer {
    const started = performance.now();
    const before = this.ctx.storage.sql.databaseSize;
    const cursor = this.ctx.storage.sql.exec(sql, ...params);
    const rows = [...cursor.raw()];
    // changes() and last_insert_rowid() are SQLite's own counters of the statement just run: what
    // D1's meta.changes and meta.last_row_id report.
    const counters = this.ctx.storage.sql.exec<{ changes: number; last: number }>("SELECT changes() AS changes, last_insert_rowid() AS last").one();
    const written = cursor.rowsWritten;
    const after = this.ctx.storage.sql.databaseSize;
    return {
      columns: cursor.columnNames,
      rows,
      meta: {
        duration: performance.now() - started,
        size_after: after,
        rows_read: cursor.rowsRead,
        rows_written: written,
        last_row_id: counters.last,
        changed_db: written > 0 || after !== before,
        // changes() is the count of the last INSERT, UPDATE or DELETE on the connection, so a read
        // reports the write before it. D1 reports 0 for a statement that wrote nothing.
        changes: written > 0 ? counters.changes : 0,
      },
    };
  }
}

/** The founding mark a closed store keeps (CLOSED_TABLE), or undefined for an open one. */
function readClosed(storage: DurableObjectStorage): string | undefined {
  const table = storage.sql.exec("SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?", CLOSED_TABLE).toArray();
  if (table.length === 0) return undefined;
  // The table and its row are written in one transaction, so a closed store always holds its row.
  const [row] = storage.sql.exec<{ founding?: string; opened_at?: string }>(`SELECT * FROM ${CLOSED_TABLE} LIMIT 1`).toArray();
  return row === undefined ? undefined : (row.founding ?? row.opened_at);
}

/** A bind value as D1 accepts it, or D1's own refusal. */
function normalise(value: unknown): SqlStorageValue {
  if (value === null || typeof value === "string" || typeof value === "number") return value;
  if (typeof value === "boolean") return value ? 1 : 0;
  if (typeof value === "bigint") return Number(value);
  if (value instanceof ArrayBuffer) return value;
  if (ArrayBuffer.isView(value)) return value.buffer.slice(value.byteOffset, value.byteOffset + value.byteLength) as ArrayBuffer;
  throw new Error(`D1_TYPE_ERROR: Type '${typeof value}' not supported`);
}

function objects<T>(answer: Answer): T[] {
  return answer.rows.map((row) => Object.fromEntries(answer.columns.map((column, i) => [column, row[i]])) as T);
}

function result<T>(answer: Answer): D1Result<T> {
  return { success: true, meta: answer.meta, results: objects<T>(answer) };
}

/**
 * A stub is an I/O object of the request that made it: a stub kept past that request fails with
 * "Cannot perform I/O on behalf of a different request". The D1 binding has no such limit, and
 * src/db.ts keys its per-isolate checks on the handle, so the handle keeps the object's id, outlives
 * requests, and takes a stub per call (no I/O: get() only names the object).
 */
type Store = () => StoreCalls;

/** The object's methods as the adapter calls them over RPC. */
interface StoreCalls {
  run(statement: Statement): Promise<Outcome<Answer>>;
  batch(statements: Statement[]): Promise<Outcome<Answer[]>>;
  exec(query: string): Promise<Outcome<D1ExecResult>>;
}

class AdapterStatement implements D1PreparedStatement {
  constructor(
    private readonly store: Store,
    readonly sql: string,
    readonly params: SqlStorageValue[] = [],
  ) {}

  bind(...values: unknown[]): D1PreparedStatement {
    return new AdapterStatement(this.store, this.sql, values.map(normalise));
  }

  statement(): Statement {
    return { sql: this.sql, params: this.params };
  }

  private async answer(): Promise<Answer> {
    return settled(await this.store().run(this.statement()));
  }

  first<T = unknown>(colName: string): Promise<T | null>;
  first<T = Record<string, unknown>>(): Promise<T | null>;
  async first<T>(colName?: string): Promise<T | null> {
    const answer = await this.answer();
    const [row] = objects<Record<string, unknown>>(answer);
    if (row === undefined) return null;
    if (colName === undefined) return row as T;
    if (!(colName in row)) throw new Error(`D1_COLUMN_NOTFOUND: Column not found (${colName})`);
    return row[colName] as T;
  }

  async run<T = Record<string, unknown>>(): Promise<D1Result<T>> {
    return result<T>(await this.answer());
  }

  async all<T = Record<string, unknown>>(): Promise<D1Result<T>> {
    return result<T>(await this.answer());
  }

  raw<T = unknown[]>(options: { columnNames: true }): Promise<[string[], ...T[]]>;
  raw<T = unknown[]>(options?: { columnNames?: false }): Promise<T[]>;
  async raw<T>(options?: { columnNames?: boolean }): Promise<T[] | [string[], ...T[]]> {
    const answer = await this.answer();
    const rows = answer.rows as T[];
    return options?.columnNames === true ? [answer.columns, ...rows] : rows;
  }
}

/** The D1Database handle over one circle's object. */
export class StoreDatabase implements D1Database {
  constructor(private readonly store: Store) {}

  prepare(query: string): D1PreparedStatement {
    return new AdapterStatement(this.store, query);
  }

  async batch<T = unknown>(statements: D1PreparedStatement[]): Promise<D1Result<T>[]> {
    const plain = statements.map((s) => {
      if (!(s instanceof AdapterStatement)) throw new Error("D1_ERROR: a batch takes statements this database prepared");
      return s.statement();
    });
    const answers = settled(await this.store().batch(plain));
    return answers.map((answer) => result<T>(answer));
  }

  async exec(query: string): Promise<D1ExecResult> {
    return settled(await this.store().exec(query));
  }

  withSession(): D1DatabaseSession {
    return {
      prepare: (query: string) => this.prepare(query),
      batch: <T>(statements: D1PreparedStatement[]) => this.batch<T>(statements),
      getBookmark: () => null,
    };
  }

  dump(): Promise<ArrayBuffer> {
    return Promise.reject(new Error("dump() applies only to alpha D1 databases"));
  }
}

/** applyD1Migrations (cloudflare:test) accepts only an object whose constructor is named D1Database. */
Object.defineProperty(StoreDatabase, "name", { value: "D1Database" });

/** The handle for one circle: the object named by its root, its id kept and a stub taken per call. */
export function circleDatabase(namespace: DurableObjectNamespace<CircleStore>, root: string): D1Database {
  const id = namespace.idFromName(root);
  return new StoreDatabase(() => namespace.get(id));
}
