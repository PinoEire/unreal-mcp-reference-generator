# Unreal MCP reference generator (UE 5.9)

`Generate-MCPReference.ps1` turns the live Unreal MCP tool registry into a small offline reference that AI coding agents read instead of querying the server for every tool: one Markdown file per toolset, one for the server's top-level tools, an index, an enum list and the agent rules. It also writes a short pointer to those rules into the project's client rules files (`CLAUDE.md` and similar; called "rules files" below).

This generator targets the UE 5.9 MCP server (tested on the 5.9 Preview). The 5.8 generator, with its PowerShell and Python scripts and its own README, is kept in the `UE5.8 and UEFN` subfolder for projects still on 5.8 and for UEFN projects. The `Measuring Tool` subfolder holds the script behind the figures in [Is it worth it on 5.9?](#is-it-worth-it-on-59).

## Origin

This tool began as a rough script that the Epic Games Education team shared with Unreal Authorized Instructors in one of its monthly calls, for them to pass on to their students. Pino De Francesco, an Unreal Authorized Instructor, expanded it into the generator in this repository and published it for anyone to use. Claude Code is in charge of keeping the generator, and the [comparison of the 5.8, 5.9 and UEFN registries](https://claude.ai/artifact/P2AJTy3mwWhyiDM9ftnWBD) that goes with it, up to date as the Unreal Engine and UEFN MCP servers change. This generator is independent: it is not an Epic Games product and is not endorsed or supported by Epic Games.

## What changed in the 5.9 server

The 5.8 generator fails on 5.9. Even run from a dump, it would write 5.8 rules into the rules files, so do not use it on a 5.9 project. On 5.9:

- **`describe_toolset` is gone.** The server answers it with `Unknown tool`. Its replacements are `describe_toolsets` (takes a list of names; schemas only with `include_schemas=true`) and `describe_tools` (exact schemas for named tools).
- **`ProgrammaticToolset` is gone**, so calls can no longer be chained with `execute_tool_script`. The only way to chain calls is the unsandboxed `execute_python`.
- **Most tool names changed.** Most toolsets are now C++ with PascalCase names, and `call_tool` takes the toolset name and the short tool name separately.
- **Plugins can add top-level tools.** Next to the four meta-tools (`list_toolsets`, `describe_toolsets`, `describe_tools`, `call_tool`), a plugin can register tools that belong to no toolset; the Unreal Canvas plugins registered 66 of them as of 2026-11-21. `list_toolsets` does not show them, so the generator reads them from the MCP `tools/list` call. They are called by name, without a toolset name.

## Running it

### Requirements

- The UE 5.9 editor running with the project open, and its MCP server listening (default `http://127.0.0.1:8000/mcp`).
- Windows PowerShell 5.1 or PowerShell 7. There is no Python port of the 5.9 generator.

To check the server: `Get-NetTCPConnection -LocalPort 8000 -State Listen`. If nothing is listening, run `ModelContextProtocol.StartServer` in the Unreal console.

### Quick start

From the project root:

```powershell
& "<path to the generator>\Generate-MCPReference.ps1" -Project . -KeepDump
```

Add `mcp_reference/_raw/` to the project's `.gitignore` if it is not there yet: the dump is about 3 MB of JSON, only needed on the machine that made it.

The run takes about a minute. Then start a **new** agent session: rules files load when a session starts, so an open conversation does not see the update. If the pointer did not change, the script says no restart is needed.

`-KeepDump` saves the raw server responses, so the reference can be rebuilt later with the editor closed (see Rebuilding without the editor) and compared against other engine versions.

### Checking it worked

Start a new session and ask for something small, such as "create a material named M_Test with a red base colour".

- **Good:** the agent reads `mcp_reference/RULES.md`, then the index, then the material toolset file, makes one `describe_tools` call if needed, then calls the tools.
- **Bad:** it calls `describe_toolsets` or `list_toolsets`, or guesses tool names. Check that the pointer block is in your client's rules file (such as `CLAUDE.md`), that `mcp_reference` sits at the project root, and that the session is new.

### Keeping it current

The reference is a snapshot of the registry. Re-run the script after every engine update; on a Preview build the registry can change between releases. Then check the index for an "Other" group: every current toolset has a group, so anything there is new, and its name prefix belongs in `$IndexGroups`.

Run it once the editor has fully loaded, including any plugin panels. A plugin's toolset can register with no tools until its own UI has loaded: the `UnrealCanvasBridge` toolset stays empty until the Unreal Canvas panel attaches, which can take a few minutes after the editor opens. A toolset listed with no tools is left out of the reference, and the script ends with a warning naming it; wait, then run it again. It also warns when `tools/list` fails, since the top-level tools are then missing.

## What it writes

| Path | Contents |
|---|---|
| `mcp_reference/INDEX.md` | Every toolset, grouped by area, with its tool count. One-line descriptions are shortened, then dropped, to fit the budget. When even that does not fit (it does not on the current 5.9 registry), `INDEX.md` lists its parts and `INDEX.part<N>.md` hold the toolset names and counts without descriptions. |
| `mcp_reference/toolsets/<toolset>.md` | The toolset's full description, how to call it, any Known quirks for its tools, and every tool's signature and one-line description. A toolset too big for one file is split into `.part<N>.md` files, and `<toolset>.md` then lists the parts. |
| `mcp_reference/toolsets/_top-level.md` | The server's top-level tools (from `tools/list`, without the four meta-tools), written like a toolset file, with a header explaining how to call tools that have no toolset. Split into parts like any toolset. Only written when the server has such tools; the index lists it under "Top-level tools (no toolset)". |
| `mcp_reference/ENUMS.md` | Valid values for every enum parameter. When they do not fit the budget (they do not on the current 5.9 registry), `ENUMS.md` lists which `ENUMS.part<N>.md` holds each enum, and the parts are kept about the same size, so an agent reads the list plus one part. |
| `mcp_reference/RULES.md` | The full agent rules, read once per session before Unreal work. |
| `mcp_reference/_raw/<toolset>.json` | Raw `describe_toolsets` responses with schemas, plus `_top-level.json` for the top-level tools (only with `-KeepDump`). |
| Pointer block in each rules file | About 600 characters telling the agent to read `RULES.md` first, plus the rules that matter even if it does not. |

Each run deletes the previous `toolsets/*.md`, `INDEX.part*.md` and `ENUMS.part*.md` files first, so nothing stale is left behind. Do not keep your own files in `toolsets/`.

With `-KeepDump`, a run also deletes the `_raw` files of toolsets the server no longer lists, so a rebuild from the dump cannot bring them back, and reports them as stale dumps. Any other `.json` file in `_raw` is deleted too, so do not keep your own files there. It keeps, and reports as kept, the earlier dump of a toolset that is listed but could not be read this run (it had no tools, or `describe_toolsets` failed for it; no tools is often temporary, see Keeping it current), and of the top-level tools when `tools/list` fails.

## Options

| Option | Meaning |
|---|---|
| `-Project DIR` | Project root. The reference goes to `<project>/mcp_reference`, and the pointer into the project's rules files. |
| `-Url URL` | MCP endpoint. Default `http://127.0.0.1:8000/mcp`. |
| `-Out DIR` | Write the reference somewhere else. Without `-Project`, no pointer is written. |
| `-Budget N` | Maximum characters per generated file; see Budget below. Default 5000. |
| `-Clients LIST` | Which rules files get the pointer: any of `Cline`, `Claude`, `Agents`, `Cursor`, `Copilot`, `Windsurf` (comma-separated, such as `Claude,Agents`), or `All`, or `Auto` (the default). |
| `-KeepDump` | Also save the raw responses under `_raw/`, and remove the dumps of toolsets the server no longer lists (see What it writes). Ignored with `-FromDump`. |
| `-FromDump DIR` | Rebuild from a saved `_raw` folder, with no editor needed. |
| `-NoRules` | Do not touch rules files. `RULES.md` is still written. |
| `-PythonApproved` | The project has approved chaining multi-step work in the unsandboxed `execute_python` without asking each time. The pointer and `RULES.md` then tell the agent to chain in `execute_python`; without the switch they tell it to ask the user first. |
| `-TimeoutSec N` | Per-request timeout in seconds. Default 180. |
| `-Quiet` | Less output. |

With `-Clients Auto`, the script updates whichever supported rules files already exist in the project (`.clinerules`, `CLAUDE.md`, `AGENTS.md`, `.cursor/rules/unreal-mcp.mdc`, `.github/copilot-instructions.md`, `.windsurfrules`). It also creates `.cursor/rules/unreal-mcp.mdc` if a `.cursor` folder exists, even if the file itself does not exist yet. If there are none, it writes `CLAUDE.md` and `AGENTS.md`.

`RULES.md` uses paths relative to the project root, so the agent can follow them from there. When there is no such path (no `-Project`, or an `-Out` on another drive), it uses absolute paths.

### Rebuilding without the editor

```powershell
& "<path to the generator>\Generate-MCPReference.ps1" -Project . -FromDump .\mcp_reference\_raw
```

Pass `-PythonApproved` again if the project uses it: a rebuild without it writes the "ask first" wording back. Each dump file must keep its name (`<toolset name>.json`, and `_top-level.json` for the top-level tools), because the toolset is looked up by that name. Dumps saved by the 5.8 generator still load.

## The pointer block and your own text

The pointer sits between two markers:

```text
<!-- BEGIN unreal-mcp-reference (generated; edits inside this block are overwritten) -->
...
<!-- END unreal-mcp-reference -->
```

- **Markers present:** only the text between them is replaced; everything else in the file is kept.
- **No markers:** the block is appended to the end of the file.
- **An unmarked `# Unreal MCP usage rules` section** from an old run of the 5.8 generator: that section (up to the next top-level `#` heading) is replaced. The original file is saved first as `<name>.backup`, or `<name>.backup-<timestamp>` if that exists; backups are never overwritten.
- **Cursor:** an `.mdc` file without front matter gets `alwaysApply: true` front matter so Cursor loads it automatically. A file that already starts with front matter keeps its own, so check that it says `alwaysApply: true`.

## Maintaining the script

### How agents use the output

This is a summary; `$RulesTemplate` in the script is authoritative. The pointer is loaded in every session. When Unreal work starts, the agent reads `RULES.md`, which tells it to:

1. Find the toolset in the index.
2. Read the toolset's file for exact tool names and signatures.
3. Look up any capitalised parameter type outside `ref<...>` in `ENUMS.md`, which gives its values or names the part file that holds them. If it is not listed, it is a struct.
4. Make **one** `describe_tools` call covering every tool that has a struct or untyped parameter (`object`, `[object]`, `any`), a description ending in `...`, or a `string` parameter whose format is not stated.
5. Call each tool with `call_tool`, passing the full toolset name and the short tool name.
6. Call a top-level tool (from `toolsets/_top-level.md`) by its name, directly or through `call_tool` with no toolset name. This step is only written when the server has top-level tools.

The rules also forbid `describe_toolsets` and `list_toolsets`, and require the user's approval before `execute_python` unless the reference was generated with `-PythonApproved`. Quirks that belong to one toolset are written into that toolset's file under **Known quirks** (for a split toolset, into its unsuffixed file, which lists the parts), so an agent reads them only when it uses that toolset; each part of a split toolset names that file. `RULES.md` keeps only the general ones. The signature notation is explained under **Reading signatures** in `RULES.md`.

### Changing the rules

Agent instructions are written in seven main places in the script:

- `$PointerTemplate` is the block written into rules files. It is loaded in every session, so keep it short and put only rules there that must hold even when `RULES.md` is not read.
- `$RulesTemplate` becomes `mcp_reference/RULES.md`. Put general rules here, and quirks that apply across toolsets under **Known quirks**.
- `$ToolsetQuirks` maps a full toolset name to quirks written into that toolset's file. Put a quirk here when it is about one toolset's tools; mark one recorded on 5.8 but not re-confirmed on 5.9 with "(5.8)". A key that matches no toolset is reported at the end of the run, so a renamed toolset is noticed. Quirks for top-level tools go under the key `_top-level`.
- `$PythonText` holds the two wordings about `execute_python` (with and without `-PythonApproved`) that replace `{python-pointer}` and `{python-rules}` in the templates above.
- `$TopLevelRules` is step 6 of `RULES.md`, about top-level tools; it replaces `{top-level-rules}` only when the server has such tools. `$TopLevelDescription` is the description shown for them in the index and their file.
- The index header, in `Write-Index`.
- The toolset-file header, built in the main generation loop (`$header`, and `$ptrHead` for a split toolset's pointer file), with its own wording for the top-level tools' files.

A few short lines also live elsewhere: the `ENUMS.md` header and the "split across N files" text in split index, enum and toolset files.

Keep all of these consistent, then re-run the script. Never edit `RULES.md`, the generated files or the text inside the markers by hand: the next run overwrites them.

Record Unreal MCP behaviour confirmed on 5.9 in `$ToolsetQuirks` (or in `$RulesTemplate` when it applies across toolsets) and re-run the script in each 5.9 project that uses it. Do not copy it into general notes about the stable engine: 5.9 is still a Preview engine, and its behaviour may not hold in the stable release. Caveats that apply to one project only go in that project's rules file (such as `CLAUDE.md`), outside the generated block.

### Budget

`-Budget` caps the size of each generated file; large toolsets, the index and the enum list are split into more parts. Four kinds of file can still exceed it:

- `RULES.md` is a fixed template read once per session, so it is not checked. To make it smaller, shorten `$RulesTemplate`.
- An enum too long to share a part gets a part of its own; it is never cut, so if that part, with its short header, still exceeds the budget it stays over and the script warns.
- A toolset whose own description fills most of the budget, or that has a single very long tool line, is never cut, so its file can stay over and the script warns.
- A toolset that fits one file without its `$ToolsetQuirks` stays one file even if its quirks take it over, because one slightly larger file is cheaper for the agent than a pointer plus parts. The script lists these files separately instead of warning (on the registry as of 2026-11-16, only `EditorToolset.MaterialToolset`, at about 5,100 characters). A split toolset's unsuffixed file, which lists the parts and holds the quirks, is never split either.

Budgets below about 1,000 are not useful: parts are never packed smaller than 800 characters, so some can end up slightly over.

### Differences from the 5.8 generator

- Uses `describe_toolsets` with `include_schemas=true` (see What changed in the 5.9 server), and reports each skipped entry, live or from a dump, with a short reason.
- `-FromDump` reads 5.9 dumps and still accepts 5.8 ones.
- Writes the full rules to `RULES.md` and only a pointer into rules files. The 5.8 generator puts its whole rules block, about 3,700 characters, into every session.
- Rules rewritten for the 5.9 meta-tools (see How agents use the output).
- Tool descriptions join the server's hard-wrapped lines, and any cut is marked `...`, so agents know when to fetch the full schema.
- Arrays keep their element type (`[ENiagaraScriptUsage]`, `[FrameNumber]`, `[int]`), and enums used inside arrays are added to `ENUMS.md`.
- Lists the server's top-level tools, which the 5.8 generator ignores, in `toolsets/_top-level.md`.
- Warns about toolsets listed with no tools, and with `-KeepDump` removes the dumps of toolsets that are gone.
- The index groups the 5.9 toolsets into twelve areas instead of the 5.8 generator's six (plus a thirteenth for the top-level tools), adding areas such as UI, audio, testing and capture, and project and plugins. A part of a split index that starts inside a group repeats that group's heading, marked "(continued)". The groups and their name prefixes are in `$IndexGroups` near the top of the script (see Keeping it current).
- The output no longer matches the 5.8 generator's, from either its PowerShell or its Python script, byte for byte.

### Known limitations

- Tool descriptions are one line and structs are not expanded, so agents still need `describe_tools` for those; the rules say when.
- All top-level tools share one file, whichever plugin registered them: `tools/list` does not say which plugin a tool comes from.
- Toolset names are parsed from `list_toolsets` lines of the form `- Name: description`. A toolset description with such a list item inside it (Dataflow's and Deformer Graph's do: `- Graph: ...`, `- Node: ...`, `- Pin: ...`) adds a false candidate, which `describe_toolsets` rejects and the run reports as skipped. It does no harm.
- The rules still send the agent to the enum list for tools it will describe anyway, whose schemas already carry the enum values. Skipping that lookup would save about 4,600 characters on the example task below.

## Is it worth it on 5.9?

On 5.8 the reference fixed a correctness problem: one `describe_toolset` response could reach about 278,000 characters, and clients that cut large results left agents guessing. On 5.9 that problem has mostly gone for agents: without schemas, a `describe_toolsets` response averages about 5,200 characters per toolset. (Only the generator fetches the much larger schemas.) The reference now saves tokens rather than preventing errors.

The figures below count the characters an agent reads for a "create a material and set its properties" task on the 5.9 server. The task uses six tools in three toolsets: `CreateMaterial`, `AddExpression`, `ConnectToOutput` and `Recompile` in `EditorToolset.MaterialToolset`; `SetProperties` in `EditorToolset.ObjectToolset`; `SaveAsset` in `EditorToolset.AssetToolset`. The reference route's rules send all but `AddExpression` to one `describe_tools` call.

| Route | First task in a session | A later task of the same size |
|---|---|---|
| Live discovery only | 57,024 | 21,995 |
| This reference | 31,978 | 16,806 |

That is about 44% less reading on the first task and 24% less on later ones. Later tasks read a little more than before the quirks moved into the toolset files, because the material and asset toolset files now carry their quirks; in exchange, `RULES.md` dropped from 8,397 to 4,370 characters. On top of that, the reference's pointer is loaded in every session, Unreal work or not: 602 characters, or 666 with `-PythonApproved`. The first-task saving (25,046 characters) covers that cost about 42 times over, so the reference pays off if at least one session in about 42 does Unreal work (38 with `-PythonApproved`).

All figures were measured on 2026-11-16: the reference files from the generated output, and the server responses (`list_toolsets` 35,029, `describe_toolsets` for the three toolsets 14,239, `describe_tools` 7,756 for six tools or 6,330 for five) from the live editor. The [comparison of the 5.8, 5.9 and UEFN registries](https://claude.ai/artifact/P2AJTy3mwWhyiDM9ftnWBD#h-ref) gives a fuller breakdown of these figures.

To re-measure the server side after a Preview update, run this with the editor open and its MCP server running (add `-Url` for a non-default endpoint):

```powershell
& "<path to the generator>\Measuring Tool\Measure-McpRoutes.ps1"
```

It connects the same way as the generator, sends the calls an agent would make, and prints the size of each of the four responses above, labelled by call (the two `describe_tools` lines also name their route). It only reads, so it changes nothing in the editor or the project. The reference side is the character count of the files the agent reads in the generated `mcp_reference/`: `RULES.md`, the index, `ENUMS.md` and the part file it points to, and the three toolset files.

## Licence

Released under the MIT License: see [LICENSE](LICENSE).
