# Shared tool documentation

One fragment per tool, named for the tool (`Read.md` documents `Read`).
`gptel-agent-update' assembles the fragments for the tools an agent declares
in its `tools:` frontmatter and substitutes them for `{{TOOLS}}` in the
agent's body.  See `gptel-agent-tool-doc-dirs'.

## What belongs here

**Routing between tools, and nothing else.**  When to reach for this tool,
which tool to use instead, and when to delegate rather than call it.

## What does NOT belong here

**Anything already in the tool's `:description`.**  Every request ships the
full tool schema, so a parameter list or usage mechanics repeated here is a
second copy the model pays for twice.  `Edit`'s uniqueness rule,
`Read`'s line-number prefixes, `Bash`'s timeout — all schema-side already.

If a mechanical detail is missing, add it to the tool's `:description` in
`gptel-agent-tools.el`, where it reaches every caller including agents that
do not use `{{TOOLS}}`.  Keep these fragments about the *choice* of tool.

## Adding a tool

Drop in `<ToolName>.md`.  It is picked up automatically for any agent that
declares that tool.  A tool with no fragment is simply omitted, so fragments
are optional; `gptel-agent-tools-tests.el` checks that the agents shipped
here stay coherent with the tools they declare.

`Agent.md` deliberately does not exist: who an agent may delegate to is part
of that agent's identity, so its block stays in the agent's own body.
