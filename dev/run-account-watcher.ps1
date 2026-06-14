<#
.SYNOPSIS
Multi-account launcher for Sellfile Creator.

.DESCRIPTION
Reads local account aliases from .env, matches the live RSL Helper WebSocket
snapshot to a local um*_RslHelper.db where possible, and launches the DB watcher
with an account-specific browser profile so Sellfile Creator autosaves stay
separate per account.
#>
param(
    [string]$AccountId,
    [string]$EnvPath = (Join-Path (Split-Path -Parent $PSScriptRoot) '.env'),
    [string]$ConfigDir = (Join-Path $env:APPDATA 'RslHelper\Config'),
    [string]$AppEntryPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'SellfileCreator.html'),
    [string]$RslHelperEndpoint = 'ws://localhost:8080/',
    [int]$Port = 8765,
    [string]$BrowserExe,
    [switch]$SkipLiveDetect,
    [switch]$NoPrompt,
    [switch]$DryRun
)

Set-StrictMode -Version Latest

function Write-Info {
    param([string]$Message)
    Write-Host "[AccountWatcher] $Message" -ForegroundColor Cyan
}

function Write-Warn {
    param([string]$Message)
    Write-Host "[AccountWatcher] WARN: $Message" -ForegroundColor Yellow
}

function Read-DotEnv {
    param([string]$Path)

    $result = @{}
    if (-not (Test-Path -LiteralPath $Path)) {
        Write-Warn ".env not found at $Path; account names will fall back to um ids."
        return $result
    }

    foreach ($line in Get-Content -LiteralPath $Path) {
        if ($line -match '^\s*#' -or [string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line -notmatch '^\s*(?<key>[A-Za-z_][A-Za-z0-9_]*)\s*=\s*(?<value>.*)\s*$') { continue }
        $key = $matches['key']
        $value = $matches['value'].Trim()
        if ($value.Length -ge 2) {
            $first = $value[0]
            $last = $value[$value.Length - 1]
            if (($first -eq '"' -and $last -eq '"') -or ($first -eq "'" -and $last -eq "'")) {
                $value = $value.Substring(1, $value.Length - 2)
            }
        }
        $result[$key] = $value
    }
    return $result
}

function Get-AccountAliases {
    param([hashtable]$Env)

    $aliases = @{}
    if ($Env.ContainsKey('SFC_ACCOUNT_MAP_JSON') -and -not [string]::IsNullOrWhiteSpace($Env['SFC_ACCOUNT_MAP_JSON'])) {
        try {
            $json = $Env['SFC_ACCOUNT_MAP_JSON'] | ConvertFrom-Json
            foreach ($property in $json.PSObject.Properties) {
                $accountId = [string]$property.Name
                $value = $property.Value
                $aliases[$accountId] = [pscustomobject]@{
                    AccountId   = $accountId
                    PlayerId    = [string]$value.playerId
                    DisplayName = [string]$value.displayName
                }
            }
            return $aliases
        } catch {
            Write-Warn "Could not parse SFC_ACCOUNT_MAP_JSON: $_"
        }
    }

    foreach ($key in $Env.Keys) {
        if ($key -notmatch '^SFC_ACCOUNT_(UM[0-9]+)_RSL_HELPER_ID$') { continue }
        $prefix = $matches[1]
        $accountId = $Env[$key]
        $aliases[$accountId] = [pscustomobject]@{
            AccountId   = $accountId
            PlayerId    = $Env["SFC_ACCOUNT_${prefix}_PLAYER_ID"]
            DisplayName = $Env["SFC_ACCOUNT_${prefix}_DISPLAY_NAME"]
        }
    }
    return $aliases
}

function Get-AccountSlug {
    param([string]$DisplayName, [string]$AccountId)

    $base = if ([string]::IsNullOrWhiteSpace($DisplayName)) { $AccountId } else { $DisplayName }
    $base = $base.Replace('[', '').Replace(']', '-')
    $slug = [regex]::Replace($base, '[^A-Za-z0-9]+', '-')
    $slug = [regex]::Replace($slug, '-+', '-').Trim('-')
    if ([string]::IsNullOrWhiteSpace($slug)) { return $AccountId }
    return $slug
}

function Get-HelperSellfilePath {
    param([string]$ConfigDir, [string]$AccountId)

    $iniPath = Join-Path $ConfigDir "${AccountId}_RSLHelper.ini"
    if (-not (Test-Path -LiteralPath $iniPath)) { return $null }

    $lines = Get-Content -LiteralPath $iniPath
    $jsonLine = $lines | Where-Object { $_ -match '^AutoSellFileNameJson=' } | Select-Object -First 1
    if ($jsonLine) { return ($jsonLine -replace '^AutoSellFileNameJson=', '').Trim() }

    $legacyLine = $lines | Where-Object { $_ -match '^AutoSellFileName=' } | Select-Object -First 1
    if ($legacyLine) { return ($legacyLine -replace '^AutoSellFileName=', '').Trim() }
    return $null
}

function Get-SandboxSellfilePath {
    param(
        [string]$RepoRoot,
        [string]$DisplayName,
        [string]$AccountId
    )

    $sandboxDir = Join-Path $RepoRoot 'sandbox\account-sellfiles'
    if (-not (Test-Path -LiteralPath $sandboxDir)) { return $null }
    $slug = Get-AccountSlug -DisplayName $DisplayName -AccountId $AccountId
    $match = Get-ChildItem -LiteralPath $sandboxDir -Filter "$slug*.hsf" -File -ErrorAction SilentlyContinue |
        Sort-Object Name |
        Select-Object -First 1
    if ($match) { return $match.FullName }
    return $null
}

function Get-DbSignatures {
    param([string[]]$DbPaths)

    if (-not $DbPaths -or $DbPaths.Count -eq 0) { return @() }
    $python = Get-Command python -ErrorAction SilentlyContinue
    if (-not $python) {
        Write-Warn 'Python was not found; automatic DB signature matching is disabled.'
        return @()
    }

    $scriptPath = Join-Path $PSScriptRoot 'account-db-signature.py'
    $jsonLines = & $python.Source $scriptPath @DbPaths
    $jsonText = ($jsonLines | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }) -join [Environment]::NewLine
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($jsonText)) {
        Write-Warn 'DB signature helper failed; falling back to manual account selection.'
        return @()
    }

    return @(ConvertFrom-Json -InputObject $jsonText)
}

function Get-ArrayCount {
    param($Value)

    if ($null -eq $Value) { return 0 }
    if ($Value -is [array]) { return $Value.Count }
    if ($Value -is [System.Collections.ICollection]) { return $Value.Count }
    return 1
}

function Get-LiveRslHelperSignature {
    param([string]$Endpoint, [int]$TimeoutSeconds = 8)

    $counts = @{}
    $ws = [System.Net.WebSockets.ClientWebSocket]::new()
    $cts = [System.Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($TimeoutSeconds))
    try {
        [void]$ws.ConnectAsync([Uri]$Endpoint, $cts.Token).GetAwaiter().GetResult()
        $request = '{"jsonrpc":"2.0","id":1,"method":"requestSfcSync","params":{}}'
        $requestBytes = [System.Text.Encoding]::UTF8.GetBytes($request)
        [void]$ws.SendAsync(
            [ArraySegment[byte]]::new($requestBytes),
            [System.Net.WebSockets.WebSocketMessageType]::Text,
            $true,
            $cts.Token
        ).GetAwaiter().GetResult()

        while (-not $cts.IsCancellationRequested) {
            $buffer = [byte[]]::new(65536)
            $segment = [ArraySegment[byte]]::new($buffer)
            $messageBytes = [System.Collections.Generic.List[byte]]::new()
            do {
                $result = $ws.ReceiveAsync($segment, $cts.Token).GetAwaiter().GetResult()
                if ($result.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) { break }
                for ($idx = 0; $idx -lt $result.Count; $idx++) {
                    $messageBytes.Add($buffer[$idx])
                }
            } while (-not $result.EndOfMessage)

            if ($result.MessageType -ne [System.Net.WebSockets.WebSocketMessageType]::Text) { continue }
            $text = [System.Text.Encoding]::UTF8.GetString($messageBytes.ToArray())
            if ([string]::IsNullOrWhiteSpace($text)) { continue }

            try { $message = $text | ConvertFrom-Json } catch { continue }
            if (-not $message.PSObject.Properties['method']) { continue }
            switch ($message.method) {
                'artifacts'      { $counts['artifacts'] = Get-ArrayCount $message.params.artifacts }
                'inboxArtifacts' { $counts['inboxArtifacts'] = Get-ArrayCount $message.params.inboxArtifacts }
                'champions'      { $counts['champions'] = Get-ArrayCount $message.params.champions }
                'lastUsed'       { $counts['lastUsed'] = Get-ArrayCount $message.params.lastUsed }
            }
            if ($counts.ContainsKey('artifacts') -and $counts.ContainsKey('inboxArtifacts') -and $counts.ContainsKey('champions')) {
                break
            }
        }
    } catch {
        Write-Warn "Could not read live RSL Helper endpoint ${Endpoint}: $_"
        return $null
    } finally {
        try { $ws.Dispose() } catch {}
        try { $cts.Dispose() } catch {}
    }

    if (-not $counts.ContainsKey('artifacts') -and -not $counts.ContainsKey('champions')) { return $null }
    return [pscustomobject]@{
        artifacts      = if ($counts.ContainsKey('artifacts')) { $counts['artifacts'] } else { $null }
        inboxArtifacts = if ($counts.ContainsKey('inboxArtifacts')) { $counts['inboxArtifacts'] } else { $null }
        champions      = if ($counts.ContainsKey('champions')) { $counts['champions'] } else { $null }
        lastUsed       = if ($counts.ContainsKey('lastUsed')) { $counts['lastUsed'] } else { $null }
    }
}

function Get-FreePort {
    param([int]$PreferredPort)

    for ($candidate = $PreferredPort; $candidate -le ($PreferredPort + 100); $candidate++) {
        $listener = $null
        try {
            $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $candidate)
            $listener.Start()
            return $candidate
        } catch {
            continue
        } finally {
            if ($listener) { $listener.Stop() }
        }
    }
    throw "No free localhost port found from $PreferredPort to $($PreferredPort + 100)."
}

function Select-AccountRow {
    param($Rows, $PreferredAccountId)

    if ($PreferredAccountId) {
        $explicit = $Rows | Where-Object { $_.AccountId -eq $PreferredAccountId } | Select-Object -First 1
        if ($explicit) { return $explicit }
        Write-Warn "Requested account id '$PreferredAccountId' was not found."
    }

    Write-Host ''
    Write-Host 'Select account:' -ForegroundColor Cyan
    for ($idx = 0; $idx -lt $Rows.Count; $idx++) {
        $row = $Rows[$idx]
        $display = if ($row.DisplayName) { $row.DisplayName } else { $row.AccountId }
        $player = if ($row.PlayerId) { " | player $($row.PlayerId)" } else { '' }
        $stats = "gear $($row.Artifacts), inbox $($row.InboxArtifacts), champs $($row.Champions)"
        Write-Host ("[{0}] {1} | {2}{3} | {4}" -f ($idx + 1), $display, $row.AccountId, $player, $stats)
    }

    while ($true) {
        $selection = Read-Host 'Account number (Enter cancels)'
        if ([string]::IsNullOrWhiteSpace($selection)) { return $null }
        $parsed = 0
        if ([int]::TryParse($selection, [ref]$parsed) -and $parsed -ge 1 -and $parsed -le $Rows.Count) {
            return $Rows[$parsed - 1]
        }
    }
}

$repoRoot = Split-Path -Parent $PSScriptRoot
$envValues = Read-DotEnv -Path $EnvPath
$aliases = Get-AccountAliases -Env $envValues

if (-not (Test-Path -LiteralPath $ConfigDir)) {
    throw "RSL Helper config directory not found: $ConfigDir"
}

$dbFiles = Get-ChildItem -LiteralPath $ConfigDir -Filter 'um*_RslHelper.db' -File |
    Sort-Object LastWriteTime -Descending
if (-not $dbFiles) {
    throw "No um*_RslHelper.db files found in $ConfigDir"
}

$signatures = Get-DbSignatures -DbPaths @($dbFiles.FullName)
$rows = foreach ($sig in $signatures) {
    if ($null -eq $sig) { continue }
    if ($sig.PSObject.Properties.Match('error').Count -gt 0) { continue }
    $alias = $aliases[$sig.accountId]
    $displayName = if ($alias) { $alias.DisplayName } else { $sig.accountId }
    $playerId = if ($alias) { $alias.PlayerId } else { $null }
    [pscustomobject]@{
        AccountId          = [string]$sig.accountId
        PlayerId           = $playerId
        DisplayName        = $displayName
        DbPath             = [string]$sig.path
        Artifacts          = $sig.artifacts
        InboxArtifacts     = if ($null -eq $sig.inboxArtifacts) { 0 } else { $sig.inboxArtifacts }
        Champions          = $sig.champions
        HelperSellfilePath = Get-HelperSellfilePath -ConfigDir $ConfigDir -AccountId $sig.accountId
        SandboxSellfilePath = Get-SandboxSellfilePath -RepoRoot $repoRoot -DisplayName $displayName -AccountId $sig.accountId
    }
}

if (-not $rows) {
    throw 'No readable account DB signatures were produced.'
}

$selected = $null
if ($AccountId) {
    $selected = $rows | Where-Object { $_.AccountId -eq $AccountId } | Select-Object -First 1
    if ($selected) {
        Write-Info "Using requested account: $($selected.DisplayName) ($($selected.AccountId))"
    } else {
        Write-Warn "Requested account id '$AccountId' was not found."
    }
}

if (-not $selected -and -not $SkipLiveDetect) {
    Write-Info "Reading live RSL Helper snapshot from $RslHelperEndpoint"
    $live = Get-LiveRslHelperSignature -Endpoint $RslHelperEndpoint
    if ($live) {
        Write-Info "Live snapshot: gear $($live.artifacts), inbox $($live.inboxArtifacts), champs $($live.champions)"
        $matches = @($rows | Where-Object {
            $_.Artifacts -eq $live.artifacts -and
            $_.InboxArtifacts -eq $live.inboxArtifacts -and
            $_.Champions -eq $live.champions
        })
        if ($matches.Count -eq 1) {
            $selected = $matches[0]
            Write-Info "Auto-selected account: $($selected.DisplayName) ($($selected.AccountId))"
        } elseif ($matches.Count -gt 1) {
            Write-Warn 'Live snapshot matched more than one DB; manual selection required.'
        } else {
            Write-Warn 'Live snapshot did not match a known DB; manual selection required.'
        }
    }
}

if (-not $selected) {
    if ($NoPrompt) {
        Write-Warn 'No account selected and -NoPrompt was set. Exiting without launching Sellfile Creator.'
        exit 1
    }
    $selected = Select-AccountRow -Rows @($rows) -PreferredAccountId $null
    if (-not $selected) {
        Write-Warn 'No account selected. Exiting without launching Sellfile Creator.'
        exit 1
    }
}

$profileDir = Join-Path $repoRoot (Join-Path '.local-browser-profiles' $selected.AccountId)
$exportDir = Join-Path $repoRoot 'sandbox\exports'
$outputPath = Join-Path $exportDir "$($selected.AccountId)-exported-sellfile.hsf"
$resolvedPort = Get-FreePort -PreferredPort $Port

Write-Host ''
Write-Host 'Selected account' -ForegroundColor Cyan
Write-Host ("  Name:       {0}" -f $selected.DisplayName)
Write-Host ("  RSL ID:     {0}" -f $selected.AccountId)
Write-Host ("  Player ID:  {0}" -f $(if ($selected.PlayerId) { $selected.PlayerId } else { '<unknown>' }))
Write-Host ("  DB:         {0}" -f $selected.DbPath)
Write-Host ("  Helper HSF: {0}" -f $(if ($selected.HelperSellfilePath) { $selected.HelperSellfilePath } else { '<not configured>' }))
Write-Host ("  Sandbox:    {0}" -f $(if ($selected.SandboxSellfilePath) { $selected.SandboxSellfilePath } else { '<missing>' }))
Write-Host ("  Output HSF: {0}" -f $outputPath)
Write-Host ("  Profile:    {0}" -f $profileDir)
Write-Host ("  Port:       {0}" -f $resolvedPort)

if ($selected.HelperSellfilePath) {
    $leaf = [System.IO.Path]::GetFileNameWithoutExtension($selected.HelperSellfilePath)
    $slug = Get-AccountSlug -DisplayName $selected.DisplayName -AccountId $selected.AccountId
    if ($leaf -notlike "*$($selected.AccountId)*" -and $leaf -notlike "*$slug*") {
        Write-Warn "Helper sellfile name is not account-qualified. Use the sandbox copy as the safe naming target before changing Helper settings."
    }
}
if (-not $selected.SandboxSellfilePath) {
    Write-Warn 'No sandbox sellfile copy was found for this account.'
}

if ($DryRun) {
    Write-Info 'Dry run: not launching account-scoped DB watcher.'
    exit 0
}

New-Item -ItemType Directory -Force -Path $exportDir | Out-Null

$watcherScript = Join-Path $PSScriptRoot 'run-db-watcher.ps1'
$watcherArgs = @(
    '-NoProfile',
    '-ExecutionPolicy', 'Bypass',
    '-File', $watcherScript,
    '-AppEntryPath', $AppEntryPath,
    '-WatchGearDb',
    '-GearDbPath', $selected.DbPath,
    '-Port', [string]$resolvedPort,
    '-OutputPath', $outputPath,
    '-BrowserUserDataDir', $profileDir
)
if (-not [string]::IsNullOrWhiteSpace($BrowserExe)) {
    $watcherArgs += @('-BrowserExe', $BrowserExe)
}

Write-Info 'Launching account-scoped DB watcher.'
& pwsh @watcherArgs
