# Unreal MCP Reference Generator

> **UE 5.8 and UEFN before 44.0 only.** This is the generator for projects still on UE 5.8 and for UEFN projects before UEFN 44.0, whose MCP server still has `describe_toolset`. For UE 5.9 projects, and for UEFN 44.0 and later (its server has the 5.9 meta-tools, so these scripts fail on it), use `Generate-MCPReference.ps1` in the parent folder (see its `README.md`), which writes UEFN rules for 44.0. Run the commands below from this `UE5.8 and UEFN` folder or by full path; from the parent folder, `.\Generate-MCPReference.ps1` runs the 5.9 script. For how UEFN's server before 44.0 differed from UE 5.8 and 5.9, see [Where UEFN fits](https://claude.ai/artifact/P2AJTy3mwWhyiDM9ftnWBD#h-uefn).

Makes the Unreal MCP server's tools discoverable by AI coding assistants that
would otherwise only see part of them.

**Run one script. Get a small set of Markdown files your assistant can actually
read, plus a rules file that tells it to.**

---

## The problem in one paragraph

The Unreal MCP server exposes its tools through `describe_toolset`. Those
responses are big: on a stock UE 5.8 install, the material toolset returns
about 26,000 characters and the Niagara system toolset about 278,000. AI clients
cap the size of a tool result before handing it to the model. Some reject an
oversized result openly (Claude Code does, and saves the full text to a file).
Others drop the middle of the response and **nothing tells the model it
happened**. It sees the first few and last few tools, assumes that is the whole
list, and starts guessing names for the ones it cannot see.

Measured on one real task ("create a blue material with roughness 0 and
metallic 100%"):

| | Tool calls | Time | Failed calls |
|---|---|---|---|
| Before | 154 | 16 min | 49 |
| After | 20 | 2 min | 0 |

In the "before" run the model eventually recovered the API by grepping
`Dispatching toolset tool:` lines out of the Unreal log from a previous
session. It worked, but it is not a plan.

---

## What this does

1. Connects to your running Unreal MCP server.
2. Enumerates every registered toolset (C++ and Python alike, since it reads
   the live registry).
3. Writes one small Markdown file per toolset: its full description (which can
   hold usage rules), then tool names, parameters, types, which are optional,
   defaults, and a one-line description of each tool.
4. Writes `INDEX.md`, grouped by area (editor, Verse and Scene Graph,
   Fortnite devices, UI, Sequencer and so on), so the assistant can find the
   right toolset.
5. Writes `ENUMS.md` with valid values for every enum parameter, and
   `STRUCTS.md` with the fields of every struct parameter (a JSON object such
   as a search filter).
6. Writes a rules file for your AI client telling it to read those files first,
   and to call `describe_toolset` only for an exact schema, when the toolset's
   file gives its `describe_toolset` size as 20k characters or less. A UEFN
   project before 44.0 gets rules written for UEFN (see
   [UEFN projects](#uefn-projects)).

Every generated file is kept under a size budget you control, so nothing gets
truncated. The exceptions are items that are never cut: a toolset's own
description, a single tool line, or a single struct. A file holding one that is
longer than the budget stays over, and the script warns you.

---

## Requirements

- Unreal Engine with the **ModelContextProtocol** plugin enabled, or UEFN
  before 44.0
- The editor **running**, with the server started
- Either **Python 3.8+** (any OS) or **Windows PowerShell 5.1+** (pick one;
  no packages to install)

On UEFN, start the server from the editor's MCP settings if it is not
running.

On Unreal Engine, if nothing is listening on the port, run this in the
Unreal console:

```
ModelContextProtocol.StartServer
```

Check it is up:

```powershell
Get-NetTCPConnection -LocalPort 8000 -State Listen
```

---

## Quick start

### Python (any platform)

```bash
python generate_mcp_reference.py --project "C:/Path/To/YourProject"
```

### PowerShell (Windows, no Python needed)

```powershell
.\Generate-MCPReference.ps1 -Project "C:\Path\To\YourProject"
```

Then **start a brand new chat or task** in your AI assistant. Rules files load
at the start of a session, so an existing conversation will not pick them up.

---

## Options

| Python | PowerShell | Meaning |
|---|---|---|
| `--project DIR` | `-Project DIR` | Project root. Reference goes to `<project>/mcp_reference`, rules to `<project>`. |
| `--url URL` | `-Url URL` | MCP endpoint. Default `http://127.0.0.1:8000/mcp` |
| `--out DIR` | `-Out DIR` | Put the reference somewhere else |
| `--budget N` | `-Budget N` | Max characters per file. Default 5000 |
| `--clients LIST` | `-Clients LIST` | Which rules files to write, `all`, or `auto`. Default `auto` |
| `--keep-dump` | `-KeepDump` | Also save the raw schemas under `_raw/` |
| `--from-dump DIR` | `-FromDump DIR` | Rebuild from a saved dump, editor closed |
| `--no-rules` | `-NoRules` | Skip rules files |
| `--mode MODE` | `-Mode MODE` | Which rules to write: `uefn`, `unreal`, or `auto` (UEFN when the project root holds a `.uefnproject` file). Default `auto` |
| `--python-approved` | `-PythonApproved` | UEFN only: tell agents they may use `execute_python` without asking first |
| `--timeout N` | `-TimeoutSec N` | Per-request timeout in seconds. Default 180 |
| `--quiet` | `-Quiet` | Less output |

The two scripts are interchangeable: given the same registry they write
byte-identical files (UTF-8 without a BOM, LF line endings, the same ordering)
on Python and on Windows PowerShell 5.1 or PowerShell 7.

### Supported clients

| Name | File written |
|---|---|
| `cline` | `.clinerules` |
| `claude` | `CLAUDE.md` |
| `agents` | `AGENTS.md` |
| `cursor` | `.cursor/rules/unreal-mcp.mdc` |
| `copilot` | `.github/copilot-instructions.md` |
| `windsurf` | `.windsurfrules` |

With the default `auto`, the script updates whichever of these files already
exist in the project (and Cursor's if a `.cursor` folder exists). If there are
none, it writes `CLAUDE.md` and `AGENTS.md`. Name clients explicitly, or pass
`all`, to write others.

### Your own content in rules files is kept

The generated rules sit between two markers:

```
<!-- BEGIN unreal-mcp-reference (generated; edits inside this block are overwritten) -->
...
<!-- END unreal-mcp-reference -->
```

On each run only the text between the markers is replaced. Put your own
project notes, and any extra quirks you discover, outside them. If a file has
no markers, the block is appended to the end.

Files written by older versions of the script have the rules without markers.
The script recognises them by the `# Unreal MCP usage rules` heading and
replaces that section (up to the next top-level `#` heading) with the marked
block. As that section may contain your own edits, the original file is saved
first to `<name>.backup`, or `<name>.backup-<timestamp>` if a backup already
exists. Backups are never overwritten.

The Cursor rule gets `alwaysApply: true` front matter so Cursor loads it
automatically.

Using something else? Write the rules for any client and copy the text into
whatever your tool reads. The content is client-agnostic.

---

## UEFN projects

These rules are for UEFN before 44.0; from 44.0 use the parent folder's script.
When the project root holds a `.uefnproject` file, the script writes rules for
UEFN instead of the UE 5.8 ones (`--mode` / `-Mode` overrides the choice). The
UEFN rules:

- give the project's real content root. A UEFN project's assets live under
  its content plugin, `/<plugin name>/` (the name is usually a GUID), not
  `/Game`, and the script reads that name from the `.uplugin` file in the
  project root. If there is not exactly one, the rules show the placeholder
  `/<project plugin name>/`: leave just the project's own `.uplugin` file in
  the root and run the script again, or note the real root in your own text
  outside the generated block, which the next run would overwrite.
- warn that Fortnite content under `/Game` may be used only if it is exposed
  to creators, and say to run `ValidateAssets` after pointing anything at it.
- use UEFN's tool names in the examples and known quirks, such as
  `EditorToolset.ObjectToolset` `SetProperties` and
  `EditorToolset.AssetToolset` `SaveAsset`.
- recommend `execute_tool_script` for chaining calls in a sandbox, and say how
  agents may use the unsandboxed `execute_python`: only after asking the user,
  or freely with `--python-approved` / `-PythonApproved`. Either way they are
  told to validate what it changed, as nothing checks it against publishing
  rules. Turn approval on only for a project, or a team, that has agreed to it.

Both kinds of rules tell the agent to call `ListSkills` first when the server
has an agent skills toolset, and to read and follow any skill that fits the
task.

---

## Choosing a budget

`--budget` is the character ceiling for each generated file. The default of
5000 is deliberately conservative and works with every client tested.

If your assistant still seems to be missing tools, lower it. The script simply
splits large toolsets, the index and `STRUCTS.md` into more parts. On a UEFN
43.11 registry (63 toolsets, 858 tools):

| Budget | Files produced |
|---|---|
| 5000 | 88 |
| 3000 | 142 |
| 1500 | 253 |

The script warns you if any file ends up over budget.

---

## Examples

```bash
# Non-default port
python generate_mcp_reference.py --project "D:/Unreal/MyGame" \
    --url http://127.0.0.1:9000/mcp

# Only Cline, tighter budget
python generate_mcp_reference.py --project "D:/Unreal/MyGame" \
    --clients cline --budget 4000

# Keep raw schemas, then rebuild later with the editor shut
python generate_mcp_reference.py --project "D:/Unreal/MyGame" --keep-dump
python generate_mcp_reference.py --project "D:/Unreal/MyGame" \
    --from-dump "D:/Unreal/MyGame/mcp_reference/_raw"
```

---

## Checking it worked

Start a new session and ask for something simple, for example:

> Create a new material named M_Test with base color red.

Watch for:

- **Good:** it reads `mcp_reference/INDEX.md`, then the material toolset file,
  then makes its calls
- **Bad:** it starts with `describe_toolset` or `list_toolsets`, or starts
  guessing tool names

If it goes wrong, check that the rules file is at the project root, that the
`mcp_reference` folder sits beside it and is not nested inside itself, and that
you started a genuinely new session.

---

## Keeping it current

This is a snapshot of your registry. It goes stale when the plugin or engine
changes. Re-run the script after any engine or plugin upgrade; it takes a
minute or two.

Each run deletes the previous `toolsets/*.md`, `INDEX.part*.md` and
`STRUCTS.part*.md` files before writing, so a toolset that was removed or now
splits into fewer parts leaves nothing stale behind. The summary lists any
files that were removed and not recreated. Do not keep your own files in
`toolsets/`.

---

## A note on what is left out

The generated files carry everything needed to *choose and call* a tool: names,
parameters, types, optionality, defaults, enum values and the fields of struct
parameters.

They deliberately omit the full JSON Schema envelope and all output schemas.
That material is the bulk of what makes `describe_toolset` unusable: 43% of
its payload is input schemas and 18% output schemas, mostly the same `refPath`
object definition repeated over and over (29 times in the material toolset
alone).

If a call is malformed, the server's error response returns the complete input
schema for that tool. So a single wrong call recovers full detail on demand,
which is far cheaper than paying tens of thousands of characters on every task.
For an output schema, the rules allow `describe_toolset` when the toolset's file
gives its size as 20k characters or less. Each toolset file states that size.

---

## Tests

From this folder:

```bash
python -m unittest discover -s tests
```

The tests use a small made-up registry in `tests/fixtures/dump`. They include
parity checks that run both scripts on it and require byte-identical output,
under each of Windows PowerShell 5.1 and PowerShell 7 that is installed; they
are skipped when neither is.

---

## This is a workaround

Worth being clear: the underlying issue is that the server has no compact
discovery path. The durable fix would be server-side: a
`list_tools(toolset_name)` returning names and signatures only, and a
`describe_tool(toolset_name, tool_name)` for a single schema. The material
toolset would then need about 1,000 characters instead of 26,000, and none of
this would be necessary.

Until that exists, this closes the gap.
