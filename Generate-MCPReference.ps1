# Copyright 2026 DFT Games Studios. All Rights Reserved.

<#
.SYNOPSIS
    Generates a compact, offline tool reference for an Unreal Engine MCP
    server, sized so AI coding clients never truncate it.

.DESCRIPTION
    The generator for UE 5.9 projects and for UEFN 44.0 and later. The 5.8
    generator (PowerShell and Python) is kept in the "UE5.8 and UEFN"
    subfolder for projects still on UE 5.8 and for UEFN before 44.0. This
    version exists because the 5.9 server (and UEFN's from 44.0) replaced
    describe_toolset with two meta-tools, describe_toolsets and
    describe_tools, and dropped ProgrammaticToolset. describe_toolsets takes
    an array of names and returns schemas only with include_schemas=true.

    A UEFN project (one whose root holds a .uefnproject file) gets rules
    written for UEFN: the project's content root read from its .uplugin file
    instead of /Game, UEFN tool names and quirks, and STRUCTS.md listing the
    fields of struct parameters.

    With include_schemas=true, the MCP server's describe_toolsets returns very
    large responses: tens or hundreds of thousands of characters. AI clients
    cap the size of a tool result before passing it to the model. Over the
    cap, some reject the result and others silently drop its middle. The
    model then sees a partial tool list with no indication anything is
    missing, and starts guessing tool names.

    This script converts the whole registry into small Markdown files that
    always fit, plus the usage rules in <reference>\RULES.md. The server's
    top-level tools (tools/list), which belong to no toolset, are listed too,
    as toolsets\_top-level.md. Each client
    rules file gets only a short pointer to RULES.md, so sessions that never
    touch Unreal do not pay for the full rules.

    Originally a port of generate_mcp_reference.py (now in "UE5.8 and UEFN").
    It keeps that script's encoding (UTF-8 without a BOM), LF line endings and
    ordering, but the content differs.

    Requires Windows PowerShell 5.1 or PowerShell 7+. No modules to install.
    The Unreal editor must be running with the ModelContextProtocol plugin
    enabled. If nothing is listening, run this in the Unreal console:
        ModelContextProtocol.StartServer
    On UEFN, start the server from the editor's MCP settings instead.

.PARAMETER Project
    Your Unreal project root. The reference is written to
    <Project>\mcp_reference and client rules files to <Project>.

.PARAMETER Url
    MCP endpoint. Default http://127.0.0.1:8000/mcp

.PARAMETER Out
    Override the reference output directory. If used without -Project,
    RULES.md uses absolute paths and no pointer is written into any client
    rules file.

.PARAMETER Budget
    Maximum characters per generated file. Default 5000.

.PARAMETER Clients
    Which client rules files to write. Default Auto: update the rules files
    that already exist in the project, or write CLAUDE.md and AGENTS.md if
    there are none. Any of: Cline, Claude, Agents, Cursor, Copilot, Windsurf,
    or All, or Auto.

    The generated pointer to RULES.md sits between BEGIN/END
    unreal-mcp-reference markers.
    Text outside the markers is never touched.

.PARAMETER KeepDump
    Also save the raw describe_toolsets JSON (with schemas) under _raw\, and
    the top-level tools as _raw\_top-level.json. Dumps of toolsets the server
    no longer lists are removed (any other .json file there is too). A
    toolset listed but not read this run (no tools, or an error) keeps its
    earlier dump, as do the top-level tools when tools/list fails.

.PARAMETER FromDump
    Regenerate from a previous -KeepDump directory instead of contacting the
    server. Works with the editor closed. Each dump must keep its file name
    (<toolset name>.json): the toolset is looked up by that name.
    _top-level.json holds the top-level tools.

.PARAMETER NoRules
    Skip writing the pointer into client rules files. RULES.md is still
    written with the reference.

.PARAMETER PythonApproved
    The project has approved chaining multi-step MCP work in the unsandboxed
    execute_python without asking each time. The rules then tell the agent
    to chain in execute_python; without the switch they tell it to ask the
    user first.

.PARAMETER Mode
    Which rules to write: Auto, Unreal or UEFN. Default Auto: UEFN when the
    project root holds a .uefnproject file, otherwise Unreal (and Unreal
    when there is no -Project). UEFN rules give the project's content root,
    read from the one .uplugin file in the project root.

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

.EXAMPLE
    .\Generate-MCPReference.ps1 -Project "D:\Unreal\MyGame" -KeepDump -PythonApproved

.EXAMPLE
    .\Generate-MCPReference.ps1 -Project "D:\Fortnite Projects\MyIsland" -KeepDump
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
    [switch]$PythonApproved,
    [ValidateSet('Auto', 'Unreal', 'UEFN')][string]$Mode = 'Auto',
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

# Index groups, in display order: each maps to lower-case toolset-name
# prefixes. UE 5.9 C++ toolsets are Module.Toolset (EditorToolset.*,
# SequencerScripting.*), next to the remaining Python ones (such as
# editor_toolset.toolsets.*). The first matching prefix wins; anything that
# matches none goes under 'Other', which is always shown last. Keep prefixes
# as specific as the module name allows, so a new toolset from another area
# lands in 'Other' (where it is noticed) instead of a wrong group.
# The table serves UE 5.9 and UEFN alike. The two Verse and Fortnite groups,
# and the prefixes added for UEFN 44.0 (geometry_toolset, materialcosttools,
# semanticsearchtoolset, doodleeditor, forge., metahuman, rigmappereditor,
# capturemanagertoolset, insightstoolset, spatialprofilertoolset,
# crashdiagnosticstoolset, emporiumtoolset, canvastoolset,
# byokgenericprovider), matched no toolset in four UE 5.9 registries checked
# on 2026-12-06, so they left those indexes unchanged. A UE plugin toolset
# with one of these prefixes would move out of 'Other' into a named group.
# The prefixes added for the UE 5.9 release registry (engine.consolesubsystem,
# engine.logsubsystem, engine.worldpartition, unrealed.,
# skeletalmesheditor, skeletalmeshmodelingtools, customizableobjecteditor,
# widgetexecutor, animblueprinttoolset, easecurvetool, ikrigeditor,
# rewinddebugger, shelltoolset) and its 'Skeletal meshes and characters'
# group were checked on 2026-12-11. Prefixes of toolsets the release dropped
# (consoletoolset, widgetanimationtoolset) are kept for older registries, which
# still get grouped indexes but no longer the console quirk (now keyed to
# Engine.ConsoleSubsystem in $ToolsetQuirks).
# The prefixes added for the ue6-main registry of 2026-12-18 (assettools.,
# markingmenus, umsleditor, umgwidgetpreview, commonuidebugging,
# entitysequencereditor, posesearcheditor, gameplaycameraseditor,
# behaviortreeeditor, navigationsystemeditor, chaosvdtoolset,
# engine.networkreplication, gameplaydebuggereditor, logvisualizer,
# gameprojectgeneration, artifactinstallerui) matched no toolset in two UE 5.9
# registries checked that day, so they left those indexes unchanged. In a UEFN
# 44.10 registry checked the same day, entitysequencereditor and
# gameplaycameraseditor moved two toolsets out of 'Other'; the prefixes added
# for the rest of that registry's 'Other' toolsets (fortmcpbackendtoolset,
# capturemanagerdeviceblueprint, capturemanageringestblueprint) matched no
# toolset in either UE registry.
$IndexGroups = [ordered]@{
    'Editor, assets and levels'           = @('editor_toolset', 'editortoolset', 'blueprinttoolsets', 'texturegraphtoolset',
                                              'meshpartitioneditor', 'geometry_toolset', 'materialcosttools',
                                              'semanticsearchtoolset', 'doodleeditor', 'forge.', 'unrealed.',
                                              'engine.worldpartition', 'assettools.', 'markingmenus', 'umsleditor')
    'Verse and Scene Graph'               = @('solariseditor', 'versefieldstoolset', 'versetagseditor', 'entityeditor')
    'Fortnite islands, devices and sessions' = @('creativedevicetools', 'valkyriefortnitetoolset', 'fortgameplaytoolset',
                                                 'valkyrieeditor', 'valkyrietoolset', 'fortmcpbackendtoolset')
    'UI (UMG, Slate, CommonUI)'           = @('umgeditor', 'widgetanimationtoolset', 'widgetfinder', 'widgetstaticanalysistoolset',
                                              'mvvmtoolset', 'commonuitoolset', 'slateinspectortoolset', 'slatedebugger',
                                              'widgetexecutor', 'umgwidgetpreview', 'commonuidebugging')
    'Animation and Sequencer'             = @('animation_toolset', 'animationassistanttoolset', 'controlrigeditor',
                                              'levelsequenceeditor', 'sequencer', 'sequencevalidator', 'templatesequenceeditor',
                                              'metahuman', 'rigmappereditor', 'capturemanagertoolset',
                                              'animblueprinttoolset', 'easecurvetool', 'ikrigeditor',
                                              'entitysequencereditor', 'posesearcheditor', 'gameplaycameraseditor',
                                              'capturemanagerdeviceblueprint', 'capturemanageringestblueprint')
    'Skeletal meshes and characters'      = @('skeletalmesheditor', 'skeletalmeshmodelingtools', 'customizableobjecteditor')
    'Physics, simulation and deformers'   = @('physicstoolsets', 'chaosclothassettoolset', 'dataflow', 'optimusscripting')
    'Niagara FX'                          = @('niagara')
    'Audio (MetaSound)'                   = @('metasoundtoolset')
    'Gameplay framework'                  = @('gastoolsets', 'gameplaytagstoolset', 'dataregistrytoolset')
    'PCG'                                 = @('pcgtoolset', 'pcgeditor')
    'Game AI, navigation and logic'       = @('aimodule', 'state_tree', 'conversation', 'worldconditions', 'navmeshtoolset',
                                              'behaviortreeeditor', 'navigationsystemeditor')
    'Testing, debugging, capture and profiling' = @('automationtesttoolset', 'consoletoolset', 'engine.consolesubsystem',
                                                    'engine.logsubsystem', 'cheatstoolset', 'inputtoolset',
                                                    'perftoolset', 'rewinddebugger', 'scenecapturetoolset', 'mediatoolset',
                                                    'insightstoolset', 'spatialprofilertoolset', 'crashdiagnosticstoolset',
                                                    'chaosvdtoolset', 'engine.networkreplication', 'gameplaydebuggereditor',
                                                    'logvisualizer')
    'Project, plugins and source control' = @('plugintoolset', 'gamefeaturestoolset', 'configsettingstoolset', 'sourcecontrol',
                                              'filesystemtoolset', 'fabtoolset', 'livecodingtoolset', 'emporiumtoolset',
                                              'shelltoolset', 'gameprojectgeneration', 'artifactinstallerui')
    'Agent and assistant tooling'         = @('aiassistanteditor', 'agentplugintoolset', 'toolsetregistry', 'unrealcanvas',
                                              'canvastoolset', 'byokgenericprovider')
    'Top-level tools (no toolset)'        = @('_top-level')
}

# The server's top-level tools (from tools/list) belong to no toolset. They
# are written as one pseudo-toolset under this name: toolsets/_top-level.md,
# _raw/_top-level.json, and a $ToolsetQuirks key of the same name. No real
# toolset name starts with '_'.
$TopLevelName = '_top-level'
$TopLevelDescription = 'Tools the server offers directly, outside any toolset (most come from plugins).'
# Top-level tools every client already knows; they are not listed.
$MetaTools = @('list_toolsets', 'describe_toolsets', 'describe_tools', 'call_tool')
# Built from the table, so a new group can never be left out of the index
$GroupOrder = @($IndexGroups.Keys) + @('Other')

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
              "  If not, run this in the Unreal console: ModelContextProtocol.StartServer`n" +
              "  (on UEFN, start the server from the editor's MCP settings)"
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

# A struct table: case-sensitive keys, so names differing only in case stay
# apart.
function New-StructTable {
    return (New-Object System.Collections.Hashtable ([StringComparer]::Ordinal))
}

# Record a struct's schema under its short title, first one seen wins. Only
# a schema whose properties are an object counts. $Structs is $null when
# STRUCTS.md is not written (Unreal projects), which makes this a no-op.
function Register-Struct {
    param($Schema, [string]$Title, $Structs)
    if ($null -eq $Structs) { return }
    if (-not ($Schema.properties -is [System.Management.Automation.PSCustomObject])) { return }
    if (-not $Structs.ContainsKey($Title)) { $Structs[$Title] = $Schema }
}

# Compact human type notation, registering any enum (and, given $Structs,
# any struct) encountered.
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
        if ($item -and $item.type -eq 'object' -and (Test-IsRef $item)) {
            $it = if ($item.title) { ($item.title -split '\.')[-1] } else { 'Object' }
            return "[ref<$it>]"
        }
        # Arrays of enums and of named structs keep their element type
        if ($item -and (($item.PSObject.Properties.Name -contains 'enum') -or ($item.type -eq 'object' -and $item.title))) {
            return '[' + (Get-TypeName $item $Enums $Structs) + ']'
        }
        # Scalars use the same names as top-level types (int, float, bool)
        if ($item -and $item.type) { return '[' + (Get-TypeName $item $Enums $Structs) + ']' }
        return '[any]'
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

# -FullName keeps a dotted name whole (top-level tools are called by their
# full name; toolset tools by the part after the toolset name).
function Get-Signature {
    param($Tool, [hashtable]$Enums, $Structs = $null, [switch]$FullName)
    $schema = $Tool.inputSchema
    $parts = @()
    if ($schema -and $schema.properties) {
        $required = @()
        if ($schema.required) { $required = @($schema.required) }
        foreach ($p in $schema.properties.PSObject.Properties) {
            $parts += Get-ParamText $p.Name $p.Value $required $Enums $Structs
        }
    }
    $short = if ($FullName) { $Tool.name } else { ($Tool.name -split '\.')[-1] }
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
    # Names that differ only in case fall back to case-sensitive order.
    # [char]1 sorts before any name character.
    $names = Sort-Ordinal @($blocks.Keys) { $_.ToLowerInvariant() + [char]1 + $_ }
    $out = @()
    foreach ($k in $names) { $out += $blocks[$k] }
    return ,$out
}

function Get-IndexGroup {
    param([string]$Name)
    $n = $Name.ToLowerInvariant()
    foreach ($g in $IndexGroups.Keys) {
        foreach ($p in $IndexGroups[$g]) { if ($n.StartsWith($p, [StringComparison]::Ordinal)) { return $g } }
    }
    return 'Other'
}

# Split rendered tool lines into groups no larger than $Max chars.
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

# Split Get-IndexBody output into index parts no larger than $Max chars
# (a single heading plus row can still exceed it). Returns an array of line
# arrays, like Split-IntoChunks.
function Split-IndexBody {
    param([string[]]$Lines, [int]$Max)
    # Regroup the flat lines: a '## ' element opens a group, '' closes it.
    $grpList = @(); $g = $null
    foreach ($ln in $Lines) {
        if ($ln.StartsWith('## ')) { $g = @{ Head = $ln; Rows = @() }; $grpList += $g }
        elseif ($ln -and $g) { $g.Rows += $ln }
    }
    $parts = @(); $cur = @(); $size = 0
    foreach ($g in $grpList) {
        $first = $true
        foreach ($row in $g.Rows) {
            $head = if ($first) { $g.Head } else { $null }
            $need = $row.Length + 1
            if ($head) { $need += $head.Length + 2 }
            if ($cur.Count -gt 0 -and ($size + $need) -gt $Max) {
                $parts += ,@($cur); $cur = @(); $size = 0
                if (-not $head) { $head = $g.Head -replace '^(## [^\n]+)', '$1 (continued)' }
            }
            if ($head) {
                if ($cur.Count -gt 0) { $cur += ''; $size += 1 }
                $cur += $head; $size += $head.Length + 1
            }
            $cur += $row; $size += $row.Length + 1
            $first = $false
        }
    }
    if ($cur.Count -gt 0) { $parts += ,@($cur) }
    # Comma prefix stops PowerShell unwrapping a single-element outer array.
    return ,$parts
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

# Short block written into client rules files (CLAUDE.md and so on). It is
# loaded in every session, so it only points to RULES.md and carries the rules
# that matter even when RULES.md is not read. {refdir} and {python-pointer}
# are substituted when the block is written.
$PointerTemplate = @'
## Unreal MCP (UE 5.9)

Before the first Unreal MCP call in a session, read `{refdir}/RULES.md`. In
short: find the toolset in `{refdir}/INDEX.md`, read its signatures in
`{refdir}/toolsets/`, then call the tool with `call_tool` (full toolset name,
short tool name). Do not call `describe_toolsets`; for schemas the files
leave out, make one `describe_tools` call covering all the tools you need.
{python-pointer}
'@

# The full rules, written to <refdir>/RULES.md and read only when Unreal work
# starts. Adapted for the UE 5.9 meta-tools; no longer matches
# RULES_TEMPLATE in generate_mcp_reference.py. A single-quoted here-string
# needs no escaping; {refdir} and {python-rules} are substituted when the
# file is written.
$RulesTemplate = @'
# Unreal MCP usage rules

## Finding tools (do this first)

This project contains a generated tool reference at `{refdir}/`.

1. Read `{refdir}/INDEX.md` to find the toolset you need.
2. Read `{refdir}/toolsets/<full toolset name>.md` for its exact tool names
   and signatures. If a toolset is split, the files end `.part1.md`,
   `.part2.md` and so on; read all parts you need.
3. If a parameter's type is a capitalised name outside `ref<...>`, look it up
   in `{refdir}/ENUMS.md`. If it is listed (such as `EMaterialProperty`), it
   is an enum: its values are in `ENUMS.md` itself or, when that file is
   split, in the `{refdir}/ENUMS.part<N>.md` file it lists the enum under. If
   it is not listed, it is a struct.
4. The files are deliberately compact. Before calling, fetch the live schema
   with `describe_tools` for any tool that has:
   - a struct or untyped parameter (a capitalised type not in `ENUMS.md`, or
     `object`, `[object]` or `any`);
   - a one-line description ending in `...` (the rest was cut);
   - a `string` parameter whose format the description does not give (a
     path, JSON and so on).

   Put every such tool into ONE call, by full name:
   `tool_names=["EditorToolset.LevelToolset.TraceWorld",
   "EditorToolset.ObjectToolset.SetProperties"]`.
5. Call the tool through `call_tool` with `toolset_name` set to the FULL
   toolset name and `tool_name` set to the short tool name (for example
   `toolset_name="EditorToolset.AssetToolset"`, `tool_name="SaveAsset"`).{top-level-rules}

**Do not call `describe_toolsets` or `list_toolsets`; use the files above.**
Their responses are large enough to be cut or rejected by some clients, and
`INDEX.md` already lists every toolset. There is no `describe_toolset`
(singular) on UE 5.9.{skills-rules}

## Reading signatures

Signatures look like this:

```
AddExpression(materialOrFunction: ref<Object>, expressionClass: ref<Object>, x?: int = 0, y?: int = 0)
```

- `?` marks an optional parameter; `= 0` shows its default.
- `ref<X>` means pass `{"refPath": "/Game/Path/Asset.Asset"}`.
- `[X]` means an array of X; for example `[string]` is an array of strings.
- A capitalised type outside `ref<...>` is an enum or a struct; see steps 3
  and 4.
- If a call still fails on a parameter, read the error before retrying: it
  names the valid parameters or the type it expected. Use `describe_tools`
  for the full schema rather than guessing.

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
- There is no `ProgrammaticToolset` or `execute_tool_script` on UE 5.9. The
  only way to chain many tool calls in one request is `execute_python`
  (`toolset_name="editor_toolset.toolsets.python_scripting.PythonScriptingTools"`),
  which runs **unsandboxed** Python with full editor access and can call
  `call_tool` from the script.
  {python-rules}
  Call the PythonScriptingTools `read_me` tool once per conversation
  before the first `execute_python`.
- Verify once at the end of a task, not after every change.

## Known quirks

Quirks that belong to one toolset are in that toolset's file, under "Known
quirks" (for a split toolset, in its unsuffixed file); "(5.8)" marks one
recorded on UE 5.8 and not yet re-confirmed on 5.9. The general ones:

- **Slow tasks refuse calls.** While the editor runs a slow task (texture
  import, shader compile, package save), a call returns `Not run: the Unreal
  Editor is running a slow task...` and changes nothing; retry it.
- **Asset folders:** create assets in a sensible folder such as
  `/Game/Materials`, not `/Game` root.
- **Assets with no MCP tool** (Paper2D sprites, C++ data assets): see the
  Known quirks in
  `editor_toolset.toolsets.python_scripting.PythonScriptingTools`.
'@

# What the rules say about execute_python, with and without -PythonApproved.
$PythonText = if ($PythonApproved) {
    @{
        Pointer = "Chain multi-step work in one ``execute_python`` script: it is unsandboxed,`nbut this project approved it, so do not ask first."
        Rules   = "This project approved ``execute_python`` for chaining multi-step work`n  without asking each time: prefer one script to many separate calls."
    }
} else {
    @{
        Pointer = 'Ask the user before using the unsandboxed `execute_python`.'
        Rules   = "Ask the user before using it; without that approval, make individual`n  ``call_tool`` calls."
    }
}
# The Rules text sits on its own lines inside a list item of $RulesTemplate,
# so each line after the first carries the item's two-space indent.

# Replaces {skills-rules} in either rules template, only when the registry
# has the agent skills toolset (otherwise {skills-rules} is removed).
$SkillsToolsetName = 'ToolsetRegistry.AgentSkillToolset'
$SkillsRules = @'


Call `ToolsetRegistry.AgentSkillToolset` `ListSkills` when you start work
in the editor. For any skill that fits the task, read it with `GetSkills`
and follow it.
'@

# Step 6 of the rules, replacing {top-level-rules} only when the server has
# top-level tools ({refdir} is substituted afterwards).
$TopLevelRules = @'

6. Tools in `{refdir}/toolsets/_top-level.md` belong to no toolset; the
   index lists them under "Top-level tools (no toolset)". Call one by its
   name, either directly (your client may list it) or through `call_tool`
   with `tool_name` set to that name and no `toolset_name`.
   `describe_tools` takes the bare name too: `tool_names=["<ToolName>"]`.
'@

# Quirks written into one toolset's file under "Known quirks", so an agent
# reads them only when it uses that toolset. Keys are full toolset names; a
# key with no matching toolset is reported, so a renamed toolset is noticed.
# (5.8) marks a quirk recorded on UE 5.8 and not yet re-confirmed on 5.9.
$ToolsetQuirks = [ordered]@{
    'EditorToolset.MaterialToolset' = @'
- **Output pins:** single-output nodes (Time, Multiply, Sine, parameters) take `outputName` `""`; multi-output nodes (TextureSample, VectorParameter) take `"RGB"`, `"R"` and so on. `GetExpressionOutputNames` lists them.
- (5.8) **Constant nodes** also take `""`: passing `"RGB"` fails with `Failed to connect to material property ...`. **Constant3Vector** stores its value in property `Constant`, a LinearColor with lowercase keys `{"r","g","b","a"}`; **Constant** stores it in `R` (uppercase).
- (5.8) **`ConnectToOutput`** returns `null` on success. That is not an error.
- (5.8) **Saving:** after editing a graph, call `Recompile`, then `EditorToolset.AssetToolset.SaveAsset` (one asset path per call).
- **Material on an actor:** see the Known quirks in `EditorToolset.ObjectToolset`.
'@
    'EditorToolset.ObjectToolset' = @'
- (5.8) **`values`** in `SetProperties` is a JSON *string*, not an object; the examples below show what goes inside it.
- **Material on an actor:** `SetProperties` on the StaticMeshComponent with `{"OverrideMaterials": [{"refPath": "/Game/.../M_X.M_X"}]}`.
- **Texture settings:** `SetProperties` takes enum names, for example `{"CompressionSettings": "TC_EditorIcon", "LODGroup": "TEXTUREGROUP_UI", "MipGenSettings": "TMGS_NoMipmaps"}` for UI art; then `EditorToolset.AssetToolset.SaveAsset`.
'@
    'EditorToolset.TextureToolset' = @'
- **Imports:** each `ImportFile` is a slow task, so in a parallel batch of imports about half are refused: re-send only those.
- **Texture settings:** see the Known quirks in `EditorToolset.ObjectToolset`.
'@
    'EditorToolset.LevelToolset' = @'
- **Level saving:** in a level that uses One File Per Actor (it has a folder under `Content/__ExternalActors__`), save placed actors with `SaveActor`; the level package itself is usually not dirty.
- **Empty actors from `AddToSceneFromClass`:** see the Known quirks in `EditorToolset.ActorToolset`.
'@
    'EditorToolset.ActorToolset' = @'
- **Empty actors:** an `/Script/Engine.Actor` from `EditorToolset.LevelToolset.AddToSceneFromClass` gets a `DefaultSceneRoot` and an editor-only billboard, which inflates `GetActorBounds`; check component transforms instead.
'@
    'EditorToolset.AssetToolset' = @'
- **Assets with no MCP tool** (Paper2D sprites, C++ data assets): see the Known quirks in `editor_toolset.toolsets.python_scripting.PythonScriptingTools`.
'@
    'EditorToolset.EditorAppToolset' = @'
- **Builds:** `ExitEditor` (without discarding) closes the editor for a full build; wait for the process to exit first.
- **PIE:** `StartPIE` / `StopPIE` run the current level. For screenshots, see the Known quirks in `SceneCaptureToolset.SceneCaptureToolset`; for console commands, see the Known quirks in `Engine.ConsoleSubsystem`.
'@
    'SceneCaptureToolset.SceneCaptureToolset' = @'
- **During PIE:** `CaptureGameViewport` with the world from `ListWorlds` (the `UEDPIE_0_...` one) screenshots the running game.
- **Offscreen and editor views:** `Capture` renders offscreen like the game, so editor-only actors are missing from it. `CaptureEditorViewport` with a `captureTransform` returns a screenshot without moving the user's camera.
- **Grey grid:** where a texture should be, it is the placeholder for a texture still loading: capture again.
'@
    # Confirmed on the 5.9 Preview's ConsoleToolset.ConsoleToolset, whose five
    # tools the release moved here unchanged; not yet re-tested in PIE here.
    'Engine.ConsoleSubsystem' = @'
- **During PIE:** `RunConsoleCommand` runs in the **editor** world, so a game-mode console command does nothing. Use `execute_python` instead (see `RULES.md` on whether to ask first): `unreal.SystemLibrary.execute_console_command(world, cmd)` with `world = unreal.get_editor_subsystem(unreal.UnrealEditorSubsystem).get_game_world()`.
'@
    'PluginToolset.PluginToolset' = @'
- **Default-on plugins:** `SetPluginEnabled` on a plugin the engine enables by default (such as Paper2D) returns `false` and writes nothing to the `.uproject`; add the entry by hand to make it explicit.
'@
    'AutomationTestToolset.AutomationTestToolset' = @'
- **New session:** in a new editor session, `RunTests` returns nothing until `DiscoverTests` has run; `RunTestsByFilter` then runs a group.
'@
    'editor_toolset.toolsets.python_scripting.PythonScriptingTools' = @'
- **Paper2D sprites:** no MCP tool creates them. Create with `AssetTools.create_asset(name, folder, unreal.PaperSprite, unreal.PaperSpriteFactory())` (the factory's starting texture is not exposed), then `set_editor_property` `source_uv`, `source_dimension` and `source_texture`; each set rebuilds the sprite's render data. To tint a placed sprite use `set_editor_property('sprite_color', ...)`: `set_sprite_color` did not stick in the editor.
- **C++ data assets:** `create_asset(name, folder, unreal.MyDataAsset, None)` picks the data-asset factory itself. Struct fields that are `BlueprintReadOnly` cannot be assigned as Python attributes; use `struct.set_editor_property(...)`.
'@
}

# ---- UEFN ----
# The texts above are for Unreal Engine projects. A UEFN project (Get-ProjectMode)
# gets the texts below instead, which name the project's content root rather
# than /Game, and use UEFN 44.0's toolsets. {content} is replaced with the
# content root, '/<plugin name>/'.

$UefnPointerTemplate = @'
## Unreal MCP (UEFN)

Before the first Unreal MCP call in a session, read `{refdir}/RULES.md`. In
short: find the toolset in `{refdir}/INDEX.md`, read its signatures in
`{refdir}/toolsets/`, then call the tool with `call_tool` (full toolset name,
short tool name). Do not call `describe_toolsets`; for schemas the files
leave out, make one `describe_tools` call covering all the tools you need.
This project's assets are under `{content}`, not `/Game`.
{python-pointer}
'@

$UefnRulesTemplate = @'
# Unreal MCP usage rules

This is a UEFN project, so these rules are written for UEFN's MCP server
(UEFN 44.0 and later). "(before 44.0)" marks a point seen on an earlier UEFN
version and not yet re-confirmed on 44.0.

## Finding tools (do this first)

This project contains a generated tool reference at `{refdir}/`.

1. Read `{refdir}/INDEX.md` to find the toolset you need.
2. Read `{refdir}/toolsets/<full toolset name>.md` for its exact tool names
   and signatures. If a toolset is split, the files end `.part1.md`,
   `.part2.md` and so on; read all parts you need.
3. If a parameter's type is a capitalised name outside `ref<...>`, look it up
   in `{refdir}/ENUMS.md`. If it is listed, it is an enum: its values are in
   `ENUMS.md` itself or, when that file is split, in the
   `{refdir}/ENUMS.part<N>.md` file it lists the enum under. If it is not
   listed, it is a struct: a JSON object whose fields are in
   `{refdir}/STRUCTS.md` or, when that file is split, in the
   `{refdir}/STRUCTS.part<N>.md` file it names.
4. The files are deliberately compact. Before calling, fetch the live schema
   with `describe_tools` for any tool that has:
   - an untyped parameter (`object`, `[object]` or `any`), or a capitalised
     type that neither `ENUMS.md` nor `STRUCTS.md` lists, or that
     `STRUCTS.md` lists with no fields;
   - a one-line description, its own or a struct field's in `STRUCTS.md`,
     ending in `...` (the rest was cut);
   - a `string` parameter whose format the description does not give (a
     path, JSON and so on).

   Put every such tool into ONE call, by full name:
   `tool_names=["CreativeDeviceTools.CreativeDeviceSubsystem.SetClassicDeviceOption",
   "EditorToolset.ObjectToolset.SetProperties"]`.
5. Call the tool through `call_tool` with `toolset_name` set to the FULL
   toolset name and `tool_name` set to the short tool name (for example
   `toolset_name="EditorToolset.AssetToolset"`, `tool_name="SaveAsset"`).{top-level-rules}

**Do not call `describe_toolsets` or `list_toolsets`; use the files above.**
Their responses are large enough to be cut or rejected by some clients, and
`INDEX.md` already lists every toolset. There is no `describe_toolset`
(singular) on UEFN 44.0.{skills-rules}

## Reading signatures

Signatures look like this:

```
SetClassicDeviceOption(devicePath: ref<Object>, optionName: string, value: string)
```

- `?` marks an optional parameter; `= 0` shows its default.
- `ref<X>` means pass `{"refPath": "{content}Path/Asset.Asset"}`.
- `[X]` means an array of X; for example `[string]` is an array of strings.
- A capitalised type outside `ref<...>` is an enum or a struct; see steps 3
  and 4.
- If a call still fails on a parameter, read the error before retrying: it
  names the valid parameters or the type it expected. Use `describe_tools`
  for the full schema rather than guessing.

## Asset paths

- The project's own assets are under `{content}`, not `/Game`. Create and
  import assets there, in a sensible subfolder rather than at the root, and
  build `refPath` values from it.
- (before 44.0) Never create or import assets under `/Game`: an import there
  reports success, but the asset lands in Fortnite's own content and is
  never saved to the project.
- (before 44.0) Some Fortnite assets are under `/Game`, but only content
  Fortnite exposes to creators may be used, or validation fails, which
  blocks publishing. After pointing an asset at `/Game` content, run
  `EditorToolset.AssetToolset` `ValidateAssets` on it. A placed actor or
  device is a package of its own, which `ValidateAssets` on the level does
  not check: validate each actor's package with `EditorValidatorSubsystem`
  `validate_assets_with_settings` in `execute_python`, as a launch does.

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
- There is no `ProgrammaticToolset` or `execute_tool_script` on UEFN 44.0.
  The only way to chain many tool calls in one request is `execute_python`
  (`toolset_name="editor_toolset.toolsets.python_scripting.PythonScriptingTools"`),
  which runs **unsandboxed** Python with full editor access and can call
  `call_tool` from the script. Nothing checks what it changes against
  publishing rules, so validate what it changed (see Asset paths).
  {python-rules}
  Call the PythonScriptingTools `read_me` tool once per conversation
  before the first `execute_python`.
- Verify once at the end of a task, not after every change.

## Known quirks

Quirks that belong to one toolset are in that toolset's file, under "Known
quirks" (for a split toolset, in its unsuffixed file). The general ones:

- **Names from before UEFN 44.0 fail**, so check names taken from project
  notes or an older reference against the index:
  - `VerseToolset.VerseToolset` is now
    `SolarisEditor.VerseSourceEditorSubsystem`; its `Grep` is now
    `SearchFiles`.
  - `ValkyrieFortniteToolset.DeviceToolset`: event bindings and classic
    device options are now in `CreativeDeviceTools.CreativeDeviceSubsystem`.
    `PlaceDevice` and the device property tools are gone: place a device
    with `EditorToolset.LevelToolset` `AddToSceneFromAsset` (from the tool
    descriptions; not yet tried), and reach a
    Verse device's settings with `EditorToolset.ObjectToolset`, as the
    `CreativeDeviceTools.CreativeDeviceSubsystem` description explains.
  - `ValkyrieToolset.EntityToolset` and `ValkyrieToolset.PrefabToolset` are
    now `EntityEditor.SceneGraphEditorSubsystem`; `FindEntities` is now
    `ListEntities`.
  - `editor_toolset.toolsets.programmatic.ProgrammaticToolset` is gone (see
    Working efficiently).
'@

# What the UEFN rules say about execute_python, with and without
# -PythonApproved: as $PythonText, except that the approved pointer adds a
# reminder to validate.
$UefnPythonText = if ($PythonApproved) {
    @{
        Pointer = "Chain multi-step work in one ``execute_python`` script: it is unsandboxed,`nbut this project approved it, so do not ask first. Validate what it`nchanged (``RULES.md``, Asset paths)."
        Rules   = $PythonText.Rules
    }
} else {
    $PythonText
}

# Shown in the UEFN rules when the project's .uplugin file cannot be found
$ContentPlaceholder = '/<project plugin name>/'

# Toolset quirks for UEFN, used instead of $ToolsetQuirks. Each was confirmed
# on UEFN 44.0 unless marked (before 44.0). A key with no matching toolset is
# reported, as for $ToolsetQuirks.
$UefnToolsetQuirks = [ordered]@{
    'EditorToolset.ObjectToolset' = @'
- **`values`** in `SetProperties` is a JSON *string*, not an object.
'@
    'EditorToolset.AssetToolset' = @'
- **`SaveAsset`** takes one asset path: call it once per asset.
- **`FindAssets`:** `filter.assetType` is a class reference, such as `{"refPath": "/Script/Engine.StaticMesh"}`; a bare class name (`StaticMesh`) is refused.
'@
    'EditorToolset.LevelToolset' = @'
- **`GetActorsInFolder`** fails on its own default `levelInstance` (a GUID without hyphens). For the level's own folders pass `levelInstance` as `{"guid": "00000000-0000-0000-0000-000000000000", "instanceGuid": "00000000-0000-0000-0000-000000000000"}`.
'@
    'CreativeDeviceTools.CreativeDeviceSubsystem' = @'
- **Option values and labels differ:** an option's stored value (such as `ShowElement`) is not the label its menu shows (`YES`). `ListClassicDeviceOptions` lists both (`GetClassicDeviceOptionValues` when the list leaves the values out). `SetClassicDeviceOption` takes a label only when no other entry shares it, and an exact value match wins over a label, so pass the value.
'@
    'SolarisEditor.VerseSourceEditorSubsystem' = @'
- **`BuildAll`** starts the build on a later tick, so it can return before the build ends. Read the result with `GetLastBuildDiagnostics` once the build has finished: called straight after `BuildAll`, it can still return the previous build's diagnostics (empty before the first build), so a clean read is not proof of success. Confirm the build from a `packages compiled ... SUCCESS` line in the editor log timestamped after your edit.
'@
    'EntityEditor.SceneGraphEditorSubsystem' = @'
- **Component properties:** this toolset has no tool for them. Read them with `EditorToolset.ObjectToolset` `ListProperties` and `GetProperties` on the component path `GetComponents` returns. Setting them with `SetProperties` is not yet confirmed on 44.0.
'@
}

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
    param([string]$ProjectDir, [string]$RefDirRel, [string[]]$Keys)
    # Paths go in last, so braces in a folder name are never taken for a placeholder
    $text = $ModePointer.Replace("`r`n", "`n").Replace('{python-pointer}', $ModePython.Pointer)
    if ($IsUefn) { $text = $text.Replace('{content}', $ContentRootText) }
    $text = $text.Replace('{refdir}', ($RefDirRel -replace '\\', '/'))
    $block = "$MarkBegin`n$($text.TrimEnd("`n"))`n$MarkEnd"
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

# Unwrap the toolset named $Name from a UE 5.9 describe_toolsets response
# ({"toolsets": {name: schema}, "errors": {name: message}}). Throws if the
# toolset is missing, quoting the server's error when it gives one. A bare
# toolset object (the UE 5.8 describe_toolset shape) is returned unchanged.
function Get-DescribedToolset {
    param($Response, [string]$Name)
    if (-not ($Response.PSObject.Properties.Name -contains 'toolsets')) { return $Response }
    $match = $Response.toolsets.PSObject.Properties | Where-Object { $_.Name -ceq $Name } | Select-Object -First 1
    if ($match) { return $match.Value }
    $err = $null
    if ($Response.errors) { $err = $Response.errors.PSObject.Properties | Where-Object { $_.Name -ceq $Name } | Select-Object -First 1 }
    if ($err) { throw "server error: $($err.Value)" }
    throw "toolset '$Name' not in the response"
}

# First sentence of an error message, at most 100 characters: the server's
# "not found" errors go on to list every toolset.
function Get-Brief {
    param([string]$Message)
    $s = (($Message -split '(?<=\.)\s', 2)[0] -replace '\s+', ' ').Trim()
    if ($s.Length -gt 100) { $s = $s.Substring(0, 97) + '...' }
    return $s
}

# Wrap top-level tools as the pseudo-toolset $TopLevelName. $Raw is what
# -KeepDump saves: {"tools": [...]}.
function New-TopLevelEntry {
    param($Tools, [string]$Raw)
    $data = [pscustomobject]@{ name = $TopLevelName; description = $TopLevelDescription; tools = @($Tools) }
    return @{ Name = $TopLevelName; Raw = $Raw; Data = $data }
}

# The server's own MCP tools (tools/list), minus the meta-tools. Returns
# $null when there are none.
function Get-TopLevelTools {
    $tools = @(); $cursor = $null; $seen = @()
    do {
        # A server that repeats a cursor would otherwise page for ever
        if ($cursor) {
            if ($seen -ccontains $cursor) { throw "tools/list repeated page cursor '$cursor'" }
            $seen += $cursor
        }
        $params = if ($cursor) { '{"cursor":' + (ConvertTo-Json ([string]$cursor)) + '}' } else { '{}' }
        $obj = (Invoke-Mcp -Body ('{"jsonrpc":"2.0","id":2,"method":"tools/list","params":' + $params + '}')) | ConvertFrom-Json
        if ($obj.PSObject.Properties.Name -contains 'error' -and $obj.error) {
            throw ("JSON-RPC error from tools/list: " + ($obj.error | ConvertTo-Json -Compress))
        }
        $tools += @($obj.result.tools | Where-Object { $_ -and $MetaTools -cnotcontains $_.name })
        $cursor = $obj.result.nextCursor
    } while ($cursor)
    if ($tools.Count -eq 0) { return $null }
    $raw = ConvertTo-Json -InputObject @{ tools = $tools } -Depth 100 -Compress
    return New-TopLevelEntry $tools $raw
}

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

    # $empty: toolsets the server lists but describes with no tools, which can
    # be temporary (see the warning at the end). $keepDump: names whose
    # earlier _raw dump must survive this run (see the raw dump step).
    $out = @(); $skipped = @(); $empty = @(); $keepDump = @()
    foreach ($n in $names) {
        try {
            # UE 5.9: describe_toolsets takes an array and omits schemas unless asked.
            $raw  = Invoke-MetaTool -Name 'describe_toolsets' -Arguments @{ toolset_names = @($n); include_schemas = $true }
            $data = Get-DescribedToolset ($raw | ConvertFrom-Json) $n
            if (-not $data.tools) {
                $skipped += $n; $empty += $n; $keepDump += $n
                Write-Info ("    {0,-60} no tools" -f $n); continue
            }
            $out += @{ Name = $n; Raw = $raw; Data = $data }
            Write-Info ("    {0,-60} {1,3} tools {2,8} chars" -f $n, @($data.tools).Count, $raw.Length)
        } catch {
            # Listed but unreadable this run (a server error or a timeout): keep
            # its earlier dump. Only toolsets the server no longer lists lose it.
            $skipped += $n; $keepDump += $n
            Write-Info ("    {0,-60} skipped: {1}" -f $n, (Get-Brief $_.Exception.Message))
        }
    }

    $topFailed = $false
    try {
        $top = Get-TopLevelTools
        if ($top) {
            $out += $top
            Write-Info ("    {0,-60} {1,3} tools {2,8} chars" -f "$TopLevelName (tools/list)", @($top.Data.tools).Count, $top.Raw.Length)
        } else {
            Write-Info ("    {0,-60} no tools besides the meta-tools" -f "$TopLevelName (tools/list)")
        }
    } catch {
        # Keep the reference usable without them, and keep their earlier dump
        $skipped += $TopLevelName; $keepDump += $TopLevelName; $topFailed = $true
        Write-Info ("    {0,-60} skipped: {1}" -f "$TopLevelName (tools/list)", (Get-Brief $_.Exception.Message))
    }
    return @{ Toolsets = $out; Skipped = $skipped; Empty = $empty; KeepDump = $keepDump; TopFailed = $topFailed }
}

function Import-FromDump {
    param([string]$DumpDir)
    $files = Sort-Ordinal @(Get-ChildItem -LiteralPath $DumpDir -Filter '*.json' -File) { $_.FullName }
    if ($files.Count -eq 0) { throw "No .json files found in $DumpDir" }
    $out = @(); $skipped = @(); $top = $null
    foreach ($f in $files) {
        $base = $f.Name.Substring(0, $f.Name.Length - 5)
        if ($base -ceq $TopLevelName) {
            try {
                $raw = [IO.File]::ReadAllText($f.FullName, [Text.Encoding]::UTF8)
                $obj = $raw | ConvertFrom-Json
                if ($obj.tools) { $top = New-TopLevelEntry @($obj.tools) $raw }
                else { $skipped += $base; Write-Info ("    {0,-60} no tools" -f $base) }
            } catch { $skipped += $base; Write-Info ("    {0,-60} skipped: {1}" -f $base, (Get-Brief $_.Exception.Message)) }
            continue
        }
        if ($base.StartsWith('_')) { continue }
        try {
            $raw  = [IO.File]::ReadAllText($f.FullName, [Text.Encoding]::UTF8)
            $data = Get-DescribedToolset ($raw | ConvertFrom-Json) $base
        } catch { $skipped += $base; Write-Info ("    {0,-60} skipped: {1}" -f $base, (Get-Brief $_.Exception.Message)); continue }
        if (-not $data.tools) { $skipped += $base; Write-Info ("    {0,-60} no tools" -f $base); continue }
        $nm = if ($data.name) { $data.name } else { $base }
        $out += @{ Name = $nm; Raw = $raw; Data = $data }
    }
    Write-Info "Loaded $($out.Count) toolsets from $DumpDir"
    if ($top) {
        $out += $top
        Write-Info "Loaded $(@($top.Data.tools).Count) top-level tools from $DumpDir"
    }
    return @{ Toolsets = $out; Skipped = $skipped; Empty = @(); KeepDump = @(); TopFailed = $false }
}

# Delete files from a previous run so none are left behind as stale.
# Returns their paths relative to $OutDir.
function Clear-Generated {
    param([string]$OutDir)
    $removed = @()
    $previous = @(Get-ChildItem -LiteralPath (Join-Path $OutDir 'toolsets') -Filter '*.md' -File) +
                @(Get-ChildItem -LiteralPath $OutDir -Filter 'INDEX.part*.md' -File) +
                @(Get-ChildItem -LiteralPath $OutDir -Filter 'ENUMS.part*.md' -File) +
                @(Get-ChildItem -LiteralPath $OutDir -Filter 'STRUCTS.md' -File) +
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
    $topRow = @($Rows | Where-Object { $_.Full -ceq $TopLevelName })
    $tsCount = @($Rows).Count - $topRow.Count
    $countLine = if ($topRow.Count -gt 0) {
        "$tsCount toolsets with $($TotalTools - $topRow[0].Count) tools, plus $($topRow[0].Count) top-level tools in ``$TopLevelName``. The number in brackets is the tool count."
    } else {
        "$tsCount toolsets, $TotalTools tools. The number in brackets is the tool count."
    }
    $topStep = if ($topRow.Count -gt 0) {
        @("4. ``$TopLevelName`` is not a toolset: call its tools by name, with no ``toolset_name``.")
    } else { @() }
    $head = @(
        '# Unreal MCP - toolset index', '',
        $countLine, '',
        '1. Find the toolset you need below.',
        '2. Read `toolsets/<full name>.md` for exact tool names and signatures.',
        '3. Call it via `call_tool` with the FULL toolset name as `toolset_name` and the short tool name as `tool_name`.') +
        $topStep + @('',
        'Use these files rather than `describe_toolsets`, whose responses with schemas can exceed client size limits. For exact schemas, call `describe_tools` with `tool_names=["<Toolset>.<Tool>", ...]`, several tools per call.', ''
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

    # Still too large: split across INDEX.partN.md files, whole rows at a
    # time. A heading is only written together with at least one of its rows,
    # and a part that starts inside a group repeats that group's heading
    # (prefix note included), marked (continued).
    $bodyLines = Get-IndexBody $Rows 0
    $groups = Split-IndexBody -Lines $bodyLines -Max ([Math]::Max($Budget - 400, 800))
    if ($groups.Count -le 1) {
        # The names-only body fits one part but not under the head text above:
        # split it into two (rarely three) roughly equal parts rather than write
        # a "part 1 of 1".
        $half = [int][Math]::Ceiling(($bodyLines -join "`n").Length / 2) + 100
        $groups = Split-IndexBody -Lines $bodyLines -Max $half
    }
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

# Write STRUCTS.md (UEFN projects only), splitting it into parts if it is
# over budget.
function Write-Structs {
    param($Structs, [hashtable]$Enums, [string]$OutDir, [int]$Budget)
    $head = @(
        '# Struct types', '',
        'A parameter whose type is one of these names takes a JSON object with these fields. `?` marks an optional field, and `= x` shows its default. Field descriptions are shortened: one ending in `...` was cut, so fetch the tool''s schema with `describe_tools`.', ''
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
                                 "A parameter whose type is one of these names takes a JSON object. Their fields are split across $($groups.Count) files, in alphabetical order. Read the one that holds the struct you need. Field descriptions are shortened: one ending in ``...`` was cut, so fetch the tool's schema with ``describe_tools``.", '') +
                               $listing) -join "`n") + "`n")
    return ,(@($mainPath) + $paths)
}

# ==========================================================================
# Main
# ==========================================================================

if ($Project) { $Project = (Resolve-Path -LiteralPath $Project).Path }

# ---- project type: UE (the 5.9 rules) or UEFN ----
$ProjectMode = $Mode.ToLowerInvariant()
if ($ProjectMode -eq 'auto') {
    $ProjectMode = if ($Project) { Get-ProjectMode $Project } else { 'unreal' }
}
$IsUefn = $ProjectMode -eq 'uefn'
$ContentRoot = if ($IsUefn -and $Project) { Get-UefnContentRoot $Project } else { $null }
$ContentRootText = if ($ContentRoot) { $ContentRoot } else { $ContentPlaceholder }
if ($IsUefn) {
    $ModePointer = $UefnPointerTemplate; $ModeRules = $UefnRulesTemplate
    $ModePython = $UefnPythonText;       $ModeQuirks = $UefnToolsetQuirks; $ModeQuirksName = 'UefnToolsetQuirks'
    $rootText = if ($ContentRoot) { $ContentRoot }
                elseif ($Project) { "not found: no single .uplugin file in the project root, so the rules show $ContentPlaceholder" }
                else { "unknown without -Project, so the rules show $ContentPlaceholder" }
    Write-Info "Project type: UEFN (content root $rootText)"
} else {
    $ModePointer = $PointerTemplate; $ModeRules = $RulesTemplate
    $ModePython = $PythonText;       $ModeQuirks = $ToolsetQuirks; $ModeQuirksName = 'ToolsetQuirks'
    Write-Info 'Project type: Unreal Engine'
}
$OutDir = if ($Out) { $Out } else { Join-Path $Project 'mcp_reference' }
New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
$OutDir = (Resolve-Path -LiteralPath $OutDir).Path
$ToolsDir = Join-Path $OutDir 'toolsets'

# ---- gather ----
$loaded = if ($FromDump) { Import-FromDump $FromDump } else { Import-FromServer }
$toolsets = $loaded.Toolsets
$skipped = $loaded.Skipped
$emptyToolsets = @($loaded.Empty)
if (@($toolsets | Where-Object { $_.Name -cne $TopLevelName }).Count -eq 0) { throw "No toolsets with tools were found." }

# ---- optional raw dump ----
$staleRaw = @(); $keptRaw = @()
if ($KeepDump -and -not $FromDump) {
    $rawDir = Join-Path $OutDir '_raw'
    New-Item -ItemType Directory -Path $rawDir -Force | Out-Null
    foreach ($ts in $toolsets) {
        Write-TextFile (Join-Path $rawDir "$($ts.Name).json") $ts.Raw
    }
    # Remove the dumps of toolsets this run did not see, so a -FromDump rebuild
    # cannot bring them back. Keep the dump of a toolset listed but not read
    # this run (no tools, often temporary, or an error) and of top-level tools
    # that could not be read: the last good dump is then still there for a
    # rebuild.
    # File names compare without case, as NTFS does: rewriting Foo.json as
    # foo.json keeps the old name, which must not then count as stale.
    $dumped = @($toolsets | ForEach-Object { $_.Name })
    foreach ($f in @(Get-ChildItem -LiteralPath $rawDir -Filter '*.json' -File)) {
        $base = $f.Name.Substring(0, $f.Name.Length - 5)
        if ($dumped -contains $base) { continue }
        if (@($loaded.KeepDump) -contains $base) { $keptRaw += $f.Name; continue }
        Remove-Item -LiteralPath $f.FullName -Force
        $staleRaw += $f.Name
    }
    Write-Info "Raw schemas saved to $rawDir"
}

# ---- generate ----
New-Item -ItemType Directory -Path $ToolsDir -Force | Out-Null
$removed = Clear-Generated $OutDir

$Enums = @{}
# Struct schemas for STRUCTS.md, collected on UEFN projects only ($null
# turns collection off, so an Unreal reference has no STRUCTS.md).
$Structs = if ($IsUefn) { New-StructTable } else { $null }
$indexRows = @()
$written = @()
$quirkOver = @()

foreach ($ts in $toolsets) {
    $full  = $ts.Name
    $tools = Sort-Ordinal @($ts.Data.tools) { $_.name }

    $lines = @()
    foreach ($t in $tools) {
        $desc = Get-OneLine $t.description
        $sig  = Get-Signature $t $Enums $Structs -FullName:($full -ceq $TopLevelName)
        if ($desc) { $lines += "- ``$sig```n  $desc" } else { $lines += "- ``$sig``" }
    }

    $tsDesc = Get-FullText $ts.Data.description
    $sigNotes = "Params marked ``?`` are optional. ``ref<X>`` means ``{`"refPath`": `"...`"}``.`n" +
                "A capitalised type outside ``ref<...>`` is an enum if ``../ENUMS.md`` lists it, otherwise a struct" +
                $(if ($IsUefn) { " in ``../STRUCTS.md``.`n" } else { ".`n" })
    $header = if ($full -ceq $TopLevelName) {
        "# $full (top-level tools)`n`n$tsDesc`n`n" +
        "These tools belong to no toolset, so ``list_toolsets`` does not show them; your client may list them itself.`n" +
        "Call one by its name directly, or via ``call_tool`` with ``tool_name`` set to the name shown below and no ``toolset_name``.`n" +
        $sigNotes +
        "For exact schemas use ``describe_tools`` with ``tool_names=[`"<ToolName>`", ...]``, several tools per call.`n`n"
    } else {
        "# $full`n`n$tsDesc`n`n" +
        "Call via ``call_tool`` with ``toolset_name=`"$full`"`` and ``tool_name`` set to the short name shown below.`n" +
        $sigNotes +
        "For exact schemas use ``describe_tools`` with ``tool_names=[`"$full.<ToolName>`", ...]``, several tools per call.`n`n"
    }

    # Toolset-specific quirks: in the single file, or for a split toolset in
    # its unsuffixed pointer file, which an agent reads before the parts (each
    # part names it). Only toolsets with quirks get the "## Tools" heading
    # that separates the quirks from the signatures. Keys match case-sensitively,
    # like the orphan check after the loop.
    $quirkSection = ''
    if (@($ModeQuirks.Keys) -ccontains $full) {
        $quirkSection = "## Known quirks`n`n" + $ModeQuirks[$full].Replace("`r`n", "`n").TrimEnd("`n") + "`n"
    }

    # Quirks do not count towards the split: a toolset that fits one file
    # without them stays one file (one read for the agent) even if its quirks
    # take it over the budget; the report lists such files separately.
    $bodyBudget = [Math]::Max($Budget - $header.Length - 200, 800)
    $groups = Split-IntoChunks -Lines $lines -Max $bodyBudget
    $plainSize = $header.Length + ($lines -join "`n").Length + 1
    if ($quirkSection -and $groups.Count -eq 1 -and $plainSize -le $Budget -and
        ($plainSize + $quirkSection.Length + "`n## Tools`n`n".Length) -gt $Budget) {
        $quirkOver += Join-Path $ToolsDir "$full.md"
    }

    $partNames = @()
    for ($i = 0; $i -lt $groups.Count; $i++) {
        $suffix = if ($groups.Count -eq 1) { '' } else { ".part$($i + 1)" }
        $fname  = "$full$suffix.md"
        $seeQuirks = if ($quirkSection) { "Known quirks for this toolset: see ``$full.md``.`n`n" } else { '' }
        $head   = if ($i -gt 0) { "# $full (part $($i + 1) of $($groups.Count))`n`n$seeQuirks" }
                  elseif ($groups.Count -eq 1 -and $quirkSection) { $header + $quirkSection + "`n## Tools`n`n" }
                  elseif ($groups.Count -eq 1) { $header }
                  else { $header + $seeQuirks }
        $path   = Join-Path $ToolsDir $fname
        Write-TextFile $path ($head + ($groups[$i] -join "`n") + "`n")
        $partNames += $fname
        $written += $path
    }

    # If a toolset was previously unsplit and now splits (or vice versa),
    # leave a pointer at the unsuffixed name so stale reads still work.
    if ($groups.Count -gt 1) {
        $ptr = Join-Path $ToolsDir "$full.md"
        $ptrQuirks = if ($quirkSection) { "`n" + $quirkSection } else { '' }
        $ptrHead = if ($full -ceq $TopLevelName) {
            "# $full (top-level tools)`n`n$tsDesc`n`n" +
            "These tools belong to no toolset: call one by its name, with no ``toolset_name``.`n`n" +
            "They are split across $($groups.Count) files. Read these instead:`n`n"
        } else { "# $full`n`nThis toolset is split across $($groups.Count) files. Read these instead:`n`n" }
        Write-TextFile $ptr ($ptrHead +
                             (($partNames | ForEach-Object { "- ``$_``" }) -join "`n") + "`n" + $ptrQuirks)
        $written += $ptr
    }

    $indexRows += @{ Full = $full; Desc = (Get-OneLine $ts.Data.description 62); Count = $tools.Count }
}

# A quirk keyed to a toolset the registry no longer has would be lost silently
$tsNames = @($toolsets | ForEach-Object { $_.Name })
$orphanQuirks = @($ModeQuirks.Keys | Where-Object { $tsNames -cnotcontains $_ })

# ---- INDEX.md (budget aware) ----
$totalTools = [int](($indexRows | ForEach-Object { $_.Count } | Measure-Object -Sum).Sum)
$written += Write-Index $indexRows $OutDir $Budget $totalTools

# ---- STRUCTS.md, UEFN only (before ENUMS.md: struct fields can use enums) ----
if ($IsUefn) { $written += Write-Structs $Structs $Enums $OutDir $Budget }

# ---- ENUMS.md (split into ENUMS.partN.md when over budget) ----
$enumIntro = 'A parameter whose type is one of these names accepts only the listed values.'
$enumTexts = @(foreach ($k in (Sort-Ordinal @($Enums.Keys))) {
    "## $k`n`n" + (($Enums[$k] | ForEach-Object { "``$_``" }) -join ', ') + "`n"
})
$enumsPath = Join-Path $OutDir 'ENUMS.md'
$single = "# Enum values`n`n$enumIntro`n`n" + ($enumTexts -join "`n")
$enumParts = @()
if ($single.Length -gt $Budget) {
    # Pack whole entries into as few parts as the budget allows, then even out
    # their sizes: an agent reads ENUMS.md plus one part, so the largest part
    # sets the cost. An entry longer than $enumMax gets a part of its own; if
    # that part exceeds the budget, the report warns about it.
    $enumMax = [Math]::Max($Budget - 200, 800)
    $enumParts = Split-IntoChunks -Lines $enumTexts -Max $enumMax
    $total = ($enumTexts | ForEach-Object { $_.Length + 1 } | Measure-Object -Sum).Sum
    $limit = [int][Math]::Ceiling($total / $enumParts.Count)
    while ($limit -lt $enumMax) {
        $even = Split-IntoChunks -Lines $enumTexts -Max $limit
        if ($even.Count -le $enumParts.Count) { $enumParts = $even; break }
        $limit += 100
    }
}
if ($enumParts.Count -le 1) {
    # Fits, or would only make one part: a split would gain nothing
    Write-TextFile $enumsPath $single
    $written += $enumsPath
} else {
    $listing = @()
    for ($i = 0; $i -lt $enumParts.Count; $i++) {
        $pn = "ENUMS.part$($i + 1).md"
        $pp = Join-Path $OutDir $pn
        Write-TextFile $pp ("# Enum values (part $($i + 1) of $($enumParts.Count))`n`n$enumIntro`n`n" + ($enumParts[$i] -join "`n"))
        $written += $pp
        $names = @($enumParts[$i] | ForEach-Object { ($_ -split "`n")[0].Substring(3) })
        $listing += "- ``$pn``: " + (($names | ForEach-Object { "``$_``" }) -join ', ')
    }
    Write-TextFile $enumsPath ("# Enum values`n`n" +
        "A parameter whose type is one of these names accepts only the values listed for it in its part file. " +
        "The values are split across $($enumParts.Count) files; find the enum below and read only its file:`n`n" +
        ($listing -join "`n") + "`n")
    $written += $enumsPath
}

# ---- RULES.md: the full rules; client rules files only point here ----
# Paths in it are relative to the project root, where the agent works
# (absolute when no -Project is given).
$rulesRef = if ($Project) { (Get-RelativePath $Project $OutDir) -replace '\\', '/' } else { $OutDir -replace '\\', '/' }
$rulesPath = Join-Path $OutDir 'RULES.md'
$hasTop = @($toolsets | Where-Object { $_.Name -ceq $TopLevelName }).Count -gt 0
$topRules = if ($hasTop) { $TopLevelRules.Replace("`r`n", "`n").TrimEnd("`n") } else { '' }
$hasSkills = @($toolsets | Where-Object { $_.Name -ceq $SkillsToolsetName }).Count -gt 0
$skillsRules = if ($hasSkills) { $SkillsRules.Replace("`r`n", "`n").TrimEnd("`n") } else { '' }
# Paths go in last, so braces in a folder name are never taken for a placeholder
$rulesText = $ModeRules.Replace("`r`n", "`n").Replace('{top-level-rules}', $topRules).Replace('{skills-rules}', $skillsRules).Replace('{python-rules}', $ModePython.Rules)
if ($IsUefn) { $rulesText = $rulesText.Replace('{content}', $ContentRootText) }
Write-TextFile $rulesPath ($rulesText.Replace('{refdir}', $rulesRef).TrimEnd("`n") + "`n")
$written += $rulesPath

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
        $made = Write-Rules $Project $refRel $keys
    }
}

# ---- report ----
$sizes = @($written | ForEach-Object { (Get-Item -LiteralPath $_).Length })
# RULES.md is a fixed template, read once per session, so it is not held to
# the per-file budget (shorten $RulesTemplate instead).
$over = @($written | Where-Object { $_ -ne $rulesPath -and $quirkOver -notcontains $_ -and (Get-Item -LiteralPath $_).Length -gt $Budget })

Write-Host "`n=== Done ==="
$topCount = @($indexRows | Where-Object { $_.Full -ceq $TopLevelName } | ForEach-Object { $_.Count })
Write-Host "  toolsets      : $(@($toolsets | Where-Object { $_.Name -cne $TopLevelName }).Count)"
Write-Host "  top-level     : $(if ($topCount.Count -gt 0) { "$($topCount[0]) tools ($TopLevelName)" } else { 'none' })"
Write-Host "  tools         : $totalTools$(if ($topCount.Count -gt 0) { " ($($totalTools - $topCount[0]) in toolsets, $($topCount[0]) top-level)" })"
Write-Host "  enum types    : $($Enums.Count)"
if ($IsUefn) { Write-Host "  struct types  : $($Structs.Count)" }
Write-Host "  project type  : $(if ($IsUefn) { "UEFN (content root $ContentRootText)" } else { 'Unreal Engine' })"
Write-Host "  files written : $($written.Count)"
Write-Host "  largest file  : $(($sizes | Measure-Object -Maximum).Maximum) chars (budget $Budget)"
Write-Host "  python        : $(if ($PythonApproved) { 'execute_python approved (-PythonApproved)' } else { 'ask before execute_python' })"
if ($skipped.Count -gt 0) { Write-Host "  skipped       : $($skipped.Count) entries with no tools or an error (listed above unless -Quiet)" }
if ($stale.Count -gt 0) {
    Write-Host "  stale removed : $($stale.Count) file(s) from a previous run"
    foreach ($name in (Sort-Ordinal $stale)) { Write-Host "    $name" }
}
if ($staleRaw.Count -gt 0) {
    Write-Host "  stale dumps   : $($staleRaw.Count) file(s) removed from _raw (not listed by the server)"
    foreach ($name in (Sort-Ordinal $staleRaw)) { Write-Host "    $name" }
}
if ($keptRaw.Count -gt 0) {
    Write-Host "  kept dumps    : $($keptRaw.Count) earlier file(s) kept in _raw (not read this run)"
    foreach ($name in (Sort-Ordinal $keptRaw)) { Write-Host "    $name" }
}
if ($emptyToolsets.Count -gt 0) {
    Write-Host "`n  WARNING: $($emptyToolsets.Count) toolset(s) listed by the server with no tools, so missing from this reference:"
    foreach ($n in $emptyToolsets) { Write-Host "    $n" }
    Write-Host "  A plugin's toolset can register empty until its own UI has loaded (Unreal Canvas's"
    Write-Host "  does until its panel attaches). Wait for it, then run the generator again."
}
if ($loaded.TopFailed) {
    Write-Host "`n  WARNING: tools/list failed, so the server's top-level tools are missing from this reference"
    Write-Host "  (the error is shown above unless -Quiet). Run the generator again once the server answers."
}
if ($over.Count -gt 0) {
    Write-Host "`n  WARNING: $($over.Count) file(s) exceed the budget:"
    foreach ($p in $over) { Write-Host ("    {0,7}  {1}" -f (Get-Item -LiteralPath $p).Length, (Split-Path $p -Leaf)) }
    Write-Host "  Each holds an item that is never cut: a toolset's full description, a single"
    Write-Host "  tool line, a single enum or a single struct. A smaller -Budget will not shrink these files."
}
if ($quirkOver.Count -gt 0) {
    Write-Host "`n  Over the budget only because of their quirks in `$$ModeQuirksName (kept as one file on purpose):"
    foreach ($p in $quirkOver) { Write-Host ("    {0,7}  {1}" -f (Get-Item -LiteralPath $p).Length, (Split-Path $p -Leaf)) }
}
if ($orphanQuirks.Count -gt 0) {
    Write-Host "`n  WARNING: quirks in `$$ModeQuirksName for toolset(s) the registry does not have (renamed or removed?):"
    foreach ($q in $orphanQuirks) { Write-Host "    $q" }
}
Write-Host "`n  Reference: $OutDir"
if ($made.Count -gt 0) {
    Write-Host "  Rules files:"
    foreach ($m in $made) { Write-Host ("    {0,-40} {1}" -f $m[0], $m[1]) }
}
if (@($made | Where-Object { $_[1] -ne 'unchanged' }).Count -gt 0) {
    Write-Host "`nNext: start a NEW chat/task in your AI client so the pointer loads,"
    Write-Host "then ask it to do something in Unreal. It should read RULES.md and"
    Write-Host "INDEX.md first, then use one describe_tools call for any schema the files leave out."
} elseif ($made.Count -gt 0) {
    Write-Host "`nThe pointer was already up to date; no restart is needed."
} else {
    Write-Host "`nNo pointer was written. Tell your AI client to read $rulesPath"
    Write-Host "before using the Unreal MCP tools."
}
