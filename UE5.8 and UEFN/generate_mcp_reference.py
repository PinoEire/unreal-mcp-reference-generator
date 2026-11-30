#!/usr/bin/env python3
# Copyright DFT Games Studios. All Rights Reserved.
"""
generate_mcp_reference.py

Generates a compact, offline tool reference for an Unreal Engine MCP server,
sized so that AI coding clients never truncate it.

WHY THIS EXISTS
    The MCP server's describe_toolset returns very large responses (tens or
    hundreds of thousands of characters). AI clients cap the size of a tool
    result before passing it to the model. Over the cap, some reject the result
    and others silently drop its middle -- so the model sees a partial tool
    list with no indication anything is missing, and starts guessing tool
    names. This script converts the whole registry into small markdown files
    that always fit.

WHAT IT DOES
    1. Connects to your running Unreal MCP server.
    2. Enumerates every registered toolset (Python and C++ alike).
    3. Writes one small markdown file per toolset: its full description, then
       tool names, parameters, types, optionality, defaults, and a one-line
       description of each tool.
    4. Writes an INDEX.md so the model can find the right toolset.
    5. Writes ENUMS.md with the valid values for every enum parameter.
    6. Writes a rules file for your AI client telling it to use all of this.

REQUIREMENTS
    Python 3.8+. Standard library only -- nothing to install.
    The Unreal editor must be running with the ModelContextProtocol plugin
    enabled. If nothing is listening, run this in the Unreal console:
        ModelContextProtocol.StartServer

BASIC USE
    python generate_mcp_reference.py --project "C:/Path/To/YourProject"

MORE OPTIONS
    --url URL           MCP endpoint (default http://127.0.0.1:8000/mcp)
    --project DIR       Project root. Reference is written to
                        <project>/mcp_reference and rules files to <project>.
    --out DIR           Write the reference here instead of <project>/mcp_reference
    --budget N          Max characters per generated file (default 5000)
    --clients LIST      Comma-separated: cline,claude,agents,cursor,copilot,
                        windsurf  or  all  or  auto  (default auto: update
                        the rules files that already exist in the project;
                        if there are none, write CLAUDE.md and AGENTS.md)
    --keep-dump         Also save the raw describe_toolset JSON
    --from-dump DIR     Regenerate from a previous --keep-dump directory
                        instead of contacting the server (offline)
    --no-rules          Skip writing client rules files
    --timeout SECONDS   Per-request timeout (default 180)
    --quiet             Less output

OUTPUT
    Generated files are UTF-8 without a BOM, with LF line endings, on every
    platform. Generate-MCPReference.ps1 produces byte-identical output.

EXAMPLES
    # Typical first run
    python generate_mcp_reference.py --project "D:/Unreal/MyGame"

    # Different port, only Cline rules, tighter budget
    python generate_mcp_reference.py --project "D:/Unreal/MyGame" \
        --url http://127.0.0.1:9000/mcp --clients cline --budget 4000

    # Capture the raw schemas too, then rebuild later without the editor open
    python generate_mcp_reference.py --project "D:/Unreal/MyGame" --keep-dump
    python generate_mcp_reference.py --project "D:/Unreal/MyGame" \
        --from-dump "D:/Unreal/MyGame/mcp_reference/_raw"

MIT-style: do what you like with this.
"""

import argparse
import glob
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request

# --------------------------------------------------------------------------
# Client rules file locations. Add your own here if your client differs.
# --------------------------------------------------------------------------
CLIENTS = {
    "cline":    ".clinerules",
    "claude":   "CLAUDE.md",
    "agents":   "AGENTS.md",
    "cursor":   os.path.join(".cursor", "rules", "unreal-mcp.mdc"),
    "copilot":  os.path.join(".github", "copilot-instructions.md"),
    "windsurf": ".windsurfrules",
}

# Clients written by --clients auto when the project has no rules files yet
AUTO_FALLBACK = ["agents", "claude"]

# The generated rules live between these markers. Anything outside them is
# left alone, so rules files can hold your own project notes as well.
MARK_BEGIN = ("<!-- BEGIN unreal-mcp-reference (generated; edits inside "
              "this block are overwritten) -->")
MARK_END = "<!-- END unreal-mcp-reference -->"
BLOCK_RE = re.compile(
    r"<!-- BEGIN unreal-mcp-reference[^\n]*-->.*?"
    r"<!-- END unreal-mcp-reference -->", re.S)

# Older versions wrote the rules without markers, starting at this heading
LEGACY_HEADING = "# Unreal MCP usage rules"

# Cursor only applies an .mdc rule automatically if its front matter says so
CURSOR_FRONT_MATTER = (
    "---\n"
    "description: Unreal MCP tool reference usage rules\n"
    "globs:\n"
    "alwaysApply: true\n"
    "---\n"
)

# Toolset name prefixes collapsed in the index to save space
INDEX_PREFIXES = [
    "editor_toolset.toolsets.",
    "animation_toolset.toolsets.",
]


# ==========================================================================
# MCP transport
# ==========================================================================

class McpError(Exception):
    pass


class McpClient:
    """Minimal MCP client over streamable HTTP. Handles plain JSON and SSE."""

    def __init__(self, url, timeout=180):
        self.url = url
        self.timeout = timeout
        self.session = None
        self._id = 0

    def _post(self, body, extra_headers=None):
        headers = {
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
        }
        if self.session:
            headers["Mcp-Session-Id"] = self.session
        if extra_headers:
            headers.update(extra_headers)

        req = urllib.request.Request(
            self.url, data=body.encode("utf-8"), headers=headers, method="POST"
        )
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                raw = resp.read().decode("utf-8", errors="replace")
                sid = resp.headers.get("Mcp-Session-Id") or resp.headers.get("mcp-session-id")
                return raw, sid
        except urllib.error.HTTPError as e:
            detail = e.read().decode("utf-8", errors="replace")[:400]
            raise McpError("HTTP %s from server. %s" % (e.code, detail))
        except urllib.error.URLError as e:
            raise McpError(
                "Could not reach %s (%s).\n"
                "  Is the Unreal editor running with the ModelContextProtocol "
                "plugin enabled?\n"
                "  If not, run this in the Unreal console: "
                "ModelContextProtocol.StartServer" % (self.url, e.reason)
            )

    @staticmethod
    def _unwrap(raw):
        """Server-Sent Events responses arrive as 'data: {...}' lines."""
        if re.search(r"(?m)^\s*data:\s*", raw):
            parts = [
                re.sub(r"^\s*data:\s*", "", ln)
                for ln in raw.splitlines()
                if re.match(r"^\s*data:\s*", ln)
            ]
            return "".join(parts)
        return raw

    def _rpc(self, method, params=None):
        self._id += 1
        body = json.dumps(
            {"jsonrpc": "2.0", "id": self._id, "method": method,
             "params": params if params is not None else {}}
        )
        raw, _ = self._post(body)
        payload = self._unwrap(raw)
        try:
            obj = json.loads(payload)
        except ValueError:
            raise McpError("Server returned non-JSON:\n%s" % payload[:400])
        if "error" in obj:
            raise McpError("JSON-RPC error: %s" % json.dumps(obj["error"])[:400])
        return obj.get("result", {})

    def connect(self):
        body = json.dumps({
            "jsonrpc": "2.0", "id": 0, "method": "initialize",
            "params": {
                "protocolVersion": "2025-03-26",
                "capabilities": {},
                "clientInfo": {"name": "mcp-reference-generator", "version": "1.0"},
            },
        })
        _, sid = self._post(body)
        if not sid:
            raise McpError(
                "Server did not return an Mcp-Session-Id header. It may not "
                "support streamable HTTP at this URL."
            )
        self.session = sid
        # Politely announce we're initialised. Some servers don't care.
        try:
            self._post(json.dumps(
                {"jsonrpc": "2.0", "method": "notifications/initialized", "params": {}}
            ))
        except McpError:
            pass
        return sid

    def call_meta(self, name, arguments=None):
        res = self._rpc("tools/call",
                        {"name": name, "arguments": arguments or {}})
        content = res.get("content") or []
        if not content:
            raise McpError("Empty content from %s" % name)
        return content[0].get("text", "")


# ==========================================================================
# Formatting helpers
# ==========================================================================

BOILERPLATE = re.compile(r"^(Provides t|T)ools for |^Provides ")


def one_line(text, limit=95):
    if not text:
        return ""
    s = text.strip().split("\n")[0].strip()
    s = re.sub(r"\s+", " ", s)
    s = BOILERPLATE.sub("", s)
    if s:
        s = s[0].upper() + s[1:]
    if len(s) > limit:
        cut = s[:limit]
        if " " in cut:
            cut = cut[: cut.rindex(" ")]
        # Return here: the final rstrip below would also strip the "..."
        return cut.rstrip(" .,") + "..."
    return s.rstrip(" .,")


def full_text(text):
    """A toolset's whole description: it can hold usage rules, so never cut it.

    Keeps its line breaks, strips indentation, and collapses runs of blank
    lines.
    """
    out = []
    for ln in (text or "").replace("\r\n", "\n").split("\n"):
        s = ln.strip()
        if s or (out and out[-1]):
            out.append(s)
    while out and not out[-1]:
        out.pop()
    return "\n".join(out)


def write_text(path, text):
    """UTF-8, no BOM, LF endings on every platform (matches the .ps1)."""
    with open(path, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(text)


def is_ref(schema):
    """True if this object schema is the {refPath: str} wrapper."""
    try:
        return "refPath" in (schema.get("properties") or {})
    except AttributeError:
        return False


def type_name(schema, enums):
    """Compact human type notation, registering any enum encountered."""
    if not isinstance(schema, dict):
        return "any"
    if "enum" in schema:
        key = schema.get("title") or "enum"
        enums.setdefault(key, schema["enum"])
        return key
    t = schema.get("type")
    if t == "object":
        title = (schema.get("title") or "").split(".")[-1]
        if is_ref(schema):
            return "ref<%s>" % (title or "Object")
        return title or "object"
    if t == "array":
        item = schema.get("items") or {}
        if isinstance(item, dict) and item.get("type") == "object" and is_ref(item):
            it = (item.get("title") or "").split(".")[-1] or "Object"
            return "[ref<%s>]" % it
        return "[%s]" % (item.get("type", "any") if isinstance(item, dict) else "any")
    return {"integer": "int", "number": "float", "boolean": "bool"}.get(t, t or "any")


def signature(tool, enums):
    schema = tool.get("inputSchema") or {}
    props = schema.get("properties") or {}
    required = set(schema.get("required") or [])
    parts = []
    for name, prop in props.items():
        s = name if name in required else name + "?"
        s += ": " + type_name(prop, enums)
        if isinstance(prop, dict) and "default" in prop:
            s += " = %s" % json.dumps(prop["default"])
        parts.append(s)
    short = tool.get("name", "?").split(".")[-1]
    return "%s(%s)" % (short, ", ".join(parts))


def index_group(name):
    n = name.lower()
    if n.startswith("editor_toolset"):
        return "Editor, assets and levels"
    if n.startswith("animation_toolset"):
        return "Animation and Sequencer"
    if n.startswith("niagara"):
        return "Niagara FX"
    if n.startswith("gastoolsets"):
        return "Gameplay Ability System"
    if n.startswith("pcgtoolset"):
        return "PCG"
    if n.startswith(("aimodule", "state_tree", "conversation", "worldconditions")):
        return "AI and logic"
    return "Other"


GROUP_ORDER = [
    "Editor, assets and levels",
    "Animation and Sequencer",
    "Niagara FX",
    "Gameplay Ability System",
    "PCG",
    "AI and logic",
    "Other",
]


# ==========================================================================
# Rules text
# ==========================================================================

# Kept word-for-word identical to the here-string in Generate-MCPReference.ps1.
# {refdir} is substituted with str.replace, so braces need no escaping.
RULES_TEMPLATE = """# Unreal MCP usage rules

## Finding tools - do this first

This project contains a generated tool reference at `{refdir}/`.

1. Read `{refdir}/INDEX.md` to find the toolset you need.
2. Read `{refdir}/toolsets/<full toolset name>.md` for its exact tool names
   and signatures. If a toolset is split, the files end `.part1.md`,
   `.part2.md` and so on - read all parts you need.
3. If a parameter's type is a capitalised name such as `EMaterialProperty`,
   it is an enum. Read `{refdir}/ENUMS.md` for its valid values.
4. Call the tool through `call_tool`, passing the FULL toolset name.

**Use the files above rather than `describe_toolset`.** Its responses run to
tens or hundreds of thousands of characters. Depending on your client, an
oversized response may be rejected or silently truncated, so you could miss
tools.

Call `describe_toolset` only when you need an exact schema the reference files
leave out, such as an output schema or a nested input, and only if the toolset's
file gives its `describe_toolset` size as 20k characters or less. If the response
is rejected, go back to the files.

`list_toolsets` is also unnecessary - `INDEX.md` lists every toolset.

## Reading signatures

Signatures look like this:

```
add_expression(material_or_function: ref<Object>, expression_class: ref<Class>, x?: int = 0, y?: int = 0)
```

- `?` marks an optional parameter; `= 0` shows its default.
- `ref<X>` means pass `{"refPath": "/Game/Path/Asset.Asset"}`.
- `[string]` means an array of strings.
- A capitalised type name is an enum - see `{refdir}/ENUMS.md`.
- If you get a parameter wrong, the error response contains the complete input
  schema for that tool. Read it and retry. That is the cheapest way to resolve
  a schema question.

## If you get stuck

- If you cannot find a tool for the task, STOP and tell the user what you were
  looking for. Do not guess tool names.
- Never probe for tool names by calling ones you have not confirmed exist.
- Never search the web, scan the filesystem, enumerate processes, or read
  Unreal log files to work out the API.
- Never call the MCP server through PowerShell, curl, or any HTTP client. Use
  the MCP tools directly.
- Never create helper scripts or request/response files in the project root.

## Working efficiently

- Batch independent operations into parallel tool calls.
- `editor_toolset.toolsets.programmatic.ProgrammaticToolset` can chain many
  tool calls in a single request. Note that the meta-tools (`describe_toolset`,
  `list_toolsets`) are NOT callable from inside its sandbox.
- Verify once at the end of a task, not after every change.

## Known quirks

These have caught people out. They may not all apply to your engine version.

- **Material output pins:** `output_name` for constant expressions is the empty
  string `""`, not `"RGB"`. Passing `"RGB"` fails with
  `Failed to connect to material property <MaterialProperty.MP_BASE_COLOR: 5>`.
- **Constant3Vector** stores its value in property `Constant`, a LinearColor
  with lowercase keys `{"r","g","b","a"}`.
- **Constant** stores its value in property `R` (uppercase).
- **`ObjectTools.set_properties`** takes `values` as a JSON *string*, not an
  object.
- **`AssetTools.save_assets`** takes `asset_paths` as an array of plain strings
  such as `["/Game/Materials/M_Foo"]`, not refPath objects.
- **`connect_to_output`** returns `null` on success. That is not an error.
- Create assets in a sensible folder such as `/Game/Materials`, not `/Game`
  root.
- After editing a material graph, call `recompile` and then
  `AssetTools.save_assets`.
"""


# ==========================================================================
# Generation
# ==========================================================================

def load_from_server(url, timeout=180, quiet=False):
    client = McpClient(url, timeout)
    if not quiet:
        print("Connecting to %s" % url)
    sid = client.connect()
    if not quiet:
        print("  session %s" % sid)

    listing = client.call_meta("list_toolsets")
    names = sorted(set(re.findall(r"(?m)^-\s+([A-Za-z0-9_.]+):", listing)))
    if not names:
        raise McpError(
            "Could not parse any toolset names from list_toolsets. "
            "Raw response began:\n%s" % listing[:400]
        )
    if not quiet:
        print("  found %d candidate toolsets" % len(names))

    out, skipped = [], []
    for name in names:
        try:
            text = client.call_meta("describe_toolset", {"toolset_name": name})
            data = json.loads(text)
            if not data.get("tools"):
                skipped.append(name)
                continue
            out.append((name, text, data))
            if not quiet:
                print("    %-60s %3d tools %8d chars"
                      % (name, len(data["tools"]), len(text)))
        except (McpError, ValueError):
            skipped.append(name)
            if not quiet:
                print("    %-60s skipped" % name)
    return out, skipped


def load_from_dump(dump_dir, quiet=False):
    out, skipped = [], []
    files = sorted(glob.glob(os.path.join(dump_dir, "*.json")))
    if not files:
        raise McpError("No .json files found in %s" % dump_dir)
    for path in files:
        base = os.path.basename(path)[:-5]
        if base.startswith("_"):
            continue
        try:
            with open(path, "r", encoding="utf-8-sig") as fh:
                text = fh.read()
            data = json.loads(text)
        except (IOError, ValueError):
            skipped.append(base)
            continue
        if not data.get("tools"):
            skipped.append(base)
            continue
        out.append((data.get("name", base), text, data))
    if not quiet:
        print("Loaded %d toolsets from %s" % (len(out), dump_dir))
    return out, skipped


def chunk(lines, budget):
    """Split rendered tool lines into groups no larger than budget chars."""
    chunks, cur, size = [], [], 0
    for ln in lines:
        if cur and size + len(ln) + 1 > budget:
            chunks.append(cur)
            cur, size = [], 0
        cur.append(ln)
        size += len(ln) + 1
    if cur:
        chunks.append(cur)
    return chunks


def _index_body(rows, desc_len):
    """Render the grouped toolset listing at a given description length."""
    out = []
    buckets = {}
    for row in rows:
        buckets.setdefault(index_group(row[0]), []).append(row)
    for group_name in GROUP_ORDER:
        group_rows = sorted(buckets.get(group_name, []))
        if not group_rows:
            continue
        prefix = next(
            (p for p in INDEX_PREFIXES
             if all(r[0].startswith(p) for r in group_rows)),
            None,
        )
        if prefix:
            out.append("## %s\n\nPrefix every name below with `%s`\n"
                       % (group_name, prefix))
        else:
            out.append("## %s\n" % group_name)
        for full, desc, n in group_rows:
            shown = full[len(prefix):] if prefix else full
            if desc_len <= 0 or not desc:
                out.append("- `%s` (%d)" % (shown, n))
            else:
                if len(desc) <= desc_len:
                    d = desc
                else:
                    cut = desc[:desc_len]
                    if " " in cut:
                        cut = cut[: cut.rindex(" ")]
                    d = cut.rstrip(" .,") + "..."
                out.append("- `%s` (%d) - %s" % (shown, n, d))
        out.append("")
    return out


def build_index(rows, out_dir, budget, total_tools):
    """Write INDEX.md, shrinking descriptions and splitting if necessary."""
    head = [
        "# Unreal MCP - toolset index",
        "",
        "%d toolsets, %d tools. The number in brackets is the tool count."
        % (len(rows), total_tools),
        "",
        "1. Find the toolset you need below.",
        "2. Read `toolsets/<full name>.md` for exact tool names and signatures.",
        "3. Call it via `call_tool` using the FULL toolset name.",
        "",
        "Use the toolset files rather than `describe_toolset`, which can "
        "exceed client size limits. Call it only for an exact schema, when "
        "the toolset file gives its size as 20k characters or less.",
        "",
    ]

    # Try progressively terser descriptions before resorting to splitting.
    for desc_len in (62, 52, 42, 32, 0):
        text = "\n".join(head + _index_body(rows, desc_len)) + "\n"
        if len(text) <= budget:
            path = os.path.join(out_dir, "INDEX.md")
            write_text(path, text)
            return [path]

    # Still too large: split by group across INDEX.partN.md files.
    body_lines = _index_body(rows, 0)
    groups = chunk(body_lines, max(budget - 400, 800))
    paths = []
    part_names = ["INDEX.part%d.md" % (i + 1) for i in range(len(groups))]
    for i, grp in enumerate(groups):
        p = os.path.join(out_dir, part_names[i])
        write_text(p, "# Unreal MCP - toolset index (part %d of %d)\n\n%s\n"
                   % (i + 1, len(groups), "\n".join(grp)))
        paths.append(p)

    main_path = os.path.join(out_dir, "INDEX.md")
    write_text(main_path, "\n".join(head + [
        "This index is split across %d files. Read them all to see every "
        "toolset:" % len(groups), ""
    ] + ["- `%s`" % n for n in part_names]) + "\n")
    return [main_path] + paths


def clear_generated(out_dir):
    """Delete files from a previous run so none are left behind as stale.

    Returns the set of file names that were removed.
    """
    removed = set()
    patterns = [os.path.join(out_dir, "toolsets", "*.md"),
                os.path.join(out_dir, "INDEX.part*.md")]
    for pattern in patterns:
        for path in glob.glob(pattern):
            os.remove(path)
            removed.add(os.path.relpath(path, out_dir))
    return removed


def generate(toolsets, out_dir, budget, quiet=False):
    tools_dir = os.path.join(out_dir, "toolsets")
    os.makedirs(tools_dir, exist_ok=True)

    enums = {}
    index_rows = []
    written = []

    for full, raw, data in toolsets:
        tools = sorted(data["tools"], key=lambda t: t.get("name", ""))
        lines = []
        for t in tools:
            desc = one_line(t.get("description", ""))
            sig = signature(t, enums)
            lines.append("- `%s`\n  %s" % (sig, desc) if desc else "- `%s`" % sig)

        header = (
            "# %s\n\n%s\n\n"
            "Call via `call_tool` with `toolset_name=\"%s\"`.\n"
            "Params marked `?` are optional. `ref<X>` means "
            "`{\"refPath\": \"...\"}`.\n"
            "Capitalised types such as `EMaterialProperty` are enums - "
            "see `../ENUMS.md`.\n"
            "`describe_toolset` returns about %dk characters for this "
            "toolset.\n\n"
            % (full, full_text(data.get("description", "")), full,
               max(1, (len(raw) + 500) // 1000))
        )

        body_budget = max(budget - len(header) - 200, 800)
        groups = chunk(lines, body_budget)

        part_names = []
        for i, grp in enumerate(groups):
            suffix = "" if len(groups) == 1 else ".part%d" % (i + 1)
            fname = "%s%s.md" % (full, suffix)
            head = header if i == 0 else "# %s (part %d of %d)\n\n" % (
                full, i + 1, len(groups))
            path = os.path.join(tools_dir, fname)
            write_text(path, head + "\n".join(grp) + "\n")
            part_names.append(fname)
            written.append(path)

        # If a toolset was previously unsplit and now splits (or vice versa),
        # leave a pointer at the unsuffixed name so stale reads still work.
        if len(groups) > 1:
            ptr = os.path.join(tools_dir, "%s.md" % full)
            write_text(ptr, "# %s\n\nThis toolset is split across %d files. "
                       "Read these instead:\n\n%s\n"
                       % (full, len(groups),
                          "\n".join("- `%s`" % p for p in part_names)))
            written.append(ptr)

        index_rows.append((full, one_line(data.get("description", ""), 62),
                           len(tools)))

    # ---- INDEX.md (budget-aware) ----
    total_tools = sum(r[2] for r in index_rows)
    index_files = build_index(index_rows, out_dir, budget, total_tools)
    written.extend(index_files)
    index_path = index_files[0]

    # ---- ENUMS.md ----
    el = ["# Enum values", "",
          "A parameter whose type is one of these names accepts only the "
          "listed values.", ""]
    for key in sorted(enums):
        el.append("## %s\n" % key)
        el.append(", ".join("`%s`" % v for v in enums[key]))
        el.append("")
    enums_path = os.path.join(out_dir, "ENUMS.md")
    write_text(enums_path, "\n".join(el) + "\n")
    written.append(enums_path)

    return written, len(enums), total_tools, index_path


def detect_clients(project_dir):
    """Clients whose rules file already exists in the project."""
    found = [k for k, rel in CLIENTS.items()
             if os.path.exists(os.path.join(project_dir, rel))]
    if "cursor" not in found and os.path.isdir(
            os.path.join(project_dir, ".cursor")):
        found.append("cursor")
    return sorted(found)


def _find_legacy(lines):
    """Line span (start, end) of an unmarked rules block from an older run.

    The block runs from LEGACY_HEADING to the next top-level heading outside
    a code fence, or to the end of the file.
    """
    start, fence = None, False
    for i, ln in enumerate(lines):
        if ln.startswith("```"):
            fence = not fence
            continue
        if fence:
            continue
        if start is None:
            if ln.rstrip() == LEGACY_HEADING:
                start = i
        elif ln.startswith("# "):
            return start, i
    return (start, len(lines)) if start is not None else None


def merge_rules(old, block, front_matter=None):
    """Put the generated block into a rules file's text, keeping the rest.

    Returns (new_text, mode) where mode is one of created, updated,
    replaced-legacy or appended.
    """
    if old is None:
        new, mode = block + "\n", "created"
    elif BLOCK_RE.search(old):
        new, mode = BLOCK_RE.sub(lambda m: block, old, count=1), "updated"
    else:
        lines = old.split("\n")
        span = _find_legacy(lines)
        if span:
            s, e = span
            tail = lines[e:]
            new = "\n".join(lines[:s] + block.split("\n")
                            + ([""] + tail if tail else [""]))
            mode = "replaced-legacy"
        else:
            new = old.rstrip("\n") + "\n\n" + block + "\n"
            mode = "appended"
    if front_matter and not new.startswith("---"):
        new = front_matter + "\n" + new
    return new, mode


def _backup_path(path):
    backup = path + ".backup"
    if os.path.exists(backup):
        backup = "%s.backup-%s" % (path, time.strftime("%Y%m%d-%H%M%S"))
    return backup


def write_rules(project_dir, refdir_rel, clients, quiet=False):
    text = RULES_TEMPLATE.replace("{refdir}", refdir_rel.replace("\\", "/"))
    block = "%s\n%s\n%s" % (MARK_BEGIN, text.rstrip("\n"), MARK_END)
    made = []
    for key in clients:
        rel = CLIENTS.get(key)
        if not rel:
            print("  ! unknown client '%s' - skipping" % key)
            continue
        path = os.path.join(project_dir, rel)
        parent = os.path.dirname(path)
        if parent:
            os.makedirs(parent, exist_ok=True)

        old, eol = None, "\n"
        if os.path.exists(path):
            with open(path, "r", encoding="utf-8-sig", newline="") as fh:
                raw = fh.read()
            if "\r\n" in raw:
                eol = "\r\n"
            old = raw.replace("\r\n", "\n")

        new, mode = merge_rules(
            old, block, CURSOR_FRONT_MATTER if key == "cursor" else None)
        if new == old:
            made.append((rel, "unchanged"))
            continue

        # Only the legacy replacement can touch text written by hand, so that
        # is the case worth a backup. Never overwrite an earlier backup.
        if mode == "replaced-legacy":
            backup = _backup_path(path)
            with open(backup, "w", encoding="utf-8", newline=eol) as fh:
                fh.write(old)
            if not quiet:
                print("  %s had unmarked rules from an older run; original "
                      "saved as %s" % (rel, os.path.basename(backup)))

        with open(path, "w", encoding="utf-8", newline=eol) as fh:
            fh.write(new)
        made.append((rel, mode))
    return made


# ==========================================================================
# Main
# ==========================================================================

def main(argv=None):
    ap = argparse.ArgumentParser(
        description="Generate a compact offline tool reference for an Unreal "
                    "MCP server.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    ap.add_argument("--url", default="http://127.0.0.1:8000/mcp")
    ap.add_argument("--project", default=None,
                    help="Project root. Reference goes to "
                         "<project>/mcp_reference, rules to <project>.")
    ap.add_argument("--out", default=None,
                    help="Override the reference output directory.")
    ap.add_argument("--budget", type=int, default=5000,
                    help="Max characters per generated file (default 5000).")
    ap.add_argument("--clients", default="auto",
                    help="Comma-separated client rules to write, 'all', or "
                         "'auto' (default: the rules files already in the "
                         "project, else CLAUDE.md and AGENTS.md). "
                         "Options: " + ",".join(sorted(CLIENTS)))
    ap.add_argument("--keep-dump", action="store_true",
                    help="Also save raw describe_toolset JSON under _raw/.")
    ap.add_argument("--from-dump", default=None,
                    help="Regenerate from a previous dump instead of the "
                         "server.")
    ap.add_argument("--no-rules", action="store_true")
    ap.add_argument("--timeout", type=int, default=180,
                    help="Per-request timeout in seconds (default 180).")
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args(argv)

    quiet = args.quiet

    if not args.project and not args.out:
        ap.error("give --project (recommended) or --out")

    project = os.path.abspath(args.project) if args.project else None
    out_dir = os.path.abspath(args.out) if args.out else os.path.join(
        project, "mcp_reference")
    os.makedirs(out_dir, exist_ok=True)

    # ---- gather ----
    try:
        if args.from_dump:
            toolsets, skipped = load_from_dump(args.from_dump, quiet)
        else:
            toolsets, skipped = load_from_server(args.url, args.timeout, quiet)
    except McpError as e:
        print("\nERROR: %s" % e, file=sys.stderr)
        return 2

    if not toolsets:
        print("\nERROR: no toolsets with tools were found.", file=sys.stderr)
        return 2

    # ---- optional raw dump ----
    if args.keep_dump and not args.from_dump:
        raw_dir = os.path.join(out_dir, "_raw")
        os.makedirs(raw_dir, exist_ok=True)
        for full, raw, _ in toolsets:
            write_text(os.path.join(raw_dir, "%s.json" % full), raw)
        if not quiet:
            print("Raw schemas saved to %s" % raw_dir)

    # ---- generate ----
    removed = clear_generated(out_dir)
    written, n_enums, total_tools, index_path = generate(
        toolsets, out_dir, args.budget, quiet)
    stale = removed - {os.path.relpath(p, out_dir) for p in written}

    # ---- rules ----
    made = []
    if not args.no_rules:
        if not project:
            if not quiet:
                print("\nSkipping rules files (no --project given).")
        else:
            choice = args.clients.strip().lower()
            if choice == "all":
                names = sorted(CLIENTS)
            elif choice == "auto":
                names = detect_clients(project)
                if not names:
                    names = AUTO_FALLBACK
                    if not quiet:
                        print("\nNo rules files found in the project; "
                              "writing %s. Use --clients to choose others."
                              % ", ".join(CLIENTS[n] for n in names))
            else:
                names = [c.strip() for c in choice.split(",") if c.strip()]
            try:
                refdir_rel = os.path.relpath(out_dir, project)
            except ValueError:
                # Different drive on Windows: there is no relative path
                refdir_rel = out_dir
            if not quiet and (os.path.isabs(refdir_rel)
                              or refdir_rel.startswith("..")):
                print("  note: the reference is outside the project; rules "
                      "will point to %s" % refdir_rel.replace("\\", "/"))
            made = write_rules(project, refdir_rel, names, quiet)

    # ---- report ----
    sizes = [(os.path.getsize(p), p) for p in written]
    over = [(s, p) for s, p in sizes if s > args.budget]

    print("\n=== Done ===")
    print("  toolsets      : %d" % len(toolsets))
    print("  tools         : %d" % total_tools)
    print("  enum types    : %d" % n_enums)
    print("  files written : %d" % len(written))
    print("  largest file  : %d chars (budget %d)"
          % (max(s for s, _ in sizes), args.budget))
    if skipped:
        print("  skipped       : %d entries with no tools" % len(skipped))
    if stale:
        print("  stale removed : %d file(s) from a previous run"
              % len(stale))
        for name in sorted(stale):
            print("    %s" % name)
    if over:
        print("\n  WARNING: %d file(s) exceed the budget:" % len(over))
        for s, p in over:
            print("    %7d  %s" % (s, os.path.basename(p)))
        print("  Re-run with a smaller --budget. A toolset's full description "
              "is never cut, so its")
        print("  file stays over if the description alone exceeds the budget.")
    print("\n  Reference: %s" % out_dir)
    if made:
        print("  Rules files:")
        for rel, mode in made:
            print("    %-40s %s" % (rel, mode))
    print("\nNext: start a NEW chat/task in your AI client so the rules load,")
    print("then ask it to do something in Unreal. It should read INDEX.md")
    print("first, and call describe_toolset only for an exact schema.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
