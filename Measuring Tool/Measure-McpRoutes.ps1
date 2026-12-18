# Copyright 2026 DFT Games Studios. All Rights Reserved.
# Measures the sizes (in characters) of the MCP meta-tool responses an agent
# reads on the live-discovery route, plus the reference route's describe_tools
# call, for the task in the README's "Is it worth it on 5.9?". It connects the
# same way as Generate-MCPReference.ps1 but sends the agent's calls, not the
# generator's. Read-only. Re-run after each engine update.
param([string]$Url = 'http://127.0.0.1:8000/mcp')
$ErrorActionPreference = 'Stop'
$script:Session = $null

function Invoke-Mcp {
    param([string]$Body, [switch]$ReturnHeaders)
    $headers = @{ Accept = 'application/json, text/event-stream' }
    if ($script:Session) { $headers['Mcp-Session-Id'] = $script:Session }
    $r = Invoke-WebRequest -Uri $Url -Method Post -Body $Body -ContentType 'application/json' -Headers $headers -UseBasicParsing -TimeoutSec 180
    if ($ReturnHeaders) { return $r }
    $text = [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray())
    if ($text -match '(?m)^\s*data:\s*') {
        $text = (($text -split "`r?`n" | Where-Object { $_ -match '^\s*data:\s*' } | ForEach-Object { $_ -replace '^\s*data:\s*', '' }) -join '')
    }
    return $text
}

$init = '{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"mcp-route-measure","version":"1.0"}}}'
$r = Invoke-Mcp -Body $init -ReturnHeaders
$sid = $r.Headers['Mcp-Session-Id']; if (-not $sid) { $sid = $r.Headers['mcp-session-id'] }
if ($sid -is [array]) { $sid = $sid[0] }
$script:Session = $sid
try { Invoke-Mcp -Body '{"jsonrpc":"2.0","method":"notifications/initialized","params":{}}' | Out-Null } catch { }

function Measure-Meta {
    param([string]$Label, [string]$Name, [string]$ArgJson)
    $body = '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"' + $Name + '","arguments":' + $ArgJson + '}}'
    $obj = (Invoke-Mcp -Body $body) | ConvertFrom-Json
    if ($obj.error) { throw "$Name error: $($obj.error | ConvertTo-Json -Compress)" }
    $len = (@($obj.result.content | ForEach-Object { $_.text }) -join '').Length
    "{0,-48} {1,7}" -f $Label, $len
    return
}

$ts = '"EditorToolset.MaterialToolset","EditorToolset.ObjectToolset","EditorToolset.AssetToolset"'
$six = '"EditorToolset.MaterialToolset.CreateMaterial","EditorToolset.MaterialToolset.AddExpression","EditorToolset.MaterialToolset.ConnectToOutput","EditorToolset.MaterialToolset.Recompile","EditorToolset.ObjectToolset.SetProperties","EditorToolset.AssetToolset.SaveAsset"'
$five = '"EditorToolset.MaterialToolset.CreateMaterial","EditorToolset.MaterialToolset.ConnectToOutput","EditorToolset.MaterialToolset.Recompile","EditorToolset.ObjectToolset.SetProperties","EditorToolset.AssetToolset.SaveAsset"'

Measure-Meta 'list_toolsets'                              'list_toolsets'      '{}'
Measure-Meta 'describe_toolsets (3, no schemas)'          'describe_toolsets'  ('{"toolset_names":[' + $ts + ']}')
Measure-Meta 'describe_tools (6 tools, live route)'       'describe_tools'     ('{"tool_names":[' + $six + ']}')
Measure-Meta 'describe_tools (5 tools, reference route)'  'describe_tools'     ('{"tool_names":[' + $five + ']}')
