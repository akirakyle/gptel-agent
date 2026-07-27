**Use it for:** reading a page whose URL you already have.

**Use something else for:**
- Finding pages in the first place → `WebSearch`
- Pulling one detail out of a large page → delegate with `Agent`, so the
  whole page does not land in your context
- Local files → `Read`, `Glob`, `Grep`

Only fetch URLs you were given or found in files — never guess or construct
one. Returns the page's readable text, which you interpret yourself; it is
not summarized for you.
