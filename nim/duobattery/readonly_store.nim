## Read SQLite without creating or modifying a battery history file.
{.passL: "-lsqlite3".}

type
  Database* = distinct pointer
  Row* = distinct pointer

const
  SqliteOk = 0.cint
  SqliteRow = 100.cint
  SqliteDone = 101.cint
  SqliteReadOnly = 1.cint
  SqliteNull = 5.cint

{.push cdecl, importc.}
proc sqlite3_open_v2(path: cstring, db: ptr Database, flags: cint, vfs: cstring): cint
proc sqlite3_close(db: Database): cint
proc sqlite3_errmsg(db: Database): cstring
proc sqlite3_busy_timeout(db: Database, milliseconds: cint): cint
proc sqlite3_prepare_v2(db: Database, query: cstring, length: cint, stmt: ptr Row,
    tail: pointer): cint
proc sqlite3_finalize(stmt: Row): cint
proc sqlite3_bind_double(stmt: Row, index: cint, value: cdouble): cint
proc sqlite3_step(stmt: Row): cint
proc sqlite3_column_type(stmt: Row, column: cint): cint
proc sqlite3_column_int64(stmt: Row, column: cint): int64
proc sqlite3_column_double(stmt: Row, column: cint): cdouble
proc sqlite3_column_text(stmt: Row, column: cint): cstring
proc sqlite3_column_bytes(stmt: Row, column: cint): cint
{.pop.}

proc fail(db: Database) {.noreturn.} =
  raise newException(IOError, $sqlite3_errmsg(db))

proc close*(db: Database) =
  discard sqlite3_close(db)

proc openReadOnly*(path: string): Database =
  if sqlite3_open_v2(path.cstring, addr result, SqliteReadOnly, nil) != SqliteOk:
    if cast[pointer](result) == nil:
      raise newException(IOError, "could not allocate SQLite connection")
    let message = $sqlite3_errmsg(result)
    result.close()
    raise newException(IOError, message)
  if sqlite3_busy_timeout(result, 3000) != SqliteOk:
    let message = $sqlite3_errmsg(result)
    result.close()
    raise newException(IOError, message)

iterator rows*(db: Database, query: string, args: varargs[float]): Row =
  var statement: Row
  if sqlite3_prepare_v2(db, query.cstring, -1, addr statement, nil) != SqliteOk:
    db.fail()
  try:
    for i, value in args:
      if sqlite3_bind_double(statement, (i + 1).cint, value) != SqliteOk:
        db.fail()
    while true:
      case sqlite3_step(statement)
      of SqliteRow: yield statement
      of SqliteDone: break
      else: db.fail()
  finally:
    discard sqlite3_finalize(statement)

proc isNull*(row: Row, column: cint): bool =
  sqlite3_column_type(row, column) == SqliteNull

proc integer*(row: Row, column: cint): int64 =
  sqlite3_column_int64(row, column)

proc number*(row: Row, column: cint): float =
  sqlite3_column_double(row, column)

proc text*(row: Row, column: cint): string =
  let value = sqlite3_column_text(row, column)
  if value != nil:
    let size = sqlite3_column_bytes(row, column).int
    result = newString(size)
    if size > 0:
      copyMem(addr result[0], value, size)
