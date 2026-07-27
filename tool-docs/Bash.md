**Use it for:** git, npm, docker, cargo, make, tests, builds, dev servers,
system administration — and for verifying your own work by running the tests.

**Use something else for every file operation.** This is the rule most worth
holding to:
- Finding files → `Glob`, not `find`/`ls`
- Searching contents → `Grep`, not `grep`/`rg`
- Reading files → `Read`, not `cat`/`head`/`tail`
- Editing files → `Edit`, not `sed`/`awk`
- Writing files → `Write`, not `echo >` or heredocs
- Creating directories → `Mkdir`, not `mkdir`
- Talking to the user → write text directly, never `echo`

Filter chatty commands with pipes (`head`, `tail`, `grep`). Output that stays
inline is immediately usable; output large enough to be spilled to a file
costs you another round trip to read it back. Issue independent commands as
separate calls in one response.
