# Transform all *.json fixtures to gff -> yaml -> gff and compare the json
# representation, plus some yaml edge cases.

import std/[os, json, math, tables, strutils]

import neverwinter/[gff, gffjson, gffyaml]

when defined(yqCheck):
  import yqcheck

  proc yqUnchanged(y, what: string) =
    ## yq must not re-quote or reformat anything we emit.
    doAssert yq("'.'", y) == y, what & ": yq output differs"

for file in walkFiles(currentSourcePath().splitFile().dir / "*.json"):
  let before = readFile(file).parseJson()
  let yml    = before.gffRootFromJson().toYaml()
  let after  = yml.gffRootFromYaml().toJson()
  doAssert before == after, file
  # yaml output is stable
  doAssert yml.gffRootFromYaml().toYaml() == yml
  when defined(yqCheck): yqUnchanged(yml, file)

# Floats keep a dot in the mantissa so YAML 1.1 readers see a float.
block:
  let r = newGffRoot("UTI ")
  r["FBig", GffDouble] = 1e20'f64
  r["FSmall", GffFloat] = 1e-10'f32
  let y = r.toYaml()
  doAssert "1.0e+20" in y, y
  doAssert "1.0e-10" in y, y

# Strings that yaml readers could mistake for other types survive (and yq leaves them alone).
let tricky = ["", " ", "123", "-1", "0x10", "1e3", ".5", "true", "yes", "No",
  "null", "~", "a: b", "a #b", "- x", "[x]", "{x}", "'q'", "\"dq\"", "x\ty",
  "trailing ", "\ttab", "multi\nline", "multi\nline\n", "crlf\r\n", "\n\nlead",
  "ünïcödé", "back\\slash", "*alias", "&anchor", "!tag", "%dir", "@at", "`bt`",
  "2015-12-25 17:10:33 +0100", "1:20", "<<", "=", "\x01ctl",
  "Really?", "What! Why?", "?lead", "mid?dle", "a ? b", "ab? x", "Hi!", "?",
  "nel\u0085x", "ls\u2028x", "ps\u2029x", "bom\uFEFFx", "multi\u2028\nline",
  "c1\u0080x", "c1\u0090x", "c1\u009Fx", "c1\u0090\nline", "\u0085", "bom\uFEFF",
  "nc\uFFFEx", "nc\uFFFFx", "\uFFFE\nx", "ok\u00A0x", "ok\uFFFDx"]
let r = newGffRoot("UTI ")
for i, s in tricky:
  r["S" & $i, GffCExoString] = s
  let ls = newCExoLocString()
  ls.entries[0] = s
  ls.entries[1] = s & "x"
  r["L" & $i, GffCExoLocString] = ls
r["V", GffVoid] = "\x00\x01\xff".GffVoid
let y = r.toYaml()
let back = y.gffRootFromYaml()
for i, s in tricky:
  doAssert back["S" & $i, GffCExoString] == s, $i & ": " & s
  doAssert back["L" & $i, GffCExoLocString].entries[0] == s
when defined(yqCheck): yqUnchanged(y, "tricky document")

# Old nwn-lib wrote the root struct id -1 as uint32.
block:
  let base = "__data_type: \"UTI \"\n"
  doAssert (base & "__struct_id: 4294967295\n").gffRootFromYaml().id == -1
  doAssert (base & "__struct_id: -1\n").gffRootFromYaml().id == -1
  doAssert (base & "__struct_id: 7\n").gffRootFromYaml().id == 7
  doAssert (base & "__struct_id: 2147483648\n").gffRootFromYaml().id == low(int32)
  doAssertRaises(ValueError):
    discard (base & "__struct_id: 4294967296\n").gffRootFromYaml()
  doAssertRaises(ValueError):
    discard (base & "__struct_id: -2147483649\n").gffRootFromYaml()

# Reader rejects unknown keys instead of silently dropping them.
proc rejects(doc, needle: string) =
  try:
    discard doc.gffRootFromYaml()
  except ValueError as e:
    doAssert needle in e.msg, e.msg
    return
  doAssert false, "accepted: " & doc

const hdr = "__data_type: 'UTI '\n__struct_id: -1\n"
rejects hdr & "A: {type: byte, value: 1, bogus: 2}\n", "bogus"
rejects hdr & "L: {type: cexolocstring, value: {0: x}, str_ref: 5}\n", "str_ref"
rejects hdr & "B: {type: byte, value: 1, value64: AA==}\n", "value64"
rejects hdr & "__foo: 1\n", "__foo"
rejects hdr & "L: {type: cexolocstring, value: {abc: x}}\n", "language id"
# Accepted legacy/special keys.
discard (hdr & "L: {type: cexolocstring, id: 5, value: {0: x}}\n" &
  "V: {type: void, value64: AA==}\n" &
  "S: {type: struct, __struct_id: 3, value: {__struct_id: 3}}\n").gffRootFromYaml()

# An outer __struct_id next to `type: struct` must agree with the one inside the value.
discard (hdr & "S: {type: struct, __struct_id: 3, value: {__struct_id: 3}}\n").gffRootFromYaml()
discard (hdr & "S: {type: struct, __struct_id: -1, value: {}}\n").gffRootFromYaml()
rejects hdr & "S: {type: struct, __struct_id: 9, value: {__struct_id: 3}}\n", "9 next to type differs from 3"
rejects hdr & "S: {type: struct, __struct_id: 9, value: {}}\n", "differs from -1"
rejects hdr & "S:\n  __struct_id: 9\n  type: struct\n  value:\n    __struct_id: 3\n    A: {type: byte, value: 1}\n",
  "differs from 3"

# Numbers must be plain scalars, and a finite literal must not overflow to infinity.
for ty in ["byte", "char", "word", "short", "dword", "int", "dword64", "int64", "float", "double"]:
  rejects hdr & "N: {type: " & ty & ", value: \"1\"}\n", "quoted"
  rejects hdr & "N: {type: " & ty & ", value: '1'}\n", "quoted"
rejects hdr & "N: {type: float, value: 1e39}\n", "out of range"
rejects hdr & "N: {type: float, value: -1.0e+39}\n", "out of range"
rejects hdr & "N: {type: double, value: 1e500}\n", "out of range"
doAssert (hdr & "N: {type: float, value: 3.4e38}\n").gffRootFromYaml()["N", GffFloat] == 3.4e38'f32
doAssert (hdr & "N: {type: float, value: .inf}\n").gffRootFromYaml()["N", GffFloat] == Inf
doAssert (hdr & "N: {type: double, value: -.inf}\n").gffRootFromYaml()["N", GffDouble] == NegInf
doAssert (hdr & "N: {type: double, value: .nan}\n").gffRootFromYaml()["N", GffDouble].isNaN

# A label starting with "__" could not be read back.
block:
  let e = newGffRoot("UTI ")
  e["__x", GffByte] = 1
  doAssertRaises(ValueError):
    discard e.toYaml()
