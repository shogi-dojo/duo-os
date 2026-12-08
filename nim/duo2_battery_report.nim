import std/[json, os, times]
import duobattery/[readonly_store, report]

if paramCount() != 1 and (paramCount() != 2 or paramStr(2) != "--context"):
  quit "usage: duo2-battery-report DATABASE [--context]", 2
try:
  let context = if paramCount() == 2: parseJson(stdin.readAll()) else: newJObject()
  let now = context{"now"}.getFloat(epochTime())
  let db = openReadOnly(paramStr(1))
  try:
    echo $buildReport(db, now, context)
  finally:
    db.close()
except IOError, ValueError, KeyError:
  quit "duo2-battery-report: " & getCurrentExceptionMsg()
