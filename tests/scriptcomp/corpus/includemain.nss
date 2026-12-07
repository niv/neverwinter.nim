// Regression test for issue #161: a script without an entry point of its own is
// still a valid script when an #include implements void main().
//
// The #150 fix must not regress either: the include's main() may only be chosen
// when the script itself declares neither void main() nor int StartingConditional().

#include "inc_lib_main"

void LibraryEntry()
{
    Assert(TRUE, "include-provided main ran");
}
