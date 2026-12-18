# Copyright 2026 DFT Games Studios. All Rights Reserved.

<#
.SYNOPSIS
    Tests the UEFN and Unreal rules of the top-level Generate-MCPReference.ps1
    without an editor.

.DESCRIPTION
    Runs the generator with -FromDump on the small UEFN 44.0 registry in
    fixtures\uefn44-dump, into temporary project folders, and checks the
    RULES.md, toolset files, STRUCTS.md and rules-file block it writes for a
    UEFN project (a .uefnproject file in the root) and for an Unreal one.
    Prints each failed check and ends with a count; the exit code is the
    number of failures.

    Run it under Windows PowerShell 5.1 and PowerShell 7:
        powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-GenerateMCPReference.ps1
        pwsh -NoProfile -File tests\Test-GenerateMCPReference.ps1

.PARAMETER Script
    The generator to test. Default: Generate-MCPReference.ps1 in the parent
    folder. Pointing it at an older copy shows the checks failing.
#>

[CmdletBinding()]
param(
    [string]$Script
)

$ErrorActionPreference = 'Stop'
# Windows PowerShell 5.1 has no $PSScriptRoot in parameter defaults
if (-not $Script) { $Script = Join-Path (Split-Path $PSScriptRoot -Parent) 'Generate-MCPReference.ps1' }
$Dump = Join-Path $PSScriptRoot 'fixtures\uefn44-dump'
$PluginName = '64a53649-2d88-4c4f-99a9-d2ba84fc582e'
$Root = Join-Path ([IO.Path]::GetTempPath()) ("mcpref-tests-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $Root | Out-Null

$script:Failures = 0
$script:Checks = 0
$script:Test = ''

function Assert-True {
    param([bool]$Condition, [string]$Message)
    $script:Checks++
    if (-not $Condition) {
        $script:Failures++
        Write-Host "  FAIL [$script:Test] $Message"
    }
}

function Assert-Contains {
    param([string]$Text, [string]$Needle, [string]$What)
    Assert-True ($Text.Contains($Needle)) "$What should contain: $Needle"
}

function Assert-NotContains {
    param([string]$Text, [string]$Needle, [string]$What)
    Assert-True (-not $Text.Contains($Needle)) "$What should not contain: $Needle"
}

function Read-Text {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    return [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
}

# A project folder holding what the generator looks at: a .uefnproject (for
# UEFN), $Plugins .uplugin files and a CLAUDE.md with the user's own text.
function New-Project {
    param([string]$Name, [switch]$Uefn, [int]$Plugins = 1, [switch]$Uproject)
    $dir = Join-Path $Root $Name
    New-Item -ItemType Directory -Path $dir | Out-Null
    if ($Uefn) { [IO.File]::WriteAllText((Join-Path $dir 'Island.uefnproject'), '{}') }
    if ($Uproject) { [IO.File]::WriteAllText((Join-Path $dir 'Game.uproject'), '{}') }
    for ($i = 0; $i -lt $Plugins; $i++) {
        $pn = if ($i -eq 0) { $PluginName } else { "extra$i" }
        [IO.File]::WriteAllText((Join-Path $dir "$pn.uplugin"), '{}')
    }
    [IO.File]::WriteAllText((Join-Path $dir 'CLAUDE.md'), "# My project`n`nOwn notes stay.`n")
    return $dir
}

# Run the generator from the fixture dump; returns its console output.
function Invoke-Generator {
    param([string]$Project, [string[]]$Extra = @(), [string]$Mode)
    $argList = @{ Project = $Project; FromDump = $Dump; Quiet = $true }
    foreach ($e in $Extra) { $argList[$e] = $true }
    if ($Mode) { $argList['Mode'] = $Mode }
    try {
        return (& $Script @argList *>&1 | Out-String)
    } catch {
        return "THREW: $($_.Exception.Message)"
    }
}

# The generated block of a rules file, or '' when there is none.
function Get-Block {
    param([string]$Text)
    $m = [regex]::Match($Text, '(?s)<!-- BEGIN unreal-mcp-reference.*?<!-- END unreal-mcp-reference -->')
    if ($m.Success) { return $m.Value }
    return ''
}

# Checks shared by every UEFN run with a content root.
function Test-UefnRules {
    param([string]$Dir, [string]$Content)
    $ref = Join-Path $Dir 'mcp_reference'
    $rules = Read-Text (Join-Path $ref 'RULES.md')
    $claude = Read-Text (Join-Path $Dir 'CLAUDE.md')
    $block = Get-Block $claude

    Assert-True ($rules.Length -gt 0) 'RULES.md is written'
    Assert-Contains $rules 'This is a UEFN project' 'RULES.md'
    Assert-Contains $rules "{`"refPath`": `"$($Content)Path/Asset.Asset`"}" 'RULES.md refPath example'
    Assert-Contains $rules "assets are under ``$Content``, not ``/Game``" 'RULES.md asset paths'
    Assert-True (-not [regex]::IsMatch($rules, '/Game/')) 'RULES.md has no /Game/ path'
    Assert-True (-not [regex]::IsMatch($block, '/Game/')) 'rules block has no /Game/ path'
    Assert-Contains $rules 'CreativeDeviceTools.CreativeDeviceSubsystem' 'RULES.md'
    Assert-Contains $rules 'SolarisEditor.VerseSourceEditorSubsystem' 'RULES.md'
    Assert-Contains $rules 'STRUCTS.md' 'RULES.md'
    # A titled object with no listed fields is in neither list: describe it
    Assert-Contains $rules 'type that neither `ENUMS.md` nor `STRUCTS.md` lists' 'RULES.md step 4'
    Assert-Contains $rules '`ListSkills`' 'RULES.md'
    Assert-NotContains $rules '{content}' 'RULES.md'
    Assert-NotContains $rules '{skills-rules}' 'RULES.md'

    # describe_toolset (singular) and execute_tool_script may be named only to
    # say they are gone
    foreach ($ln in ($rules -split "`n")) {
        if ($ln -match '`describe_toolset`|execute_tool_script') {
            Assert-True ($ln -match '\bno\b|gone') "RULES.md names a removed tool as usable: $ln"
        }
    }
    # Pre-44.0 names appear only in the Known quirks list of renamed toolsets
    $beforeQuirks = ($rules -split '## Known quirks')[0]
    foreach ($old in @('VerseToolset.VerseToolset', 'ValkyrieFortniteToolset.DeviceToolset', 'editor_toolset.toolsets.programmatic', 'ValkyrieToolset.EntityToolset')) {
        Assert-NotContains $beforeQuirks $old 'RULES.md before Known quirks'
        Assert-NotContains $block $old 'rules block'
    }
    # Every 5.9-only quirk stays out of a UEFN reference
    foreach ($ue in @('Engine.ConsoleSubsystem', 'PluginToolset.PluginToolset', 'AutomationTestToolset.AutomationTestToolset', '(5.8)')) {
        Assert-NotContains $rules $ue 'RULES.md'
    }
    $python = Read-Text (Join-Path $ref 'toolsets\editor_toolset.toolsets.python_scripting.PythonScriptingTools.md')
    Assert-True ($python.Length -gt 0) 'PythonScriptingTools file is written'
    Assert-NotContains $python 'Paper2D' 'PythonScriptingTools file (5.9 quirk)'

    Assert-True ($block.Length -gt 0) 'CLAUDE.md has the generated block'
    Assert-Contains $block '## Unreal MCP (UEFN)' 'rules block'
    Assert-Contains $block "assets are under ``$Content``" 'rules block'
    Assert-Contains $block 'mcp_reference/RULES.md' 'rules block'
    Assert-NotContains $block 'describe_toolset`' 'rules block'
    Assert-Contains $claude 'Own notes stay.' 'CLAUDE.md'

    $structs = Read-Text (Join-Path $ref 'STRUCTS.md')
    Assert-Contains $structs '## AssetSearchFilter' 'STRUCTS.md'
    Assert-Contains $structs '- `assetType?: ref<Object> = null`' 'STRUCTS.md'

    $asset = Read-Text (Join-Path $ref 'toolsets\EditorToolset.AssetToolset.md')
    Assert-Contains $asset 'otherwise a struct in `../STRUCTS.md`' 'AssetToolset file'
    Assert-Contains $asset '/Script/Engine.StaticMesh' 'AssetToolset quirks'
    Assert-NotContains $asset '/Game/' 'AssetToolset file'
    $verse = Read-Text (Join-Path $ref 'toolsets\SolarisEditor.VerseSourceEditorSubsystem.md')
    Assert-Contains $verse '`GetLastBuildDiagnostics`' 'Verse toolset quirks'
    $object = Read-Text (Join-Path $ref 'toolsets\EditorToolset.ObjectToolset.md')
    Assert-NotContains $object '/Game/' 'ObjectToolset file'
    Assert-NotContains $object '(5.8)' 'ObjectToolset file'
}

try {
    # ---- UEFN project, asking before execute_python ----
    $script:Test = 'uefn'
    $d = New-Project 'uefn' -Uefn
    $out = Invoke-Generator $d
    Assert-NotContains $out 'THREW' 'output'
    Test-UefnRules $d "/$PluginName/"
    $rules = Read-Text (Join-Path $d 'mcp_reference\RULES.md')
    Assert-Contains $rules 'Ask the user before using it' 'RULES.md'
    Assert-Contains $out 'project type  : UEFN' 'output'
    # Every UEFN quirk key matches a fixture toolset, and no 5.9 key is checked
    Assert-NotContains $out 'WARNING: quirks in' 'output'

    # ---- UEFN project with -PythonApproved ----
    $script:Test = 'uefn-approved'
    $d = New-Project 'uefn-approved' -Uefn
    $out = Invoke-Generator $d @('PythonApproved')
    Test-UefnRules $d "/$PluginName/"
    $rules = Read-Text (Join-Path $d 'mcp_reference\RULES.md')
    $block = Get-Block (Read-Text (Join-Path $d 'CLAUDE.md'))
    Assert-Contains $rules 'This project approved `execute_python`' 'RULES.md'
    Assert-Contains $block 'so do not ask first' 'rules block'

    # ---- Special characters in the project path ----
    $script:Test = 'uefn-odd-path'
    $d = New-Project "odd [dir] it's `$x & {refdir} 100%" -Uefn
    $out = Invoke-Generator $d
    Assert-NotContains $out 'THREW' 'output'
    Test-UefnRules $d "/$PluginName/"

    # ---- UEFN project without a single .uplugin: placeholder root ----
    foreach ($n in @(0, 2)) {
        $script:Test = "uefn-$n-plugins"
        $d = New-Project "uefn-$n-plugins" -Uefn -Plugins $n
        $out = Invoke-Generator $d
        Assert-NotContains $out 'THREW' 'output'
        $rules = Read-Text (Join-Path $d 'mcp_reference\RULES.md')
        Assert-Contains $rules 'assets are under `/<project plugin name>/`' 'RULES.md'
        Assert-NotContains $rules "/$PluginName/" 'RULES.md'
        Assert-Contains $out '/<project plugin name>/' 'output'
    }

    # ---- Unreal project: the UE 5.9 rules ----
    $script:Test = 'unreal'
    $d = New-Project 'unreal' -Uproject -Plugins 0
    $out = Invoke-Generator $d
    Assert-NotContains $out 'THREW' 'output'
    $ref = Join-Path $d 'mcp_reference'
    $rules = Read-Text (Join-Path $ref 'RULES.md')
    $block = Get-Block (Read-Text (Join-Path $d 'CLAUDE.md'))
    Assert-Contains $rules '{"refPath": "/Game/Path/Asset.Asset"}' 'RULES.md'
    Assert-Contains $rules '(singular) on UE 5.9.' 'RULES.md'
    Assert-Contains $rules '`ListSkills`' 'RULES.md'
    Assert-NotContains $rules 'UEFN' 'RULES.md'
    Assert-NotContains $rules 'STRUCTS' 'RULES.md'
    Assert-Contains $block '## Unreal MCP (UE 5.9)' 'rules block'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $ref 'STRUCTS.md'))) 'no STRUCTS.md for Unreal'
    $asset = Read-Text (Join-Path $ref 'toolsets\EditorToolset.AssetToolset.md')
    Assert-Contains $asset 'otherwise a struct.' 'AssetToolset file'
    $object = Read-Text (Join-Path $ref 'toolsets\EditorToolset.ObjectToolset.md')
    Assert-Contains $object '(5.8) **`values`**' 'ObjectToolset file (5.9 quirks)'
    Assert-Contains $out 'project type  : Unreal Engine' 'output'

    # ---- A .uplugin alone does not make a UEFN project ----
    $script:Test = 'unreal-with-plugin'
    $d = New-Project 'unreal-with-plugin'
    $null = Invoke-Generator $d
    $rules = Read-Text (Join-Path $d 'mcp_reference\RULES.md')
    Assert-Contains $rules '/Game/Path/Asset.Asset' 'RULES.md'

    # ---- No agent skills toolset: no ListSkills paragraph ----
    $script:Test = 'no-skills'
    $d = New-Project 'no-skills' -Uefn
    $noSkills = Join-Path $Root 'dump-no-skills'
    New-Item -ItemType Directory -Path $noSkills | Out-Null
    Get-ChildItem -LiteralPath $Dump -Filter '*.json' | Where-Object { $_.Name -ne 'ToolsetRegistry.AgentSkillToolset.json' } |
        Copy-Item -Destination $noSkills
    $saved = $Dump; $Dump = $noSkills
    $null = Invoke-Generator $d
    $Dump = $saved
    $rules = Read-Text (Join-Path $d 'mcp_reference\RULES.md')
    Assert-True ($rules.Length -gt 0) 'RULES.md is written'
    Assert-NotContains $rules 'ListSkills' 'RULES.md'
    Assert-NotContains $rules '{skills-rules}' 'RULES.md'

    # ---- A file of the user's beside STRUCTS.md survives ----
    $script:Test = 'own-file'
    $d = New-Project 'own-file' -Uefn
    New-Item -ItemType Directory -Path (Join-Path $d 'mcp_reference') | Out-Null
    [IO.File]::WriteAllText((Join-Path $d 'mcp_reference\STRUCTS_notes.md'), 'mine')
    $null = Invoke-Generator $d
    Assert-True (Test-Path -LiteralPath (Join-Path $d 'mcp_reference\STRUCTS_notes.md')) 'STRUCTS_notes.md kept'

    # ---- -Mode overrides detection, both ways ----
    $script:Test = 'mode-uefn'
    $d = New-Project 'mode-uefn'
    $null = Invoke-Generator $d -Mode 'UEFN'
    Test-UefnRules $d "/$PluginName/"

    $script:Test = 'mode-unreal'
    $d = New-Project 'mode-unreal' -Uefn
    $null = Invoke-Generator $d -Mode 'Unreal'
    $rules = Read-Text (Join-Path $d 'mcp_reference\RULES.md')
    Assert-Contains $rules '/Game/Path/Asset.Asset' 'RULES.md'

    # ---- Switching a folder from UEFN to Unreal removes STRUCTS.md ----
    $script:Test = 'switch'
    $d = New-Project 'switch' -Uefn
    $null = Invoke-Generator $d
    Remove-Item -LiteralPath (Join-Path $d 'Island.uefnproject')
    $out = Invoke-Generator $d
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $d 'mcp_reference\STRUCTS.md'))) 'STRUCTS.md removed'
    $block = Get-Block (Read-Text (Join-Path $d 'CLAUDE.md'))
    Assert-Contains $block '## Unreal MCP (UE 5.9)' 'rules block'
    Assert-NotContains $block 'UEFN' 'rules block'

    # ---- Toolsets new in 5.9, ue6-main and UEFN 44.10 land in named groups ----
    $script:Test = 'release-groups'
    $d = New-Project 'release-groups' -Uproject -Plugins 0
    $release = Join-Path $Root 'dump-release'
    New-Item -ItemType Directory -Path $release | Out-Null
    Copy-Item -Path (Join-Path $Dump '*.json') -Destination $release
    $expected = [ordered]@{
        'AnimBlueprintToolset.AnimBlueprintDslToolset'                 = 'Animation and Sequencer'
        'CustomizableObjectEditor.CustomizableObjectScriptingSubsystem' = 'Skeletal meshes and characters'
        'EaseCurveTool.EaseCurveToolSubsystem'                         = 'Animation and Sequencer'
        'Engine.ConsoleSubsystem'                                      = 'Testing, debugging, capture and profiling'
        'Engine.LogSubsystem'                                          = 'Testing, debugging, capture and profiling'
        'Engine.WorldPartitionBlueprintLibrary'                        = 'Editor, assets and levels'
        'IKRigEditor.IKRetargetEvaluationToolset'                      = 'Animation and Sequencer'
        'IKRigEditor.IKRigToolset'                                     = 'Animation and Sequencer'
        'RewindDebuggerVLogToolset.RewindDebuggerVLogToolset'           = 'Testing, debugging, capture and profiling'
        'RewindDebuggerToolset.RewindDebuggerToolset'                  = 'Testing, debugging, capture and profiling'
        'ShellToolset.ShellToolset'                                    = 'Project, plugins and source control'
        'SkeletalMeshEditor.SkeletalMeshEditorSubsystem'               = 'Skeletal meshes and characters'
        'SkeletalMeshModelingTools.SkeletalMeshConversionSubsystem'    = 'Skeletal meshes and characters'
        'UnrealEd.EditorActorSubsystem'                                = 'Editor, assets and levels'
        'WidgetExecutor.WidgetExecutorSubsystem'                       = 'UI (UMG, Slate, CommonUI)'
        # Listed by the ue6-main server (EntitySequencerEditor and GameplayCamerasEditor also by UEFN 44.10)
        'ArtifactInstallerUI.ArtifactInstallerSubsystem'               = 'Project, plugins and source control'
        'AssetTools.AssetPathLibrary'                                  = 'Editor, assets and levels'
        'BehaviorTreeEditor.BehaviorTreeEditingSubsystem'              = 'Game AI, navigation and logic'
        'ChaosVDToolset.ChaosVDNavigationToolset'                      = 'Testing, debugging, capture and profiling'
        'ChaosVDToolset.ChaosVDToolset'                                = 'Testing, debugging, capture and profiling'
        'ChaosVDToolset.ChaosVDViewToolset'                            = 'Testing, debugging, capture and profiling'
        'CommonUIDebugging.CommonUIDebuggerSubsystem'                  = 'UI (UMG, Slate, CommonUI)'
        'Engine.NetworkReplicationSubsystem'                           = 'Testing, debugging, capture and profiling'
        'EntitySequencerEditor.MovieSceneVerseEventSectionExtensions'  = 'Animation and Sequencer'
        'GameProjectGeneration.NativeClassEditorSubsystem'             = 'Project, plugins and source control'
        'GameplayCamerasEditor.GameplayCamerasEditorSubsystem'         = 'Animation and Sequencer'
        'GameplayDebuggerEditor.GameplayDebuggerToolset'               = 'Testing, debugging, capture and profiling'
        'LogVisualizer.LogVisualizerSubsystem'                         = 'Testing, debugging, capture and profiling'
        'MarkingMenus.MarkingMenusEditorSubsystem'                     = 'Editor, assets and levels'
        'NavigationSystemEditor.NavigationEditorSubsystem'             = 'Game AI, navigation and logic'
        'PoseSearchEditor.PoseSearchDebuggerEditorSubsystem'           = 'Animation and Sequencer'
        'UMGWidgetPreview.WidgetPreviewEditorSubsystem'                = 'UI (UMG, Slate, CommonUI)'
        'UMSLEditor.MaterialUMSLToolset'                               = 'Editor, assets and levels'
        # Listed by UEFN 44.10 only
        'CaptureManagerDeviceBlueprint.CaptureManagerDeviceBlueprintLibrary' = 'Animation and Sequencer'
        'CaptureManagerIngestBlueprint.CaptureManagerIngestBlueprintLibrary' = 'Animation and Sequencer'
        'FortMcpBackendToolset.FortMcpBackendToolset'                  = 'Fortnite islands, devices and sessions'
    }
    # A one-tool dump per toolset, named as the generator expects
    foreach ($name in $expected.Keys) {
        $json = @{ toolsets = @{ $name = @{ name = $name; version = '1.0'; description = "Fixture for $name."
                    tools = @(@{ name = "$name.Ping"; description = 'Does nothing.'
                                 inputSchema = @{ type = 'object'; additionalProperties = $false } }) } }
                   errors = @{} } | ConvertTo-Json -Depth 10
        [IO.File]::WriteAllText((Join-Path $release "$name.json"), $json)
    }
    $saved = $Dump; $Dump = $release
    $out = Invoke-Generator $d
    $Dump = $saved
    Assert-NotContains $out 'THREW' 'output'
    $ref = Join-Path $d 'mcp_reference'
    $index = (Get-ChildItem -LiteralPath $ref -Filter 'INDEX*.md' | Sort-Object Name | ForEach-Object { Read-Text $_.FullName }) -join "`n"
    Assert-NotContains $index '## Other' 'index'
    # The group each toolset is listed under: the last group heading above it
    $group = ''; $found = @{}
    foreach ($ln in ($index -split "`n")) {
        if ($ln -match '^## (.+?)( \(continued\))?\s*$') { $group = $Matches[1] }
        elseif ($ln -match '^- `([^`]+)`') { $found[$Matches[1]] = $group }
    }
    foreach ($name in $expected.Keys) {
        Assert-True ($found[$name] -eq $expected[$name]) "$name should be under '$($expected[$name])', is under '$($found[$name])'"
    }
    # The console quirk moved with the toolset
    $console = Read-Text (Join-Path $ref 'toolsets\Engine.ConsoleSubsystem.md')
    Assert-Contains $console 'runs in the **editor** world' 'Engine.ConsoleSubsystem quirks'
    # Its key matches a toolset, so it is not reported as unmatched
    Assert-Contains $out 'WARNING: quirks in' 'output (other 5.9 keys are unmatched here)'
    Assert-True (-not [regex]::IsMatch($out, '(?m)^\s+Engine\.ConsoleSubsystem\s*$')) 'Engine.ConsoleSubsystem quirk key is matched'
} finally {
    Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ("{0} of {1} checks failed ({2})" -f $script:Failures, $script:Checks, $PSVersionTable.PSEdition)
exit $script:Failures
