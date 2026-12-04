# yq helper for the yaml tests, only imported with -d:yqCheck. Needs mikefarah yq v4 on PATH.

import std/[os, osproc, strutils]

proc yq*(args, input: string): string =
  ## Runs `yq args` on `input`. Fails if yq is missing or does not succeed.
  doAssert findExe("yq") != "", "yq not found, but -d:yqCheck was given"
  doAssert "mikefarah" in execCmdEx("yq --version").output, "yq is not mikefarah yq v4"
  let (output, code) = execCmdEx("yq " & args, input = input)
  doAssert code == 0, "yq " & args & " failed: " & output
  output
