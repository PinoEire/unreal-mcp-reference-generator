# Copyright 2026 DFT Games Studios. All Rights Reserved.

<#
.SYNOPSIS
    Generates a compact, offline tool reference for an Unreal Engine MCP
    server, sized so AI coding clients never truncate it.

.DESCRIPTION
    The MCP server's describe_toolset returns very large responses - tens or
    hundreds of thousands of characters. AI clients cap the size of a tool
    result before passing it to the model. Over the cap, some reject the result
    and others silently drop its middle. The model then sees a partial tool
    list with no indication anything is missing, and starts guessing tool
    names.

    This script converts the whole registry into small markdown files that
    always fit (one per toolset, an index, and lists of the enum and struct
    types that parameters use), plus a rules file telling your AI client to use
    them. A UEFN project gets rules written for UEFN before 44.0 (from 44.0,
    use the 5.9 generator in the parent folder).

    It is a port of generate_mcp_reference.py and produces byte-identical
    output: UTF-8 without a BOM, LF line endings, the same ordering.

    Requires Windows PowerShell 5.1 or PowerShell 7+. No modules to install.
    The Unreal editor must be running with the ModelContextProtocol plugin
    enabled. If nothing is listening, run this in the Unreal console:
        ModelContextProtocol.StartServer

.PARAMETER Project
    Your Unreal project root. The reference is written to
    <Project>\mcp_reference and client rules files to <Project>.

.PARAMETER Url
    MCP endpoint. Default http://127.0.0.1:8000/mcp

.PARAMETER Out
    Override the reference output directory.

.PARAMETER Budget
    Maximum characters per generated file. Default 5000.

.PARAMETER Clients
    Which client rules files to write. Default Auto: update the rules files
    that already exist in the project, or write CLAUDE.md and AGENTS.md if
    there are none. Any of: Cline, Claude, Agents, Cursor, Copilot, Windsurf,
    or All, or Auto.

    The generated rules sit between BEGIN/END unreal-mcp-reference markers.
    Text outside the markers is never touched.

.PARAMETER KeepDump
    Also save the raw describe_toolset JSON under _raw\.

.PARAMETER FromDump
    Regenerate from a previous -KeepDump directory instead of contacting the
    server. Works with the editor closed.

.PARAMETER NoRules
    Skip writing client rules files.

.PARAMETER Mode
    Which rules to write: Auto, UEFN or Unreal. Default Auto: UEFN when the
    project root holds a .uefnproject file. UEFN rules give the project's
    content root, read from the one .uplugin file in the project root.

.PARAMETER PythonApproved
    UEFN only: tell agents they may use the unsandboxed execute_python
    without asking first. Use it only where the project or team has agreed.

.PARAMETER TimeoutSec
    Per-request timeout in seconds. Default 180.

.PARAMETER Quiet
    Less output.

.EXAMPLE
    .\Generate-MCPReference.ps1 -Project "D:\Unreal\MyGame"

.EXAMPLE
    .\Generate-MCPReference.ps1 -Project "D:\Unreal\MyGame" -Clients Cline -Budget 4000

.EXAMPLE
    .\Generate-MCPReference.ps1 -Project "D:\Unreal\MyGame" -Url http://127.0.0.1:9000/mcp -KeepDump
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)][string]$Project,
    [string]$Url = 'http://127.0.0.1:8000/mcp',
    [string]$Out,
    [int]$Budget = 5000,
    [string[]]$Clients = @('Auto'),
    [switch]$KeepDump,
    [string]$FromDump,
    [switch]$NoRules,
    [ValidateSet('Auto', 'Unreal', 'UEFN')][string]$Mode = 'Auto',
    [switch]$PythonApproved,
    [int]$TimeoutSec = 180,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'

if (-not $Project -and -not $Out) {
    throw "Give -Project (recommended) or -Out."
}

# --------------------------------------------------------------------------
# Client rules file locations. Add your own here if your client differs.
# --------------------------------------------------------------------------
$ClientFiles = @{
    'cline'    = '.clinerules'
    'claude'   = 'CLAUDE.md'
    'agents'   = 'AGENTS.md'
    'cursor'   = '.cursor\rules\unreal-mcp.mdc'
    'copilot'  = '.github\copilot-instructions.md'
    'windsurf' = '.windsurfrules'
}

# Clients written by -Clients Auto when the project has no rules files yet
$AutoFallback = @('agents', 'claude')

# The generated rules live between these markers. Anything outside them is
# left alone, so rules files can hold your own project notes as well.
$MarkBegin = '<!-- BEGIN unreal-mcp-reference (generated; edits inside this block are overwritten) -->'
$MarkEnd   = '<!-- END unreal-mcp-reference -->'
$BlockPattern = '(?s)<!-- BEGIN unreal-mcp-reference[^\n]*-->.*?<!-- END unreal-mcp-reference -->'

# Older versions wrote the rules without markers, starting at this heading
$LegacyHeading = '# Unreal MCP usage rules'

# Cursor only applies an .mdc rule automatically if its front matter says so
$CursorFrontMatter = "---`ndescription: Unreal MCP tool reference usage rules`nglobs:`nalwaysApply: true`n---`n"

# Toolset name prefixes collapsed in the index to save space
$IndexPrefixes = @('editor_toolset.toolsets.', 'animation_toolset.toolsets.')
# Index groups in display order, each with the lower-case toolset name
# prefixes it collects. Covers UE 5.8 and UEFN names; anything else is Other.
# Kept identical to INDEX_GROUPS in generate_mcp_reference.py. The leading
# comma keeps each (name, prefixes) pair as one element of the outer array.
$IndexGroups = @(
    ,@('Editor, assets and levels', @(
        'editor_toolset', 'editortoolset', 'consoletoolset', 'geometry_toolset',
        'materialcosttools', 'physicstoolsets', 'scenecapturetoolset',
        'gameplaytagstoolset', 'emporiumtoolset', 'semanticsearchtoolset',
        'valkyrieeditor'))
    ,@('Verse and Scene Graph', @(
        'versetoolset', 'versefieldstoolset', 'valkyrietoolset'))
    ,@('Fortnite devices, sessions and quests', @(
        'valkyriefortnitetoolset', 'fortgameplaytoolset', 'questeditorassistant'))
    ,@('UI and widgets', @(
        'umgtoolset', 'mvvmtoolset', 'widgetanimationtoolset',
        'widgetstaticanalysistoolset', 'commonuitoolset'))
    ,@('Animation and Sequencer', @('animation_toolset'))
    ,@('Niagara FX', @('niagara'))
    ,@('Gameplay Ability System', @('gastoolsets'))
    ,@('PCG', @('pcgtoolset'))
    ,@('AI and logic', @('aimodule', 'state_tree', 'conversation', 'worldconditions'))
    ,@('Profiling', @('insightstoolset', 'spatialprofilertoolset', 'perftoolset'))
)
$GroupOrder = @($IndexGroups | ForEach-Object { $_[0] }) + @('Other')

$Utf8NoBom = New-Object System.Text.UTF8Encoding $false
$Invariant = [Globalization.CultureInfo]::InvariantCulture

function Write-Info {
    param([string]$Message)
    if (-not $Quiet) { Write-Host $Message }
}

# UTF-8, no BOM, text written exactly as given (callers use LF endings).
# Set-Content would add a BOM in 5.1 and a trailing CRLF in every version.
function Write-TextFile {
    param([string]$Path, [string]$Text)
    [IO.File]::WriteAllText($Path, $Text, $Utf8NoBom)
}

# Sort like Python's sorted(): ordinal and case-sensitive. Sort-Object is
# culture-aware and ignores case, which orders '.', '_' and capitals
# differently.
function Sort-Ordinal {
    param([object[]]$Items, [scriptblock]$Key = { $_ })
    if ($null -eq $Items) { return ,@() }
    $arr = [object[]]@($Items)
    if ($arr.Count -lt 2) { return ,$arr }
    # Array.Sort(keys, items) does not work here: PowerShell passes the items
    # array as a copy, so only the keys get sorted. Sort "key<NUL>index"
    # strings instead; NUL sorts first, so key order is unaffected.
    $keys = @($arr | ForEach-Object $Key)
    $tagged = New-Object 'string[]' $arr.Count
    for ($i = 0; $i -lt $arr.Count; $i++) { $tagged[$i] = [string]$keys[$i] + [char]0 + $i }
    [Array]::Sort($tagged, [StringComparer]::Ordinal)
    $sorted = New-Object 'object[]' $arr.Count
    for ($i = 0; $i -lt $arr.Count; $i++) {
        $sorted[$i] = $arr[[int]$tagged[$i].Substring($tagged[$i].LastIndexOf([char]0) + 1)]
    }
    return ,$sorted
}

# ==========================================================================
# MCP transport
# ==========================================================================

$script:Session = $null

function Read-Payload {
    param([string]$Content)
    if ($Content -match '(?m)^\s*data:\s*') {
        $lines = $Content -split "`r?`n" |
                 Where-Object { $_ -match '^\s*data:\s*' } |
                 ForEach-Object { $_ -replace '^\s*data:\s*', '' }
        return ($lines -join '')
    }
    return $Content
}

function Invoke-Mcp {
    param([string]$Body, [switch]$ReturnHeaders)
    $headers = @{ Accept = 'application/json, text/event-stream' }
    if ($script:Session) { $headers['Mcp-Session-Id'] = $script:Session }
    try {
        $r = Invoke-WebRequest -Uri $Url -Method Post -Body $Body `
                -ContentType 'application/json' -Headers $headers `
                -UseBasicParsing -TimeoutSec $TimeoutSec
    } catch {
        throw ("Could not reach {0}`n  {1}`n" -f $Url, $_.Exception.Message) +
              "  Is the Unreal editor running with the ModelContextProtocol plugin enabled?`n" +
              "  If not, run this in the Unreal console: ModelContextProtocol.StartServer"
    }
    if ($ReturnHeaders) { return $r }
    # Decode as UTF-8 ourselves: without a charset in the response, 5.1
    # decodes .Content as ISO-8859-1 and mangles non-ASCII text.
    $text = [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray())
    return (Read-Payload $text)
}

function Connect-Mcp {
    $init = '{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"mcp-reference-generator","version":"1.0"}}}'
    $r = Invoke-Mcp -Body $init -ReturnHeaders
    $sid = $r.Headers['Mcp-Session-Id']
    if (-not $sid) { $sid = $r.Headers['mcp-session-id'] }
    if (-not $sid) {
        throw "Server did not return an Mcp-Session-Id header. It may not support streamable HTTP at this URL."
    }
    if ($sid -is [array]) { $sid = $sid[0] }
    $script:Session = $sid
    # Politely announce we're initialised. Some servers don't care.
    try {
        Invoke-Mcp -Body '{"jsonrpc":"2.0","method":"notifications/initialized","params":{}}' | Out-Null
    } catch { }
    return $sid
}

function Invoke-MetaTool {
    param([string]$Name, [hashtable]$Arguments = @{})
    $argJson = if ($Arguments.Count -eq 0) { '{}' } else { $Arguments | ConvertTo-Json -Compress -Depth 10 }
    $body = '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"' +
            $Name + '","arguments":' + $argJson + '}}'
    $raw = Invoke-Mcp -Body $body
    $obj = $raw | ConvertFrom-Json
    if ($obj.PSObject.Properties.Name -contains 'error' -and $obj.error) {
        throw ("JSON-RPC error from {0}: {1}" -f $Name, ($obj.error | ConvertTo-Json -Compress))
    }
    if (-not $obj.result -or -not $obj.result.content) { throw "Empty content from $Name" }
    return $obj.result.content[0].text
}

# ==========================================================================
# Formatting helpers
# ==========================================================================

function Get-OneLine {
    param([string]$Text, [int]$Limit = 95)
    if (-not $Text) { return '' }
    # Server descriptions are hard-wrapped, so join the first paragraph's lines
    # before cutting; anything dropped (the end of a long first paragraph, or
    # any later paragraph) is marked '...' so agents know to fetch the full schema.
    $paras = @(($Text.Trim() -replace "`r`n", "`n") -split "`n\s*`n")
    $s = ($paras[0] -replace '\s+', ' ').Trim()
    $more = $paras.Count -gt 1
    # -creplace: case-sensitive, like Python's re.sub
    $s = $s -creplace '^(Provides t|T)ools for |^Provides ', ''
    if ($s.Length -gt 0) { $s = $s.Substring(0, 1).ToUpperInvariant() + $s.Substring(1) }
    if ($s.Length -gt $Limit) {
        $s = $s.Substring(0, $Limit)
        if ($s.Contains(' ')) { $s = $s.Substring(0, $s.LastIndexOf(' ')) }
        $more = $true
    }
    # Add the '...' after TrimEnd, which would otherwise strip it
    if ($more) { return $s.TrimEnd(' ', '.', ',') + '...' }
    return $s.TrimEnd(' ', '.', ',')
}

# A toolset's whole description: it can hold usage rules, so never cut it.
# Keeps its line breaks, strips indentation, and collapses runs of blank lines.
function Get-FullText {
    param([string]$Text)
    if (-not $Text) { return '' }
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($ln in (($Text -replace "`r`n", "`n") -split "`n")) {
        $s = $ln.Trim()
        if ($s -or ($out.Count -gt 0 -and $out[$out.Count - 1])) { $out.Add($s) }
    }
    while ($out.Count -gt 0 -and -not $out[$out.Count - 1]) { $out.RemoveAt($out.Count - 1) }
    return ($out -join "`n")
}

# Serialise a value parsed by ConvertFrom-Json the way Python's json.dumps()
# does: ', ' and ': ' separators, non-ASCII escaped as \uXXXX, floats always
# with a decimal point.
function ConvertTo-PyJson {
    param($Value)
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [string]) {
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append('"')
        foreach ($ch in $Value.ToCharArray()) {
            $c = [int]$ch
            if     ($c -eq 0x22) { [void]$sb.Append('\"') }
            elseif ($c -eq 0x5C) { [void]$sb.Append('\\') }
            elseif ($c -eq 0x0A) { [void]$sb.Append('\n') }
            elseif ($c -eq 0x0D) { [void]$sb.Append('\r') }
            elseif ($c -eq 0x09) { [void]$sb.Append('\t') }
            elseif ($c -eq 0x08) { [void]$sb.Append('\b') }
            elseif ($c -eq 0x0C) { [void]$sb.Append('\f') }
            elseif ($c -lt 0x20 -or $c -gt 0x7E) { [void]$sb.Append(('\u{0:x4}' -f $c)) }
            else { [void]$sb.Append($ch) }
        }
        [void]$sb.Append('"')
        return $sb.ToString()
    }
    # 5.1 parses '1.0' as [decimal], 7+ as [double]; Python keeps it a float.
    if ($Value -is [double] -or $Value -is [single] -or $Value -is [decimal]) {
        $s = ([double]$Value).ToString('R', $Invariant)
        if ($s -match '^(-?[\d.]+)E([+-])(\d+)$') {
            return '{0}e{1}{2}' -f $Matches[1], $Matches[2], $Matches[3].PadLeft(2, '0')
        }
        if ($s -notmatch '[.]') { $s += '.0' }
        return $s
    }
    if ($Value -is [ValueType]) { return ([IFormattable]$Value).ToString($null, $Invariant) }
    if ($Value -is [Collections.IDictionary]) {
        $parts = foreach ($k in $Value.Keys) { (ConvertTo-PyJson ([string]$k)) + ': ' + (ConvertTo-PyJson $Value[$k]) }
        return '{' + (@($parts) -join ', ') + '}'
    }
    if ($Value -is [Collections.IEnumerable]) {
        $parts = foreach ($v in $Value) { ConvertTo-PyJson $v }
        return '[' + (@($parts) -join ', ') + ']'
    }
    $parts = foreach ($p in $Value.PSObject.Properties) { (ConvertTo-PyJson $p.Name) + ': ' + (ConvertTo-PyJson $p.Value) }
    return '{' + (@($parts) -join ', ') + '}'
}

# True if this object schema is the {refPath: str} wrapper.
function Test-IsRef {
    param($Schema)
    if (-not $Schema -or -not $Schema.properties) { return $false }
    return ($Schema.properties.PSObject.Properties.Name -contains 'refPath')
}

# A struct table: case-sensitive keys, like a Python dict.
function New-StructTable {
    return (New-Object System.Collections.Hashtable ([StringComparer]::Ordinal))
}

# Record a struct's schema under its short title, first one seen wins. Like
# the Python, only a schema whose properties are an object counts.
function Register-Struct {
    param($Schema, [string]$Title, $Structs)
    if ($null -eq $Structs) { return }
    if (-not ($Schema.properties -is [System.Management.Automation.PSCustomObject])) { return }
    if (-not $Structs.ContainsKey($Title)) { $Structs[$Title] = $Schema }
}

# Compact human type notation, registering any enum or struct encountered.
function Get-TypeName {
    param($Schema, [hashtable]$Enums, $Structs = $null)
    if (-not $Schema) { return 'any' }
    if ($Schema.PSObject.Properties.Name -contains 'enum') {
        $key = if ($Schema.title) { $Schema.title } else { 'enum' }
        if (-not $Enums.ContainsKey($key)) { $Enums[$key] = @($Schema.enum) }
        return $key
    }
    $t = $Schema.type
    if ($t -eq 'object') {
        $title = ''
        if ($Schema.title) { $title = ($Schema.title -split '\.')[-1] }
        if (Test-IsRef $Schema) { if (-not $title) { $title = 'Object' }; return "ref<$title>" }
        if ($title) { Register-Struct $Schema $title $Structs; return $title }
        return 'object'
    }
    if ($t -eq 'array') {
        $item = $Schema.items
        if ($item -and $item.type -eq 'object') {
            $it = if ($item.title) { ($item.title -split '\.')[-1] } else { '' }
            if (Test-IsRef $item) { if (-not $it) { $it = 'Object' }; return "[ref<$it>]" }
            if ($it) { Register-Struct $item $it $Structs; return "[$it]" }
        }
        $it2 = if ($item -and $item.type) { $item.type } else { 'any' }
        return "[$it2]"
    }
    switch ($t) {
        'integer' { return 'int' }
        'number'  { return 'float' }
        'boolean' { return 'bool' }
        default   { if ($t) { return $t } else { return 'any' } }
    }
}

# One parameter or struct field as name?: type = default.
function Get-ParamText {
    param([string]$Name, $Prop, [string[]]$Required, [hashtable]$Enums, $Structs)
    $s = if ($Required -ccontains $Name) { $Name } else { $Name + '?' }
    $s += ': ' + (Get-TypeName $Prop $Enums $Structs)
    if ($Prop -and $Prop.PSObject.Properties.Name -contains 'default') {
        $s += ' = ' + (ConvertTo-PyJson $Prop.default)
    }
    return $s
}

function Get-Signature {
    param($Tool, [hashtable]$Enums, $Structs = $null)
    $schema = $Tool.inputSchema
    $parts = @()
    if ($schema -and $schema.properties) {
        $required = @()
        if ($schema.required) { $required = @($schema.required) }
        foreach ($p in $schema.properties.PSObject.Properties) {
            $parts += Get-ParamText $p.Name $p.Value $required $Enums $Structs
        }
    }
    $short = ($Tool.name -split '\.')[-1]
    return "$short($($parts -join ', '))"
}

# A struct's section of STRUCTS.md, ending in a newline.
function Get-StructBlock {
    param([string]$Name, $Schema, [hashtable]$Enums, $Structs)
    $required = @()
    if ($Schema.required) { $required = @($Schema.required) }
    $lines = @()
    if ($Schema.properties) {
        foreach ($p in $Schema.properties.PSObject.Properties) {
            $line = '- `' + (Get-ParamText $p.Name $p.Value $required $Enums $Structs) + '`'
            $desc = if ($p.Value) { Get-OneLine $p.Value.description } else { '' }
            if ($desc) { $lines += "$line`n  $desc" } else { $lines += $line }
        }
    }
    $body = if ($lines.Count -gt 0) { $lines -join "`n" } else { 'No fields are listed.' }
    return "## $Name`n`n$body`n"
}

# Every struct's section, sorted by name ignoring case. Rendering a struct can
# register the structs and enums its fields use, so keep going until no new
# struct turns up.
function Get-StructBlocks {
    param($Structs, [hashtable]$Enums)
    $blocks = New-StructTable
    while ($blocks.Count -lt $Structs.Count) {
        $todo = Sort-Ordinal @($Structs.Keys | Where-Object { -not $blocks.ContainsKey($_) })
        foreach ($n in $todo) { $blocks[$n] = Get-StructBlock $n $Structs[$n] $Enums $Structs }
    }
    # Names that differ only in case fall back to case-sensitive order, like
    # the Python's (lower, name) key. [char]1 sorts before any name character.
    $names = Sort-Ordinal @($blocks.Keys) { $_.ToLowerInvariant() + [char]1 + $_ }
    $out = @()
    foreach ($k in $names) { $out += $blocks[$k] }
    return ,$out
}

function Get-IndexGroup {
    param([string]$Name)
    $n = $Name.ToLowerInvariant()
    foreach ($g in $IndexGroups) {
        foreach ($p in $g[1]) {
            if ($n.StartsWith($p, [StringComparison]::Ordinal)) { return $g[0] }
        }
    }
    return 'Other'
}

# Split rendered lines or blocks into groups no larger than $Max chars.
function Split-IntoChunks {
    param([string[]]$Lines, [int]$Max)
    $chunks = @(); $cur = @(); $size = 0
    foreach ($ln in $Lines) {
        if ($cur.Count -gt 0 -and ($size + $ln.Length + 1) -gt $Max) {
            $chunks += ,@($cur); $cur = @(); $size = 0
        }
        $cur += $ln; $size += $ln.Length + 1
    }
    if ($cur.Count -gt 0) { $chunks += ,@($cur) }
    # Comma prefix stops PowerShell unwrapping a single-element outer array.
    return ,$chunks
}

# Relative path from $From to $To like Python's os.path.relpath, or $To
# itself when there is none (a different drive).
function Get-RelativePath {
    param([string]$From, [string]$To)
    $f = @([IO.Path]::GetFullPath($From).TrimEnd('\', '/') -split '[\\/]')
    $t = @([IO.Path]::GetFullPath($To).TrimEnd('\', '/') -split '[\\/]')
    # -ne / -eq ignore case, as Windows paths (and relpath there) do
    if ($f[0] -ne $t[0]) { return $To }
    $i = 0
    while ($i -lt $f.Count -and $i -lt $t.Count -and $f[$i] -eq $t[$i]) { $i++ }
    $parts = @(@('..') * ($f.Count - $i)) + @($t | Select-Object -Skip $i)
    if ($parts.Count -eq 0) { return '.' }
    return ($parts -join '\')
}

# ==========================================================================
# Rules text
# ==========================================================================

# Each template is kept word-for-word identical to its counterpart in
# generate_mcp_reference.py. Single-quoted here-strings need no escaping;
# {refdir}, {content} and {python} are substituted in Get-RulesText.
$RulesTemplate = @'
# Unreal MCP usage rules

## Finding tools - do this first

This project contains a generated tool reference at `{refdir}/`.

1. Read `{refdir}/INDEX.md` to find the toolset you need.
2. Read `{refdir}/toolsets/<full toolset name>.md` for its exact tool names
   and signatures. If a toolset is split, the files end `.part1.md`,
   `.part2.md` and so on - read all parts you need.
3. A capitalised parameter type outside `ref<...>` is an enum if
   `{refdir}/ENUMS.md` lists it. Otherwise it is a struct: a JSON object whose
   fields are listed in `{refdir}/STRUCTS.md`.
4. Call the tool through `call_tool`, passing the FULL toolset name.

**Use the files above rather than `describe_toolset`.** Its responses run to
tens or hundreds of thousands of characters. Depending on your client, an
oversized response may be rejected or silently truncated, so you could miss
tools.

Call `describe_toolset` only when you need an exact schema the reference files
leave out, such as an output schema, and only if the toolset's file gives its
`describe_toolset` size as 20k characters or less. If the response is
rejected, go back to the files.

`list_toolsets` is also unnecessary - `INDEX.md` lists every toolset.

If `INDEX.md` lists `ToolsetRegistry.AgentSkillToolset`, call its `ListSkills`
when you start work in the editor. For any skill that fits the task, read it
with `GetSkills` and follow it.

## Reading signatures

Signatures look like this:

```
add_expression(material_or_function: ref<Object>, expression_class: ref<Class>, x?: int = 0, y?: int = 0)
```

- `?` marks an optional parameter; `= 0` shows its default.
- `ref<X>` means pass `{"refPath": "/Game/Path/Asset.Asset"}`.
- `[X]` means an array of X; for example `[string]` is an array of strings.
- A capitalised type outside `ref<...>` is an enum or a struct: see step 3
  above.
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
'@

$UefnRulesTemplate = @'
# Unreal MCP usage rules

This is a UEFN project, so these rules are written for UEFN's MCP server
before UEFN 44.0.

## Finding tools - do this first

This project contains a generated tool reference at `{refdir}/`.

1. Read `{refdir}/INDEX.md` to find the toolset you need.
2. Read `{refdir}/toolsets/<full toolset name>.md` for its exact tool names
   and signatures. If a toolset is split, the files end `.part1.md`,
   `.part2.md` and so on - read all parts you need.
3. A capitalised parameter type outside `ref<...>` is an enum if
   `{refdir}/ENUMS.md` lists it. Otherwise it is a struct: a JSON object whose
   fields are listed in `{refdir}/STRUCTS.md`.
4. Call the tool through `call_tool`, passing the FULL toolset name.

**Use the files above rather than `describe_toolset`.** Its responses run to
tens or hundreds of thousands of characters. Depending on your client, an
oversized response may be rejected or silently truncated, so you could miss
tools.

Call `describe_toolset` only when you need an exact schema the reference files
leave out, such as an output schema, and only if the toolset's file gives its
`describe_toolset` size as 20k characters or less. If the response is
rejected, go back to the files.

`list_toolsets` is also unnecessary - `INDEX.md` lists every toolset.

If `INDEX.md` lists `ToolsetRegistry.AgentSkillToolset`, call its `ListSkills`
when you start work in the editor. For any skill that fits the task, read it
with `GetSkills` and follow it.

## Reading signatures

Signatures look like this:

```
AddExpression(materialOrFunction: ref<Object>, expressionClass: ref<Object>, x?: int = 0, y?: int = 0)
```

- `?` marks an optional parameter; `= 0` shows its default.
- `ref<X>` means pass `{"refPath": "{content}Path/Asset.Asset"}`.
- `[X]` means an array of X; for example `[string]` is an array of strings.
- A capitalised type outside `ref<...>` is an enum or a struct: see step 3
  above.
- If you get a parameter wrong, the error response contains the complete input
  schema for that tool. Read it and retry. That is the cheapest way to resolve
  a schema question.

## Asset paths

- The project's own assets are under `{content}`, not `/Game`. Create and
  import assets there, in a sensible subfolder rather than at the root, and
  build `refPath` values from it.
- Never create or import assets under `/Game`: an import there reports
  success, but the asset lands in Fortnite's own content and is never saved
  to the project.
- Some Fortnite assets are under `/Game`, but only content Fortnite exposes
  to creators may be used, or validation fails, which blocks publishing.
  After pointing an asset at `/Game` content, run `EditorToolset.AssetToolset`
  `ValidateAssets` on it. A placed actor or device is a package of its own,
  which `ValidateAssets` on the level does not check: validate each actor's
  package with `EditorValidatorSubsystem` `validate_assets_with_settings` in
  `execute_python`, as a launch does.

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
- `editor_toolset.toolsets.programmatic.ProgrammaticToolset` `execute_tool_script`
  chains many tool calls in one sandboxed request. Use it for multi-step work,
  and to return only the fields you need from a result too large for one
  reply. The meta-tools (`describe_toolset`, `list_toolsets`) are NOT callable
  from inside its sandbox.
{python}
- Verify once at the end of a task, not after every change.

## Known quirks

These were seen on UEFN. They may not all apply to your UEFN version.

- **`EditorToolset.ObjectToolset` `SetProperties`** takes `values` as a JSON
  *string*, not an object.
- **`EditorToolset.AssetToolset` `SaveAsset`** takes one asset path: call it
  once per asset.
- **`EditorToolset.AssetToolset` `FindAssets`:** `filter.assetType` takes a
  class object path such as `/Script/Engine.AnimSequence`, not a bare class
  name.
- **`ValkyrieFortniteToolset.DeviceToolset` `SetClassicDeviceOption`** takes
  the option's value (such as `On`), which can differ from the label shown in
  the editor. Look the value up with `GetClassicDeviceOptionValues` first.
- **`VerseToolset.VerseToolset` `BuildAll`** returns its diagnostics directly,
  with file, line and severity. If no entry has Error severity, the build
  succeeded; an empty result can also mean nothing needed compiling.
'@

# The {python} line of the UEFN rules, without and with -PythonApproved
$PythonAskText = @'
- `editor_toolset.toolsets.python_scripting.PythonScriptingTools` `execute_python`
  runs unsandboxed Python with full editor access, and nothing checks what it
  changes against publishing rules. Ask the user before using it, and
  validate what it changed (see Asset paths).
'@

$PythonApprovedText = @'
- `editor_toolset.toolsets.python_scripting.PythonScriptingTools` `execute_python`
  runs unsandboxed Python with full editor access, and nothing checks what it
  changes against publishing rules. It is approved for this project: use it
  when a task needs something the tools cannot do, then validate what it
  changed (see Asset paths).
'@

# Shown in the UEFN rules when the project's plugin file cannot be found
$ContentPlaceholder = '/<project plugin name>/'

# 'uefn' if the project root holds a .uefnproject file, else 'unreal'.
function Get-ProjectMode {
    param([string]$ProjectDir)
    if (@(Get-ChildItem -LiteralPath $ProjectDir -Filter '*.uefnproject' -File).Count -gt 0) { return 'uefn' }
    return 'unreal'
}

# A UEFN project's content root, '/<plugin name>/', or $null. The project's
# content is a plugin, usually named after a GUID, mounted at its name, so
# the root comes from the one .uplugin file in the project root.
function Get-UefnContentRoot {
    param([string]$ProjectDir)
    $plugins = @(Get-ChildItem -LiteralPath $ProjectDir -Filter '*.uplugin' -File)
    if ($plugins.Count -ne 1) { return $null }
    return '/' + $plugins[0].Name.Substring(0, $plugins[0].Name.Length - '.uplugin'.Length) + '/'
}

# The rules for this project type, with every placeholder filled in.
function Get-RulesText {
    param([string]$Mode, [string]$RefDir, [string]$ContentRoot, [bool]$Approved)
    if ($Mode -eq 'uefn') {
        $py = if ($Approved) { $PythonApprovedText } else { $PythonAskText }
        $text = $UefnRulesTemplate.Replace("`r`n", "`n").Replace('{python}', $py.Replace("`r`n", "`n"))
        $root = if ($ContentRoot) { $ContentRoot } else { $ContentPlaceholder }
        $text = $text.Replace('{content}', $root)
    } else {
        $text = $RulesTemplate.Replace("`r`n", "`n")
    }
    return $text.Replace('{refdir}', ($RefDir -replace '\\', '/'))
}

# ==========================================================================
# Rules files
# ==========================================================================

# Clients whose rules file already exists in the project.
function Get-DetectedClients {
    param([string]$ProjectDir)
    $found = @()
    foreach ($k in $ClientFiles.Keys) {
        if (Test-Path -LiteralPath (Join-Path $ProjectDir $ClientFiles[$k])) { $found += $k }
    }
    if ($found -notcontains 'cursor' -and (Test-Path -LiteralPath (Join-Path $ProjectDir '.cursor') -PathType Container)) {
        $found += 'cursor'
    }
    return (Sort-Ordinal $found)
}

# Line span (start, end) of an unmarked rules block from an older run: from
# the legacy heading to the next top-level heading outside a code fence, or
# to the end of the file. Returns $null if there is none.
function Find-LegacyBlock {
    param([string[]]$Lines)
    $start = -1; $fence = $false
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $ln = $Lines[$i]
        if ($ln.StartsWith('```')) { $fence = -not $fence; continue }
        if ($fence) { continue }
        if ($start -lt 0) {
            if ($ln.TrimEnd() -ceq $LegacyHeading) { $start = $i }
        } elseif ($ln.StartsWith('# ')) {
            return ,@($start, $i)
        }
    }
    if ($start -ge 0) { return ,@($start, $Lines.Count) }
    return $null
}

# Put the generated block into a rules file's text, keeping the rest.
# Returns @{ Text; Mode } where Mode is created, updated, replaced-legacy or
# appended. $Old is $null for a file that does not exist yet (left untyped on
# purpose: a [string] parameter would turn $null into '').
function Merge-Rules {
    param($Old, [string]$Block, [string]$FrontMatter)
    if ($null -eq $Old) {
        $new = $Block + "`n"; $mode = 'created'
    } elseif ([regex]::IsMatch($Old, $BlockPattern)) {
        $new = ([regex]$BlockPattern).Replace($Old, $Block.Replace('$', '$$'), 1)
        $mode = 'updated'
    } else {
        $lines = $Old -split "`n"
        $span = Find-LegacyBlock $lines
        if ($span) {
            $s = $span[0]; $e = $span[1]
            $parts = @()
            if ($s -gt 0) { $parts += $lines[0..($s - 1)] }
            $parts += ($Block -split "`n")
            if ($e -lt $lines.Count) { $parts += ''; $parts += $lines[$e..($lines.Count - 1)] }
            else { $parts += '' }
            $new = $parts -join "`n"; $mode = 'replaced-legacy'
        } else {
            $new = $Old.TrimEnd("`n") + "`n`n" + $Block + "`n"; $mode = 'appended'
        }
    }
    if ($FrontMatter -and -not $new.StartsWith('---')) { $new = $FrontMatter + "`n" + $new }
    return @{ Text = $new; Mode = $mode }
}

function Get-BackupPath {
    param([string]$Path)
    $backup = "$Path.backup"
    if (Test-Path -LiteralPath $backup) { $backup = "$Path.backup-$(Get-Date -Format 'yyyyMMdd-HHmmss')" }
    return $backup
}

# Returns a list of @($relPath, $mode) pairs.
function Write-Rules {
    param([string]$ProjectDir, [string]$Text, [string[]]$Keys)
    $block = "$MarkBegin`n$($Text.TrimEnd("`n"))`n$MarkEnd"
    $made = @()
    foreach ($k in $Keys) {
        if (-not $ClientFiles.ContainsKey($k)) {
            Write-Host "  ! unknown client '$k' - skipping"
            continue
        }
        $rel = $ClientFiles[$k]
        $path = Join-Path $ProjectDir $rel
        $parent = Split-Path $path -Parent
        if ($parent) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }

        $old = $null; $eol = "`n"
        if (Test-Path -LiteralPath $path) {
            # ReadAllText detects and strips a BOM; Get-Content in 5.1 would
            # misread BOM-less UTF-8 as ANSI.
            $raw = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
            if ($raw.Contains("`r`n")) { $eol = "`r`n" }
            $old = $raw.Replace("`r`n", "`n")
        }

        $fm = if ($k -eq 'cursor') { $CursorFrontMatter } else { '' }
        $merged = Merge-Rules $old $block $fm
        if ($merged.Text -ceq $old) { $made += ,@($rel, 'unchanged'); continue }

        # Only the legacy replacement can touch text written by hand, so that
        # is the case worth a backup. Never overwrite an earlier backup.
        if ($merged.Mode -eq 'replaced-legacy') {
            $backup = Get-BackupPath $path
            Write-TextFile $backup $old.Replace("`n", $eol)
            Write-Info "  $rel had unmarked rules from an older run; original saved as $(Split-Path $backup -Leaf)"
        }

        # No BOM: a BOM ahead of Cursor's '---' front matter would hide it.
        Write-TextFile $path $merged.Text.Replace("`n", $eol)
        $made += ,@($rel, $merged.Mode)
    }
    return ,$made
}

# ==========================================================================
# Generation
# ==========================================================================

function Import-FromServer {
    Write-Info "Connecting to $Url"
    $sid = Connect-Mcp
    Write-Info "  session $sid"

    $listing = Invoke-MetaTool -Name 'list_toolsets'
    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($m in [regex]::Matches($listing, '(?m)^-\s+([A-Za-z0-9_.]+):')) { [void]$set.Add($m.Groups[1].Value) }
    if ($set.Count -eq 0) {
        throw ("Could not parse any toolset names from list_toolsets. Raw response began:`n" +
               $listing.Substring(0, [Math]::Min(400, $listing.Length)))
    }
    $names = Sort-Ordinal @($set)
    Write-Info "  found $($names.Count) candidate toolsets"

    $out = @(); $skipped = @()
    foreach ($n in $names) {
        try {
            $raw  = Invoke-MetaTool -Name 'describe_toolset' -Arguments @{ toolset_name = $n }
            $data = $raw | ConvertFrom-Json
            if (-not $data.tools) { $skipped += $n; continue }
            $out += @{ Name = $n; Raw = $raw; Data = $data }
            Write-Info ("    {0,-60} {1,3} tools {2,8} chars" -f $n, @($data.tools).Count, $raw.Length)
        } catch {
            $skipped += $n
            Write-Info ("    {0,-60} skipped" -f $n)
        }
    }
    return @{ Toolsets = $out; Skipped = $skipped }
}

function Import-FromDump {
    param([string]$DumpDir)
    $files = Sort-Ordinal @(Get-ChildItem -LiteralPath $DumpDir -Filter '*.json' -File) { $_.FullName }
    if ($files.Count -eq 0) { throw "No .json files found in $DumpDir" }
    $out = @(); $skipped = @()
    foreach ($f in $files) {
        $base = $f.Name.Substring(0, $f.Name.Length - 5)
        if ($base.StartsWith('_')) { continue }
        try {
            $raw  = [IO.File]::ReadAllText($f.FullName, [Text.Encoding]::UTF8)
            $data = $raw | ConvertFrom-Json
        } catch { $skipped += $base; continue }
        if (-not $data.tools) { $skipped += $base; continue }
        $nm = if ($data.name) { $data.name } else { $base }
        $out += @{ Name = $nm; Raw = $raw; Data = $data }
    }
    Write-Info "Loaded $($out.Count) toolsets from $DumpDir"
    return @{ Toolsets = $out; Skipped = $skipped }
}

# Delete files from a previous run so none are left behind as stale.
# Returns their paths relative to $OutDir.
function Clear-Generated {
    param([string]$OutDir)
    $removed = @()
    $previous = @(Get-ChildItem -LiteralPath (Join-Path $OutDir 'toolsets') -Filter '*.md' -File) +
                @(Get-ChildItem -LiteralPath $OutDir -Filter 'INDEX.part*.md' -File) +
                @(Get-ChildItem -LiteralPath $OutDir -Filter 'STRUCTS.part*.md' -File)
    foreach ($f in $previous) {
        Remove-Item -LiteralPath $f.FullName -Force
        $removed += Get-RelativePath $OutDir $f.FullName
    }
    return ,$removed
}

# Render the grouped toolset listing at a given description length.
function Get-IndexBody {
    param($Rows, [int]$DescLen)
    $out = @()
    $buckets = @{}
    foreach ($r in $Rows) {
        $g = Get-IndexGroup $r.Full
        if (-not $buckets.ContainsKey($g)) { $buckets[$g] = @() }
        $buckets[$g] += $r
    }
    foreach ($g in $GroupOrder) {
        if (-not $buckets.ContainsKey($g)) { continue }
        $rows = Sort-Ordinal $buckets[$g] { $_.Full }
        $prefix = $null
        foreach ($p in $IndexPrefixes) {
            $all = $true
            foreach ($r in $rows) { if (-not $r.Full.StartsWith($p, [StringComparison]::Ordinal)) { $all = $false; break } }
            if ($all) { $prefix = $p; break }
        }
        if ($prefix) { $out += "## $g`n`nPrefix every name below with ``$prefix```n" }
        else         { $out += "## $g`n" }
        foreach ($r in $rows) {
            $shown = if ($prefix) { $r.Full.Substring($prefix.Length) } else { $r.Full }
            if ($DescLen -le 0 -or -not $r.Desc) {
                $out += "- ``$shown`` ($($r.Count))"
            } else {
                $d = $r.Desc
                if ($d.Length -gt $DescLen) {
                    $cut = $d.Substring(0, $DescLen)
                    if ($cut.Contains(' ')) { $cut = $cut.Substring(0, $cut.LastIndexOf(' ')) }
                    $d = $cut.TrimEnd(' ', '.', ',') + '...'
                }
                $out += "- ``$shown`` ($($r.Count)) - $d"
            }
        }
        $out += ''
    }
    return ,$out
}

# Write INDEX.md, shrinking descriptions and splitting if necessary.
function Write-Index {
    param($Rows, [string]$OutDir, [int]$Budget, [int]$TotalTools)
    $head = @(
        '# Unreal MCP - toolset index', '',
        "$($Rows.Count) toolsets, $TotalTools tools. The number in brackets is the tool count.", '',
        '1. Find the toolset you need below.',
        '2. Read `toolsets/<full name>.md` for exact tool names and signatures.',
        '3. Call it via `call_tool` using the FULL toolset name.', '',
        'Use the toolset files rather than `describe_toolset`, which can exceed client size limits. Call it only for an exact schema, when the toolset file gives its size as 20k characters or less.', ''
    )

    # Try progressively terser descriptions before resorting to splitting.
    foreach ($dl in @(62, 52, 42, 32, 0)) {
        $text = (($head + (Get-IndexBody $Rows $dl)) -join "`n") + "`n"
        if ($text.Length -le $Budget) {
            $path = Join-Path $OutDir 'INDEX.md'
            Write-TextFile $path $text
            return ,@($path)
        }
    }

    # Still too large: split by group across INDEX.partN.md files.
    $bodyLines = Get-IndexBody $Rows 0
    $groups = Split-IntoChunks -Lines $bodyLines -Max ([Math]::Max($Budget - 400, 800))
    $paths = @(); $partNames = @()
    for ($i = 0; $i -lt $groups.Count; $i++) {
        $pn = "INDEX.part$($i + 1).md"
        $p  = Join-Path $OutDir $pn
        Write-TextFile $p ("# Unreal MCP - toolset index (part $($i + 1) of $($groups.Count))`n`n" + ($groups[$i] -join "`n") + "`n")
        $partNames += $pn; $paths += $p
    }
    $mainPath = Join-Path $OutDir 'INDEX.md'
    Write-TextFile $mainPath ((($head + @("This index is split across $($groups.Count) files. Read them all to see every toolset:", '') +
                               ($partNames | ForEach-Object { "- ``$_``" })) -join "`n") + "`n")
    return ,(@($mainPath) + $paths)
}

# Write STRUCTS.md, splitting it into parts if it is over budget.
function Write-Structs {
    param($Structs, [hashtable]$Enums, [string]$OutDir, [int]$Budget)
    $head = @(
        '# Struct types', '',
        'A parameter whose type is one of these names takes a JSON object with these fields. `?` marks an optional field, and `= x` shows its default.', ''
    )
    # No @() here: the function returns its array whole, and @() would nest it
    $blocks = Get-StructBlocks $Structs $Enums
    if ($blocks.Count -eq 0) { $blocks = @("None of the tools takes a struct parameter.`n") }
    $text = ($head -join "`n") + "`n" + ($blocks -join "`n")
    $mainPath = Join-Path $OutDir 'STRUCTS.md'
    # Too large: split between sections, never inside one, with the same
    # margin as the index for the listing that names the parts.
    $groups = Split-IntoChunks -Lines $blocks -Max ([Math]::Max($Budget - 400, 800))
    if ($text.Length -le $Budget -or $groups.Count -eq 1) {
        # One group means a single struct over budget: it is never cut
        Write-TextFile $mainPath $text
        return ,@($mainPath)
    }

    $paths = @(); $listing = @()
    for ($i = 0; $i -lt $groups.Count; $i++) {
        $pn = "STRUCTS.part$($i + 1).md"
        $p  = Join-Path $OutDir $pn
        Write-TextFile $p ("# Struct types (part $($i + 1) of $($groups.Count))`n`n" + ($groups[$i] -join "`n"))
        $paths += $p
        $first = ($groups[$i][0] -split "`n", 2)[0].Substring(3)
        $last  = ($groups[$i][-1] -split "`n", 2)[0].Substring(3)
        $span  = if ($first -ceq $last) { $first } else { "$first to $last" }
        $listing += "- ``$pn``: $span"
    }
    Write-TextFile $mainPath (((@('# Struct types', '',
                                 "A parameter whose type is one of these names takes a JSON object. Their fields are split across $($groups.Count) files, in alphabetical order. Read the one that holds the struct you need:", '') +
                               $listing) -join "`n") + "`n")
    return ,(@($mainPath) + $paths)
}

# ==========================================================================
# Main
# ==========================================================================

if ($Project) { $Project = (Resolve-Path -LiteralPath $Project).Path }

$ProjectMode = $Mode.ToLowerInvariant()
if ($ProjectMode -eq 'auto') {
    $ProjectMode = if ($Project) { Get-ProjectMode $Project } else { 'unreal' }
}
$ContentRoot = if ($ProjectMode -eq 'uefn' -and $Project) { Get-UefnContentRoot $Project } else { $null }
if ($ProjectMode -eq 'uefn' -and -not $Project) {
    Write-Info 'Project type: UEFN (no -Project, so no rules)'
} elseif ($ProjectMode -eq 'uefn') {
    $rootText = if ($ContentRoot) { $ContentRoot } else { 'not found: no single .uplugin file in the project root' }
    Write-Info "Project type: UEFN (content root $rootText)"
} else {
    Write-Info 'Project type: Unreal Engine'
}
if ($PythonApproved -and $ProjectMode -ne 'uefn') {
    Write-Info '  note: -PythonApproved applies to UEFN projects only; ignored'
}

$OutDir = if ($Out) { $Out } else { Join-Path $Project 'mcp_reference' }
New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
$OutDir = (Resolve-Path -LiteralPath $OutDir).Path
$ToolsDir = Join-Path $OutDir 'toolsets'

# ---- gather ----
$loaded = if ($FromDump) { Import-FromDump $FromDump } else { Import-FromServer }
$toolsets = $loaded.Toolsets
$skipped = $loaded.Skipped
if ($toolsets.Count -eq 0) { throw "No toolsets with tools were found." }

# ---- optional raw dump ----
if ($KeepDump -and -not $FromDump) {
    $rawDir = Join-Path $OutDir '_raw'
    New-Item -ItemType Directory -Path $rawDir -Force | Out-Null
    foreach ($ts in $toolsets) {
        Write-TextFile (Join-Path $rawDir "$($ts.Name).json") $ts.Raw
    }
    Write-Info "Raw schemas saved to $rawDir"
}

# ---- generate ----
New-Item -ItemType Directory -Path $ToolsDir -Force | Out-Null
$removed = Clear-Generated $OutDir

$Enums = @{}
$Structs = New-StructTable
$indexRows = @()
$written = @()

foreach ($ts in $toolsets) {
    $full  = $ts.Name
    $tools = Sort-Ordinal @($ts.Data.tools) { $_.name }

    $lines = @()
    foreach ($t in $tools) {
        $desc = Get-OneLine $t.description
        $sig  = Get-Signature $t $Enums $Structs
        if ($desc) { $lines += "- ``$sig```n  $desc" } else { $lines += "- ``$sig``" }
    }

    $tsDesc = Get-FullText $ts.Data.description
    $sizeK  = [Math]::Max(1, [int][Math]::Floor(($ts.Raw.Length + 500) / 1000))
    $header = "# $full`n`n$tsDesc`n`n" +
              "Call via ``call_tool`` with ``toolset_name=`"$full`"``.`n" +
              "Params marked ``?`` are optional. ``ref<X>`` means ``{`"refPath`": `"...`"}``.`n" +
              "A capitalised type outside ``ref<...>`` is an enum if ``../ENUMS.md`` lists it, otherwise a struct in ``../STRUCTS.md``.`n" +
              "``describe_toolset`` returns about ${sizeK}k characters for this toolset.`n`n"

    $bodyBudget = [Math]::Max($Budget - $header.Length - 200, 800)
    $groups = Split-IntoChunks -Lines $lines -Max $bodyBudget

    $partNames = @()
    for ($i = 0; $i -lt $groups.Count; $i++) {
        $suffix = if ($groups.Count -eq 1) { '' } else { ".part$($i + 1)" }
        $fname  = "$full$suffix.md"
        $head   = if ($i -eq 0) { $header } else { "# $full (part $($i + 1) of $($groups.Count))`n`n" }
        $path   = Join-Path $ToolsDir $fname
        Write-TextFile $path ($head + ($groups[$i] -join "`n") + "`n")
        $partNames += $fname
        $written += $path
    }

    # If a toolset was previously unsplit and now splits (or vice versa),
    # leave a pointer at the unsuffixed name so stale reads still work.
    if ($groups.Count -gt 1) {
        $ptr = Join-Path $ToolsDir "$full.md"
        Write-TextFile $ptr ("# $full`n`nThis toolset is split across $($groups.Count) files. Read these instead:`n`n" +
                             (($partNames | ForEach-Object { "- ``$_``" }) -join "`n") + "`n")
        $written += $ptr
    }

    $indexRows += @{ Full = $full; Desc = (Get-OneLine $ts.Data.description 62); Count = $tools.Count }
}

# ---- INDEX.md (budget aware) ----
$totalTools = [int](($indexRows | ForEach-Object { $_.Count } | Measure-Object -Sum).Sum)
$written += Write-Index $indexRows $OutDir $Budget $totalTools

# ---- STRUCTS.md (before ENUMS.md: struct fields can use enums) ----
$written += Write-Structs $Structs $Enums $OutDir $Budget

# ---- ENUMS.md ----
$el = @('# Enum values', '', 'A parameter whose type is one of these names accepts only the listed values.', '')
foreach ($k in (Sort-Ordinal @($Enums.Keys))) {
    $el += "## $k`n"
    $el += (($Enums[$k] | ForEach-Object { "``$_``" }) -join ', ')
    $el += ''
}
$enumsPath = Join-Path $OutDir 'ENUMS.md'
Write-TextFile $enumsPath (($el -join "`n") + "`n")
$written += $enumsPath

$writtenRel = @($written | ForEach-Object { Get-RelativePath $OutDir $_ })
$stale = @($removed | Where-Object { $writtenRel -notcontains $_ })

# ---- rules ----
$made = @()
if (-not $NoRules) {
    if (-not $Project) {
        Write-Info "`nSkipping rules files (no -Project given)."
    } else {
        # Same semantics as the Python --clients string
        $choice = ($Clients -join ',').Trim().ToLowerInvariant()
        if ($choice -eq 'all') {
            $keys = Sort-Ordinal @($ClientFiles.Keys)
        } elseif ($choice -eq 'auto') {
            $keys = Get-DetectedClients $Project
            if ($keys.Count -eq 0) {
                $keys = $AutoFallback
                Write-Info ("`nNo rules files found in the project; writing {0}. Use -Clients to choose others." -f
                            (($keys | ForEach-Object { $ClientFiles[$_] }) -join ', '))
            }
        } else {
            $keys = @($choice -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        }
        $refRel = Get-RelativePath $Project $OutDir
        if ([IO.Path]::IsPathRooted($refRel) -or $refRel.StartsWith('..')) {
            Write-Info "  note: the reference is outside the project; rules will point to $($refRel -replace '\\', '/')"
        }
        $rulesText = Get-RulesText $ProjectMode $refRel $ContentRoot ([bool]$PythonApproved)
        $made = Write-Rules $Project $rulesText $keys
    }
}

# ---- report ----
$sizes = @($written | ForEach-Object { (Get-Item -LiteralPath $_).Length })
$over = @($written | Where-Object { (Get-Item -LiteralPath $_).Length -gt $Budget })

Write-Host "`n=== Done ==="
Write-Host "  toolsets      : $($toolsets.Count)"
Write-Host "  tools         : $totalTools"
Write-Host "  enum types    : $($Enums.Count)"
Write-Host "  struct types  : $($Structs.Count)"
Write-Host "  files written : $($written.Count)"
Write-Host "  largest file  : $(($sizes | Measure-Object -Maximum).Maximum) chars (budget $Budget)"
if ($skipped.Count -gt 0) { Write-Host "  skipped       : $($skipped.Count) entries with no tools" }
if ($stale.Count -gt 0) {
    Write-Host "  stale removed : $($stale.Count) file(s) from a previous run"
    foreach ($name in (Sort-Ordinal $stale)) { Write-Host "    $name" }
}
if ($over.Count -gt 0) {
    Write-Host "`n  WARNING: $($over.Count) file(s) exceed the budget:"
    foreach ($p in $over) { Write-Host ("    {0,7}  {1}" -f (Get-Item -LiteralPath $p).Length, (Split-Path $p -Leaf)) }
    Write-Host "  Each holds an item that is never cut: a toolset's full description, a single"
    Write-Host "  tool line or a single struct. A smaller -Budget will not shrink these files."
}
Write-Host "`n  Reference: $OutDir"
if ($made.Count -gt 0) {
    Write-Host "  Rules files:"
    foreach ($m in $made) { Write-Host ("    {0,-40} {1}" -f $m[0], $m[1]) }
}
Write-Host "`nNext: start a NEW chat/task in your AI client so the rules load,"
Write-Host "then ask it to do something in Unreal. It should read INDEX.md"
Write-Host "first, and call describe_toolset only for an exact schema."
