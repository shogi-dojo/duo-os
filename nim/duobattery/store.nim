## The collector's side of the local store, /var/lib/duo2-battery/usage.db
## (battery/duo2battery/store.py): the same schema, transactions, JSON text,
## retention and clear. The report reads it through readonly_store.nim.
import std/[json, math, options, os, tables]
import pycompat
{.passL: "-lsqlite3".}

type
  Writer* = distinct pointer
  Statement = distinct pointer
  SampleRow* = object
    t*: float
    level*: Option[int64]
    status*: Option[string]
    charger*: int64
    currentMa*, voltageV*, chargeMah*: Option[float]
    usbMw*: float
    lit*: int64
  PeriodRow* = tuple[t0, t1: float, what: string]
  UsageKey* = tuple[bucket: float, kind, key: string]
  UsageRow* = object
    mah*, cpuMah*, gpuMah*: float
    extra*: OrderedTable[string, float]
  GroupRow* = object
    t0*, t1*: float
    kind*: string
    measured*: Option[float]
    prior*, model*, scale*: float

const
  DbPath* = "/var/lib/duo2-battery/usage.db"
  KeepDays* = 7
  BucketS* = 600.0
  Schema* = 1
  Tables = """
CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v TEXT);
CREATE TABLE IF NOT EXISTS samples (
    t REAL PRIMARY KEY, level INTEGER, status TEXT, charger INTEGER,
    current_ma REAL, voltage_v REAL, charge_mah REAL, usb_mw REAL, lit INTEGER);
CREATE TABLE IF NOT EXISTS periods (t0 REAL, t1 REAL, what TEXT);
CREATE INDEX IF NOT EXISTS periods_t1 ON periods (t1);
CREATE TABLE IF NOT EXISTS usage (
    bucket REAL, kind TEXT, key TEXT, mah REAL, cpu_mah REAL, gpu_mah REAL, extra TEXT,
    PRIMARY KEY (bucket, kind, key));
CREATE TABLE IF NOT EXISTS groups (
    t0 REAL, t1 REAL, kind TEXT, measured REAL, prior REAL, model REAL, scale REAL);
CREATE INDEX IF NOT EXISTS groups_t1 ON groups (t1);
"""
  SqliteOk = 0.cint
  SqliteRow = 100.cint
  SqliteDone = 101.cint
  SqliteNull = 5.cint
  OpenReadWrite = 0x2.cint
  OpenCreate = 0x4.cint

{.push cdecl, importc.}
proc sqlite3_open_v2(path: cstring, db: ptr Writer, flags: cint, vfs: cstring): cint
proc sqlite3_close(db: Writer): cint
proc sqlite3_errmsg(db: Writer): cstring
proc sqlite3_busy_timeout(db: Writer, milliseconds: cint): cint
proc sqlite3_exec(db: Writer, sql: cstring, callback, arg: pointer, error: pointer): cint
proc sqlite3_prepare_v2(db: Writer, query: cstring, length: cint, stmt: ptr Statement,
    tail: pointer): cint
proc sqlite3_finalize(stmt: Statement): cint
proc sqlite3_bind_double(stmt: Statement, index: cint, value: cdouble): cint
proc sqlite3_bind_int64(stmt: Statement, index: cint, value: int64): cint
proc sqlite3_bind_null(stmt: Statement, index: cint): cint
proc sqlite3_bind_text(stmt: Statement, index: cint, value: cstring, size: cint,
    destructor: int): cint
proc sqlite3_step(stmt: Statement): cint
proc sqlite3_changes(db: Writer): cint
proc sqlite3_column_type(stmt: Statement, column: cint): cint
proc sqlite3_column_double(stmt: Statement, column: cint): cdouble
proc sqlite3_column_text(stmt: Statement, column: cint): cstring
proc sqlite3_column_bytes(stmt: Statement, column: cint): cint
{.pop.}

const SqliteTransient = -1 # SQLITE_TRANSIENT: SQLite copies the text

type Value = object
  case kind: range[0 .. 3]
  of 0: discard
  of 1: integer: int64
  of 2: number: float
  of 3: text: string

proc null(): Value = Value(kind: 0)
proc val(x: int64): Value = Value(kind: 1, integer: x)
proc val(x: float): Value = Value(kind: 2, number: x)
proc val(x: string): Value = Value(kind: 3, text: x)
proc val[T](x: Option[T]): Value = (if x.isSome: val(x.get) else: null())

proc fail(db: Writer) {.noreturn.} =
  raise newException(IOError, $sqlite3_errmsg(db))

proc close*(db: Writer) =
  discard sqlite3_close(db)

proc exec(db: Writer, sql: string) =
  if sqlite3_exec(db, sql.cstring, nil, nil, nil) != SqliteOk:
    db.fail()

proc prepare(db: Writer, sql: string, args: openArray[Value]): Statement =
  if sqlite3_prepare_v2(db, sql.cstring, -1, addr result, nil) != SqliteOk:
    db.fail()
  for i, arg in args:
    let index = (i + 1).cint
    let rc = case arg.kind
      of 0: sqlite3_bind_null(result, index)
      of 1: sqlite3_bind_int64(result, index, arg.integer)
      of 2: sqlite3_bind_double(result, index, arg.number)
      of 3: sqlite3_bind_text(result, index, arg.text.cstring, arg.text.len.cint, SqliteTransient)
    if rc != SqliteOk:
      discard sqlite3_finalize(result)
      db.fail()

proc run(db: Writer, sql: string, args: varargs[Value]): int =
  ## Execute one statement; the rows it changed.
  let statement = db.prepare(sql, args)
  defer: discard sqlite3_finalize(statement)
  while true:
    case sqlite3_step(statement)
    of SqliteRow: discard
    of SqliteDone: break
    else: db.fail()
  sqlite3_changes(db).int

proc columnText(statement: Statement, column: cint): Option[string] =
  if sqlite3_column_type(statement, column) == SqliteNull:
    return none(string)
  let value = sqlite3_column_text(statement, column)
  var text = newString(sqlite3_column_bytes(statement, column).int)
  if text.len > 0: copyMem(addr text[0], value, text.len)
  some(text)

template transaction(db: Writer, body: untyped) =
  ## Python's `with db:` around statements that open a transaction.
  db.exec("BEGIN")
  try:
    body
    db.exec("COMMIT")
  except CatchableError:
    discard sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
    raise

proc connect*(path = DbPath): Writer =
  ## Open (create) the store and its tables; `schema` is set once.
  if sqlite3_open_v2(path.cstring, addr result, OpenReadWrite or OpenCreate, nil) != SqliteOk:
    if cast[pointer](result) == nil:
      raise newException(IOError, "could not allocate SQLite connection")
    let message = $sqlite3_errmsg(result)
    result.close()
    raise newException(IOError, message)
  try:
    if sqlite3_busy_timeout(result, 5000) != SqliteOk: result.fail()
    result.exec(Tables)
    discard result.run("INSERT OR IGNORE INTO meta VALUES ('schema', ?)", val($Schema))
  except IOError:
    result.close()
    raise

proc getMeta*(db: Writer, key: string): JsonNode =
  ## The stored JSON value, or nil (missing or not JSON).
  let statement = db.prepare("SELECT v FROM meta WHERE k = ?", [val(key)])
  defer: discard sqlite3_finalize(statement)
  case sqlite3_step(statement)
  of SqliteRow:
    let text = statement.columnText(0)
    if text.isNone: return nil
    try:
      result = parseJson(text.get)
    except JsonParsingError, ValueError:
      result = nil
  of SqliteDone: result = nil
  else: db.fail()

proc setMeta*(db: Writer, key: string, value: JsonNode) =
  discard db.run("INSERT OR REPLACE INTO meta VALUES (?, ?)", val(key), val(pyJson(value)))

proc bucketOf*(t: float): float =
  ## The 10-minute bucket a time falls in (Python: float(int(t // 600) * 600)).
  pyFloorDiv(t, BucketS).trunc * BucketS

proc mergeExtra*(a, b: OrderedTable[string, float]): OrderedTable[string, float] =
  result = a
  for k, v in b:
    result[k] = result.getOrDefault(k, 0.0) + v

proc extraJson(extra: OrderedTable[string, float]): string =
  var node = newJObject()
  for k, v in extra: node[k] = %v
  pyJson(node, compact = true)

proc parseExtra(text: string): OrderedTable[string, float] =
  for k, v in parseJson(text).fields:
    result[k] = v.getFloat

proc write*(db: Writer, samples: openArray[SampleRow] = [], periods: openArray[PeriodRow] = [],
    usage: OrderedTable[UsageKey, UsageRow] = initOrderedTable[UsageKey, UsageRow](),
    groups: openArray[GroupRow] = []) =
  ## One transaction: new samples, finished periods, usage per (bucket, kind,
  ## key) added to what is stored, calibration groups.
  db.transaction:
    for s in samples:
      discard db.run("INSERT OR REPLACE INTO samples VALUES (?,?,?,?,?,?,?,?,?)",
        val(s.t), val(s.level), val(s.status), val(s.charger), val(s.currentMa),
        val(s.voltageV), val(s.chargeMah), val(s.usbMw), val(s.lit))
    for p in periods:
      discard db.run("INSERT INTO periods VALUES (?,?,?)", val(p.t0), val(p.t1), val(p.what))
    for k, u in usage:
      var (mah, cpu, gpu, extra) = (u.mah, u.cpuMah, u.gpuMah, u.extra)
      let statement = db.prepare(
        "SELECT mah, cpu_mah, gpu_mah, extra FROM usage WHERE bucket=? AND kind=? AND key=?",
        [val(k.bucket), val(k.kind), val(k.key)])
      try:
        case sqlite3_step(statement)
        of SqliteRow:
          for i, total in [addr mah, addr cpu, addr gpu]:
            if sqlite3_column_type(statement, i.cint) != SqliteNull:
              total[] += sqlite3_column_double(statement, i.cint)
          let stored = statement.columnText(3)
          let old = if stored.isSome and stored.get.len > 0: parseExtra(stored.get)
                    else: initOrderedTable[string, float]()
          extra = mergeExtra(old, extra)
        of SqliteDone: discard
        else: db.fail()
      finally:
        discard sqlite3_finalize(statement)
      discard db.run("INSERT OR REPLACE INTO usage VALUES (?,?,?,?,?,?,?)",
        val(k.bucket), val(k.kind), val(k.key), val(mah), val(cpu), val(gpu),
        val(extraJson(extra)))
    for g in groups:
      discard db.run("INSERT INTO groups VALUES (?,?,?,?,?,?,?)", val(g.t0), val(g.t1),
        val(g.kind), val(g.measured), val(g.prior), val(g.model), val(g.scale))

proc prune*(db: Writer, now: float, keepDays = KeepDays): int =
  ## Drop everything older than keepDays; the rows dropped.
  let cut = now - (keepDays * 86400).float
  db.transaction:
    for sql in ["DELETE FROM samples WHERE t < ?", "DELETE FROM periods WHERE t1 < ?",
        "DELETE FROM usage WHERE bucket + 600 < ?", "DELETE FROM groups WHERE t1 < ?"]:
      result += db.run(sql, val(cut))

proc clear*(db: Writer) =
  ## "Clear usage history": every sample, period, usage row and group; the
  ## calibration (meta) stays.
  db.transaction:
    for table in ["samples", "periods", "usage", "groups"]:
      discard db.run("DELETE FROM " & table)
  db.exec("VACUUM")

proc ensureDir*(path = DbPath) =
  createDir(path.parentDir)
