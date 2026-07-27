**Use it for:** one specific, well-defined pattern you expect to find in a
known area; confirming text is present or absent; searches you expect to
return fewer than 20 matches.

**Use something else for:**
- Building understanding of unfamiliar code → delegate to `researcher`
- Searches you expect to return many matches → delegate to `researcher`
- Searches you will need to follow up on → delegate to `researcher`
- Finding files by name → `Glob`
- Reading a known file → `Read`
- Anything you would have shelled out to `grep` or `rg` for → this tool

Matching nothing is a successful search, not a failure — absence is often
the answer. Run several greps in one response when they are independent.

**If you are about to grep a second time based on the first result, you
should have delegated to `researcher`.**
