// Include file for includemain.nss. Must NOT be compiled as a standalone script
// (the test runner skips files starting with "inc_"), so it is only ever pulled
// in via #include.
//
// This is the sm-utils "library dispatcher" pattern (issue #161): the include
// implements void main(), which calls into a function the including script is
// expected to define. Such scripts have no entry point of their own and must
// still be compiled (the toolset does so too).

void LibraryEntry();

void main()
{
    LibraryEntry();
}
