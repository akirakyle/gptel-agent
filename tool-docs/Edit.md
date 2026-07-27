**Use it for:** changing part of an existing file — targeted replacements of
code, configuration or prose.

**Use something else for:**
- A file that does not exist yet → `Write`
- Purely adding lines at a known position → `Insert`
- Anything you would have shelled out to `sed` or `awk` for → this tool

Prefer editing an existing file over creating a new one. To change several
files, issue one call per file in a single response so they run in parallel.
