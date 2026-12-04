# Type- and byte-fidelity of GFF <-> YAML: binary -> yaml -> binary. With -d:yqCheck, also
# through a no-op yq and through yq edits of string fields. The string and stream readers
# must agree.

import std/[tables, streams, strutils, strformat, unicode]

import neverwinter/gff
import neverwinter/gffyaml

var failures = 0
proc fail(msg: string) =
  inc failures
  echo "FAIL: ", msg.substr(0, 400)

proc bytesOf(r: GffRoot): string =
  let s = newStringStream()
  s.write(r)
  s.data

proc fromString(y: string): GffRoot = y.gffRootFromYaml()
proc fromStream(y: string): GffRoot = newStringStream(y).gffRootFromYaml()

when defined(yqCheck):
  import std/os
  import yqcheck

proc readers(y: string): seq[(string, GffRoot)] =
  for (n, f) in [("string", fromString), ("stream", fromStream)]:
    try: result.add (n, f(y))
    except CatchableError as e:
      fail(n & " reader raised: " & e.msg.substr(0, 200))

proc diffFields(a, b: GffStruct, path: string): string =
  ## First structural/value difference between two trees ("" if equal).
  if a.id != b.id: return path & " struct id " & $a.id & " vs " & $b.id
  for k, v in a.fields:
    if k notin b.fields: return path & "/" & k & " missing"
    let w = b.fields[k]
    if v.fieldKind != w.fieldKind: return path & "/" & k & &" kind {v.fieldKind} vs {w.fieldKind}"
    case v.fieldKind
    of GffFieldKind.Struct:
      let d = diffFields(v.getValue(GffStruct), w.getValue(GffStruct), path & "/" & k)
      if d != "": return d
    of GffFieldKind.List:
      let (x, y) = (v.getValue(GffList), w.getValue(GffList))
      if x.len != y.len: return path & "/" & k & " list len"
      for i in 0 ..< x.len:
        let d = diffFields(x[i], y[i], path & "/" & k & "[" & $i & "]")
        if d != "": return d
    else:
      var x = newGffRoot(); x.fields[k] = v
      var y = newGffRoot(); y.fields[k] = w
      if x.bytesOf != y.bytesOf: return path & "/" & k & " value differs: " & $v & " vs " & $w

proc check(bin, y, what: string) =
  let orig = newStringStream(bin).readGffRoot(false)
  for (n, r) in readers(y):
    let d = diffFields(orig, r, "") & diffFields(r, orig, "")
    if d != "": fail(what & ": " & n & " reader differs: " & d)

proc rt(r: GffRoot, what: string) =
  ## binary -> yaml -> binary, plus (with -d:yqCheck) no-op yq, yq -P and yq style changes.
  let bin0 = r.bytesOf
  let parsed = newStringStream(bin0).readGffRoot(false)
  let bin = parsed.bytesOf
  let y = parsed.toYaml()
  check(bin, y, what & " [yaml]")
  when defined(yqCheck):
    check(bin, yq(".", y), what & " [yq .]")
    check(bin, yq("-P '.'", y), what & " [yq -P]")
    check(bin, yq("'.. style=\"\"'", y), what & " [yq style=\"\"]")
    check(bin, yq("'.. style=\"flow\"'", y), what & " [yq flow]")
    if ".nan" notin y and "inf" notin y: check(bin, yq("-o=json '.'", y), what & " [yq as json-yaml]") # JSON is YAML

# 1. all types, numeric edges
let root = newGffRoot("UTI ")
root["B0", GffByte] = 0; root["B1", GffByte] = 255
root["C0", GffChar] = low(GffChar); root["C1", GffChar] = high(GffChar); root["C2", GffChar] = 0
root["W0", GffWord] = 0; root["W1", GffWord] = high(GffWord)
root["S0", GffShort] = low(GffShort); root["S1", GffShort] = high(GffShort); root["S2", GffShort] = -1
root["D0", GffDword] = 0; root["D1", GffDword] = high(GffDword)
root["I0", GffInt] = low(GffInt); root["I1", GffInt] = high(GffInt); root["I2", GffInt] = -1; root["I3", GffInt] = 0
root["Q0", GffDword64] = 0; root["Q1", GffDword64] = high(GffDword64)
root["Q2", GffDword64] = GffDword64(1'u64 shl 63); root["Q3", GffDword64] = GffDword64((1'u64 shl 53) + 1)
root["L0", GffInt64] = low(GffInt64); root["L1", GffInt64] = high(GffInt64); root["L2", GffInt64] = -1
root["L3", GffInt64] = GffInt64((1'i64 shl 53) + 1)

proc f32(bits: uint32): GffFloat = cast[GffFloat](bits)
proc f64(bits: uint64): GffDouble = cast[GffDouble](bits)
let floats32: seq[uint32] = @[0'u32, uint32(0x80000000), 1'u32, uint32(0x007FFFFF), uint32(0x00800000), uint32(0x7F7FFFFF), uint32(0xFF7FFFFF), uint32(0x3DCCCCCD), uint32(0x7F800000), uint32(0xFF800000), uint32(0x3F800000), uint32(0x358637BD), uint32(0x4B189680), uint32(0x49742400), uint32(0x2EDBE6FF)]
for i, b in floats32: root[&"F{i}", GffFloat] = f32(b)
let floats64: seq[uint64] = @[0'u64, uint64(0x8000000000000000), 1'u64, uint64(0x000FFFFFFFFFFFFF), uint64(0x0010000000000000), uint64(0x7FEFFFFFFFFFFFFF), uint64(0xFFEFFFFFFFFFFFFF), uint64(0x3FB999999999999A), uint64(0x7FF0000000000000), uint64(0xFFF0000000000000), uint64(0x3FF0000000000000), uint64(0x4415AF1D78B58C40), uint64(0x3C9CD2B297D889BC), uint64(0x0000000000000002)]
for i, b in floats64: root[&"G{i}", GffDouble] = f64(b)

var voidAll = newString(256)
for i in 0 .. 255: voidAll[i] = chr(i)
root["V0", GffVoid] = "".GffVoid
root["V1", GffVoid] = voidAll.GffVoid
root["V2", GffVoid] = "\x00".GffVoid
root["V3", GffVoid] = repeat("ab\x00\xFF", 5000).GffVoid

# struct / list shapes
let es = newGffStruct()                      # empty struct, id -1
root["T0", GffStruct] = es
let s0 = newGffStruct(0); root["T1", GffStruct] = s0
let sm = newGffStruct(int32.high); sm["X", GffByte] = 1; root["T2", GffStruct] = sm
let sn = newGffStruct(-5); root["T3", GffStruct] = sn
root["LS0", GffList] = newGffList()
var l1 = newGffList(); l1.add newGffStruct(); l1.add newGffStruct(7); l1.add newGffStruct(0)
root["LS1", GffList] = l1
let nested = newGffStruct(1)
var inner = newGffList(); inner.add newGffStruct(2); nested["In", GffList] = inner
nested["E", GffStruct] = newGffStruct()
root["T4", GffStruct] = nested

# CExoLocString shapes
proc loc(sr: StrRef, ents: openArray[(int, string)]): GffCExoLocString =
  result = newCExoLocString(); result.strRef = sr
  for (k, v) in ents: result.entries[k] = v
root["LC0", GffCExoLocString] = loc(BadStrRef, [])
root["LC1", GffCExoLocString] = loc(0, [])
root["LC2", GffCExoLocString] = loc(12345, [(0, "en")])
root["LC3", GffCExoLocString] = loc(BadStrRef, [(0, "en"), (1, "fem"), (2, "fr"), (3, ""), (130, "x\ny"), (255, "null")])
root["LC4", GffCExoLocString] = loc(high(StrRef) - 1, [(0, "")])
root["LC5", GffCExoLocString] = loc(high(StrRef), [(0, "a"), (4, "d")])
root["LC6", GffCExoLocString] = loc(BadStrRef, [(0, "l1\nl2\n"), (1, "~")])
rt(root, "all-types")

# NaN: only the canonical quiet NaN is written (as .nan); the others cannot be, see tyamlstrict
block:
  let r = newGffRoot("UTI "); r["F", GffFloat] = f32(0x7FC00000'u32); r["D", GffDouble] = f64(0x7FF8000000000000'u64)
  rt(r, "nan")

# 2. tricky strings
var tricky = @["", "null", "Null", "NULL", "~", "true", "false", "yes", "no", "on", "off", "y", "n",
  "True", "TRUE", "Yes", "NO", "0", "-0", "0.0", "1e3", ".inf", "-.inf", ".nan", "0x10", "0o7", "012",
  "1_000", "+1", " leading", "trailing ", "a: b", "#x", "- x", "[x]", "{x}", "&a", "*a", "!t", "|", ">",
  "'", "\"", "%", "@", "`", "multi\nline", "\ttab", "\r\n", "x\n", "x\n\n\n", "\n", "\n\n", " ", "  \n",
  "a\n b", "a \nb", "\n\nx", "x\r", "\rx", "a#b", "a #b", "a:b", ":", "::", "?", "- ", "-", "--- x", "---",
  "...", "<<", "=", "123", "1.5", "12:30", "2001-01-01", "0b101", "1,000", "1e", "e1", "0x", "Inf", "NaN",
  "nul", "nulll", "Ñull", "é", "日本語", "😀", " ", " ", " ", "\u0085", "﻿", "​",
  "tab\tin", "q'q", "q\"q", "back\\", "\\n", "\\x41", "\\u0041", "x # y", "x#", "a,b", "{", "}", "[", "]",
  "k: v\nk2: v2", "- a\n- b", "!!str x", "!!null", "&x y", "*x", "|-\n x", "# c", "\x7F", "\x1B[0m"]
for l in [200, 201, 100_000]: tricky.add repeat("x", l)
tricky.add repeat("line of text\n", 3000)
tricky.add repeat("a: b ", 100)
for c in 1 .. 255: tricky.add "a" & $Rune(c) & "b"   # every char of Latin-1 individually, plus alone:
for c in 1 .. 255: tricky.add $Rune(c)


# the binary round trip (only strings the gff layer itself round-trips, i.e. cp1252-encodable)
proc gffSurvives(s: string): bool =
  let r = newGffRoot("UTI "); r["S", GffCExoString] = s
  try: newStringStream(r.bytesOf).readGffRoot(false)["S", GffCExoString] == s
  except CatchableError: false
var skippedByGff = 0
let r2 = newGffRoot("UTI ")
var n = 0
for s in tricky:
  if s.len > 70_000: continue
  if not s.gffSurvives: inc skippedByGff; continue
  r2[&"S{n}", GffCExoString] = s
  if s.validateUtf8 == -1 and s.len <= 16 and '\0' notin s: r2[&"R{n}", GffResRef] = s.GffResRef
  r2[&"L{n}", GffCExoLocString] = loc(BadStrRef, [(0, s), (3, s & "x")])
  inc n
r2["Huge", GffCExoString] = repeat("x", 100_000)
rt(r2, "tricky-strings")

# 2b. every raw byte 0x00..0xFF as a stored byte (cp1252 on disk)
const NoUtf8 = [0x81, 0x8D, 0x8F, 0x90, 0x9D] # undefined in cp1252: kept as raw bytes
for b in 0 .. 255:
  let r = newGffRoot("UTI ")
  r["S", GffCExoString] = "QQQ"
  let lc = newCExoLocString(); lc.entries[0] = "QQQ"; r["L", GffCExoLocString] = lc
  let bin = r.bytesOf.replace("QQQ", "Q" & chr(b) & "Q")
  let parsed = newStringStream(bin).readGffRoot(false)
  # parsed -> yaml -> bin must give the same bytes as the file
  if parsed.bytesOf != bin: fail(&"byte 0x{b:02X}: gff read/write itself not stable (gff layer, not yaml)")
  if b in NoUtf8:
    try:
      discard parsed.toYaml()
      fail(&"byte 0x{b:02X}: invalid UTF-8 was written")
    except ValueError as e: doAssert "field S" in e.msg, e.msg
    continue
  let y = parsed.toYaml()
  check(bin, y, &"byte 0x{b:02X}")
  when defined(yqCheck): check(bin, yq(".", y), &"byte 0x{b:02X} yq")

when defined(yqCheck):
  # 3. yq edits of string fields
  let base = block:
    let r = newGffRoot("UTI ")
    r["S", GffCExoString] = "orig"
    r["R", GffResRef] = "orig".GffResRef
    r["L", GffCExoLocString] = loc(77, [(0, "orig"), (2, "orig2")])
    r["N", GffInt] = 5
    r.toYaml()
  var edited = 0
  for s in tricky:
    if '\0' in s or s.len > 100_000 or s.validateUtf8 != -1: continue
    putEnv("V", s)
    let resref = s.len <= 127 # a longer one can't be written to a GFF, and the reader refuses it
    let y = yq("""'.S.value = strenv(V) | .L.value."0" = strenv(V) | .L.value."2" = strenv(V)""" &
      (if resref: " | .R.value = strenv(V)'" else: "'"), base)
    inc edited
    for (nm, r) in readers(y):
      let what = nm & " edit " & s.substr(0, 40).escape
      if r.fields["S"].fieldKind != GffFieldKind.CExoString or r["S", GffCExoString] != s: fail(what & " S: " & r["S", GffCExoString].escape)
      if r.fields["R"].fieldKind != GffFieldKind.ResRef or r["R", GffResRef].string != (if resref: s else: "orig"): fail(what & " R")
      let lc = r["L", GffCExoLocString]
      if r.fields["L"].fieldKind != GffFieldKind.CExoLocString or lc.entries[0] != s or lc.entries[2] != s or lc.strRef != 77: fail(what & " L")
      if r["N", GffInt] != 5: fail(what & " N")
  echo "yq edits checked: ", edited

doAssert failures == 0, $failures & " failures"
