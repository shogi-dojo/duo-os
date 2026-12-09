## Arithmetic and text that match the collector's Python behaviour exactly,
## so the Nim collector learns the same coefficients and writes the same
## store text as the code it replaces.
import std/[json, math, strutils]

# Python rounds every operation; a fused multiply-add (the C compilers'
# default on arm64) would change the last bits of every estimate.
{.passC: "-ffp-contract=off".}

proc pySum*(values: openArray[float]): float =
  ## CPython 3.12+ `sum()` of floats: Neumaier-compensated.
  var c = 0.0
  for x in values:
    let t = result + x
    if abs(result) >= abs(x):
      c += (result - t) + x
    else:
      c += (x - t) + result
    result = t
  if c != 0.0 and c.classify notin {fcNan, fcInf, fcNegInf}:
    result += c

proc pyMax*(a, b: float): float =
  ## Python's `max(a, b)`: the first argument unless the second is larger.
  if b > a: b else: a

proc pyMin*(a, b: float): float =
  if b < a: b else: a

proc pyFloorDiv*(x, y: float): float =
  ## Python's float `x // y`.
  var m = x mod y
  var d = (x - m) / y
  if m != 0.0 and (y < 0.0) != (m < 0.0):
    m += y
    d -= 1.0
  if d != 0.0:
    result = floor(d)
    if d - result > 0.5:
      result += 1.0
  else:
    result = copySign(0.0, x / y)

proc pyRepr*(x: float): string =
  ## Python's `repr(float)`: shortest round-trip digits, scientific notation
  ## below 1e-4 and from 1e16 on.
  case x.classify
  of fcNan: return "NaN"
  of fcInf: return "Infinity"
  of fcNegInf: return "-Infinity"
  else: discard
  var text = $x
  var sign = ""
  if text.startsWith('-'):
    sign = "-"
    text = text[1 .. ^1]
  var exponent = 0
  let e = text.find('e')
  if e >= 0:
    exponent = parseInt(text[e + 1 .. ^1])
    text = text[0 ..< e]
  let dot = text.find('.')
  var digits = text
  var point = text.len
  if dot >= 0:
    digits = text[0 ..< dot] & text[dot + 1 .. ^1]
    point = dot
  var lead = 0
  while lead < digits.len - 1 and digits[lead] == '0':
    inc lead
  digits = digits[lead .. ^1]
  point -= lead
  digits = digits.strip(leading = false, chars = {'0'})
  if digits.len == 0:
    return sign & "0.0"
  let decpt = point + exponent # value = 0.DIGITS x 10^decpt
  if decpt > -4 and decpt <= 16:
    if decpt <= 0:
      result = "0." & repeat('0', -decpt) & digits
    elif decpt >= digits.len:
      result = digits & repeat('0', decpt - digits.len) & ".0"
    else:
      result = digits[0 ..< decpt] & "." & digits[decpt .. ^1]
  else:
    let power = decpt - 1
    result = digits[0 .. 0]
    if digits.len > 1:
      result.add "." & digits[1 .. ^1]
    result.add "e" & (if power < 0: "-" else: "+") & align($abs(power), 2, '0')
  result = sign & result

proc addPyJson*(output: var string, node: JsonNode, compact: bool) =
  ## `json.dumps(value)` (compact: `separators=(",", ":")`).
  let comma = if compact: "," else: ", "
  let colon = if compact: ":" else: ": "
  case node.kind
  of JNull: output.add "null"
  of JBool: output.add(if node.bval: "true" else: "false")
  of JInt: output.add $node.num
  of JFloat: output.add pyRepr(node.fnum)
  of JString: output.add escapeJson(node.str)
  of JArray:
    output.add '['
    for i, item in node.elems:
      if i > 0: output.add comma
      output.addPyJson(item, compact)
    output.add ']'
  of JObject:
    output.add '{'
    var first = true
    for key, item in node.pairs:
      if not first: output.add comma
      first = false
      output.add escapeJson(key)
      output.add colon
      output.addPyJson(item, compact)
    output.add '}'

proc pyJson*(node: JsonNode, compact = false): string =
  result.addPyJson(node, compact)

proc cSnprintf(buffer: cstring, size: csize_t, format: cstring): cint
  {.importc: "snprintf", header: "<stdio.h>", varargs.}

proc pyRound*(value: float, places: int): float =
  ## Python's `round(x, places)`: correctly rounded from the exact binary value.
  if value.classify in {fcNan, fcInf, fcNegInf}:
    return value
  var buffer: array[384, char]
  let size = cSnprintf(cast[cstring](addr buffer[0]), buffer.len.csize_t, "%.*f",
    places.cint, value)
  if size < 0 or size.int >= buffer.len:
    return value
  parseFloat($cast[cstring](addr buffer[0]))
