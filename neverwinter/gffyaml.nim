# yaml support for gff reading/writing

## Reads and writes GFF as YAML. The document schema mirrors `gffjson` 1:1 (same keys, type
## names and `__data_type`/`__struct_id`/`value64` conventions), so `yq -o json` yields
## gffjson-compatible data apart from float formatting.
##
## Output is tuned for diffing:
## * keys are sorted case-insensitively, as in the json output
## * every leaf field is one line in flow style: `Tag: {type: cexostring, value: foo}`
## * structs, lists and multi-line strings use block style
## * floats use the shortest form that reads back as the same value for their width
## * strings that a YAML 1.1 or 1.2 reader could take for another type are double-quoted
##
## The reader never guesses and never drops data: a null or empty value, an explicit tag, a
## string that is not valid UTF-8, a key or value that does not belong where it is, and
## anything the GFF writer could not encode are all errors. Integers must be canonical
## decimal (`0`, or no leading zero; a `-` only on signed types, never `-0`). Floats are
## decimal literals that fit their type (float32 for `float`, float64 for `double`): one that
## overflows, or that is not zero but rounds to zero, is an error; subnormals that are
## representable are fine. `.nan` is the canonical quiet NaN; `.inf` and `-.inf` are infinite.
## VOID data is canonical padded base64. Everything raises `ValueError`.

import std/[streams, tables, strutils, algorithm, base64, math, unicode]

import yaml/[data, parser, stream, hints]

import gff, languages

# NimYAML's presenter only condenses flow mappings with a single pair onto one line, so
# the (very regular) document shape is emitted here and NimYAML is only used for parsing.

const Yaml11Reserved = ["y", "n", "yes", "no", "on", "off", "true", "false",
                        "null", "~", "<<", "="]

const PlainSafe = {'A'..'Z', 'a'..'z', '0'..'9', '_', '-', '.', '/', '@',
                   ' ', '(', ')', '\'', '!', '?', '+', '=', '$', '%', ';',
                   '<', '>', '^', '\\'} + {'\x80'..'\xFF'}

proc specialEsc(s: string, i: int): string =
  ## The escape for the multi-byte character at `i` that must be double-quoted and
  ## escaped, or "". These are the YAML 1.1 line breaks (U+0085, U+2028, U+2029), the
  ## other C1 controls (U+0080..U+009F), the BOM (U+FEFF) and the noncharacters
  ## U+FFFE/U+FFFF, in the forms yq v4 leaves unchanged.
  if i + 1 >= s.len: return
  let two = s[i .. i + 1]
  let three = if i + 2 < s.len: s[i .. i + 2] else: ""
  if two == "\xC2\x85": "\\N"
  elif two[0] == '\xC2' and two[1] in {'\x80'..'\x9F'}: "\\x" & toHex(ord(two[1]), 2)
  elif three == "\xE2\x80\xA8": "\\L"
  elif three == "\xE2\x80\xA9": "\\P"
  elif three == "\xEF\xBB\xBF": "\\uFEFF"
  elif three == "\xEF\xBF\xBE": "\\uFFFE"
  elif three == "\xEF\xBF\xBF": "\\uFFFF"
  else: ""

proc hasSpecial(s: string): bool =
  for i in 0 ..< s.len:
    if s[i] in {'\xC2', '\xE2', '\xEF'} and s.specialEsc(i) != "": return true

proc isPlainSafe(s: string, key = false): bool =
  ## True if `s` can be written as a plain scalar (also inside flow
  ## collections) and will be read back as the same string by both
  ## YAML 1.2 (yq v4, NimYAML) and YAML 1.1 (PyYAML/python-yq) readers.
  if s.len == 0 or s.len > 200: return false
  if s[0] notin {'A'..'Z', 'a'..'z', '_', '/', '('} and s[0] notin {'\x80'..'\xFF'}:
    return false            # indicators, digits, '.', '-', '+' etc.
  if s[^1] == ' ': return false
  var highBytes = false
  for c in s:
    if c notin PlainSafe: return false # also covers ": " and " #"
    if c == '?' and not key: return false # yq v4 re-quotes values containing '?' (and rejects
                                          # "? " in flow context); as block mapping keys it
                                          # leaves a non-leading '?' alone.
    if c >= '\x80': highBytes = true
  if highBytes and s.hasSpecial: return false
  # With the first-character rule above only null, true and false can be mistaken for another type.
  if s[0] in {'n', 'N', 't', 'T', 'f', 'F'} and guessType(s) != yTypeUnknown: return false
  if s.len <= 5 and s.toLowerAscii in Yaml11Reserved: return false
  true

proc addQuoted(result: var string, s: string) =
  ## Appends a YAML double-quoted scalar. Escapes are a subset valid in both YAML and JSON.
  result.add '"'
  var i = 0
  while i < s.len:
    let c = s[i]
    if c in {'\xC2', '\xE2', '\xEF'}:
      let esc = s.specialEsc(i)
      if esc != "":
        result.add esc
        inc i, (if c == '\xC2': 2 else: 3)
        continue
    inc i
    case c
    of '"': result.add "\\\""
    of '\\': result.add "\\\\"
    of '\n': result.add "\\n"
    of '\r': result.add "\\r"
    of '\t': result.add "\\t"
    of '\0'..'\x08', '\x0B', '\x0C', '\x0E'..'\x1F', '\x7F':
      result.add "\\x" & toHex(ord(c), 2)
    else: result.add c
  result.add '"'

proc addScalar(o: var string, s: string, key = false) =
  if s.isPlainSafe(key): o.add s else: o.addQuoted s

proc plainOrQuoted(s: string): string =
  result = newStringOfCap(s.len + 2)
  result.addScalar s

proc trailingNewlines(s: string): int =
  for i in countdown(s.high, 0):
    if s[i] == '\n': inc result else: break

proc canLiteral(s: string): bool =
  ## Multi-line strings without \r or control chars and without leading
  ## blanks are written as literal blocks for readable diffs.
  if '\n' notin s or s.len == 0: return false
  if s[0] in {' ', '\t', '\n'} or s.hasSpecial: return false
  for c in s:
    if c in {'\0'..'\x08', '\x0B'..'\x1F', '\x7F'}: return false
  for line in s.split('\n'):
    if line.len > 0 and line[^1] in {' ', '\t'}: return false
  s.trailingNewlines < s.len

proc literal(o: var string, s: string, ind: int) =
  let nl = s.trailingNewlines
  o.add(if nl == 0: "|-" elif nl == 1: "|" else: "|+")
  let body = s[0 ..< s.len - nl]
  for line in body.split('\n'):
    o.add '\n'
    if line.len > 0:
      o.add spaces(ind)
      o.add line
  for i in 1 ..< nl: o.add '\n'

proc isCanonicalNan(f: float32): bool = cast[uint32](f) == 0x7FC00000'u32
proc isCanonicalNan(f: float64): bool = cast[uint64](f) == 0x7FF8000000000000'u64

proc fmtFloat[T: float32|float64](f: T): string =
  case classify(f)
  of fcNan: ".nan"
  of fcInf: ".inf"
  of fcNegInf: "-.inf"
  else:
    var s = $f   # shortest round-trip representation for T
    if not s.contains({'.', 'e', 'E', 'n', 'N'}): s &= ".0"
    elif '.' notin s and 'e' in s: s = s.replace("e", ".0e") # YAML 1.1 needs a dot
    s

proc sortedKeys[T](t: TableRef[string, T]): seq[string] =
  for k in t.keys: result.add k
  result.sort(cmpIgnoreCase)

proc locKeys(ls: GffCExoLocString): seq[string] =
  for k in ls.entries.keys: result.add $k
  result.sort(cmpIgnoreCase) # same order as json output

proc isOneLine(ls: GffCExoLocString): bool =
  var total = 0
  for _, e in ls.entries:
    if e.canLiteral: return false
    total += e.len
  ls.entries.len <= 1 and total <= 80

proc writeStruct(o: var string, s: GffStruct, ind: int, dash: bool)

template simple(o: var string, t, val: string) =
  o.add " {type: "
  o.add t
  o.add ", value: "
  o.add val
  o.add "}\n"

proc writeCExoString(o: var string, s: string, ind: int) =
  if not s.canLiteral:
    o.simple("cexostring", plainOrQuoted(s))
    return
  o.add '\n'
  o.add spaces(ind + 2)
  o.add "type: cexostring\n"
  o.add spaces(ind + 2)
  o.add "value: "
  o.literal(s, ind + 4)
  o.add '\n'

proc writeLocInline(o: var string, ls: GffCExoLocString) =
  o.add " {type: cexolocstring, value: {"
  var first = true
  for k in ls.locKeys:
    if not first: o.add ", "
    first = false
    o.addQuoted k
    o.add ": "
    o.addScalar ls.entries[k.parseInt]
  if ls.strRef != BadStrRef:
    if not first: o.add ", "
    o.add "id: "
    o.add $ls.strRef
  o.add "}}\n"

proc writeLocBlock(o: var string, ls: GffCExoLocString, ind: int) =
  o.add '\n'
  o.add spaces(ind + 2)
  o.add "type: cexolocstring\n"
  o.add spaces(ind + 2)
  o.add "value:\n"
  for k in ls.locKeys:
    let e = ls.entries[k.parseInt]
    o.add spaces(ind + 4)
    o.addQuoted k
    o.add ": "
    if e.canLiteral: o.literal(e, ind + 6)
    else: o.addScalar e
    o.add '\n'
  if ls.strRef != BadStrRef:
    o.add spaces(ind + 4)
    o.add "id: "
    o.add $ls.strRef
    o.add '\n'

proc writeStructField(o: var string, st: GffStruct, ind: int) =
  o.add '\n'
  o.add spaces(ind + 2)
  o.add "__struct_id: "
  o.add $st.id
  o.add '\n'
  o.add spaces(ind + 2)
  o.add "type: struct\n"
  o.add spaces(ind + 2)
  o.add "value:"
  if st.id == -1 and st.fields.len == 0: o.add " {}\n"
  else:
    o.add '\n'
    o.writeStruct(st, ind + 4, false)

proc writeListField(o: var string, l: GffList, ind: int) =
  if l.len == 0:
    o.simple("list", "[]")
    return
  o.add '\n'
  o.add spaces(ind + 2)
  o.add "type: list\n"
  o.add spaces(ind + 2)
  o.add "value:\n"
  for e in l: o.writeStruct(e, ind + 6, true)

proc writeField(o: var string, v: GffField, ind: int) =
  ## Writes the field mapping (after "Label:"), either inline or as block.
  case v.fieldKind
  of GffFieldKind.Byte:    o.simple("byte", $v.getValue(GffByte))
  of GffFieldKind.Char:    o.simple("char", $v.getValue(GffChar))
  of GffFieldKind.Word:    o.simple("word", $v.getValue(GffWord))
  of GffFieldKind.Short:   o.simple("short", $v.getValue(GffShort))
  of GffFieldKind.Dword:   o.simple("dword", $v.getValue(GffDword))
  of GffFieldKind.Int:     o.simple("int", $v.getValue(GffInt))
  of GffFieldKind.Dword64: o.simple("dword64", $v.getValue(GffDword64))
  of GffFieldKind.Int64:   o.simple("int64", $v.getValue(GffInt64))
  of GffFieldKind.Float:   o.simple("float", fmtFloat(v.getValue(GffFloat)))
  of GffFieldKind.Double:  o.simple("double", fmtFloat(v.getValue(GffDouble)))
  of GffFieldKind.ResRef:  o.simple("resref", plainOrQuoted(v.getValue(GffResRef).string))
  of GffFieldKind.Void:
    o.add " {type: void, value64: "
    o.addQuoted v.getValue(GffVoid).string.encode()
    o.add "}\n"
  of GffFieldKind.CExoString: o.writeCExoString(v.getValue(GffCExoString), ind)
  of GffFieldKind.CExoLocString:
    let ls = v.getValue(GffCExoLocString)
    if ls.isOneLine: o.writeLocInline(ls) else: o.writeLocBlock(ls, ind)
  of GffFieldKind.Struct: o.writeStructField(v.getValue(GffStruct), ind)
  of GffFieldKind.List: o.writeListField(v.getValue(GffList), ind)

proc writeStruct(o: var string, s: GffStruct, ind: int, dash: bool) =
  ## Writes struct s as block mapping at indentation ind. If dash is set,
  ## it is a sequence item and the first line gets a "- " prefix.
  var first = true
  template prefix() =
    if first and dash:
      o.add spaces(ind - 2)
      o.add "- "
    else: o.add spaces(ind)
    first = false

  if s of GffRoot:
    prefix()
    o.add "__data_type: "
    o.addQuoted s.GffRoot.fileType
    o.add '\n'
  if s.id != -1:
    prefix(); o.add "__struct_id: " & $s.id & "\n"
  let f = s.fields
  for k in sortedKeys(f):
    prefix()
    o.addScalar(k, key = true)
    o.add ':'
    o.writeField(f[k], ind)
  if first: # completely empty struct
    o.add spaces(if dash: ind - 2 else: ind)
    o.add(if dash: "- {}\n" else: "{}\n")

proc fieldErr(path, msg: string): ref ValueError =
  newException(ValueError, "field " & (if path == "": "(root)" else: path) & ": " & msg)

proc checkUtf8(s, path: string) =
  ## The tree holds strings as read from the file, where bytes undefined in the file's
  ## encoding pass through unconverted; YAML can only carry valid UTF-8.
  let bad = s.validateUtf8
  if bad != -1:
    raise fieldErr(path, "string is not valid UTF-8 (at byte " & $bad & "), YAML cannot hold it")

proc checkNan(f: float32|float64, path: string) =
  ## `.nan` reads back as the canonical quiet NaN, so any other NaN would change.
  if f.classify == fcNan and not f.isCanonicalNan:
    raise fieldErr(path, "NaN with sign or payload bits cannot be written as .nan")

proc checkWritable(s: GffStruct, path: string) =
  ## Raises ValueError, naming the field path, for a value toYaml cannot write faithfully.
  if s of GffRoot: checkUtf8(s.GffRoot.fileType, path)
  for k, v in s.fields:
    let p = if path == "": k else: path & "/" & k
    if k.startsWith("__"):
      raise fieldErr(p, "label starts with __, which the reader takes for metadata")
    checkUtf8(k, p)
    case v.fieldKind
    of GffFieldKind.Float: checkNan(v.getValue(GffFloat).float32, p)
    of GffFieldKind.Double: checkNan(v.getValue(GffDouble).float64, p)
    of GffFieldKind.CExoString: checkUtf8(v.getValue(GffCExoString), p)
    of GffFieldKind.ResRef: checkUtf8(v.getValue(GffResRef).string, p)
    of GffFieldKind.CExoLocString:
      for lang, e in v.getValue(GffCExoLocString).entries: checkUtf8(e, p & "/" & $lang)
    of GffFieldKind.Struct: checkWritable(v.getValue(GffStruct), p)
    of GffFieldKind.List:
      for i, e in v.getValue(GffList): checkWritable(e, p & "[" & $i & "]")
    else: discard

proc toYaml*(s: GffRoot): string =
  ## Returns the given GffRoot as a YAML document. Raises ValueError, naming the field path,
  ## if a value cannot be written so that it reads back unchanged: a string that is not valid
  ## UTF-8, a NaN that is not the canonical quiet NaN, or a label starting with `__`.
  s.checkWritable("")
  result = newStringOfCap(4096)
  result.writeStruct(s, 0, false)

proc writeYaml*(io: Stream, s: GffRoot) =
  ## Writes the given GffRoot as a YAML document to io. Raises ValueError as `toYaml` does.
  io.write(s.toYaml)

# reader

type
  Scalar = object
    ## A scalar event, cut down to what the reader needs.
    text: string
    line: int
    plain, set: bool

proc toStructId(x: BiggestInt): int32 =
  ## nwn-lib wrote the root id -1 as its uint32 form 4294967295.
  if x in 0'i64 .. int64(high(uint32)): cast[int32](uint32(x))
  elif x in int64(low(int32)) .. int64(high(int32)): int32(x)
  else: raise newException(ValueError, "struct id out of range: " & $x)

proc err(line: int, msg: string): ref ValueError =
  newException(ValueError, "yaml line " & $line & ": " & msg)

proc node(s: YamlStream): Event =
  ## The next event. Aliases and explicit tags (`!!int 5`, `! 5`) would change what a value
  ## means, so they are errors, and so is a scalar that is not valid UTF-8.
  result = s.next()
  let tag = case result.kind
    of yamlScalar: result.scalarProperties.tag
    of yamlStartMap: result.mapProperties.tag
    of yamlStartSeq: result.seqProperties.tag
    of yamlAlias: raise err(result.startPos.line, "aliases are not supported")
    else: yTagQuestionMark
  # The parser also gives quoted scalars the non-specific tag `!`, so only a plain one has
  # an explicit `!`; a quoted scalar is a string either way.
  let quoted = result.kind == yamlScalar and result.scalarStyle != ssPlain
  if tag != yTagQuestionMark and not (quoted and tag == yTagExclamationMark):
    raise err(result.startPos.line, "explicit tag " & $tag & " is not supported")
  if result.kind == yamlScalar:
    let bad = result.scalarContent.validateUtf8
    if bad != -1:
      raise err(result.startPos.line, "string is not valid UTF-8 (at byte " & $bad & ")")

proc scalar(s: YamlStream): Scalar =
  var e = s.node
  if e.kind != yamlScalar: raise err(e.startPos.line, "expected scalar")
  Scalar(text: move e.scalarContent, line: e.startPos.line, set: true,
         plain: e.scalarStyle == ssPlain)

proc capture(s: YamlStream, into: BufferYamlStream = nil) =
  ## Consumes one node, copying its events to `into` if given.
  var depth = 0
  while true:
    let e = s.node
    case e.kind
    of yamlStartMap, yamlStartSeq: inc depth
    of yamlEndMap, yamlEndSeq: dec depth
    else: discard
    if into != nil: into.put e
    if depth == 0: break

proc isNull(s: Scalar): bool =
  ## A plain scalar YAML reads as null: empty, `~`, `null`, `Null` or `NULL`.
  s.plain and s.text in ["", "~", "null", "Null", "NULL"]

proc str(s: sink Scalar): string =
  ## Only a quoted scalar or a plain non-null one is a string: null and an empty value
  ## are errors, an empty string has to be written `""`.
  if s.isNull: raise err(s.line, "null or empty value (an empty string is written \"\")")
  move s.text

proc decimal(s: Scalar, signed: bool): tuple[negative: bool, magnitude: uint64] =
  ## Parses a canonical decimal integer: `0`, or digits without a leading zero; with `signed`
  ## also with a leading `-` (but not `-0`). A quoted scalar is a string, not a number.
  if not s.plain: raise err(s.line, "expected a number, got a quoted string")
  let t = s.text
  let first = if signed and t.startsWith('-'): 1 else: 0
  if first >= t.len or (t[first] == '0' and t.len > 1):
    if s.isNull: discard s.str
    raise err(s.line, "not a canonical " & (if signed: "" else: "unsigned ") & "integer: " & t)
  result.negative = first == 1
  for i in first ..< t.len:
    let d = ord(t[i]) - ord('0')
    if d notin 0 .. 9: raise err(s.line, "not a canonical integer: " & t)
    let digit = uint64(d)
    if result.magnitude > (high(uint64) - digit) div 10:
      raise err(s.line, "integer out of range: " & t)
    result.magnitude = result.magnitude * 10 + digit

proc intOf(s: Scalar, T: typedesc): T =
  let (negative, magnitude) = s.decimal(signed = true)
  if magnitude > uint64(high(T)) + uint64(negative):
    raise err(s.line, "value out of range for " & $T & ": " & s.text)
  T(cast[int64](if negative: 0 - magnitude else: magnitude))

proc uintOf(s: Scalar, T: typedesc): T =
  let magnitude = s.decimal(signed = false).magnitude
  if magnitude > uint64(high(T)): raise err(s.line, "value out of range for " & $T & ": " & s.text)
  T(magnitude)

proc structIdOf(s: Scalar): int32 =
  try: toStructId(s.intOf(BiggestInt))
  except ValueError as e: raise err(s.line, e.msg)

proc floatFromStr(s: string, single: bool): float64 =
  ## Parses a float; a finite literal that overflows the type's range, or is not zero but
  ## rounds to zero in it, is an error. NaN is the canonical quiet NaN of the type.
  case s
  of ".nan", ".NaN", ".NAN":
    if single: cast[float32](0x7FC00000'u32).float64
    else: cast[float64](0x7FF8000000000000'u64)
  of ".inf", ".Inf", ".INF", "+.inf", "+.Inf", "+.INF": Inf
  of "-.inf", "-.Inf", "-.INF": NegInf
  else:
    if '_' in s: raise newException(ValueError, "invalid float: " & s)
    let f = s.parseFloat
    if f.classify in {fcInf, fcNegInf, fcNan} or
        (single and f.float32.classify in {fcInf, fcNegInf}):
      raise newException(ValueError, "float out of range: " & s)
    let nonZero = s.split({'e', 'E'})[0].find({'1'..'9'}) != -1 # digits of the mantissa
    if nonZero and (if single: f.float32.float64 else: f) == 0:
      raise newException(ValueError, "float rounds to zero: " & s)
    f

proc floatOf(s: Scalar, single: bool): float64 =
  if not s.plain: raise err(s.line, "expected a number, got a quoted string")
  try: floatFromStr(s.text, single)
  except ValueError as e:
    if s.isNull: discard s.str
    raise err(s.line, e.msg)

proc readStruct(s: YamlStream, st: GffStruct)

proc readList(s: YamlStream): GffList =
  let e = s.node
  if e.kind != yamlStartSeq: raise err(e.startPos.line, "expected sequence")
  result = newGffList()
  while s.peek.kind != yamlEndSeq:
    let item = newGffStruct()
    s.readStruct(item)
    result.add item
  discard s.node

proc readLoc(s: YamlStream): GffCExoLocString =
  let e = s.node
  if e.kind != yamlStartMap: raise err(e.startPos.line, "expected mapping")
  result = newCExoLocString()
  var sawId = false
  while true:
    var ke = s.node
    if ke.kind == yamlEndMap: break
    if ke.kind != yamlScalar: raise err(ke.startPos.line, "language ids must be scalars")
    let line = ke.startPos.line
    let key = move ke.scalarContent
    if key == "id":
      if sawId: raise err(line, "duplicate key id")
      sawId = true
      result.strRef = s.scalar.uintOf(StrRef)
      if result.strRef == BadStrRef: raise err(line, "id " & $BadStrRef & " means no id, leave it out")
      continue
    # int32 is what the GFF writer can encode
    let lang = try: Scalar(text: key, line: line, plain: true, set: true).uintOf(int32).int
               except ValueError: raise err(line, "bad language id (0 to 2147483647): " & key)
    if lang in result.entries: raise err(line, "duplicate key " & key)
    result.entries[lang] = s.scalar.str

proc readValue(s: YamlStream, st: GffStruct, k: string, ty: Scalar) =
  ## Reads the value of the field `k` of type `ty` (not void) from `s`, into `st`.
  case ty.text
  of "byte": st[k, GffByte] = s.scalar.uintOf(GffByte)
  of "char": st[k, GffChar] = s.scalar.intOf(GffChar)
  of "word": st[k, GffWord] = s.scalar.uintOf(GffWord)
  of "short": st[k, GffShort] = s.scalar.intOf(GffShort)
  of "dword": st[k, GffDword] = s.scalar.uintOf(GffDword)
  of "int": st[k, GffInt] = s.scalar.intOf(GffInt)
  of "dword64": st[k, GffDword64] = s.scalar.uintOf(GffDword64)
  of "int64": st[k, GffInt64] = s.scalar.intOf(GffInt64)
  of "float": st[k, GffFloat] = s.scalar.floatOf(single = true).GffFloat
  of "double": st[k, GffDouble] = s.scalar.floatOf(single = false).GffDouble
  of "cexostring": st[k, GffCExoString] = s.scalar.str
  of "resref":
    let r = s.scalar
    # The GFF writes a resref's length as an int8, so a longer one can't be written. (The
    # game itself only takes 16 characters; gffjson doesn't check that either.)
    if r.text.len > int(high(int8)): raise err(r.line, "resref longer than 127 bytes")
    st[k, GffResRef] = r.str.GffResRef
  of "struct":
    let sv = newGffStruct()
    s.readStruct(sv)
    st[k, GffStruct] = sv
  of "list": st[k, GffList] = s.readList
  of "cexolocstring": st[k, GffCExoLocString] = s.readLoc
  else: raise err(ty.line, "unknown field type " & ty.text)

proc once(s: YamlStream, into: var Scalar, key: string, line: int) =
  ## Reads the scalar value of a key that may appear once.
  if into.set: raise err(line, "duplicate key " & key)
  into = s.scalar

proc allow(sc: Scalar, key: string, ok: bool, ty: string) =
  ## Some keys only go with some types.
  if sc.set and not ok: raise err(sc.line, "unknown key '" & key & "' for type " & ty)

proc voidData(s: Scalar): string =
  ## Decodes canonical padded base64, as the writer emits it.
  let text = s.str
  result = try: text.decode except ValueError: raise err(s.line, "invalid base64")
  if result.encode != text: raise err(s.line, "base64 is not canonical padded base64")

proc readField(s: YamlStream, st: GffStruct, k: string) =
  ## Reads the field mapping `{type, value, ...}` of label `k`. The keys may come in any
  ## order; a `value` that arrives before `type` is buffered until the type is known.
  # shortcut: a buffered value is copied again at each nesting level that also has its value
  # before its type, so hand-written input nested n levels deep like that costs O(n^2). yq
  # and the writer put `type` first, and a real file is a few levels deep.
  let m = s.node
  if m.kind != yamlStartMap: raise err(m.startPos.line, "expected mapping")
  var ty, plain, v64, outerId, legacyId: Scalar
  var buf: BufferYamlStream
  var sawValue = false

  template readValueFrom(src: YamlStream) =
    if ty.text == "void": plain = src.scalar # a void's `value64` wins over a plain `value`
    else: src.readValue(st, k, ty)

  while true:
    var ke = s.node
    if ke.kind == yamlEndMap: break
    if ke.kind != yamlScalar: raise err(ke.startPos.line, "field keys must be scalars")
    let line = ke.startPos.line
    case ke.scalarContent
    of "type": s.once(ty, "type", line)
    of "value64": s.once(v64, "value64", line)
    of "__struct_id": s.once(outerId, "__struct_id", line)
    of "id": s.once(legacyId, "id", line)
    of "value":
      if sawValue: raise err(line, "duplicate key value")
      sawValue = true
      if ty.set: s.readValueFrom
      else:
        buf = newBufferYamlStream()
        s.capture(buf)
    else: raise err(line, "unknown key '" & ke.scalarContent & "'")

  let line = m.startPos.line
  if not ty.set: raise err(line, "missing type")
  let t = ty.text
  v64.allow("value64", t == "void", t)
  outerId.allow("__struct_id", t == "struct", t)
  legacyId.allow("id", t == "cexolocstring", t)
  if buf != nil: buf.readValueFrom
  if t == "void":
    if v64.set and plain.set: raise err(v64.line, "void has both value64 and value")
    if v64.set: st[k, GffVoid] = v64.voidData.GffVoid
    elif plain.set: st[k, GffVoid] = plain.str.GffVoid
    else: raise err(line, "missing value")
  elif not sawValue: raise err(line, "missing value")
  if outerId.set:
    let inner = st[k, GffStruct].id
    if outerId.structIdOf != inner:
      raise err(outerId.line, "__struct_id " & outerId.text & " next to type differs from " &
        $inner & " inside value")
  if legacyId.set: # an older layout wrote the id next to `value`
    let loc = st[k, GffCExoLocString]
    if loc.strRef != BadStrRef: raise err(legacyId.line, "id both inside and next to value")
    loc.strRef = legacyId.uintOf(StrRef)

proc readStruct(s: YamlStream, st: GffStruct) =
  ## Reads a mapping into `st`. Only the root has a `__data_type`, its file type.
  let m = s.node
  if m.kind != yamlStartMap: raise err(m.startPos.line, "expected mapping for struct")
  var sawId, sawType = false
  while true:
    var ke = s.node
    if ke.kind == yamlEndMap: break
    let line = ke.startPos.line
    if ke.kind != yamlScalar: raise err(line, "struct keys must be scalars")
    let key = move ke.scalarContent
    if key.startsWith("__"):
      case key
      of "__struct_id":
        if sawId: raise err(line, "duplicate key " & key)
        sawId = true
        st.id = s.scalar.structIdOf
      of "__data_type":
        if not (st of GffRoot): raise err(line, "unknown struct key " & key)
        if sawType: raise err(line, "duplicate key " & key)
        sawType = true
        let t = s.scalar
        let fileType = t.str
        if fileType.len != 4: raise err(t.line, "__data_type must be 4 bytes: " & fileType)
        st.GffRoot.fileType = fileType
      else: raise err(line, "unknown struct key " & key)
    else:
      if key.len notin 1 .. 16: raise err(line, "label must be 1 to 16 bytes: " & key)
      let before = st.fields.len
      s.readField(st, key)
      if st.fields.len == before: raise err(line, "duplicate key " & key) # it replaced one

proc readRoot(s: YamlStream, filename: string): GffRoot =
  try:
    try:
      discard s.next() # stream start
      let doc = s.node
      result = newGffRoot("")
      s.readStruct(result)
      if result.fileType == "": raise err(doc.startPos.line, "missing __data_type")
      for want in [yamlEndDoc, yamlEndStream]:
        if s.node.kind != want: raise err(doc.startPos.line, "more than one document")
    except YamlStreamError as e: # a syntax error
      let le = e.parent
      if not (le of YamlLoadingError): raise
      let mark = (ref YamlLoadingError)(le).mark
      raise newException(ValueError, "yaml line " & $mark.line & ", column " & $mark.column &
        ": " & le.msg)
  except ValueError as e:
    raise newException(ValueError, (if filename == "": "" else: filename & ": ") & e.msg)

proc gffRootFromYaml*(io: Stream, filename = ""): GffRoot =
  ## Reads a GffRoot from a YAML document. Raises ValueError on any issues, including
  ## YAML syntax errors, naming the line; with a `filename`, the message starts with it.
  initYamlParser().parse(io).readRoot(filename)

proc gffRootFromYaml*(s: string, filename = ""): GffRoot =
  ## Reads a GffRoot from a YAML document, as `gffRootFromYaml(Stream)`.
  initYamlParser().parse(s).readRoot(filename)
