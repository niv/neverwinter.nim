# The yaml reader and writer never guess: whatever is not exactly representable raises a
# ValueError, instead of becoming a default.

import std/[strutils, streams, math, tables]

import neverwinter/[gff, gffyaml]

proc doc(field: string): string = "__data_type: \"UTI \"\n" & field

proc rejects(y, needle: string) =
  ## Reading `y` raises a plain ValueError whose message contains `needle`.
  try:
    discard y.gffRootFromYaml()
    doAssert false, "was accepted:\n" & y
  except ValueError as e:
    doAssert $e.name == "ValueError", "raised " & $e.name & ": " & e.msg
    doAssert needle in e.msg, "message lacks '" & needle & "': " & e.msg
  doAssertRaises(ValueError):
    discard newStringStream(y).gffRootFromYaml()

proc field(ty, value: string): string = doc("F: {type: " & ty & ", value: " & value & "}\n")
proc block1(ty, value: string): string = doc("F:\n  type: " & ty & "\n  value:" & value & "\n")

# null, ~ and empty are not empty values, in flow and block style, for every type with a value
for ty in ["cexostring", "resref", "void", "cexolocstring", "list", "int", "float", "struct"]:
  for v in ["null", "~", "Null", "NULL", ""]:
    rejects field(ty, v), "yaml line 2:"
    rejects block1(ty, if v == "": "" else: " " & v), "yaml line "
rejects doc("F: {type: void, value64: null}\n"), "yaml line 2:"
rejects doc("F: {type: void, value64: }\n"), "yaml line 2:"
rejects field("cexolocstring", "{0: null}"), "yaml line 2:"
rejects field("cexolocstring", "{0: }"), "yaml line 2:"
rejects field("cexolocstring", "{0: a, id: null}"), "yaml line 2:"
# only explicit empty values are empty
for ty in ["cexostring", "resref"]:
  doAssert field(ty, "\"\"").gffRootFromYaml().toYaml().contains("value: \"\"")
doAssert field("list", "[]").gffRootFromYaml()["F", GffList].len == 0
doAssert field("cexolocstring", "{}").gffRootFromYaml()["F", GffCExoLocString].entries.hasKey(0) == false

# explicit tags are not ignored
rejects field("cexostring", "!!int 5"), "tag"
rejects field("cexostring", "!!str 5"), "tag"
rejects field("int", "!!str 5"), "tag"
rejects field("int", "!!int 5"), "tag"
rejects field("float", "!!float 5"), "tag"
rejects field("cexostring", "!custom x"), "tag"
rejects doc("F: !!map {type: int, value: 5}\n"), "tag"
rejects doc("F: {type: list, value: !!seq []}\n"), "tag"
rejects doc("F: {type: !!str int, value: 5}\n"), "tag"
doAssert field("int", "5").gffRootFromYaml()["F", GffInt] == 5

# integers are canonical decimal
for ty in ["byte", "word", "dword", "dword64", "char", "short", "int", "int64"]:
  for v in ["1_0", "010", "00", "+5", "0x10", "0o7", "5.0", "1e1", "-0"]:
    rejects field(ty, v), "yaml line 2:"
rejects field("byte", "-1"), "yaml line 2:"
rejects field("int", "-01"), "yaml line 2:"
rejects field("int", "99999999999999999999"), "yaml line 2:"
rejects doc("__struct_id: 010\nF: {type: int, value: 5}\n"), "010"
rejects field("float", "1_0.5"), "yaml line 2:"
for ty in ["byte", "int", "int64", "dword64"]:
  doAssert field(ty, "0").gffRootFromYaml().toYaml() == field(ty, "0")
doAssert field("int", "-10").gffRootFromYaml()["F", GffInt] == -10

# the same through the NimYAML reader, for documents in a layout other than toYaml's
rejects "# c\n" & field("int", "010"), "yaml line 3:"
rejects "# c\n" & field("cexostring", "null"), "yaml line 3:"

# errors name the line
let nested = doc("A:\n  __struct_id: 1\n  type: struct\n  value:\n    L: {type: list, value: []}\n" &
  "    M:\n      type: list\n      value:\n      - B: {type: int, value: 010}\n")
rejects nested, "yaml line 10:"

# whatever the reader accepts, the GFF writer can encode: no Defect, and a line in the message
for k in ["+1", "1_0", "-1", "99999999999", "2147483648", "01", "a"]:
  rejects field("cexolocstring", "{" & k & ": x}"), "yaml line 2:"
doAssert field("cexolocstring", "{2147483647: x}").gffRootFromYaml() != nil
rejects field("resref", "\"" & 'a'.repeat(128) & "\""), "yaml line 2:"
doAssert field("resref", "\"" & 'a'.repeat(127) & "\"").gffRootFromYaml() != nil
rejects doc(repeat('a', 17) & ": {type: byte, value: 1}\n"), "yaml line 2:"
rejects doc("\"\": {type: byte, value: 1}\n"), "yaml line 2:"
doAssert doc(repeat('a', 16) & ": {type: byte, value: 1}\n").gffRootFromYaml() != nil
for t in ["\"UTI\"", "\"UTI  \"", "\"\""]:
  rejects "__data_type: " & t & "\n", "yaml line 1:"

# no key is silently dropped
rejects doc("S: {type: struct, value: {__data_type: \"UTI \"}}\n"), "unknown struct key"
rejects "__data_type: \"UTI \"\n__data_type: \"UTI \"\n", "duplicate key"
rejects doc("V: {type: void, value64: AA==, value: AA==}\n"), "yaml line 2:"
rejects doc("L: {type: cexolocstring, id: 5, value: {0: x, id: 5}}\n"), "yaml line 2:"
rejects doc("L: {type: cexolocstring, id: 5, value: {0: x, id: 4294967295}}\n"), "yaml line 2:"

# strings must be valid UTF-8, in values and in keys
rejects doc("F: {type: cexostring, value: \"a\xFF\"}\n"), "UTF-8"
rejects doc("F: {type: cexostring, value: a\xC3}\n"), "UTF-8"
rejects doc("a\xFF: {type: byte, value: 1}\n"), "UTF-8"

# a nonzero float that rounds to zero is an error, a representable subnormal is not
for lit in ["1e-46", "1.0e-50", "1e-400"]:
  rejects field("float", lit), "yaml line 2:"
rejects field("double", "1e-400"), "yaml line 2:"
rejects field("double", "4.9e-325"), "yaml line 2:"
for lit in ["0", "0.0", "-0.0", "0e5", "1e-45", "1e-38"]:
  doAssert field("float", lit).gffRootFromYaml() != nil
doAssert field("double", "5e-324").gffRootFromYaml()["F", GffDouble] > 0

# the non-specific tag `!` is a tag too
rejects field("int", "! 1"), "tag"
rejects field("cexostring", "! abc"), "tag"
rejects doc("F: ! {type: int, value: 1}\n"), "tag"
rejects doc("F: {type: list, value: ! []}\n"), "tag"
doAssert field("cexostring", "\"1\"").gffRootFromYaml()["F", GffCExoString] == "1"

# void data is canonical padded base64
for b in ["abc", "ab", "YQ", "YQ=", "Y Q==", "YQ==\\n", "!!!!", "YR=="]:
  rejects doc("V: {type: void, value64: \"" & b & "\"}\n"), "yaml line 2:"
doAssert doc("V: {type: void, value64: YQ==}\n").gffRootFromYaml()["V", GffVoid].string == "a"

# yaml syntax errors are ValueErrors with a position, and name the file when given one
rejects "a: [1\n", "yaml line "
try:
  discard "a: [1\n".gffRootFromYaml("some.yml")
  doAssert false
except ValueError as e:
  doAssert e.msg.startsWith("some.yml: "), e.msg

# the writer refuses what the reader could not give back
proc writeRaises(r: GffRoot, needle: string) =
  try:
    discard r.toYaml()
    doAssert false, "was written"
  except ValueError as e:
    doAssert needle in e.msg, e.msg

for bad in ["\x81", "a\x8D", "\x8F\x8F", "\x90", "\x9D", "\xC3", "\xFF"]:
  let r = newGffRoot("UTI ")
  let inner = newGffStruct(2)
  inner["Name", GffCExoString] = "x" & bad
  var l = newGffList()
  l.add newGffStruct()
  l.add inner
  r["Items", GffList] = l
  writeRaises(r, "field Items[1]/Name")
  let r2 = newGffRoot("UTI ")
  r2["R", GffResRef] = ("a" & bad).GffResRef
  writeRaises(r2, "field R")
  let ls = newCExoLocString()
  ls.entries[3] = bad
  let r3 = newGffRoot("UTI ")
  r3["L", GffCExoLocString] = ls
  writeRaises(r3, "field L/3")
  let r4 = newGffRoot("UTI ")
  r4["a" & bad, GffByte] = 1
  writeRaises(r4, "field a")

proc nan32(bits: uint32): GffFloat = cast[GffFloat](bits)
proc nan64(bits: uint64): GffDouble = cast[GffDouble](bits)
for bits in [0xFFC00000'u32, 0x7FA00001'u32, 0x7FC00001'u32, 0xFFFFFFFF'u32]:
  let r = newGffRoot("UTI ")
  r["Inner", GffStruct] = newGffStruct(1)
  r["Inner", GffStruct]["F", GffFloat] = nan32(bits)
  writeRaises(r, "field Inner/F")
for bits in [0xFFF8000000000000'u64, 0x7FF0000000000001'u64, 0x7FF8000000000001'u64]:
  let r = newGffRoot("UTI ")
  r["D", GffDouble] = nan64(bits)
  writeRaises(r, "field D")

# the canonical quiet NaN stays .nan and reads back bit for bit
let r = newGffRoot("UTI ")
r["F", GffFloat] = nan32(0x7FC00000'u32)
r["D", GffDouble] = nan64(0x7FF8000000000000'u64)
let y = r.toYaml()
doAssert "value: .nan" in y
for back in [y.gffRootFromYaml(), newStringStream(y).gffRootFromYaml()]:
  doAssert cast[uint32](back["F", GffFloat]) == 0x7FC00000'u32
  doAssert cast[uint64](back["D", GffDouble]) == 0x7FF8000000000000'u64
doAssert doc("F: {type: float, value: .NaN}\n").gffRootFromYaml()["F", GffFloat].classify == fcNan
