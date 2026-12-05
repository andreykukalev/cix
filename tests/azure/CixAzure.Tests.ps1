#Requires -Version 5.1
<#
  Checks the Azure scripts without Azure: they parse, the module works, and provision.ps1 runs its preview path against a
  fake Azure CLI. CI runs this on Windows PowerShell 5.1 (powershell.exe) and on PowerShell 7 (pwsh), so 7-only syntax or
  parameters fail here. No network, no sign-in, no keys (the signing check uses Microsoft's documented sample).

    powershell -NoProfile -ExecutionPolicy Bypass -File tests/azure/CixAzure.Tests.ps1
    pwsh -NoProfile -File tests/azure/CixAzure.Tests.ps1
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path (Join-Path $PSScriptRoot '..') '..')).Path
$azureTools = Join-Path (Join-Path $repo 'tools') 'azure'
$failures = New-Object System.Collections.Generic.List[string]
$onWindows = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT

function Check([string]$Name, [scriptblock]$Test) {
  try { & $Test; Write-Host "ok   $Name" }
  catch {
    $failures.Add($Name)
    Write-Host "FAIL $Name -- $($_.Exception.Message)" -ForegroundColor Red
    # In GitHub Actions, also as an annotation: job logs aren't readable from where agents work, annotations are.
    if ($env:GITHUB_ACTIONS -eq 'true') { Write-Host "::error title=CixAzure.Tests ($($PSVersionTable.PSVersion))::$Name -- $(($_.Exception.Message -replace '[\r\n]+', ' ').Substring(0, [Math]::Min(900, ($_.Exception.Message -replace '[\r\n]+', ' ').Length)))" }
  }
}
function Expect($Actual, $Expected, [string]$What) {
  if ($Actual -ne $Expected) { throw "$What`: expected '$Expected', got '$Actual'" }
}

Write-Host "PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"

Check 'every script parses on this version' {
  foreach ($f in @(Get-ChildItem $azureTools -Filter *.ps*1) + @(Get-Item (Join-Path (Join-Path $repo 'tools') 'setup-secrets.ps1'))) {
    $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$errors) | Out-Null
    if ($errors) { throw "$($f.Name): $(($errors | ForEach-Object { "line $($_.Extent.StartLineNumber): $($_.Message)" }) -join '; ')" }
  }
}

Check 'no "$name?" in strings (PowerShell reads the ? as part of the variable name)' {
  foreach ($f in @(Get-ChildItem $azureTools -Filter *.ps*1) + @(Get-Item (Join-Path (Join-Path $repo 'tools') 'setup-secrets.ps1'))) {
    $n = 0
    foreach ($line in [IO.File]::ReadAllLines($f.FullName)) {
      $n++
      if ($line -match '\$(\w+:)?\w+\?') { throw "$($f.Name):$n uses `$name? (write `${name}? instead)" }
    }
  }
}

Check 'scripts are plain ASCII (5.1 reads files without a byte-order mark as ANSI)' {
  foreach ($f in Get-ChildItem $azureTools -Filter *.ps*1) {
    foreach ($b in [IO.File]::ReadAllBytes($f.FullName)) { if ($b -gt 127) { throw "$($f.Name) has a non-ASCII byte" } }
  }
}

Import-Module (Join-Path $azureTools 'CixAzure.psm1') -Force

Check 'Cosmos DB signing matches the documented example' {
  $sample = @('dsZQi3KtZmCv1ljt3VNWNm7sQUF1y5rJfC6kv5Jiwv', 'W0EndXdDku/dkKBp8/ufDToSxLzR4y+O/0H/t4bQtVNw==') -join '' # Microsoft's sample, not a key
  $token = New-CixCosmosAuthToken -Verb GET -ResourceType dbs -ResourceLink 'dbs/ToDoList' -Date 'Thu, 27 Apr 2017 00:51:12 GMT' -Key $sample
  Expect ([Uri]::UnescapeDataString($token)) 'type=master&ver=1.0&sig=c09PEVJrgp2uQRkr934kFbTqhByc7TVr3OHyqlu+c+c=' 'token'
}

Check 'settings load as nested hashtables, with the shared account settings, on every version' {
  $s = Read-CixEnvironment -Name dev
  if ($s -isnot [hashtable] -or $s.cosmos -isnot [hashtable] -or $s.tags -isnot [hashtable] -or $s.shared -isnot [hashtable]) { throw 'not hashtables' }
  Expect $s.cosmos.databaseName '' 'databaseName (dev has none since ADR-0028)'
  Expect ($s.protected -is [bool]) $true 'protected is a bool'
  Expect $s.shared.resourceGroup 'rg-shared' 'shared resource group'
  Expect $s.shared.enableFreeTier $true 'shared free tier'
  Expect (@($s.shared.allowedIpRanges).Count) 0 'allowedIpRanges'
  foreach ($f in @(Get-ChildItem (Join-CixPath $repo 'infra' 'environments') -Filter *.json) + @(Get-ChildItem (Join-CixPath $repo 'infra' 'shared') -Filter *.json)) {
    Get-Content $f.FullName -Raw | ConvertFrom-Json | Out-Null
  }
}

Check 'CI publishes the dashboard with the same pinned Static Web Apps CLI as provision.ps1' {
  $script = [IO.File]::ReadAllText((Join-Path $azureTools 'provision.ps1'))
  $ci = [IO.File]::ReadAllText((Join-CixPath $repo '.github' 'workflows' 'ci.yml'))
  if ($script -notmatch "\`$SwaCliVersion = '([\d.]+)'") { throw 'no $SwaCliVersion in provision.ps1' }
  $version = $Matches[1]
  if ($ci -notmatch 'SWA_CLI_VERSION: "([\d.]+)"') { throw 'no SWA_CLI_VERSION in ci.yml' }
  Expect $Matches[1] $version 'SWA CLI version in CI'
}

Check 'Join-CixPath joins several parts' {
  Expect (Join-CixPath 'a' 'b' 'c') (Join-Path (Join-Path 'a' 'b') 'c') 'path'
}

Check 'deployment parameters: valid JSON, no byte-order mark, arrays stay arrays, every template parameter given' {
  $s = Read-CixEnvironment -Name dev
  $s.shared.allowedIpRanges = @('203.0.113.7')
  foreach ($d in @((Get-CixDeploymentValues -Settings $s -Shared), (Get-CixDeploymentValues -Settings $s -SharedAccountName 'cosmos-shared-test'))) {
    $path = New-CixParametersFile -Values $d.Values -Label $d.Label
    try {
      $bytes = [IO.File]::ReadAllBytes($path)
      if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { throw 'has a BOM' }
      $raw = [IO.File]::ReadAllText($path)
      $p = ($raw | ConvertFrom-Json).parameters
      # Every parameter the template declares without a default must be given, and nothing it doesn't declare.
      $template = [IO.File]::ReadAllText($d.Template)
      $declared = @([regex]::Matches($template, '(?m)^param (\w+) ') | ForEach-Object { $_.Groups[1].Value })
      $required = @([regex]::Matches($template, '(?m)^param (\w+) [\w\[\]]+\s*$') | ForEach-Object { $_.Groups[1].Value })
      foreach ($name in $p.PSObject.Properties.Name) { if ($declared -notcontains $name) { throw "$($d.Label): $name isn't a template parameter" } }
      foreach ($name in $required) { if (-not $p.PSObject.Properties[$name]) { throw "$($d.Label): $name is required but not given" } }
      if ($d.Label -eq 'shared') {
        if ($raw -notmatch '"allowedIpRanges":\s*\{\s*"value":\s*\[\s*"203\.0\.113\.7"\s*\]') { throw 'allowedIpRanges is not a one-item array' }
        Expect $p.resourceGroupName.value 'rg-shared' 'shared resource group'
        Expect $p.enableFreeTier.value $true 'enableFreeTier'
      }
      else {
        Expect $p.resourceGroupName.value 'rg-cix-dev' 'resource group'
        Expect $p.sharedResourceGroupName.value 'rg-shared' 'shared resource group'
        Expect $p.sharedAccountName.value 'cosmos-shared-test' 'shared account'
        Expect $p.databaseName.value '' 'databaseName: none'
        Expect $p.databaseThroughput.value 400 'databaseThroughput (within the template''s range, though unused)'
        Expect $p.tags.value.purpose 'cix-dashboard' 'tags'
      }
    }
    finally { Remove-Item $path -ErrorAction SilentlyContinue }
  }
}

$ownerId = '11111111-2222-3333-4444-555555555555'

# The agents' templates deploy a paper engine only: the owner switches a protected environment's engine to live from their own
# sign-in (ADR-0017). The live-mode hook doesn't read Bicep, so this holds the line: one way to set the mode, to Paper, never
# Production, and the exchange keys named in one place only, mounted only where main.bicep says the environment is protected.
$exchangeKeyLines = @("{ secret: 'revolutx-api-key', path: 'RevolutX__ApiKey' }", "{ secret: 'revolutx-private-key', path: 'RevolutX__PrivateKeyPem' }")
Check 'the Azure templates only ever run a paper engine' {
  $files = @(Get-ChildItem (Join-CixPath $repo 'infra') -Recurse -Filter '*.bicep')
  if ($files.Count -lt 3) { throw "found only $($files.Count) Bicep files" }
  $modes = @()
  $keyLines = @()
  foreach ($file in $files) {
    $text = [IO.File]::ReadAllText($file.FullName)
    foreach ($line in ($text -split "`n")) {
      if ($line -match '(?i)trading(__|:)mode') { $modes += $line.Trim() }
      if ($line -match '(?i)ASPNETCORE_ENVIRONMENT' -and $line -notmatch "value: 'Azure'") { throw "$($file.Name): $($line.Trim())" }
      if ($line -match '^\s*//') { continue }
      if ($file.Name -eq 'agents-apps.bicep' -and $exchangeKeyLines -contains $line.Trim()) { $keyLines += $line.Trim(); continue }
      if ($line -match '(?i)revolut|\blive\b') { throw "$($file.Name) mentions the exchange or live trading outside a comment: $($line.Trim())" }
    }
  }
  if ($modes.Count -ne 1 -or $modes[0] -ne "{ name: 'Trading__Mode', value: 'Paper' }") { throw "trading mode settings: $($modes -join ' | ')" }
  if ($keyLines.Count -ne 2) { throw "the exchange key files are named $($keyLines.Count) times in agents-apps.bicep, not once each" }
}

Check 'only a protected environment gets the exchange keys, in its engine alone' {
  $main = [IO.File]::ReadAllText((Join-CixPath $repo 'infra' 'main.bicep'))
  $apps = [IO.File]::ReadAllText((Join-CixPath $repo 'infra' 'modules' 'agents-apps.bicep'))
  if (([regex]::Matches($main, '(?m)^\s*exchangeKeys: protectedEnvironment\s*$')).Count -ne 1) { throw 'main.bicep must pass exchangeKeys: protectedEnvironment, once' }
  if ($apps -notmatch '(?m)^param exchangeKeys bool = false\s*$') { throw 'exchangeKeys must default to false' }
  # Every use of the keys' names is behind exchangeKeys: the secrets, the volume and its mount, and the engine's access.
  foreach ($use in @('secrets: exchangeKeys ? engineSecrets : []', "volumes: exchangeKeys ? [{ name: 'secrets', storageType: 'Secret', secrets: engineSecretFiles }] : []",
      "volumeMounts: exchangeKeys ? [{ volumeName: 'secrets', mountPath: '/run/secrets' }] : []", 'for i in range(0, exchangeKeys ? length(exchangeKeyFiles) : 0): {')) {
    if (-not $apps.Contains($use)) { throw "agents-apps.bicep lacks: $use" }
  }
  foreach ($name in 'engineSecrets', 'engineSecretFiles') {
    $uses = [regex]::Matches($apps, "\b$name\b").Count
    if ($uses -ne 2) { throw "$name is used $($uses - 1) times, not once behind exchangeKeys" }
  }
  # The jobs never see them: their secrets stay claude-token alone.
  if (([regex]::Matches($apps, 'exchangeKeyFiles')).Count -ne 5) { throw 'exchangeKeyFiles is used somewhere other than the engine' }
}

Check 'the agents'' templates set what the engine and the job scripts read' {
  $apps = [IO.File]::ReadAllText((Join-CixPath $repo 'infra' 'modules' 'agents-apps.bicep'))
  $jobCount = ([regex]::Matches([IO.File]::ReadAllText((Join-CixPath $repo 'infra' 'modules' 'agents-names.bicep')), "\{ key: '")).Count
  $allowed = ([regex]::Matches($apps, "name: 'ToolServer__Entra__Agents__")).Count
  if ($jobCount -lt 1 -or $allowed -ne $jobCount) { throw "$jobCount jobs but $allowed allowlisted identities at the engine" }
  $scripts = (Get-ChildItem (Join-CixPath $repo 'tools' 'trader') -Filter '*.sh' | ForEach-Object { [IO.File]::ReadAllText($_.FullName) }) -join "`n"
  foreach ($m in [regex]::Matches($apps, "name: '((CIX|CLAUDE|TRADER|ANALYST)_[A-Z_]+)'")) {
    $name = $m.Groups[1].Value
    if (-not $scripts.Contains($name)) { throw "agents-apps.bicep sets $name, which no script in tools/trader reads" }
  }
}

# The container's user has no app data folder, so the engine stops at startup unless the file journal's folder is set.
Check 'the engine in Azure is given a journal folder under /tmp' {
  $apps = [IO.File]::ReadAllText((Join-CixPath $repo 'infra' 'modules' 'agents-apps.bicep'))
  if ($apps -notmatch "\{ name: 'Journal__Directory', value: '/tmp/[a-z-]+' \}") { throw 'Journal__Directory is not set to a folder under /tmp' }
}

# A stopped engine (startEngine false) still runs once per new revision: it must not queue agent runs, or the jobs calling
# it keep it awake and it trades until the cutover.
Check 'the engine queues agent runs only when startEngine is true' {
  $apps = [IO.File]::ReadAllText((Join-CixPath $repo 'infra' 'modules' 'agents-apps.bicep'))
  if ($apps -notmatch "\{ name: 'AgentRuns__Mode', value: startEngine \? 'Queue' : 'Off' \}") { throw 'AgentRuns__Mode does not follow startEngine' }
  if (([regex]::Matches($apps, 'AgentRuns__Mode')).Count -ne 1) { throw 'AgentRuns__Mode is set more than once' }
}

# No VNet of its own (Azure bills a load balancer and an IP for one, and CIX uses neither): the engine stays private through
# its environment-only ingress, in an environment that takes no traffic from the internet.
Check 'the Container Apps environment has no VNet, takes no public traffic, and the engine''s ingress stays inside it' {
  $platform = [IO.File]::ReadAllText((Join-CixPath $repo 'infra' 'modules' 'agents-platform.bicep'))
  if ($platform -match '(?m)^\s*(vnetConfiguration|infrastructureSubnetId)\b|Microsoft\.Network/') { throw 'the environment is put on a VNet (a billed load balancer and IP)' }
  if (([regex]::Matches($platform, "(?m)^\s*publicNetworkAccess: 'Disabled'")).Count -ne 1) { throw 'the environment accepts public traffic' }
  $apps = [IO.File]::ReadAllText((Join-CixPath $repo 'infra' 'modules' 'agents-apps.bicep'))
  if ($apps -notmatch '(?m)^\s*external: false\b') { throw 'the engine''s ingress reaches outside its environment' }
  if ($apps -match '(?m)^\s*external: true\b') { throw 'an app''s ingress reaches outside its environment' }
  # Either would let traffic from outside the environment reach an app with internal ingress.
  foreach ($name in Get-ChildItem (Join-CixPath $repo 'infra') -Recurse -Filter *.bicep) {
    if ([IO.File]::ReadAllText($name.FullName) -match '(?i)httpRouteConfigs|privateEndpoints') { throw "$($name.Name) routes outside traffic into the environment" }
  }
}

# The engine in Azure signs in to Cosmos DB with its identity: no account key anywhere in the agents' templates, and its
# roles reach CIX's containers only, never delete, and leave the journal append-only.
Check 'the engine''s Cosmos DB access: no account key, no deletes, the journal append-only' {
  $modules = Join-CixPath $repo 'infra' 'modules'
  foreach ($name in 'agents-platform.bicep', 'agents-apps.bicep') {
    $text = [IO.File]::ReadAllText((Join-CixPath $modules $name))
    if ($text -match '(?i)listKeys\(\)\.primary(Master|Readonly)|AccountKey|cosmos-key') { throw "$name hands out the account key" }
  }
  $apps = [IO.File]::ReadAllText((Join-CixPath $modules 'agents-apps.bicep'))
  if ($apps -notmatch "\{ name: 'Cosmos__ManagedIdentityClientId', value: engineIdentity\.properties\.clientId \}") { throw 'the engine is not given its identity for Cosmos DB' }
  $access = [IO.File]::ReadAllText((Join-CixPath $modules 'cosmos-engine-access.bicep'))
  if ($access -match '(?i)items/delete|\{item\}/delete|unmask|executeStoredProcedure|manageConflicts') { throw 'a role allows more than reading and writing items' }
  if ($access -notmatch "var databaseScope = '\$\{account\.id\}/dbs/\$\{databaseName\}'") { throw 'the roles are not limited to CIX''s database' }
  $perContainer = "'\$\{databaseScope\}/colls/\$\{a\.container\}'"
  if (([regex]::Matches($access, "assignableScopes: \[$perContainer\]")).Count -ne 1 -or ([regex]::Matches($access, "(?m)^\s*scope: $perContainer")).Count -ne 1) { throw 'the roles are not assignable and assigned per container' }
  # The shared pieces only read: item writes are spelled out per container below.
  Expect ([regex]::Match($access, "(?m)^var item = '([^']+)'").Groups[1].Value) 'Microsoft.DocumentDB/databaseAccounts/sqlDatabases/containers/items' 'item actions'
  Expect ([regex]::Match($access, "(?m)^var metadata = '([^']+)'").Groups[1].Value) 'Microsoft.DocumentDB/databaseAccounts/readMetadata' 'metadata action'
  $query = @([regex]::Matches([regex]::Match($access, '(?s)var query = \[(.*?)\]').Groups[1].Value, "'([^']+)'") | ForEach-Object { $_.Groups[1].Value })
  Expect ($query -join ',') 'Microsoft.DocumentDB/databaseAccounts/sqlDatabases/containers/executeQuery,Microsoft.DocumentDB/databaseAccounts/sqlDatabases/containers/readChangeFeed' 'query actions'
  if ($access -match '/\*') { throw 'a role uses a wildcard' }
  $parts = @{}
  foreach ($part in @(($access -split "container: '") | Select-Object -Skip 1)) { $parts[$part.Substring(0, $part.IndexOf("'"))] = $part }
  Expect (($parts.Keys | Sort-Object) -join ',') 'journal,requests,state' 'containers'
  if (([regex]::Matches($access, '\$\{item\}/')).Count -ne 7 -or ([regex]::Matches($access, "Microsoft\.DocumentDB/[^']*items")).Count -ne 1) { throw 'item actions written some other way than per container' }
  if ($parts['journal'] -notmatch '\$\{item\}/create' -or $parts['journal'] -match '\$\{item\}/(replace|upsert)') { throw 'the journal role is not append-only' }
  if ($parts['requests'] -match '\$\{item\}/(create|upsert)') { throw 'the engine may only update requests, not add them' }
}

Check 'agents settings: dev''s are valid, dates stay text, and they reach the template as its parameters' {
  $s = Read-CixEnvironment -Name dev
  # Since ADR-0028 dev runs no engine and keeps only the registry the stocks image is built in.
  Expect $s.agents.deploy 'registry' 'agents.deploy in dev.json'
  Expect ($s.agents.budgetStartDate -is [string]) $true 'budgetStartDate is text'
  Expect $s.agents.budgetStartDate '2026-11-01' 'budgetStartDate'
  $s.agents.deploy = 'platform'
  $d = Get-CixDeploymentValues -Settings $s -SharedAccountName 'cosmos-shared-test' -Agents @{ budgetContactEmail = 'owner@example.com'; ownerObjectId = $ownerId }
  Expect $d.Values.agents 'platform' 'agents'
  Expect $d.Values.agentsLocation 'polandcentral' 'agentsLocation'
  Expect ($s.agents.startEngine -is [bool]) $true 'startEngine is a boolean'
  Expect $d.Values.startEngine $s.agents.startEngine 'startEngine'
  Expect $d.Values.monthlyBudget 40 'monthlyBudget'
  Expect $d.Values.budgetContactEmail 'owner@example.com' 'budgetContactEmail'
  Expect $d.Values.ownerObjectId $ownerId 'ownerObjectId'
  foreach ($key in 'engineImageDigest', 'agentImageDigest') { if ($d.Values.Contains($key)) { throw "$key given without a value" } }
  $digest = 'sha256:' + ('0' * 64)
  $withApps = Get-CixDeploymentValues -Settings $s -SharedAccountName 'cosmos-shared-test' -Agents @{ engineAudience = 'api://x'; engineImageDigest = $digest; agentImageDigest = $digest }
  Expect $withApps.Values.engineImageDigest $digest 'engineImageDigest'
  Expect $withApps.Values.agentImageDigest $digest 'agentImageDigest'
  $template = [IO.File]::ReadAllText($d.Template)
  foreach ($name in @($d.Values.Keys) + @($withApps.Values.Keys)) { if ($template -notmatch "(?m)^param $name ") { throw "$name isn't a template parameter" } }
}

foreach ($case in @(
    @{ Change = { param($a) $a.deploy = 'all' }; Says = 'agents.deploy must be none, registry, platform or apps' },
    @{ Change = { param($a) $a.startEngine = 'yes' }; Says = 'agents.startEngine must be true or false' },
    @{ Change = { param($a) $a.traderModel = 'Sonnet; rm' }; Says = 'agents.traderModel must be a model alias' },
    @{ Change = { param($a) $a.budgetStartDate = '2026-11-15' }; Says = 'first of a month' },
    @{ Change = { param($a) $a.Remove('location') }; Says = "agents is missing 'location'" })) {
  Check "agents settings refused: $($case.Says)" {
    $s = Read-CixEnvironment -Name dev
    & $case.Change $s.agents
    $message = $null
    try { Assert-CixAgentSettings -Settings $s -Path 'dev.json' } catch { $message = $_.Exception.Message }
    if (-not $message -or -not $message.Contains($case.Says)) { throw "got: $message" }
  }
}

Check 'the protected (live-money) environment: its own group and database, no dashboard, its engine in Azure' {
  $s = Read-CixEnvironment -Name prod
  Expect $s.protected $true 'protected'
  Expect $s.resourceGroup 'rg-cix-live' 'resource group (owner decision 6)'
  Expect $s.cosmos.databaseName 'cix-live' 'database (owner decision 5)'
  Expect $s.deployDashboard $false 'deployDashboard'
  Expect $s.tags.purpose 'cix-live-trading' 'tags'
  if (@('platform', 'apps') -notcontains $s.agents.deploy) { throw "agents.deploy is $($s.agents.deploy)" }
}

Check 'dev''s dashboard reads the live engine''s own database for its live view; the protected environment names none' {
  $dev = Get-CixDeploymentValues -Settings (Read-CixEnvironment -Name dev) -SharedAccountName 'cosmos-shared-test'
  Expect $dev.Values.liveDatabaseName 'cix-live' 'dev: liveDatabaseName'
  $prod = Get-CixDeploymentValues -Settings (Read-CixEnvironment -Name prod) -SharedAccountName 'cosmos-shared-test'
  Expect $prod.Values.Contains('liveDatabaseName') $false 'prod: liveDatabaseName'
}

Check 'ConvertFrom-CixJson sends array items one by one' {
  Expect (@('[{"a":1},{"a":2},{"a":3}]' | ConvertFrom-CixJson | Where-Object { $_.a -ge 2 }).Count) 2 'filtered items'
  Expect (@('[]' | ConvertFrom-CixJson).Count) 0 'empty array'
  Expect ('{"a":1}' | ConvertFrom-CixJson).a 1 'object'
}

Check 'secret files: exact content, no byte-order mark, readable only by you' {
  $path = Write-CixSecretFile -Name 'cix_selftest' -Value 'not-a-secret'
  try {
    Expect ([IO.File]::ReadAllText($path)) 'not-a-secret' 'content'
    Expect ([IO.File]::ReadAllBytes($path).Length) 12 'length'
    if ($onWindows) {
      $rules = @((Get-Acl $path).Access)
      $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
      $others = @($rules | Where-Object { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]) -ne $me })
      Expect $others.Count 0 'access rules for anyone else'
    }
    else {
      $mode = (& stat -c '%a' $path 2>$null)
      if ($LASTEXITCODE -ne 0) { $mode = (& stat -f '%Lp' $path) } # macOS
      Expect $mode '600' 'file mode'
    }
  }
  finally { Remove-Item $path -Force -ErrorAction SilentlyContinue }
}

# --- Fakes: a loopback Cosmos DB and an Azure CLI that writes a warning to stderr on every call, as the real one often does ---
$sample = @('dsZQi3KtZmCv1ljt3VNWNm7sQUF1y5rJfC6kv5Jiwv', 'W0EndXdDku/dkKBp8/ufDToSxLzR4y+O/0H/t4bQtVNw==') -join '' # Microsoft's sample, not a key

function Start-FakeCosmos([string[]]$Replies) {
  <# Answers one connection per reply, in order, and records each request (head and body). #>
  $listener = New-Object System.Net.Sockets.TcpListener ([Net.IPAddress]::Loopback), 0
  $listener.Start()
  $server = [PowerShell]::Create()
  [void]$server.AddScript({
      param($listener, $replies)
      $seen = New-Object System.Collections.Generic.List[string]
      foreach ($reply in $replies) {
        $client = $listener.AcceptTcpClient()
        $stream = $client.GetStream()
        $reader = New-Object System.IO.StreamReader $stream, ([Text.Encoding]::ASCII)
        $head = New-Object System.Collections.Generic.List[string]
        while ($true) { $line = $reader.ReadLine(); if ([string]::IsNullOrEmpty($line)) { break }; $head.Add($line) }
        $length = 0
        foreach ($l in $head) { if ($l -match '^Content-Length:\s*(\d+)') { $length = [int]$Matches[1] } }
        $buffer = New-Object char[] $length
        $read = 0
        while ($read -lt $length) { $read += $reader.Read($buffer, $read, $length - $read) }
        $seen.Add(($head -join "`n") + "`nBODY:" + (-join $buffer))
        $bytes = [Text.Encoding]::ASCII.GetBytes($reply)
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush()
        $client.Close()
      }
      , $seen.ToArray()
    }).AddArgument($listener).AddArgument($Replies)
  return [pscustomobject]@{ Listener = $listener; Server = $server; Async = $server.BeginInvoke(); Port = $listener.LocalEndpoint.Port }
}

function Stop-FakeCosmos($Fake) {
  <# The requests it received, in order. #>
  try {
    if (-not $Fake.Async.AsyncWaitHandle.WaitOne(20000)) { throw 'the fake Cosmos DB did not get every request it expected' }
    return @($Fake.Server.EndInvoke($Fake.Async) | ForEach-Object { $_ })
  }
  finally { $Fake.Listener.Stop(); $Fake.Server.Dispose() }
}

function Reply([int]$Status, [string]$Body = '', [string]$Extra = '') {
  $reason = @{ 200 = 'OK'; 404 = 'Not Found'; 429 = 'Too Many Requests' }[$Status]
  return "HTTP/1.1 $Status $reason`r`nContent-Type: application/json`r`n$($Extra)Content-Length: $($Body.Length)`r`nConnection: close`r`n`r`n$Body"
}

function New-FakeAz([string]$CosmosAccounts = '[]', [string]$GroupExists = 'false', [string]$GroupTags = '{}',
  [string]$GroupList = '[]', [bool]$DatabaseExists = $true, [hashtable]$Extra = @{}) {
  <# A directory holding a fake az (az.cmd on Windows); put it first on PATH. #>
  $dir = Join-Path ([IO.Path]::GetTempPath()) "cix-fake-az-$([guid]::NewGuid().ToString('N'))"
  New-Item -ItemType Directory -Path $dir | Out-Null
  $answers = [ordered]@{
    'version'        = '{"azure-cli": "2.65.0"}'
    'bicep'          = 'Bicep CLI version 0.30.3'
    'account list'   = '[{"id":"00000000-0000-0000-0000-000000000001","name":"Enabled one","state":"Enabled"},{"id":"00000000-0000-0000-0000-000000000002","name":"Disabled one","state":"Disabled"}]'
    'account show'   = '{"id":"00000000-0000-0000-0000-000000000001","name":"Enabled one","tenantId":"00000000-0000-0000-0000-0000000000aa"}'
    'group exists'   = $GroupExists
    'group show'     = "{`"name`":`"rg-cix-dev`",`"tags`":$GroupTags}"
    'group list'     = $GroupList
    'cosmosdb list'  = $CosmosAccounts
    # Read-only key only: if a run ever forgot -SkipEngineConfig, reading the read-write key fails before any file is written.
    'cosmosdb keys'  = "{`"primaryReadonlyMasterKey`": `"$sample`"}"
    'deployment sub create' = '{"properties":{"outputs":{"accountName":{"value":"cosmos-shared-x"},"cosmosAccountName":{"value":"cosmos-shared-x"},"cosmosEndpoint":{"value":"https://cosmos-shared-x.documents.azure.com:443/"},"staticWebAppName":{"value":"stapp-cix-dev"},"dashboardUrl":{"value":"https://dash.example"}}}}'
  }
  foreach ($k in $Extra.Keys) { $answers[$k] = $Extra[$k] }
  if ($onWindows) {
    $lines = @('@echo off', 'echo %* >> "%~dp0calls.log"', 'echo WARNING: fake az writes to stderr 1>&2')
    foreach ($k in $answers.Keys) {
      $match = switch (($k -split ' ').Count) { 1 { '"%1"' } 2 { '"%1 %2"' } 3 { '"%1 %2 %3"' } 4 { '"%~1 %~2 %~3 %~4"' } default { '"%~1 %~2 %~3 %~4 %~5"' } } # %~: an argument in quotes (--filter "appId eq ...") can't break the line
      $lines += "if $match==`"$k`" echo $($answers[$k])& exit /b 0"
    }
    if (-not $DatabaseExists) { $lines += 'if "%1 %2"=="cosmosdb sql" echo ERROR: (NotFound) Resource not found 1>&2& exit /b 3' }
    $lines += @('if "%1"=="fail" echo boom 1>&2& exit /b 3', 'exit /b 0')
    [IO.File]::WriteAllText((Join-Path $dir 'az.cmd'), ($lines -join "`r`n"), [Text.Encoding]::ASCII)
  }
  else {
    $lines = @('#!/bin/sh', 'echo "$*" >> "$(dirname "$0")/calls.log"', 'echo "WARNING: fake az writes to stderr" >&2', 'case "$1 $2 $3 $4 $5 " in')
    foreach ($k in $answers.Keys) {
      $pattern = "'$k '*"
      $lines += "  $pattern) echo '$($answers[$k])' ;;"
    }
    if (-not $DatabaseExists) { $lines += "  'cosmosdb sql '*) echo 'ERROR: (NotFound) Resource not found' >&2; exit 3 ;;" }
    $lines += @("  'fail '*) echo boom >&2; exit 3 ;;", 'esac')
    $script = Join-Path $dir 'az'
    [IO.File]::WriteAllText($script, (($lines -join "`n") + "`n"))
    chmod +x $script
  }
  return $dir
}

function Assert-FakeAzFirst([string]$Dir) {
  <# Never let a test reach the real Azure CLI (some runs deploy with -Yes, others read keys). #>
  $resolved = (Get-Command az -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
  if (-not $resolved -or (Split-Path -Parent $resolved) -ne $Dir) { throw "the fake az isn't first on PATH (got '$resolved')" }
}

function Invoke-WithFakeAz([hashtable]$Fake, [scriptblock]$Script) {
  <# Runs $Script with a fake az first on PATH; returns what it wrote (all streams) and the error, if any. #>
  $dir = New-FakeAz @Fake
  $env:PATH = "$dir$([IO.Path]::PathSeparator)$savedPath"
  $result = @{ Output = ''; Error = $null; Calls = '' }
  try {
    Assert-FakeAzFirst $dir
    $result.Output = & $Script *>&1 | Out-String
  }
  catch { $result.Error = $_.Exception.Message }
  finally {
    $env:PATH = $savedPath
    $log = Join-Path $dir 'calls.log'
    if (Test-Path $log) { $result.Calls = [IO.File]::ReadAllText($log) }
    Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
  }
  return $result
}

$savedPath = $env:PATH
$fake = New-FakeAz
$env:PATH = "$fake$([IO.Path]::PathSeparator)$savedPath"
try {
  Assert-FakeAzFirst $fake
  Check 'az warnings on stderr are not errors (5.1 would stop on them)' {
    Expect ((Invoke-CixAz @('version', '-o', 'json') | ConvertFrom-CixJson).'azure-cli') '2.65.0' 'version'
    Assert-CixAzureCli 6>$null
  }

  Check 'Invoke-CixNative relaxes stderr handling for script blocks from scripts too, and restores it' {
  # A script block from this script runs in this script's scope (not the module's): what 5.1 does with stderr depends on it.
  $ErrorActionPreference = 'Stop'
  $out = Invoke-CixNative { & az fail now 2>&1 }
  if ($LASTEXITCODE -ne 3) { throw "exit code $LASTEXITCODE" }
  if (-not (($out | ForEach-Object { "$_" }) -join ' ').Contains('boom')) { throw 'stderr not captured' }
  Expect $ErrorActionPreference 'Stop' 'restored preference'
}

Check 'az missing from PATH is a failure, not a stale success' {
    $env:PATH = Join-Path ([IO.Path]::GetTempPath()) 'cix-no-such-dir'
    $global:LASTEXITCODE = 0
    $failed = $false
    try { Invoke-CixAz @('version') | Out-Null } catch { $failed = $true }
    finally { $env:PATH = "$fake$([IO.Path]::PathSeparator)$savedPath" }
    Expect $failed $true 'threw'
  }

  Check 'a failing az call throws with its message' {
    $message = $null
    try { Invoke-CixAz @('fail', 'now') | Out-Null } catch { $message = $_.Exception.Message }
    if ($message -notmatch 'az fail now failed: .*boom') { throw "got: $message" }
  }

  Check 'provision.ps1 -WhatIfOnly with no shared account yet previews it and stops, picking the enabled subscription' {
    $output = & (Join-Path $azureTools 'provision.ps1') -Environment dev -WhatIfOnly 6>&1 | Out-String
    if ($output -notmatch 'Subscription: Enabled one') { throw "no subscription line: $output" }
    if ($output -notmatch "CIX's own preview needs the shared account") { throw "didn't stop after the shared preview: $output" }
  }
}
finally {
  $env:PATH = $savedPath
  Remove-Item $fake -Recurse -Force -ErrorAction SilentlyContinue
}

Check 'a non-https Cosmos DB endpoint is refused before any request' {
  $message = $null
  try { Invoke-CixCosmosRequest -Endpoint 'http://example.invalid/' -Key 'AAAA' -Method GET -ResourceType docs -ResourceLink 'x' -Path 'x' | Out-Null }
  catch { $message = $_.Exception.Message }
  Expect $message 'The Cosmos DB endpoint must use https.' 'message'
}

Check 'ConvertFrom-CixJson emits nothing for empty output' {
  Expect (@('' | ConvertFrom-CixJson).Count) 0 'items'
}

Check 'Cosmos DB requests: headers, retry on 429, continuation, 404' {
  $body = '{"Documents":[{"id":"e1","day":"2026-10-25"}],"_count":1}'
  $cosmos = Start-FakeCosmos @((Reply 429 '' "x-ms-retry-after-ms: 5`r`n"), (Reply 200 $body "x-ms-continuation: next-page`r`n"), (Reply 404))
  $seen = @()
  try {
    $r = Invoke-CixCosmosRequest -Endpoint "http://127.0.0.1:$($cosmos.Port)/" -Key $sample -Method POST -ResourceType docs `
      -ResourceLink 'dbs/cix/colls/journal' -Path 'dbs/cix/colls/journal/docs' -Body '{"query":"SELECT c.id FROM c","parameters":[]}' `
      -Headers @{ 'x-ms-documentdb-isquery' = 'True' } -CrossPartition
    Expect $r.Status 200 'status after one 429'
    Expect $r.Continuation 'next-page' 'continuation'
    Expect (($r.Body | ConvertFrom-Json).Documents[0].id) 'e1' 'body'
    $missing = Get-CixCosmosItem -Endpoint "http://127.0.0.1:$($cosmos.Port)/" -Key $sample -Database cix -Container state -Id 'engine-status-paper' -PartitionKey 'engine-status-paper'
    if ($null -ne $missing) { throw '404 should be $null' }
  }
  finally { $seen = Stop-FakeCosmos $cosmos }
  Expect $seen.Count 3 'requests'
  $query = $seen[1]
  if ($query -notmatch '(?im)^POST /dbs/cix/colls/journal/docs HTTP/1\.1$') { throw "request line: $query" }
  if ($query -notmatch '(?im)^authorization: type%3Dmaster%26ver%3D1\.0%26sig%3D') { throw 'authorization header' }
  if ($query -notmatch '(?im)^content-type: application/query\+json$') { throw 'content type' }
  if ($query -notmatch '(?im)^x-ms-documentdb-query-enablecrosspartition: True$') { throw 'cross-partition header' }
  if ($query -match '(?im)^expect:') { throw 'sent Expect: 100-continue' }
  if ($query -notmatch 'BODY:\{"query":"SELECT c\.id FROM c","parameters":\[\]\}') { throw 'body' }
  if ($seen[2] -notmatch '(?im)^GET /dbs/cix/colls/state/docs/engine-status-paper HTTP/1\.1$') { throw "read line: $($seen[2])" }
  if ($seen[2] -notmatch '(?im)^x-ms-documentdb-partitionkey: \["engine-status-paper"\]$') { throw 'partition key header' }
}

# dev has had no database since ADR-0028. The reset and the writer's paper role still serve an environment with one, so their
# tests run the scripts from a copy of tools/azure beside environment files whose dev.json names its database 'cix', as
# dev's did before; removed at the end.
function New-PaperDbCopy {
  $root = Join-Path ([IO.Path]::GetTempPath()) "cix-paperdb-$([guid]::NewGuid().ToString('N'))"
  New-Item -ItemType Directory -Path (Join-Path $root 'tools'), (Join-Path $root 'infra') | Out-Null
  Copy-Item -Recurse $azureTools (Join-Path $root 'tools')
  foreach ($d in 'environments', 'shared') { Copy-Item -Recurse (Join-CixPath $repo 'infra' $d) (Join-Path $root 'infra') }
  $dev = Join-CixPath $root 'infra' 'environments' 'dev.json'
  $json = [regex]::Replace([IO.File]::ReadAllText($dev), '"databaseName":\s*""', '"databaseName": "cix", "databaseThroughput": 400')
  if ($json -notmatch '"databaseName": "cix"') { throw 'dev.json has no empty databaseName to replace' }
  [IO.File]::WriteAllText($dev, $json)
  return $root
}
$paperDb = New-PaperDbCopy
$paperDbTools = Join-CixPath $paperDb 'tools' 'azure'

$devTags = '{"cix-environment":"dev","cix-protected":"false","cix-database":"cix","cix-cosmos-account":"cosmos-shared-x"}'
$ownClaim = "[{`"name`":`"rg-cix-dev`",`"tags`":$devTags}]"
$sharedAccount = '[{"name":"cosmos-shared-x","documentEndpoint":"https://cosmos-shared-x.documents.azure.com:443/","tags":{"shared-role":"cosmos"}}]'

# A delete lock on the shared account forbids deleting containers, and recreating them is provisioning's job: the reset
# deletes documents only.
Check 'reset-database.ps1 deletes documents only, never a container, the database or the account' {
  $script = Get-Content (Join-Path $azureTools 'reset-database.ps1') -Raw
  foreach ($pattern in @("'delete'", 'Invoke-CixDeployment', 'ResetSchema')) {
    if ($script.Contains($pattern)) { throw "reset-database.ps1 contains $pattern" }
  }
}

Check 'reset-database.ps1 dry run end to end: finds the tagged account, reads the heartbeat, plans, deletes nothing' {
  $heartbeat = [DateTimeOffset]::UtcNow.AddMinutes(-10).ToString('o')
  $state = '{"Documents":[{"id":"engine-state-paper","type":"engine-state"},{"id":"spec-good@v1-abc","type":"strategy-spec"}],"_count":2}'
  $journal = '{"Documents":[{"id":"j1","day":"2026-10-24"},{"id":"j2","day":"2026-10-24"},{"id":"j3","day":"2026-10-24"}],"_count":3}'
  $cosmos = Start-FakeCosmos @(
    (Reply 200 "{`"id`":`"engine-status-paper`",`"updatedAt`":`"$heartbeat`"}"),
    (Reply 404),
    (Reply 200 $state),
    (Reply 200 $journal))
  # An untagged account in the shared group must not trip StrictMode; only the one tagged shared-role=cosmos is used.
  $accounts = "[{`"name`":`"other`",`"tags`":{}},{`"name`":`"cosmos-shared-x`",`"documentEndpoint`":`"http://127.0.0.1:$($cosmos.Port)/`",`"tags`":{`"shared-role`":`"cosmos`"}}]"
  $dir = New-FakeAz -CosmosAccounts $accounts -GroupExists 'true' -GroupTags $devTags -GroupList $ownClaim
  $env:PATH = "$dir$([IO.Path]::PathSeparator)$savedPath"
  $seen = @()
  try { Assert-FakeAzFirst $dir; $output = & (Join-Path $paperDbTools 'reset-database.ps1') -Environment dev -Target All 6>&1 | Out-String }
  finally {
    $env:PATH = $savedPath
    Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
    $seen = Stop-FakeCosmos $cosmos
  }
  foreach ($expected in @('Account:  cosmos-shared-x (shared) in rg-shared', 'paper: last heartbeat 10 minutes ago', 'live: no status record',
      'would remove state/engine-state-paper', 'keeps state/spec-good@v1-abc', 'from 1 day(s): 2026-10-24 to 2026-10-24', 'Dry run: nothing was changed')) {
    if (-not $output.Contains($expected)) { throw "missing '$expected' in: $output" }
  }
  if (@($seen | Where-Object { $_ -match '^DELETE ' }).Count -ne 0) { throw 'a dry run sent a DELETE' }
}

Check 'reset-database.ps1 State plans every document of the mode, and -IncludeRequests only that mode''s requests' {
  $heartbeat = [DateTimeOffset]::UtcNow.AddMinutes(-10).ToString('o')
  $state = '{"Documents":[{"id":"engine-state-paper","type":"engine-state"},{"id":"engine-lease-paper","type":"engine-lease"},{"id":"agent-runs-paper","type":"agent-runs"},{"id":"paper-account","type":"paper-account"},{"id":"agent-runs-live","type":"agent-runs"},{"id":"spec-x-paper","type":"strategy-spec"}],"_count":6}'
  $requests = '{"Documents":[{"id":"r1","day":"2026-10-26"},{"id":"r2","day":"2026-10-26","tradingMode":"live"},{"id":"r3","day":"2026-10-25","tradingMode":"paper"}],"_count":3}'
  $cosmos = Start-FakeCosmos @(
    (Reply 200 "{`"id`":`"engine-status-paper`",`"updatedAt`":`"$heartbeat`"}"),
    (Reply 404),
    (Reply 200 $state),
    (Reply 200 $requests))
  $accounts = "[{`"name`":`"cosmos-shared-x`",`"documentEndpoint`":`"http://127.0.0.1:$($cosmos.Port)/`",`"tags`":{`"shared-role`":`"cosmos`"}}]"
  $dir = New-FakeAz -CosmosAccounts $accounts -GroupExists 'true' -GroupTags $devTags -GroupList $ownClaim
  $env:PATH = "$dir$([IO.Path]::PathSeparator)$savedPath"
  $seen = @()
  try { Assert-FakeAzFirst $dir; $output = & (Join-Path $paperDbTools 'reset-database.ps1') -Environment dev -Target State -IncludeRequests 6>&1 | Out-String }
  finally {
    $env:PATH = $savedPath
    Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
    $seen = Stop-FakeCosmos $cosmos
  }
  foreach ($expected in @('containers: state, requests', 'would remove state/engine-state-paper', 'would remove state/engine-lease-paper',
      'would remove state/agent-runs-paper', 'would remove state/paper-account', 'keeps state/agent-runs-live', 'keeps state/spec-x-paper',
      'would remove 2 owner request(s)', 'keeps requests/r2 (live)', 'Dry run: nothing was changed')) {
    if (-not $output.Contains($expected)) { throw "missing '$expected' in: $output" }
  }
  if ($output.Contains('would remove journal')) { throw "planned journal entries for -Target State: $output" }
  if (@($seen | Where-Object { $_ -match '(?im)^POST /dbs/cix/colls/requests/docs HTTP/1\.1$' }).Count -ne 1) { throw 'never queried the requests container' }
  if (@($seen | Where-Object { $_ -match '^DELETE ' }).Count -ne 0) { throw 'a dry run sent a DELETE' }
}

$prodClaim = '{"name":"rg-cix-prod","tags":{"cix-environment":"prod","cix-protected":"true","cix-database":"cix","cix-cosmos-account":"cosmos-shared-x"}}'
foreach ($case in @(
    @{ Fake = @{ GroupExists = 'true'; GroupTags = '{"cix-environment":"dev","cix-protected":"true"}' }; Says = "isn't tagged cix-protected=false (it says 'true')" },
    @{ Fake = @{ GroupExists = 'true'; GroupTags = '{"cix-protected":"false"}' }; Says = "isn't tagged cix-environment=dev (it says 'nothing')" },
    @{ Fake = @{ GroupExists = 'true'; GroupTags = '{"cix-environment":"dev","cix-protected":"false"}'; CosmosAccounts = $sharedAccount; GroupList = '[]' }; Says = "isn't tagged cix-database=cix and cix-cosmos-account=cosmos-shared-x" },
    @{ Fake = @{ GroupExists = 'true'; GroupTags = $devTags; CosmosAccounts = $sharedAccount; GroupList = "[$($ownClaim.Trim('[', ']')),$prodClaim]" }; Says = "is claimed by resource group(s) rg-cix-prod" })) {
  Check "reset-database.ps1 refuses: $($case.Says)" {
    $r = Invoke-WithFakeAz $case.Fake { & (Join-Path $paperDbTools 'reset-database.ps1') -Environment dev -Target All }
    if (-not $r.Error -or -not $r.Error.Contains($case.Says)) { throw "got: $($r.Error)" }
  }
}

# The protected (real-money) environment: refused without -LiveWhenFlat, and with it only while the live account is flat.
Check 'reset-database.ps1 refuses the protected environment without -LiveWhenFlat, and -LiveWhenFlat anywhere else' {
  $r = Invoke-WithFakeAz @{} { & (Join-Path $azureTools 'reset-database.ps1') -Environment prod -Target All }
  if (-not $r.Error -or -not $r.Error.Contains('Only -LiveWhenFlat resets it')) { throw "prod: $($r.Error)" }
  $r = Invoke-WithFakeAz @{} { & (Join-Path $azureTools 'reset-database.ps1') -Environment dev -LiveWhenFlat -Target All }
  if (-not $r.Error -or -not $r.Error.Contains("is for a protected environment; 'dev' isn't one")) { throw "dev: $($r.Error)" }
  foreach ($extra in @(@{ IgnoreRunningEngine = $true }, @{ IncludeSpecArchive = $true }, @{ Mode = 'paper' })) {
    $r = Invoke-WithFakeAz @{} { & (Join-Path $azureTools 'reset-database.ps1') -Environment prod -LiveWhenFlat -Target All @extra }
    if (-not $r.Error -or -not $r.Error.Contains('protected environment')) { throw "$($extra.Keys): $($r.Error)" }
  }
}

$liveTags = '{"cix-environment":"prod","cix-protected":"true","cix-database":"cix-live","cix-cosmos-account":"cosmos-shared-x"}'
function Invoke-LiveReset([string]$Holdings, [string]$StateValue, [string[]]$More = @()) {
  <# A dry run of -LiveWhenFlat against a fake account: the live status ten minutes old, valued a minute before. #>
  $heartbeat = [DateTimeOffset]::UtcNow.AddMinutes(-10).ToString('o')
  $valued = [DateTimeOffset]::UtcNow.AddMinutes(-11).ToString('o')
  $holdingsField = if ($Holdings) { ",`"holdings`":$Holdings" } else { '' }
  $status = "{`"id`":`"engine-status-live`",`"updatedAt`":`"$heartbeat`",`"value`":{`"portfolio`":{`"at`":`"$valued`",`"currency`":`"EUR`"$holdingsField}}}"
  $state = "{`"id`":`"engine-state-live`",`"updatedAt`":`"$heartbeat`",`"value`":$StateValue}"
  $cosmos = Start-FakeCosmos (@((Reply 404), (Reply 200 $status), (Reply 200 $status), (Reply 200 $state)) + $More)
  $accounts = "[{`"name`":`"cosmos-shared-x`",`"documentEndpoint`":`"http://127.0.0.1:$($cosmos.Port)/`",`"tags`":{`"shared-role`":`"cosmos`"}}]"
  try {
    return Invoke-WithFakeAz @{ CosmosAccounts = $accounts; GroupExists = 'true'; GroupTags = $liveTags; GroupList = "[{`"name`":`"rg-cix-live`",`"tags`":$liveTags}]" } {
      & (Join-Path $azureTools 'reset-database.ps1') -Environment prod -LiveWhenFlat -Target State
    }
  }
  finally { $null = Stop-FakeCosmos $cosmos }
}

Check 'reset-database.ps1 -LiveWhenFlat refuses while the live account holds a coin or an order is in flight' {
  $r = Invoke-LiveReset '[{"symbol":"SOL-EUR","valueQuote":12.5},{"symbol":"DOGE-EUR","valueQuote":"0.30"}]' '{"orders":[{"side":"Buy","symbol":"ETH-EUR"}]}'
  foreach ($expected in @("isn't flat", 'SOL-EUR: about 12.5 EUR', 'order in flight: Buy ETH-EUR')) {
    if (-not $r.Error -or -not $r.Error.Contains($expected)) { throw "missing '$expected' in: $($r.Error)" }
  }
  if ($r.Error.Contains('DOGE-EUR')) { throw "a residual below -DustQuote blocked the reset: $($r.Error)" }

  # A plan the status hasn't caught up with yet (a buy filled since the last valuation), and an order in the older format.
  $r = Invoke-LiveReset '[]' '{"orders":[],"knownClientOrderIds":["c-1"],"positions":{"ADA-EUR":{"symbol":"ADA-EUR","status":"open"}}}'
  foreach ($expected in @('position plan for ADA-EUR (open)', '1 order(s) sent and not yet seen finish')) {
    if (-not $r.Error -or -not $r.Error.Contains($expected)) { throw "missing '$expected' in: $($r.Error)" }
  }

  # A portfolio without its holdings proves nothing.
  $r = Invoke-LiveReset '' '{"orders":[]}'
  if (-not $r.Error -or -not $r.Error.Contains('without its holdings')) { throw "no holdings: $($r.Error)" }
}

Check 'reset-database.ps1 -LiveWhenFlat plans the live state of a flat account, residuals aside, and deletes nothing in a dry run' {
  $docs = '{"Documents":[{"id":"engine-state-live","type":"engine-state"},{"id":"tradable-pairs-live","type":"tradable-pairs"},{"id":"spec-safe@v2-abc","type":"strategy-spec"}],"_count":3}'
  $r = Invoke-LiveReset '[{"symbol":"DOGE-EUR","valueQuote":0.3}]' '{"orders":[],"positions":{}}' @((Reply 200 $docs))
  if ($r.Error) { throw $r.Error }
  foreach ($expected in @('DOGE-EUR: residual of about 0.3 EUR', 'Flat at the engine''s last status', 'would remove state/engine-state-live',
      'would remove state/tradable-pairs-live', 'keeps state/spec-safe@v2-abc', 'no position plan', 'Dry run: nothing was changed')) {
    if (-not $r.Output.Contains($expected)) { throw "missing '$expected' in: $($r.Output)" }
  }
}

# A copy of dev.json as environment 'citest' (its own group and database), with agents.deploy set here and the engine
# stopped, rather than whatever dev.json has; written to infra/environments/citest.json by the helpers below, and removed after.
function Get-CitestJson([string]$Deploy) {
  $json = (Get-Content (Join-CixPath $repo 'infra' 'environments' 'dev.json') -Raw).Replace('"dev"', '"citest"').Replace('rg-cix-dev', 'rg-cix-citest')
  $json = [regex]::Replace($json, '"databaseName":\s*""', '"databaseName": "cix-citest", "databaseThroughput": 400')
  if ($json -notmatch '"databaseName": "cix-citest"') { throw 'dev.json has no empty databaseName to replace' }
  if ($json -notmatch '"deploy": "(none|registry|platform|apps)"') { throw 'dev.json has no agents.deploy to replace' }
  if ($json -notmatch '"startEngine": (true|false)') { throw 'dev.json has no agents.startEngine to replace' }
  $json = [regex]::Replace($json, '"startEngine": (true|false)', '"startEngine": false')
  return [regex]::Replace($json, '"deploy": "(none|registry|platform|apps)"', "`"deploy`": `"$Deploy`"")
}
function Invoke-CitestProvision([hashtable]$Fake, [hashtable]$Arguments) {
  <# provision.ps1 for CIX alone (agents.deploy none), whatever dev.json deploys. #>
  $file = Join-CixPath $repo 'infra' 'environments' 'citest.json'
  [IO.File]::WriteAllText($file, (Get-CitestJson 'none'))
  try { return Invoke-WithFakeAz $Fake { & (Join-Path $azureTools 'provision.ps1') -Environment citest @Arguments } }
  finally { Remove-Item $file -Force }
}

Check 'provision.ps1 rerun: uses the existing shared account untouched and previews CIX (new database)' {
  $r = Invoke-CitestProvision @{ GroupExists = 'true'; CosmosAccounts = $sharedAccount; GroupList = '[]'; DatabaseExists = $false } @{ WhatIfOnly = $true }
  if ($r.Error) { throw $r.Error }
  foreach ($expected in @('Using cosmos-shared-x; left unchanged', "==> CIX (rg-cix-citest, database 'cix-citest')", 'Preview only: nothing was changed.')) {
    if (-not $r.Output.Contains($expected)) { throw "missing '$expected' in: $($r.Output)" }
  }
}

Check 'provision.ps1 full run (-Yes) with an existing shared account: deploys CIX and reports the dashboard' {
  $r = Invoke-CitestProvision @{ GroupExists = 'true'; CosmosAccounts = $sharedAccount; GroupList = '[]'; DatabaseExists = $false } @{ Yes = $true; SkipEngineConfig = $true }
  if ($r.Error) { throw $r.Error }
  foreach ($expected in @('Using cosmos-shared-x; left unchanged', 'Cosmos DB account:  cosmos-shared-x (shared, in rg-shared)', 'Dashboard:          https://dash.example')) {
    if (-not $r.Output.Contains($expected)) { throw "missing '$expected' in: $($r.Output)" }
  }
}

Check 'provision.ps1 full run (-Yes) with no shared account: creates it, then CIX' {
  $r = Invoke-CitestProvision @{ GroupExists = 'false'; GroupList = '[]'; DatabaseExists = $false } @{ Yes = $true; SkipEngineConfig = $true }
  if ($r.Error) { throw $r.Error }
  foreach ($expected in @('Shared account: cosmos-shared-x', "==> CIX (rg-cix-citest, database 'cix-citest')", 'Dashboard:          https://dash.example')) {
    if (-not $r.Output.Contains($expected)) { throw "missing '$expected' in: $($r.Output)" }
  }
}

$site = '{"id":"/subscriptions/x/resourceGroups/rg-cix-dev/providers/Microsoft.Web/staticSites/stapp-cix-dev","name":"stapp-cix-dev"}'
$cleanApp = @{
  'staticwebapp show'           = $site
  'ad app list'                 = '[{"appId":"11111111-1111-1111-1111-111111111111","displayName":"cix-dashboard-deploy-dev"},{"appId":"33333333-3333-3333-3333-333333333333","displayName":"cix-dashboard-deploy-devtest"}]'
  'ad app show'                 = '{"appId":"11111111-1111-1111-1111-111111111111","passwordCredentials":[],"keyCredentials":[]}'
  'ad signed-in-user'           = '{"id":"me"}'
  'ad app owner'                = '[{"id":"me"}]'
  'ad sp list'                  = '[{"id":"22222222-2222-2222-2222-222222222222"}]'
  'ad sp show'                  = '{"id":"22222222-2222-2222-2222-222222222222","passwordCredentials":[],"keyCredentials":[]}'
  'ad sp owner'                 = '[]'
  'rest'                        = '{"value":[]}'
  'ad app federated-credential' = '[]'
  'role definition'             = '[]'
  'role assignment'             = '[]'
}
function Invoke-SetupCi([hashtable]$Overrides) {
  $extra = @{}; foreach ($k in $cleanApp.Keys) { $extra[$k] = $cleanApp[$k] }
  foreach ($k in $Overrides.Keys) { $extra[$k] = $Overrides[$k] }
  return Invoke-WithFakeAz @{ Extra = $extra } { & (Join-Path $azureTools 'setup-ci-deploy.ps1') -Environment dev -Repository 'owner/repo' -RepositoryIds '11/22' -Yes }
}

Check 'setup-ci-deploy.ps1 (-Yes) creates the identity, a main-only credential and the role, then prints the variables' {
  $r = Invoke-SetupCi @{ 'ad app list' = '[]'; 'ad app create' = '{"appId":"11111111-1111-1111-1111-111111111111"}'; 'ad sp list' = '[]'; 'ad sp create' = '{"id":"22222222-2222-2222-2222-222222222222"}' }
  if ($r.Error) { throw $r.Error }
  $creates = @($r.Calls -split "`n" | Where-Object { $_ -match '\bcreate\b' })
  if ($creates.Count -eq 0 -or $creates[-1] -notmatch 'federated-credential create') { throw "the trust for main must be created last; creates were: $($creates -join '; ')" }
  foreach ($expected in @('trusted only for repo:owner@11/repo@22:ref:refs/heads/main', 'Trusts repo:owner@11/repo@22:ref:refs/heads/main.', 'Assigned CIX dashboard deployer (dev) on stapp-cix-dev.',
      'AZURE_CLIENT_ID = 11111111-1111-1111-1111-111111111111', 'AZURE_TENANT_ID = 00000000-0000-0000-0000-0000000000aa', 'DASHBOARD_ENVIRONMENT = dev')) {
    if (-not $r.Output.Contains($expected)) { throw "missing '$expected' in: $($r.Output)" }
  }
}

$mainCredential = '[{"id":"new","subject":"repo:owner@11/repo@22:ref:refs/heads/main","issuer":"https://token.actions.githubusercontent.com","audiences":["api://AzureADTokenExchange"]}]'

Check 'setup-ci-deploy.ps1 accepts a reused identity that is exactly as it should be, changing nothing' {
  $r = Invoke-SetupCi @{
    'ad app federated-credential' = $mainCredential
    'role definition'             = '[{"permissions":[{"actions":["Microsoft.Web/staticSites/read","Microsoft.Web/staticSites/listSecrets/action"],"notActions":[],"dataActions":[],"notDataActions":[]}],"assignableScopes":["/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-cix-dev"]}]'
    'role assignment'             = '[{"roleDefinitionName":"CIX dashboard deployer (dev)","scope":"/subscriptions/x/resourceGroups/rg-cix-dev/providers/Microsoft.Web/staticSites/stapp-cix-dev"}]'
  }
  if ($r.Error) { throw $r.Error }
  foreach ($expected in @('Already trusts repo:owner@11/repo@22:ref:refs/heads/main.', 'Exists, with exactly the expected actions.', 'Already assigned CIX dashboard deployer (dev) on stapp-cix-dev.')) {
    if (-not $r.Output.Contains($expected)) { throw "missing '$expected' in: $($r.Output)" }
  }
}
Check 'setup-ci-deploy.ps1 replaces the name-only trust an earlier version made with the immutable one' {
  $legacy = '[{"id":"old-trust","subject":"repo:owner/repo:ref:refs/heads/main","issuer":"https://token.actions.githubusercontent.com","audiences":["api://AzureADTokenExchange"]}]'
  $r = Invoke-SetupCi @{ 'ad app federated-credential' = $legacy }
  if ($r.Error) { throw $r.Error }
  $calls = $r.Calls.Replace('"', '')
  foreach ($call in @('ad app federated-credential create --id 11111111-1111-1111-1111-111111111111', 'ad app federated-credential delete --id 11111111-1111-1111-1111-111111111111 --federated-credential-id old-trust')) {
    if (-not $calls.Contains($call)) { throw "no '$call' in: $calls" }
  }
  if ($calls.IndexOf('federated-credential delete') -lt $calls.IndexOf('federated-credential create')) { throw 'removed the old trust before adding the new one' }
  if (-not $r.Output.Contains('Removed the trust for repo:owner/repo:ref:refs/heads/main.')) { throw "no note in: $($r.Output)" }
}

Check 'setup-ci-deploy.ps1 keeps an immutable trust made by hand and removes the name-only one beside it' {
  $both = '[{"id":"new","subject":"repo:owner@11/repo@22:ref:refs/heads/main","issuer":"https://token.actions.githubusercontent.com","audiences":["api://AzureADTokenExchange"]},{"id":"old-trust","subject":"repo:owner/repo:ref:refs/heads/main","issuer":"https://token.actions.githubusercontent.com","audiences":["api://AzureADTokenExchange"]}]'
  $r = Invoke-SetupCi @{ 'ad app federated-credential' = $both }
  if ($r.Error) { throw $r.Error }
  $calls = $r.Calls.Replace('"', '')
  if ($calls -match 'federated-credential create') { throw "it created another trust: $calls" }
  $deletes = @($calls -split "`n" | Where-Object { $_ -match 'federated-credential delete' })
  if ($deletes.Count -ne 1 -or -not $deletes[0].Contains('--federated-credential-id old-trust')) { throw "expected one delete of old-trust, got: $($deletes -join '; ')" }
  if (-not $r.Output.Contains('Already trusts repo:owner@11/repo@22:ref:refs/heads/main.')) { throw "no note in: $($r.Output)" }
}

foreach ($case in @(
    @{ Name = 'a client secret'; Overrides = @{ 'ad app show' = '{"appId":"1","passwordCredentials":[{"keyId":"k"}],"keyCredentials":[]}' }; Says = 'passwordCredentials' },
    @{ Name = 'another owner'; Overrides = @{ 'ad app owner' = '[{"id":"me"},{"id":"someone-else"}]' }; Says = 'other owners (someone-else)' },
    @{ Name = 'a pull-request credential'; Overrides = @{ 'ad app federated-credential' = '[{"subject":"repo:owner/repo:pull_request","issuer":"https://token.actions.githubusercontent.com","audiences":["api://AzureADTokenExchange"]}]' }; Says = 'also trusts repo:owner/repo:pull_request' },
    @{ Name = 'a main credential for other repository IDs'; Overrides = @{ 'ad app federated-credential' = '[{"subject":"repo:owner@11/repo@99:ref:refs/heads/main","issuer":"https://token.actions.githubusercontent.com","audiences":["api://AzureADTokenExchange"]}]' }; Says = 'also trusts repo:owner@11/repo@99:ref:refs/heads/main' },
    @{ Name = 'a main credential for another repository'; Overrides = @{ 'ad app federated-credential' = '[{"subject":"repo:other/repo:ref:refs/heads/main","issuer":"https://token.actions.githubusercontent.com","audiences":["api://AzureADTokenExchange"]}]' }; Says = 'also trusts repo:other/repo:ref:refs/heads/main' },
    @{ Name = 'a main credential from another issuer'; Overrides = @{ 'ad app federated-credential' = '[{"subject":"repo:owner/repo:ref:refs/heads/main","issuer":"https://evil.example","audiences":["api://AzureADTokenExchange"]}]' }; Says = 'issuer https://evil.example' },
    @{ Name = 'a broader role of the same name'; Overrides = @{ 'ad app federated-credential' = $mainCredential; 'role definition' = '[{"permissions":[{"actions":["Microsoft.Web/*"]}],"assignableScopes":["/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-cix-dev"]}]' }; Says = 'grants other rights than it should' },
    @{ Name = 'a same-named role with data actions'; Overrides = @{ 'ad app federated-credential' = $mainCredential; 'role definition' = '[{"permissions":[{"actions":["Microsoft.Web/staticSites/read","Microsoft.Web/staticSites/listSecrets/action"],"notActions":[],"dataActions":["Microsoft.DocumentDB/*"]}],"assignableScopes":["/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-cix-dev"]}]' }; Says = 'grants other rights than it should' },
    @{ Name = 'another role assignment, before trusting main'; Overrides = @{ 'role assignment' = '[{"roleDefinitionName":"Contributor","scope":"/subscriptions/x"}]' }; Says = 'also holds Contributor on /subscriptions/x' },
    @{ Name = 'a service principal secret'; Overrides = @{ 'ad sp show' = '{"id":"2","passwordCredentials":[{"keyId":"k"}],"keyCredentials":[]}' }; Says = 'service principal of cix-dashboard-deploy-dev has passwordCredentials' },
    @{ Name = 'a service principal owner'; Overrides = @{ 'ad sp owner' = '[{"id":"someone-else"}]' }; Says = 'service principal of cix-dashboard-deploy-dev has other owners' },
    @{ Name = 'API permissions or directory roles'; Overrides = @{ 'rest' = '{"value":[{"id":"x"}]}' }; Says = 'has appRoleAssignments' })) {
  Check "setup-ci-deploy.ps1 refuses a reused identity with $($case.Name), changing nothing" {
    $r = Invoke-SetupCi $case.Overrides
    if (-not $r.Error -or -not $r.Error.Contains($case.Says)) { throw "got: $($r.Error)" }
    if ($r.Calls -match '(?m)\b(create|delete)\b') { throw "it changed something before refusing: $(($r.Calls -split "`n" | Where-Object { $_ -match 'create|delete' }) -join '; ')" }
  }
}

# setup-ci-deploy.ps1 -For agents: the identity CI deploys the engine and the jobs with, on an environment with the platform.
$agentsRegistryId = '/subscriptions/x/resourceGroups/rg-cix-citest/providers/Microsoft.ContainerRegistry/registries/crcixcitest1'
$agentsGroupId = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-cix-citest'
$agentsTargets = @('Microsoft.App/containerApps/ca-cix-citest-engine', 'Microsoft.App/jobs/caj-cix-citest-trader', 'Microsoft.App/jobs/caj-cix-citest-requests',
  'Microsoft.App/jobs/caj-cix-citest-analyst') | ForEach-Object { "$agentsGroupId/providers/$_" }
$agentsOthers = @('Microsoft.App/managedEnvironments/cae-cix-citest', 'Microsoft.ManagedIdentity/userAssignedIdentities/id-cix-citest-engine',
  'Microsoft.KeyVault/vaults/kvcixcitest1') | ForEach-Object { "$agentsGroupId/providers/$_" }
$agentsResources = '[' + ((@($agentsTargets) + @($agentsOthers) | ForEach-Object { "{`"id`":`"$_`"}" }) -join ',') + ']'
$agentsActions = '["Microsoft.App/containerApps/read","Microsoft.App/containerApps/revisions/deactivate/action","Microsoft.App/containerApps/revisions/read","Microsoft.App/containerApps/write","Microsoft.App/jobs/read","Microsoft.App/jobs/write","Microsoft.ContainerRegistry/registries/read"]'
# The role as the script made it before deployments stopped the engine's old revision (#80).
$agentsActionsBefore = '["Microsoft.App/containerApps/read","Microsoft.App/containerApps/revisions/read","Microsoft.App/containerApps/write","Microsoft.App/jobs/read","Microsoft.App/jobs/write","Microsoft.ContainerRegistry/registries/read"]'
# The GitHub environment's rules as GitHub gives them back once set: the owner (ID 11) alone, no admin bypass, chosen branches.
$liveRules = '{"name":"citest","can_admins_bypass":false,"protection_rules":[{"type":"required_reviewers","prevent_self_review":false,"reviewers":[{"type":"User","reviewer":{"login":"owner","id":11}}]},{"type":"branch_policy"}],"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
function New-FakeGh([string]$Dir, [string]$Rules = $liveRules, [string]$Branches = '[]', [string]$BranchesAfter = '[{"name":"main","type":"branch"}]') {
  <# A fake gh next to the fake az, logging to the same calls.log (with the environment rules it was sent): the GitHub
     environment citest of owner/repo, its branch policies ($BranchesAfter once one was added), and variables. #>
  if ($onWindows) {
    $lines = @('@echo off', 'echo gh %* >> "%~dp0calls.log"', 'if "%1 %2"=="repo view" echo owner/repo& exit /b 0',
      'if "%1 %2 %3 %4"=="api --method PUT repos/owner/repo/environments/citest" type "%~6" >> "%~dp0calls.log"& exit /b 0',
      'if "%1 %2 %3"=="api --method POST" type nul > "%~dp0main-allowed"& exit /b 0',
      "if `"%1 %2`"==`"api repos/owner/repo/environments/citest/deployment-branch-policies`" if exist `"%~dp0main-allowed`" (echo $BranchesAfter& exit /b 0) else (echo $Branches& exit /b 0)",
      "if `"%*`"==`"api repos/owner/repo/environments/citest`" echo $Rules& exit /b 0",
      'if "%1 %2"=="variable set" exit /b 0', 'exit /b 1')
    [IO.File]::WriteAllText((Join-Path $Dir 'gh.cmd'), ($lines -join "`r`n"), [Text.Encoding]::ASCII)
  }
  else {
    $lines = @('#!/bin/sh', 'd="$(dirname "$0")"', 'echo "gh $*" >> "$d/calls.log"',
      'case "$1 $2" in "repo view") echo owner/repo; exit 0 ;; esac',
      'if [ "$1 $2 $3 $4" = "api --method PUT repos/owner/repo/environments/citest" ]; then cat "$6" >> "$d/calls.log"; exit 0; fi',
      'if [ "$1 $2 $3" = "api --method POST" ]; then touch "$d/main-allowed"; exit 0; fi',
      "if [ `"`$1 `$2`" = 'api repos/owner/repo/environments/citest/deployment-branch-policies' ]; then if [ -f `"`$d/main-allowed`" ]; then echo '$BranchesAfter'; else echo '$Branches'; fi; exit 0; fi",
      "if [ `"`$*`" = 'api repos/owner/repo/environments/citest' ]; then echo '$Rules'; exit 0; fi",
      'if [ "$1 $2" = "variable set" ]; then exit 0; fi', 'exit 1')
    $script = Join-Path $Dir 'gh'
    [IO.File]::WriteAllText($script, (($lines -join "`n") + "`n"))
    chmod +x $script
  }
}

function Invoke-SetupAgentsCi([hashtable]$Overrides, [string]$Deploy = 'platform', [bool]$Protected = $false, [hashtable]$Gh = @{}, [switch]$SetGitHubVariables) {
  $file = Join-CixPath $repo 'infra' 'environments' 'citest.json'
  $json = (Get-CitestJson $Deploy)
  if ($Protected) { $json = $json.Replace('"protected": false', '"protected": true') }
  [IO.File]::WriteAllText($file, $json)
  $extra = @{}; foreach ($k in $cleanApp.Keys) { $extra[$k] = $cleanApp[$k] }
  $extra['ad app list'] = '[]'; $extra['ad app create'] = '{"appId":"66666666-6666-6666-6666-666666666666"}'
  $extra['ad sp list'] = '[]'; $extra['ad sp create'] = '{"id":"77777777-7777-7777-7777-777777777777"}'
  $extra['acr list'] = '[{"name":"crcixcitest1","tags":{"cix-environment":"citest"}}]'
  $extra['acr show'] = $agentsRegistryId
  $extra['resource list'] = $agentsResources
  foreach ($k in $Overrides.Keys) { $extra[$k] = $Overrides[$k] }
  try {
    return Invoke-WithFakeAz @{ GroupExists = 'true'; Extra = $extra } {
      # A protected environment's setup needs gh: the fake one, never the real one.
      if ($Protected) { New-FakeGh -Dir (Split-Path -Parent (Get-Command az -CommandType Application | Select-Object -First 1).Source) @Gh }
      & (Join-Path $azureTools 'setup-ci-deploy.ps1') -Environment citest -Repository 'owner/repo' -RepositoryIds '11/22' -For agents -Yes -SetGitHubVariables:$SetGitHubVariables
    }
  }
  finally { Remove-Item $file -Force }
}

Check 'setup-ci-deploy.ps1 -For agents (-Yes), platform: its own identity, AcrPush and the deployer role on the registry only, trust last' {
  $r = Invoke-SetupAgentsCi @{}
  if ($r.Error) { throw "$($r.Error) -- $($r.Output)" }
  $calls = $r.Calls.Replace('"', '') # Windows logs arguments with spaces in quotes
  $creates = @($calls -split "`n" | Where-Object { $_ -match '\bcreate\b' })
  if ($creates[-1] -notmatch 'federated-credential create') { throw "the trust for main must be created last; creates were: $($creates -join '; ')" }
  foreach ($call in @('ad app create --display-name cix-agents-deploy-citest', 'role definition create',
      "--role AcrPush --scope $agentsRegistryId", "--role CIX agents deployer (citest) --scope $agentsRegistryId")) {
    if (-not $calls.Contains($call)) { throw "no '$call' in: $calls" }
  }
  $assigned = @($calls -split "`n" | Where-Object { $_ -match 'role assignment create' })
  Expect $assigned.Count 2 'role assignments'
  $onGroup = @($assigned | Where-Object { $_ -match "--scope $([regex]::Escape($agentsGroupId))(\s|$)" })
  if ($onGroup.Count -gt 0) { throw "assigned something on the whole group: $($onGroup -join '; ')" }
  foreach ($expected in @('AGENTS_AZURE_CLIENT_ID = 66666666-6666-6666-6666-666666666666', 'AGENTS_REGISTRY = crcixcitest1', 'AGENTS_ENVIRONMENT = citest',
      'Assigned AcrPush on crcixcitest1.', 'run this again.')) {
    if (-not $r.Output.Contains($expected)) { throw "missing '$expected' in: $($r.Output)" }
  }
  if ($r.Output.Contains('DASHBOARD_ENVIRONMENT') -or $calls.Contains('staticwebapp')) { throw 'set up the dashboard instead' }
}

Check 'setup-ci-deploy.ps1 -For agents (-Yes), apps: the deployer role on the engine and the jobs, never the group' {
  $r = Invoke-SetupAgentsCi @{} 'apps'
  if ($r.Error) { throw "$($r.Error) -- $($r.Output)" }
  $calls = $r.Calls.Replace('"', '')
  foreach ($scope in @($agentsTargets) + @($agentsRegistryId)) {
    if (-not $calls.Contains("--role CIX agents deployer (citest) --scope $scope")) { throw "the deployer role isn't on $scope`: $($r.Calls)" }
  }
  $assigned = @($calls -split "`n" | Where-Object { $_ -match 'role assignment create' })
  Expect $assigned.Count 6 'role assignments (AcrPush, and the deployer role on the registry, the engine and the jobs)'
  $beyond = @($assigned | Where-Object { $_ -match "--scope $([regex]::Escape($agentsGroupId))(\s|$)" -or $_ -match 'managedEnvironments|userAssignedIdentities|kvcixcitest1' })
  if ($beyond.Count -gt 0) { throw "assigned something beyond those: $($beyond -join '; ')" }
  if ($r.Output.Contains('run this again')) { throw 'asked to run again although apps is deployed' }
}

Check 'setup-ci-deploy.ps1 -For agents accepts its own earlier setup, changing nothing' {
  $r = Invoke-SetupAgentsCi @{
    'ad app list'                 = '[{"appId":"66666666-6666-6666-6666-666666666666","displayName":"cix-agents-deploy-citest"}]'
    'ad sp list'                  = '[{"id":"77777777-7777-7777-7777-777777777777"}]'
    'ad app federated-credential' = $mainCredential
    'role definition'             = "[{`"permissions`":[{`"actions`":$agentsActions,`"notActions`":[],`"dataActions`":[],`"notDataActions`":[]}],`"assignableScopes`":[`"$agentsGroupId`"]}]"
    'role assignment'             = "[{`"roleDefinitionName`":`"AcrPush`",`"scope`":`"$agentsRegistryId`"},{`"roleDefinitionName`":`"CIX agents deployer (citest)`",`"scope`":`"$agentsRegistryId`"}]"
  }
  if ($r.Error) { throw "$($r.Error) -- $($r.Output)" }
  foreach ($expected in @('Already trusts repo:owner@11/repo@22:ref:refs/heads/main.', 'Exists, with exactly the expected actions.', 'Already assigned AcrPush on crcixcitest1.', 'Already assigned CIX agents deployer (citest) on crcixcitest1.')) {
    if (-not $r.Output.Contains($expected)) { throw "missing '$expected' in: $($r.Output)" }
  }
  if ($r.Calls -match '(?m)\bcreate\b') { throw "it changed something: $($r.Calls)" }
}

Check 'setup-ci-deploy.ps1 -For agents adds what its earlier role lacks (stopping revisions), in place' {
  $r = Invoke-SetupAgentsCi @{
    'ad app list'                 = '[{"appId":"66666666-6666-6666-6666-666666666666","displayName":"cix-agents-deploy-citest"}]'
    'ad sp list'                  = '[{"id":"77777777-7777-7777-7777-777777777777"}]'
    'ad app federated-credential' = $mainCredential
    'role definition'             = "[{`"permissions`":[{`"actions`":$agentsActionsBefore,`"notActions`":[],`"dataActions`":[],`"notDataActions`":[]}],`"assignableScopes`":[`"$agentsGroupId`"]}]"
    'role assignment'             = "[{`"roleDefinitionName`":`"AcrPush`",`"scope`":`"$agentsRegistryId`"},{`"roleDefinitionName`":`"CIX agents deployer (citest)`",`"scope`":`"$agentsRegistryId`"}]"
  }
  if ($r.Error) { throw "$($r.Error) -- $($r.Output)" }
  if (-not $r.Calls.Contains('role definition update')) { throw "the role wasn't updated: $($r.Calls)" }
  if (-not $r.Output.Contains('Added Microsoft.App/containerApps/revisions/deactivate/action.')) { throw "missing what was added in: $($r.Output)" }
  if ($r.Calls -match '(?m)\bcreate\b') { throw "it created something: $($r.Calls)" }
}

foreach ($case in @(
    @{ Name = 'agents.deploy none'; Deploy = 'none'; Overrides = @{}; Says = 'run provision.ps1 with agents.deploy registry or platform first' },
    @{ Name = 'a protected environment without its apps'; Deploy = 'platform'; Protected = $true; Overrides = @{}; Says = 'deploy the live engine with provision.ps1 first' },
    @{ Name = 'a protected environment''s identity trusting main itself'; Deploy = 'apps'; Protected = $true; Overrides = @{ 'ad app list' = '[{"appId":"66666666-6666-6666-6666-666666666666","displayName":"cix-agents-deploy-citest"}]'; 'ad sp list' = '[{"id":"77777777-7777-7777-7777-777777777777"}]'; 'ad app federated-credential' = $mainCredential }; Says = 'also trusts repo:owner@11/repo@22:ref:refs/heads/main' },
    @{ Name = 'apps not deployed yet'; Deploy = 'apps'; Overrides = @{ 'resource list' = '[]' }; Says = "ca-cix-citest-engine isn't in rg-cix-citest" },
    @{ Name = 'an older, broader role of the same name'; Deploy = 'platform'; Overrides = @{ 'role definition' = "[{`"permissions`":[{`"actions`":[`"Microsoft.App/containerApps/listSecrets/action`",`"Microsoft.App/containerApps/write`"],`"notActions`":[],`"dataActions`":[],`"notDataActions`":[]}],`"assignableScopes`":[`"$agentsGroupId`"]}]" }; Says = 'grants other rights than it should' },
    @{ Name = 'no registry yet'; Deploy = 'platform'; Overrides = @{ 'acr list' = '[]' }; Says = 'No container registry for citest' },
    @{ Name = 'a reused identity holding another role'; Deploy = 'platform'; Overrides = @{ 'ad app list' = '[{"appId":"66666666-6666-6666-6666-666666666666","displayName":"cix-agents-deploy-citest"}]'; 'ad sp list' = '[{"id":"77777777-7777-7777-7777-777777777777"}]'; 'role assignment' = '[{"roleDefinitionName":"Owner","scope":"/subscriptions/x"}]' }; Says = 'also holds Owner on /subscriptions/x' })) {
  Check "setup-ci-deploy.ps1 -For agents refuses: $($case.Name)" {
    $r = Invoke-SetupAgentsCi $case.Overrides $case.Deploy ([bool]$case['Protected'])
    if (-not $r.Error -or -not $r.Error.Contains($case.Says)) { throw "got: $($r.Error)" }
    if ($r.Calls -match '(?m)\bcreate\b') { throw 'it changed something before refusing' }
  }
}

Check 'setup-ci-deploy.ps1 -For agents (-Yes), protected: trusts only its GitHub environment, and sets LIVE_* variables alone' {
  $r = Invoke-SetupAgentsCi @{} 'apps' $true
  if ($r.Error) { throw "$($r.Error) -- $($r.Output)" }
  $calls = $r.Calls.Replace('"', '')
  $creates = @($calls -split "`n" | Where-Object { $_ -match '\bcreate\b' })
  if ($creates[-1] -notmatch 'federated-credential create') { throw "the trust must be created last; creates were: $($creates -join '; ')" }
  foreach ($scope in @($agentsTargets) + @($agentsRegistryId)) {
    if (-not $calls.Contains("--role CIX agents deployer (citest) --scope $scope")) { throw "the deployer role isn't on $scope`: $($r.Calls)" }
  }
  Expect @($calls -split "`n" | Where-Object { $_ -match 'role assignment create' }).Count 6 'role assignments'
  foreach ($expected in @('trusted only for repo:owner@11/repo@22:environment:citest', 'Trusts repo:owner@11/repo@22:environment:citest.',
      'LIVE_AZURE_CLIENT_ID = 66666666-6666-6666-6666-666666666666', 'LIVE_REGISTRY = crcixcitest1', 'LIVE_TENANT_ID = 00000000-0000-0000-0000-0000000000aa',
      'LIVE_SUBSCRIPTION_ID = 00000000-0000-0000-0000-000000000001', 'for your approval (Review deployments')) {
    if (-not $r.Output.Contains($expected)) { throw "missing '$expected' in: $($r.Output)" }
  }
  foreach ($never in @('refs/heads/main', 'AGENTS_', ' AZURE_CLIENT_ID', ' AZURE_TENANT_ID', ' AZURE_SUBSCRIPTION_ID')) {
    if ($r.Output.Contains($never)) { throw "mentions '$never' in: $($r.Output)" }
  }
  # The environment's rules, set and read back before Azure trusts it; the variables only with -SetGitHubVariables.
  foreach ($rule in @('"can_admins_bypass":\s*false', '"prevent_self_review":\s*false', '"custom_branch_policies":\s*true', '"protected_branches":\s*false', '"type":\s*"User"', '"id":\s*11\b')) {
    if ($r.Calls -notmatch $rule) { throw "the environment wasn't sent $rule`: $($r.Calls)" }
  }
  foreach ($call in @('gh api --method POST repos/owner/repo/environments/citest/deployment-branch-policies -f name=main -f type=branch', 'gh api repos/owner/repo/environments/citest')) {
    if (-not $calls.Contains($call)) { throw "no '$call' in: $calls" }
  }
  if ($calls.LastIndexOf('gh api repos/owner/repo/environments/citest') -gt $calls.IndexOf('federated-credential create')) { throw 'Azure trusted the environment before its rules were read back' }
  if ($calls.Contains('gh variable set')) { throw 'set variables without -SetGitHubVariables' }
  if (-not $r.Output.Contains('waits for your approval, and only runs from main')) { throw "no note in: $($r.Output)" }

  $r = Invoke-SetupAgentsCi @{} 'apps' $true -SetGitHubVariables
  if ($r.Error) { throw "$($r.Error) -- $($r.Output)" }
  foreach ($k in 'LIVE_AZURE_CLIENT_ID', 'LIVE_REGISTRY', 'LIVE_TENANT_ID', 'LIVE_SUBSCRIPTION_ID') {
    if (-not $r.Calls.Contains("gh variable set $k --repo owner/repo")) { throw "didn't set $k`: $($r.Calls)" }
  }
  if ($r.Calls -match 'variable set (AGENTS|AZURE)_') { throw "touched paper's variables: $($r.Calls)" }
}

foreach ($case in @(
    @{ Name = 'admins able to skip the review'; Gh = @{ Rules = $liveRules.Replace('"can_admins_bypass":false', '"can_admins_bypass":true') }; Says = 'admins can skip its review' },
    @{ Name = 'another reviewer beside the owner'; Gh = @{ Rules = $liveRules.Replace('"id":11}}]', '"id":11}},{"type":"User","reviewer":{"login":"x","id":99}}]') }; Says = 'not you alone' },
    @{ Name = 'no required reviewer'; Gh = @{ Rules = '{"name":"citest","can_admins_bypass":false,"protection_rules":[],"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}' }; Says = 'reviewers are none' },
    @{ Name = 'other branches allowed'; Gh = @{ Branches = '[{"name":"main","type":"branch"},{"name":"dev*","type":"branch"}]' }; Says = 'also allows branch:dev*' },
    @{ Name = 'every branch allowed'; Gh = @{ Rules = $liveRules.Replace(',"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}', ',"deployment_branch_policy":null') }; Says = "isn't limited to chosen branches" })) {
  Check "setup-ci-deploy.ps1 -For agents, protected, refuses a GitHub environment with $($case.Name), before Azure trusts it" {
    $r = Invoke-SetupAgentsCi @{} 'apps' $true $case.Gh
    if (-not $r.Error -or -not $r.Error.Contains($case.Says)) { throw "got: $($r.Error) -- $($r.Calls)" }
    if ($r.Calls -match 'federated-credential create') { throw 'Azure trusts the environment anyway' }
  }
}

# --- setup-dashboard-requests.ps1: the dashboard's create-only writer identity (ADR-0012) -------------------------------------
$writerSite = '{"id":"/subscriptions/x/resourceGroups/rg-cix-dev/providers/Microsoft.Web/staticSites/stapp-cix-dev","name":"stapp-cix-dev","defaultHostname":"dash.example"}'
$writerAccount = '[{"id":"/subscriptions/x/resourceGroups/rg-shared/providers/Microsoft.DocumentDB/databaseAccounts/cosmos-shared-x","name":"cosmos-shared-x","documentEndpoint":"https://cosmos-shared-x.documents.azure.com:443/","tags":{"shared-role":"cosmos"}}]'
$writerScope = '/subscriptions/x/resourceGroups/rg-shared/providers/Microsoft.DocumentDB/databaseAccounts/cosmos-shared-x/dbs/cix/colls/requests'
$writerRole = "[{`"id`":`"/role/r1`",`"name`":`"r1`",`"roleName`":`"CIX dashboard request writer (dev)`",`"assignableScopes`":[`"$writerScope`"],`"permissions`":[{`"dataActions`":[`"Microsoft.DocumentDB/databaseAccounts/readMetadata`",`"Microsoft.DocumentDB/databaseAccounts/sqlDatabases/containers/items/create`"],`"notDataActions`":[]}]}]"
$fakePassword = @('fake', 'writer', 'pass', '7f3a') -join '-' # built at run time; must never appear in output or on a command line
$newWriter = @{
  'staticwebapp show'                     = $writerSite
  'ad signed-in-user'                     = '{"id":"me"}'
  'ad app list'                           = '[]'
  'ad app create'                         = '{"appId":"44444444-4444-4444-4444-444444444444"}'
  'ad sp create'                          = '{"id":"55555555-5555-5555-5555-555555555555"}'
  'cosmosdb sql role definition list'     = '[]'
  'cosmosdb sql role definition create'   = '{"id":"/role/r1","name":"r1"}'
  'ad app credential'                     = "{`"appId`":`"44444444-4444-4444-4444-444444444444`",`"password`":`"$fakePassword`"}"
  'rest'                                  = '{"value":[],"properties":{"COSMOS_ENDPOINT":"https://cosmos-shared-x.documents.azure.com:443/"}}'
  'staticwebapp users list'               = '[]'
  'staticwebapp users invite'             = 'https://dash.example/.auth/invitations/abc'
}
$existingWriter = @{
  'staticwebapp show'                     = $writerSite
  'ad signed-in-user'                     = '{"id":"me"}'
  'ad app list'                           = '[{"appId":"44444444-4444-4444-4444-444444444444","displayName":"cix-dashboard-writer-dev"}]'
  'ad app show'                           = '{"appId":"44444444-4444-4444-4444-444444444444","passwordCredentials":[{"displayName":"cix-dashboard-requests"}],"keyCredentials":[]}'
  'ad app federated-credential'           = '[]'
  'ad app owner'                          = '[{"id":"me"}]'
  'ad sp list'                            = '[{"id":"55555555-5555-5555-5555-555555555555"}]'
  'ad sp show'                            = '{"id":"55555555-5555-5555-5555-555555555555","passwordCredentials":[],"keyCredentials":[]}'
  'ad sp owner'                           = '[]'
  'role assignment'                       = '[]'
  'cosmosdb sql role definition list'     = $writerRole
  'cosmosdb sql role assignment list'     = "[{`"principalId`":`"55555555-5555-5555-5555-555555555555`",`"roleDefinitionId`":`"/role/r1`",`"scope`":`"$writerScope`"},{`"principalId`":`"someone-else`",`"roleDefinitionId`":`"/role/other`",`"scope`":`"/`"}]"
  'rest'                                  = '{"value":[],"properties":{"COSMOS_WRITER_TENANT_ID":"00000000-0000-0000-0000-0000000000aa","COSMOS_WRITER_CLIENT_ID":"44444444-4444-4444-4444-444444444444","COSMOS_WRITER_SECRET":"set","DASHBOARD_OWNER_USER_ID":"owner-uid"}}'
  'staticwebapp users list'               = '[{"displayName":"owner@example.com","provider":"aad","userId":"owner-uid","roles":"anonymous,authenticated,owner"}]'
}
# The second role, on the live engine's requests (ADR-0018): dev's account also holds prod's database, cix-live.
$liveScope = $writerScope.Replace('/dbs/cix/', '/dbs/cix-live/')
$liveRoleJson = $writerRole.Replace('"/role/r1"', '"/role/r2"').Replace('"r1"', '"r2"').Replace('CIX dashboard request writer (dev)', 'CIX dashboard live request writer (dev)').Replace($writerScope, $liveScope)
$bothRoles = $writerRole.Substring(0, $writerRole.Length - 1) + ',' + $liveRoleJson.Substring(1)
$writerAssignment = "{`"principalId`":`"55555555-5555-5555-5555-555555555555`",`"roleDefinitionId`":`"/role/r1`",`"scope`":`"$writerScope`"}"
$liveAssignment = "{`"principalId`":`"55555555-5555-5555-5555-555555555555`",`"roleDefinitionId`":`"/role/r2`",`"scope`":`"$liveScope`"}"
function Invoke-SetupWriter([hashtable]$Base, [hashtable]$Overrides = @{}, [hashtable]$More = @{}) {
  $extra = @{}; foreach ($k in $Base.Keys) { $extra[$k] = $Base[$k] }
  foreach ($k in $Overrides.Keys) { $extra[$k] = $Overrides[$k] }
  return Invoke-WithFakeAz @{ GroupExists = 'true'; CosmosAccounts = $writerAccount; Extra = $extra } {
    & (Join-Path $paperDbTools 'setup-dashboard-requests.ps1') -Environment dev -OwnerAccount 'owner@example.com' -Yes @More
  }
}

Check 'setup-dashboard-requests.ps1 (-Yes) creates a create-only identity and stores its secret without ever showing it' {
  $r = Invoke-SetupWriter $newWriter
  if ($r.Error) { throw "failed: $($r.Error)" }
  foreach ($call in 'ad app create', 'ad sp create', 'cosmosdb sql role definition create', 'cosmosdb sql role assignment create', 'ad app credential reset', 'staticwebapp users invite') {
    if ($r.Calls -notmatch [regex]::Escape($call)) { throw "no '$call' call: $($r.Calls)" }
  }
  if ($r.Calls -notmatch 'cosmosdb sql role assignment create .*--scope /dbs/cix/colls/requests') { throw 'the assignment is not scoped to the requests container' }
  if ($r.Calls -notmatch 'rest --method put --url https://management\.azure\.com/subscriptions/x/resourceGroups/rg-cix-dev/providers/Microsoft\.Web/staticSites/stapp-cix-dev/config/appsettings\S* --body @') {
    throw "the settings weren't written from a file: $($r.Calls)"
  }
  if ($r.Calls -match '--append') { throw 'an earlier secret would stay valid' }
  if ($r.Output.Contains($fakePassword) -or $r.Calls.Contains($fakePassword)) { throw 'the secret was printed or put on a command line' }
  if ($r.Output -notmatch 'auth/invitations/abc') { throw "the invitation link wasn't shown: $($r.Output)" }
  if ($r.Calls -notmatch 'users invite .*--invitation-expiration-in-hours 2 ') { throw 'the invitation should expire in 2 hours' }
  if ($r.Calls -notmatch 'staticwebapp users list .*--authentication-provider all ') { throw 'users are listed for all providers only (the API refuses one provider)' }
  if ($r.Output -notmatch 'run this script again') { throw "it didn't say to run it again to confirm the owner: $($r.Output)" }
}

Check 'setup-dashboard-requests.ps1 confirms the owner by user ID once the invitation is accepted' {
  $r = Invoke-SetupWriter $existingWriter @{ 'rest' = '{"value":[],"properties":{"COSMOS_WRITER_TENANT_ID":"00000000-0000-0000-0000-0000000000aa","COSMOS_WRITER_CLIENT_ID":"44444444-4444-4444-4444-444444444444","COSMOS_WRITER_SECRET":"set"}}' }
  if ($r.Error) { throw "failed: $($r.Error)" }
  if ($r.Calls -notmatch '--method put') { throw "the owner wasn't stored: $($r.Calls)" }
  if ($r.Calls -match '(?m)\bcreate\b|credential reset|users invite') { throw "it changed something else: $($r.Calls)" }
  if ($r.Output -notmatch 'Confirmed') { throw "no confirmation: $($r.Output)" }
}

Check 'setup-dashboard-requests.ps1 refuses when someone else holds the owner role' {
  foreach ($case in @(
      @{ Users = '[{"displayName":"owner@example.com","provider":"aad","userId":"owner-uid","roles":"owner"},{"displayName":"stranger@example.com","provider":"aad","userId":"x","roles":"anonymous,owner"}]'; Says = 'stranger@example.com also hold(s) the owner role' },
      @{ Users = '[{"displayName":"owner@example.com","provider":"github","userId":"gh","roles":"owner"}]'; Says = 'owner@example.com also hold(s) the owner role' },
      @{ Users = '[{"displayName":"owner@example.com","userId":"np","roles":"owner"}]'; Says = 'owner@example.com also hold(s) the owner role' },
      @{ Users = '[{"displayName":"owner@example.com","provider":"aad","userId":"a","roles":"owner"},{"displayName":"owner@example.com","provider":"aad","userId":"b","roles":"owner"}]'; Says = 'More than one account named owner@example.com' })) {
    $r = Invoke-SetupWriter $existingWriter @{ 'staticwebapp users list' = $case.Users }
    if (-not $r.Error -or -not $r.Error.Contains($case.Says)) { throw "for $($case.Users) got: $($r.Error)" }
    if ($r.Calls -match '--method put|users invite') { throw "it changed the owner: $($r.Calls)" }
  }
}

Check 'setup-dashboard-requests.ps1 run again changes nothing that is already in place' {
  $r = Invoke-SetupWriter $existingWriter
  if ($r.Error) { throw "failed: $($r.Error)" }
  if ($r.Calls -match '(?m)\bcreate\b|credential reset|--method put|users invite') { throw "it changed something: $($r.Calls)" }
  if ($r.Output -notmatch 'is the confirmed owner') { throw "no owner line: $($r.Output)" }
}

Check 'setup-dashboard-requests.ps1 -RotateSecret replaces the secret only' {
  $r = Invoke-SetupWriter $existingWriter @{ 'ad app credential' = $newWriter['ad app credential'] } @{ RotateSecret = $true }
  if ($r.Error) { throw "failed: $($r.Error)" }
  if ($r.Calls -notmatch 'ad app credential reset' -or $r.Calls -notmatch '--method put') { throw "the secret wasn't replaced: $($r.Calls)" }
  if ($r.Calls -match '(?m)\bcreate\b') { throw 'it created something' }
}

foreach ($case in @(
    @{ Name = 'a client secret it did not create'; Overrides = @{ 'ad app show' = '{"appId":"4","passwordCredentials":[{"displayName":"someone"}],"keyCredentials":[]}' }; Says = "client secrets this script didn't create" },
    @{ Name = 'a second secret of the same name'; Overrides = @{ 'ad app show' = '{"appId":"4","passwordCredentials":[{"displayName":"cix-dashboard-requests"},{"displayName":"cix-dashboard-requests"}],"keyCredentials":[]}' }; Says = 'has 2 client secrets' },
    @{ Name = 'the writer role assigned to someone else'; Overrides = @{ 'cosmosdb sql role assignment list' = "[{`"principalId`":`"55555555-5555-5555-5555-555555555555`",`"roleDefinitionId`":`"/role/r1`",`"scope`":`"$writerScope`"},{`"principalId`":`"intruder`",`"roleDefinitionId`":`"/role/r1`",`"scope`":`"$writerScope`"}]" }; Says = 'is also assigned to intruder' },
    @{ Name = 'a federated credential'; Overrides = @{ 'ad app federated-credential' = '[{"subject":"repo:x/y:ref:refs/heads/main"}]' }; Says = 'trusts external tokens' },
    @{ Name = 'an Azure role'; Overrides = @{ 'role assignment' = '[{"roleDefinitionName":"Reader","scope":"/subscriptions/x"}]' }; Says = 'holds Azure roles (Reader on /subscriptions/x)' },
    @{ Name = 'a broader Cosmos DB role of the same name'; Overrides = @{ 'cosmosdb sql role definition list' = $writerRole.Replace('items/create', 'items/*') }; Says = 'allows more than creating items' },
    @{ Name = 'a same-named role on the whole account'; Overrides = @{ 'cosmosdb sql role definition list' = $writerRole.Replace($writerScope, '/') }; Says = 'allows more than creating items' },
    @{ Name = 'another Cosmos DB role assignment'; Overrides = @{ 'cosmosdb sql role assignment list' = '[{"principalId":"55555555-5555-5555-5555-555555555555","roleDefinitionId":"/role/data-contributor","scope":"/"}]' }; Says = 'other Cosmos DB role assignments' },
    @{ Name = 'a broader live request role'; Overrides = @{ 'cosmosdb sql role definition list' = $writerRole.Substring(0, $writerRole.Length - 1) + ',' + $liveRoleJson.Replace('items/create', 'items/*').Substring(1) }; Says = 'allows more than creating items in cix-live/requests' },
    @{ Name = 'the live request role on the paper container'; Overrides = @{ 'cosmosdb sql role definition list' = $bothRoles.Replace("`"assignableScopes`":[`"$liveScope`"]", "`"assignableScopes`":[`"$writerScope`"]") }; Says = 'allows more than creating items in cix-live/requests' },
    @{ Name = 'the live request role assigned to someone else'; Overrides = @{ 'cosmosdb sql role definition list' = $bothRoles; 'cosmosdb sql role assignment list' = "[$writerAssignment,$liveAssignment,$($liveAssignment.Replace('55555555-5555-5555-5555-555555555555', 'intruder'))]" }; Says = 'is also assigned to intruder' },
    @{ Name = 'the paper role assigned on the live container'; Overrides = @{ 'cosmosdb sql role assignment list' = "[$writerAssignment,$($writerAssignment.Replace($writerScope, $liveScope))]" }; Says = 'other Cosmos DB role assignments' })) {
  Check "setup-dashboard-requests.ps1 refuses a reused identity with $($case.Name), changing nothing" {
    $r = Invoke-SetupWriter $existingWriter $case.Overrides @{ RotateSecret = $true }
    if (-not $r.Error -or -not $r.Error.Contains($case.Says)) { throw "got: $($r.Error)" }
    if ($r.Calls -match '(?m)\bcreate\b|credential reset|--method put|users invite') { throw "it changed something before refusing: $($r.Calls)" }
  }
}

Check 'setup-dashboard-requests.ps1 -LiveRequests adds a create-only role on the live requests container, and nothing else' {
  $r = Invoke-SetupWriter $existingWriter @{ 'cosmosdb sql role definition create' = '{"id":"/role/r2","name":"r2"}' } @{ LiveRequests = $true }
  if ($r.Error) { throw "failed: $($r.Error)" }
  if ($r.Calls -notmatch 'cosmosdb sql role definition create .*--body @') { throw "no live role created from a file: $($r.Calls)" }
  if ($r.Calls -notmatch 'cosmosdb sql role assignment create .*--role-definition-id /role/r2 --principal-id 55555555-5555-5555-5555-555555555555 --scope /dbs/cix-live/colls/requests ') { throw "the new live role isn't assigned on cix-live/requests: $($r.Calls)" }
  if (@([regex]::Matches($r.Calls, 'role assignment create')).Count -ne 1) { throw "it assigned more than the live role: $($r.Calls)" }
  if ($r.Calls -match 'credential reset|--method put|users invite') { throw "it changed something else: $($r.Calls)" }
  if ($r.Output -notmatch 'real money') { throw "it didn't say what the role allows: $($r.Output)" }
}

Check 'setup-dashboard-requests.ps1 accepts the live role once in place, with or without -LiveRequests, and changes nothing' {
  foreach ($more in @(@{}, @{ LiveRequests = $true })) {
    $r = Invoke-SetupWriter $existingWriter @{ 'cosmosdb sql role definition list' = $bothRoles; 'cosmosdb sql role assignment list' = "[$writerAssignment,$liveAssignment]" } $more
    if ($r.Error) { throw "failed: $($r.Error)" }
    if ($r.Calls -match '(?m)\bcreate\b|credential reset|--method put|users invite') { throw "it changed something: $($r.Calls)" }
    if ($r.Output -notmatch 'Live requests|Already assigned') { throw "no line about live requests: $($r.Output)" }
  }
}

# dev itself, with no database since ADR-0028: no paper role; a leftover one is deleted, and the live role is the only one.
$oldPaperRole = $writerRole.Replace('"name":"r1"', '"name":"r1"') # its scope, dbs/cix, is the deleted database's
$oldPaperAssignment = $writerAssignment.Replace('{"principalId"', '{"name":"a1","principalId"')
function Invoke-SetupWriterDev([hashtable]$Base, [hashtable]$Overrides = @{}, [hashtable]$More = @{}) {
  $extra = @{}; foreach ($k in $Base.Keys) { $extra[$k] = $Base[$k] }
  foreach ($k in $Overrides.Keys) { $extra[$k] = $Overrides[$k] }
  return Invoke-WithFakeAz @{ GroupExists = 'true'; CosmosAccounts = $writerAccount; Extra = $extra } {
    & (Join-Path $azureTools 'setup-dashboard-requests.ps1') -Environment dev -OwnerAccount 'owner@example.com' -Yes @More
  }
}

Check 'setup-dashboard-requests.ps1 on dev (no database) deletes the leftover paper role, keeps the live one, and creates none' {
  $r = Invoke-SetupWriterDev $existingWriter @{ 'cosmosdb sql role definition list' = $bothRoles; 'cosmosdb sql role assignment list' = "[$oldPaperAssignment,$liveAssignment]" } @{ LiveRequests = $true }
  if ($r.Error) { throw "failed: $($r.Error)" }
  if ($r.Calls -notmatch 'cosmosdb sql role assignment delete .*--role-assignment-id a1 --yes') { throw "the paper role's assignment wasn't deleted: $($r.Calls)" }
  if ($r.Calls -notmatch 'cosmosdb sql role definition delete .*--id r1 --yes') { throw "the paper role wasn't deleted: $($r.Calls)" }
  if ($r.Calls -match '--id r2|role-assignment-id (?!a1)') { throw "it deleted more than the paper role: $($r.Calls)" }
  if ($r.Calls -match '(?m)\bcreate\b|credential reset|--method put|users invite') { throw "it changed something else: $($r.Calls)" }
}

Check 'setup-dashboard-requests.ps1 on dev (no database) gives a new identity the live role only' {
  $r = Invoke-SetupWriterDev $newWriter @{ 'cosmosdb sql role definition create' = '{"id":"/role/r2","name":"r2"}' } @{ LiveRequests = $true }
  if ($r.Error) { throw "failed: $($r.Error)" }
  if (@([regex]::Matches($r.Calls, 'role definition create')).Count -ne 1) { throw "it created more than the live role: $($r.Calls)" }
  if ($r.Calls -notmatch 'role assignment create .*--scope /dbs/cix-live/colls/requests ') { throw "the live role isn't assigned on cix-live/requests: $($r.Calls)" }
  if ($r.Calls -match '/dbs/cix/') { throw "it touched the paper database: $($r.Calls)" }
}

Check 'setup-dashboard-requests.ps1 on dev (no database) without -LiveRequests says the requests need it' {
  $r = Invoke-SetupWriterDev $existingWriter @{ 'cosmosdb sql role definition list' = $liveRoleJson; 'cosmosdb sql role assignment list' = "[$liveAssignment]" }
  if ($r.Error) { throw "failed: $($r.Error)" }
  if ($r.Output -notmatch 'pass -LiveRequests') { throw "no hint: $($r.Output)" }
  if ($r.Calls -match '(?m)\bcreate\b|delete|credential reset|--method put|users invite') { throw "it changed something: $($r.Calls)" }
}

Check 'reset-database.ps1 refuses dev: it has no database' {
  $r = Invoke-WithFakeAz @{ GroupExists = 'true'; GroupTags = '{"cix-environment":"dev","cix-protected":"false"}'; CosmosAccounts = $sharedAccount; GroupList = '[]' } {
    & (Join-Path $azureTools 'reset-database.ps1') -Environment dev -Target All
  }
  if (-not $r.Error -or -not $r.Error.Contains('names no database')) { throw "got: $($r.Error)" }
}

Check 'the CIX template deploys a database, and the engine roles on it, only when it names one' {
  $main = [IO.File]::ReadAllText((Join-CixPath $repo 'infra' 'main.bicep'))
  if ($main -notmatch "module database 'modules/cosmos-database\.bicep' = if \(hasDatabase\)") { throw 'the database is deployed unconditionally' }
  if ($main -notmatch "module engineCosmosAccess 'modules/cosmos-engine-access\.bicep' = if \(hasPlatform && hasDatabase\)") { throw 'engine roles without a database' }
  if ([IO.File]::ReadAllText((Join-CixPath $repo 'infra' 'modules' 'dashboard.bicep')) -match 'COSMOS_DATABASE:') { throw 'the dashboard still gets COSMOS_DATABASE' }
}

Import-Module (Join-Path $azureTools 'CixAzure.psm1') -Force # the copy's scripts imported the copy's module
Remove-Item $paperDb -Recurse -Force -ErrorAction SilentlyContinue

Check 'only the deploy-dashboard and deploy-live jobs may request Azure sign-in tokens, and workflows run only on push, pull_request or workflow_dispatch' {
  # A guard against accidents, not a security control: anyone who can change main can change this test too (ADR-0010).
  $files = @(Get-ChildItem (Join-CixPath $repo '.github' 'workflows') -File | Where-Object { $_.Extension -in '.yml', '.yaml' })
  if ($files.Count -eq 0) { throw 'no workflows found' }
  foreach ($f in $files) {
    $lines = [IO.File]::ReadAllLines($f.FullName)
    $text = $lines -join "`n"
    if ($text -match 'write-all') { throw "$($f.Name) grants write-all" }
    # Triggers: the keys under the top-level on:, or its inline value.
    $triggers = @()
    for ($i = 0; $i -lt $lines.Count; $i++) {
      if ($lines[$i] -match '^["'']?on["'']?\s*:\s*(.*)$') {
        $inline = $Matches[1].Trim()
        if ($inline -and -not $inline.StartsWith('#')) { $triggers += @($inline.Trim('[', ']', '{', '}') -split ',' | ForEach-Object { ($_ -split ':')[0].Trim(' ', '"', "'") } | Where-Object { $_ }) }
        for ($j = $i + 1; $j -lt $lines.Count -and ($lines[$j] -match '^\s' -or $lines[$j] -eq ''); $j++) {
          if ($lines[$j] -match '^  ["'']?([A-Za-z_]+)["'']?\s*:') { $triggers += $Matches[1] }
        }
      }
    }
    if ($triggers.Count -eq 0) { throw "$($f.Name): couldn't read its triggers" }
    $unexpected = @($triggers | Where-Object { $_ -notin 'push', 'pull_request', 'workflow_dispatch' })
    if ($unexpected.Count -gt 0) { throw "$($f.Name) runs on $($unexpected -join ', '); only push, pull_request and workflow_dispatch are allowed" }
    # id-token, in any spelling, only in ci.yml: once inside each of the deploy-dashboard and deploy-live jobs (no paper deploy since ADR-0028).
    $grants = @([regex]::Matches($text, 'id-token'))
    if ($f.Name -ne 'ci.yml') { if ($grants.Count -gt 0) { throw "$($f.Name) mentions id-token" }; continue }
    Expect $grants.Count 2 'id-token mentions in ci.yml'
    foreach ($job in 'deploy-dashboard', 'deploy-live') {
      $jobStart = $text.IndexOf("`n  ${job}:")
      if ($jobStart -lt 0) { throw "ci.yml has no $job job" }
      $next = [regex]::Match($text.Substring($jobStart + 1), '\n  [A-Za-z_-]+:')
      $jobEnd = if ($next.Success) { $jobStart + 1 + $next.Index } else { $text.Length }
      $inside = @($grants | Where-Object { $_.Index -gt $jobStart -and $_.Index -lt $jobEnd })
      Expect $inside.Count 1 "id-token mentions in the $job job"
    }
  }
}

Check 'provision.ps1 refuses a database that exists but no CIX environment claims' {
  $r = Invoke-CitestProvision @{ GroupExists = 'true'; CosmosAccounts = $sharedAccount; GroupList = '[]'; DatabaseExists = $true } @{ WhatIfOnly = $true }
  if (-not $r.Error -or -not $r.Error.Contains("already exists in cosmos-shared-x but no CIX environment claims it")) { throw "got: $($r.Error)" }
}

$citestClaim = '{"name":"rg-cix-citest","managedBy":null,"tags":{"cix-database":"cix-citest","cix-cosmos-account":"cosmos-shared-x"}}'
function Get-ManagedClaim([string]$Group) {
  return "{`"name`":`"ME_cae-cix-citest_rg-cix-citest_polandcentral`",`"managedBy`":`"/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/$Group/providers/Microsoft.App/managedEnvironments/cae-cix-citest`",`"tags`":{`"cix-database`":`"cix-citest`",`"cix-cosmos-account`":`"cosmos-shared-x`"}}"
}
Check "provision.ps1 accepts the claim its own Container Apps environment's managed group copies" {
  $r = Invoke-CitestProvision @{ GroupExists = 'true'; CosmosAccounts = $sharedAccount; GroupList = "[$citestClaim,$(Get-ManagedClaim 'RG-CIX-CITEST')]"; DatabaseExists = $true } @{ WhatIfOnly = $true }
  if ($r.Error) { throw $r.Error }
  if (-not $r.Output.Contains('Preview only: nothing was changed.')) { throw "no preview in: $($r.Output)" }
}
Check "provision.ps1 refuses a claim from a group another environment's Container Apps environment manages" {
  $r = Invoke-CitestProvision @{ GroupExists = 'true'; CosmosAccounts = $sharedAccount; GroupList = "[$citestClaim,$(Get-ManagedClaim 'rg-cix-prod')]"; DatabaseExists = $true } @{ WhatIfOnly = $true }
  if (-not $r.Error -or -not $r.Error.Contains('is claimed by resource group(s) ME_cae-cix-citest_rg-cix-citest_polandcentral')) { throw "got: $($r.Error)" }
}

Check 'provision.ps1 refuses to create the shared account over an untagged one' {
  $r = Invoke-WithFakeAz @{ GroupExists = 'true'; CosmosAccounts = '[{"name":"someone-elses","tags":{}}]' } {
    & (Join-Path $azureTools 'provision.ps1') -Environment dev -WhatIfOnly
  }
  if (-not $r.Error -or -not $r.Error.Contains('none tagged shared-role=cosmos')) { throw "got: $($r.Error)" }
}

Check 'two environment files sharing one database are refused' {
  $copy = Join-CixPath $repo 'infra' 'environments' 'prodcopy.json'
  [IO.File]::WriteAllText($copy, (Get-Content (Join-CixPath $repo 'infra' 'environments' 'prod.json') -Raw).Replace('"prod"', '"prodcopy"'))
  try {
    $message = $null
    try { Read-CixEnvironment -Name prod | Out-Null } catch { $message = $_.Exception.Message }
    if (-not $message -or -not $message.Contains("is also used by prodcopy.json")) { throw "got: $message" }
  }
  finally { Remove-Item $copy -Force }
}

Check 'an environment may name no database unless it is protected or runs an engine' {
  foreach ($case in @(
      @{ Name = 'nodbprot'; Edit = { param($j) $j.Replace('"protected": false', '"protected": true') }; Says = 'a protected environment needs cosmos.databaseName' },
      @{ Name = 'nodbapps'; Edit = { param($j) [regex]::Replace($j, '"deploy": "(none|registry|platform|apps)"', '"deploy": "apps"') }; Says = 'agents.deploy apps runs an engine, which needs cosmos.databaseName' })) {
    $file = Join-CixPath $repo 'infra' 'environments' "$($case.Name).json"
    $json = (Get-Content (Join-CixPath $repo 'infra' 'environments' 'dev.json') -Raw).Replace('"dev"', "`"$($case.Name)`"").Replace('rg-cix-dev', "rg-cix-$($case.Name)")
    [IO.File]::WriteAllText($file, (& $case.Edit $json))
    try {
      $message = $null
      try { Read-CixEnvironment -Name $case.Name | Out-Null } catch { $message = $_.Exception.Message }
      if (-not $message -or -not $message.Contains($case.Says)) { throw "$($case.Name): got: $message" }
    }
    finally { Remove-Item $file -Force }
  }
}

# The engine and agents in Azure (agents.deploy apps), against a fake az: an environment file of its own, removed after.
$agentsFake = @{
  'bicep'                 = 'Bicep CLI version 0.33.0'
  'provider show'         = '{"resourceTypes":[{"resourceType":"jobs","locations":["Poland Central"]},{"resourceType":"containerApps","locations":["Poland Central"]},{"resourceType":"managedEnvironments","locations":["Poland Central","Germany West Central"]}]}'
  'ad signed-in-user'     = "{`"id`":`"$ownerId`",`"userPrincipalName`":`"owner@example.com`"}"
  'ad app owner'          = "[{`"id`":`"$ownerId`"}]"
  'keyvault list'         = '[{"name":"kvother","tags":{}},{"name":"kvcixcitest1","tags":{"cix-environment":"citest"}}]'
  'acr list'              = '[{"name":"crcixcitest1","tags":{"cix-environment":"citest"}}]'
  'keyvault secret list'  = '[{"name":"claude-token","id":"https://kvcixcitest1.vault.azure.net/secrets/claude-token"}]'
  'ad app list'           = '[]'
  'ad app create'         = '44444444-4444-4444-4444-444444444444'
  'ad app show'           = '{"appRoles":[]}'
  'ad sp show'            = '{"id":"66666666-6666-6666-6666-666666666666","appRoleAssignmentRequired":false}'
  'rest --method get'     = '{"value":[]}'
  'ad sp owner'           = '[]'
  'ad sp list'            = '[]'
  'acr repository list'   = '["cix-engine","cix-trader"]'
  'acr repository show-tags' = '["abc123","def456"]'
  'acr repository show'   = "sha256:$('5' * 64)"
  'resource list'         = '[]'
  'consumption budget'    = '[{"name":"budget-cix-citest"}]'
  'deployment sub create' = '{"properties":{"outputs":{"cosmosAccountName":{"value":"cosmos-shared-x"},"cosmosEndpoint":{"value":"https://cosmos-shared-x.documents.azure.com:443/"},"staticWebAppName":{"value":"stapp-cix-citest"},"dashboardUrl":{"value":"https://dash.example"},"registryServer":{"value":"crcixcitest1.azurecr.io"},"keyVaultName":{"value":"kvcixcitest1"},"engineAppName":{"value":"ca-cix-citest-engine"},"agentJobNames":{"value":["caj-cix-citest-trader","caj-cix-citest-requests","caj-cix-citest-analyst"]},"agentJobPrincipalIds":{"value":["aaaaaaaa-0000-0000-0000-000000000001","aaaaaaaa-0000-0000-0000-000000000002","aaaaaaaa-0000-0000-0000-000000000003"]}}}}'
}
function Invoke-AgentsProvision([hashtable]$Overrides, [hashtable]$Arguments, [string]$Deploy = 'apps', [bool]$Protected = $false) {
  $file = Join-CixPath $repo 'infra' 'environments' 'citest.json'
  $json = (Get-CitestJson $Deploy)
  if ($Protected) { $json = $json.Replace('"protected": false', '"protected": true') }
  [IO.File]::WriteAllText($file, $json)
  $extra = @{}; foreach ($k in $agentsFake.Keys) { $extra[$k] = $agentsFake[$k] }
  foreach ($k in $Overrides.Keys) { $extra[$k] = $Overrides[$k] }
  try {
    return Invoke-WithFakeAz @{ GroupExists = 'true'; CosmosAccounts = $sharedAccount; GroupList = '[]'; DatabaseExists = $false; Extra = $extra } {
      & (Join-Path $azureTools 'provision.ps1') -Environment citest @Arguments
    }
  }
  finally { Remove-Item $file -Force }
}

$digest5 = "sha256:$('5' * 64)"
Check 'provision.ps1 agents apps (-Yes): creates the engine''s Entra app, deploys both images by digest and reports the apps' {
  $r = Invoke-AgentsProvision @{} @{ Yes = $true; SkipEngineConfig = $true; ImageTag = 'abc123' }
  if ($r.Error) { throw "$($r.Error) -- $($r.Output)" }
  foreach ($expected in @('Engine and agents (apps, in polandcentral)', 'Images: crcixcitest1, tag abc123. Engine: stopped', "cix-engine@$digest5", "cix-trader@$digest5", 'Created the Entra app registration cix-engine-citest',
      'Engine app: ca-cix-citest-engine; jobs: caj-cix-citest-trader, caj-cix-citest-requests, caj-cix-citest-analyst')) {
    if (-not $r.Output.Contains($expected)) { throw "missing '$expected' in: $($r.Output)" }
  }
  foreach ($call in @('ad app update --id 44444444-4444-4444-4444-444444444444 --identifier-uris api://44444444-4444-4444-4444-444444444444', 'ad sp create --id 44444444-4444-4444-4444-444444444444',
      "ad app owner add --id 44444444-4444-4444-4444-444444444444 --owner-object-id $ownerId",
      'acr repository show-tags --name crcixcitest1 --repository cix-engine', 'acr repository show-tags --name crcixcitest1 --repository cix-trader',
      'acr repository show --name crcixcitest1 --image cix-engine:abc123 --query digest', 'acr repository show --name crcixcitest1 --image cix-trader:abc123 --query digest')) {
    if (-not $r.Calls.Contains($call)) { throw "no '$call' in: $($r.Calls)" }
  }
  if ($r.Calls.Contains('keyvault secret set')) { throw 'uploaded claude-token although the vault has it' }
  if ($r.Calls -match 'keyvault secret show') { throw 'read a secret value' }
  if ($r.Calls.Contains('keyvault secret delete') -or $r.Calls.Contains('role assignment delete')) { throw "deleted something: $($r.Calls)" }
  # Only the three job identities may get a token for the engine.
  foreach ($call in @('ad app update --id 44444444-4444-4444-4444-444444444444 --app-roles @', 'ad sp update --id 66666666-6666-6666-6666-666666666666 --set appRoleAssignmentRequired=true')) {
    if (-not $r.Calls.Contains($call)) { throw "no '$call' in: $($r.Calls)" }
  }
  Expect ([regex]::Matches($r.Calls, 'rest --method post --url https://graph\.microsoft\.com/v1\.0/servicePrincipals/66666666-6666-6666-6666-666666666666/appRoleAssignedTo')).Count 3 'app role assignments'
  if ($r.Calls.IndexOf('ad app update --id 44444444-4444-4444-4444-444444444444 --app-roles') -lt $r.Calls.IndexOf('deployment sub create')) { throw 'set up the app role before the deployment made the jobs' }
}

Check 'provision.ps1 agents apps leaves the engine''s app role alone when it is set up, and refuses anyone else assigned to it' {
  $role = '{"appRoles":[{"allowedMemberTypes":["Application"],"id":"77777777-7777-7777-7777-777777777777","isEnabled":true,"value":"CIX.Agent"}]}'
  $sp = '{"id":"66666666-6666-6666-6666-666666666666","appRoleAssignmentRequired":true}'
  $mine = '{"value":[' + ((1..3 | ForEach-Object { "{`"principalId`":`"aaaaaaaa-0000-0000-0000-00000000000$_`",`"appRoleId`":`"77777777-7777-7777-7777-777777777777`",`"principalDisplayName`":`"job$_`"}" }) -join ',') + ']}'
  $r = Invoke-AgentsProvision @{ 'ad app show' = $role; 'ad sp show' = $sp; 'rest --method get' = $mine } @{ Yes = $true; SkipEngineConfig = $true; ImageTag = 'abc123' }
  if ($r.Error) { throw "$($r.Error) -- $($r.Output)" }
  foreach ($never in @('--app-roles', 'ad sp update', 'rest --method post --url https://graph')) { if ($r.Calls.Contains($never)) { throw "ran '$never' although it was set up" } }
  $stranger = $mine.Replace('aaaaaaaa-0000-0000-0000-000000000003', '99999999-9999-9999-9999-999999999999').Replace('job3', 'someone')
  $r = Invoke-AgentsProvision @{ 'ad app show' = $role; 'ad sp show' = $sp; 'rest --method get' = $stranger } @{ Yes = $true; SkipEngineConfig = $true; ImageTag = 'abc123' }
  if (-not $r.Error -or -not $r.Error.Contains('someone (99999999-9999-9999-9999-999999999999)')) { throw "got: $($r.Error)" }
  if ($r.Calls.Contains('rest --method post --url https://graph')) { throw 'assigned the role anyway' }
  # Refused too, before any change: another owner of the service principal, more than one page of assignments, and any
  # assignment from before the role existed (a job identity's default access included).
  foreach ($case in @(
      @{ Overrides = @{ 'ad sp owner' = "[{`"id`":`"$ownerId`"},{`"id`":`"88888888-8888-8888-8888-888888888888`"}]" }; Says = 'other owners (88888888-8888-8888-8888-888888888888)' },
      @{ Overrides = @{ 'rest --method get' = '{"value":[],"@odata.nextLink":"https://graph.microsoft.com/next"}' }; Says = 'more assignments than one page lists' },
      @{ Overrides = @{ 'rest --method get' = '{"value":[{"principalId":"aaaaaaaa-0000-0000-0000-000000000001","appRoleId":"00000000-0000-0000-0000-000000000000","principalDisplayName":"job1"}]}' }; Says = 'job1 (aaaaaaaa-0000-0000-0000-000000000001)' })) {
    $r = Invoke-AgentsProvision $case.Overrides @{ Yes = $true; SkipEngineConfig = $true; ImageTag = 'abc123' }
    if (-not $r.Error -or -not $r.Error.Contains($case.Says)) { throw "got: $($r.Error)" }
    foreach ($never in @('--app-roles', 'ad sp update', 'rest --method post --url https://graph')) { if ($r.Calls.Contains($never)) { throw "ran '$never' before refusing ($($case.Says))" } }
  }
}

Check 'provision.ps1 agents deletes the cosmos-key an earlier template left in Key Vault, and the engine''s access to it' {
  $vaultId = '/subscriptions/x/resourceGroups/rg-cix-citest/providers/Microsoft.KeyVault/vaults/kvcixcitest1'
  $r = Invoke-AgentsProvision @{ 'keyvault secret list' = '[{"name":"cosmos-key"},{"name":"claude-token"}]'; 'keyvault show' = $vaultId } @{ Yes = $true; SkipEngineConfig = $true } 'platform'
  if ($r.Error) { throw "$($r.Error) -- $($r.Output)" }
  foreach ($call in @("role assignment delete --scope $vaultId/secrets/cosmos-key --yes", 'keyvault secret delete --vault-name kvcixcitest1 --name cosmos-key')) {
    if (-not $r.Calls.Contains($call)) { throw "no '$call' in: $($r.Calls)" }
  }
  if ($r.Calls.IndexOf('keyvault secret delete') -lt $r.Calls.IndexOf('deployment sub create')) { throw 'deleted it before the deployment' }
  if (-not $r.Output.Contains('still holds cosmos-key')) { throw "no warning in: $($r.Output)" }
  if ($r.Calls -match 'keyvault secret show') { throw 'read a secret value' }
}

Check 'provision.ps1 agents apps preview creates nothing in Entra' {
  $r = Invoke-AgentsProvision @{} @{ WhatIfOnly = $true; ImageTag = 'abc123' }
  if ($r.Error) { throw "$($r.Error) -- $($r.Output)" }
  foreach ($never in @('ad app create', 'ad app update', 'ad sp create', 'deployment sub create', 'keyvault secret set')) {
    if ($r.Calls.Contains($never)) { throw "a preview ran '$never'" }
  }
  if (-not $r.Output.Contains('the preview uses a placeholder')) { throw "no placeholder note in: $($r.Output)" }
}

Check 'provision.ps1 agents apps keeps the images the engine and the jobs run, by digest, and sends budget alerts where -BudgetEmail says' {
  $apps = '/subscriptions/x/resourceGroups/rg-cix-citest/providers/Microsoft.App'
  $agentDigest = "sha256:$('7' * 64)"
  $running = @{
    # Also an app of another environment in the group, and a job whose name only ends the same: neither is read.
    'resource list' = "[{`"id`":`"$apps/containerApps/ca-cix-citest-engine`",`"name`":`"ca-cix-citest-engine`",`"type`":`"Microsoft.App/containerApps`",`"tags`":{`"cix-environment`":`"citest`"}},{`"id`":`"$apps/containerApps/ca-cix-other-engine`",`"name`":`"ca-cix-other-engine`",`"type`":`"Microsoft.App/containerApps`",`"tags`":{`"cix-environment`":`"other`"}},{`"id`":`"$apps/jobs/caj-cix-citest-trader`",`"name`":`"caj-cix-citest-trader`",`"type`":`"Microsoft.App/jobs`",`"tags`":{`"cix-environment`":`"citest`"}},{`"id`":`"$apps/jobs/old-caj-cix-citest-trader`",`"name`":`"old-caj-cix-citest-trader`",`"type`":`"Microsoft.App/jobs`",`"tags`":{`"cix-environment`":`"citest`"}}]"
    # The engine as deployed before digests (by tag), the trader job by digest.
    'resource show' = "[{`"type`":`"Microsoft.App/containerApps`",`"properties`":{`"template`":{`"containers`":[{`"image`":`"crcixcitest1.azurecr.io/cix-engine:def456`"}]}}},{`"type`":`"Microsoft.App/jobs`",`"properties`":{`"template`":{`"containers`":[{`"image`":`"crcixcitest1.azurecr.io/cix-trader@$agentDigest`"}]}}}]"
  }
  $r = Invoke-AgentsProvision $running @{ Yes = $true; SkipEngineConfig = $true; BudgetEmail = 'alerts@example.com' }
  if ($r.Error) { throw "$($r.Error) -- $($r.Output)" }
  foreach ($expected in @('Images: crcixcitest1, the ones running now', 'alerts to alerts@example.com.')) { if (-not $r.Output.Contains($expected)) { throw "missing '$expected' in: $($r.Output)" } }
  foreach ($call in @("resource show --ids $apps/containerApps/ca-cix-citest-engine $apps/jobs/caj-cix-citest-trader -o json",
      'acr repository show --name crcixcitest1 --image cix-engine:def456 --query digest', "acr repository show --name crcixcitest1 --image cix-trader@$agentDigest --query digest")) {
    if (-not $r.Calls.Contains($call)) { throw "no '$call' in: $($r.Calls)" }
  }
  if ($r.Calls.Contains('show-tags')) { throw "looked for a tag although none was given: $($r.Calls)" }
  if ($r.Calls -cmatch '(^|\s)containerapp ') { throw "used the containerapp extension: $($r.Calls)" }
}

# A protected environment (ADR-0017): the citest copy marked protected, its images from its own registry, where CI pushes them
# (nothing is promoted from a paper environment since ADR-0028; dev's registry stays in the fake to show it is never read).
$devApps = '/subscriptions/x/resourceGroups/rg-cix-dev/providers/Microsoft.App'
function Get-ProtectedFake([string]$RunningDigest = "sha256:$('5' * 64)") {
  <# Both registries, and dev's engine and trader job running $RunningDigest (the fake gives every image the 5s digest). #>
  return @{
    'acr list'      = '[{"name":"crcixcitest1","tags":{"cix-environment":"citest"}},{"name":"crcixdev1","tags":{"cix-environment":"dev"}}]'
    'resource list' = "[{`"id`":`"$devApps/containerApps/ca-cix-dev-engine`",`"name`":`"ca-cix-dev-engine`",`"type`":`"Microsoft.App/containerApps`",`"tags`":{`"cix-environment`":`"dev`"}},{`"id`":`"$devApps/jobs/caj-cix-dev-trader`",`"name`":`"caj-cix-dev-trader`",`"type`":`"Microsoft.App/jobs`",`"tags`":{`"cix-environment`":`"dev`"}}]"
    'resource show' = "[{`"type`":`"Microsoft.App/containerApps`",`"properties`":{`"template`":{`"containers`":[{`"image`":`"crcixdev1.azurecr.io/cix-engine@$RunningDigest`"}]}}},{`"type`":`"Microsoft.App/jobs`",`"properties`":{`"template`":{`"containers`":[{`"image`":`"crcixdev1.azurecr.io/cix-trader@$RunningDigest`"}]}}}]"
  }
}
$protectedFake = Get-ProtectedFake
function New-FakeKeyFiles {
  <# Two files standing in for the exchange keys, with content built at run time: not a secret. #>
  $dir = Join-Path ([IO.Path]::GetTempPath()) "cix-keys-$([guid]::NewGuid().ToString('N'))"
  New-Item -ItemType Directory -Path $dir | Out-Null
  $marker = @('fake', 'exchange', 'key', '9c1d') -join '-'
  [IO.File]::WriteAllText((Join-Path $dir 'api.txt'), $marker)
  [IO.File]::WriteAllText((Join-Path $dir 'private.pem'), $marker)
  [IO.File]::WriteAllText((Join-Path $dir 'bom.txt'), $marker, (New-Object Text.UTF8Encoding $true))
  return @{ Dir = $dir; Api = (Join-Path $dir 'api.txt'); Pem = (Join-Path $dir 'private.pem'); Bom = (Join-Path $dir 'bom.txt'); Marker = $marker }
}

Check 'provision.ps1 protected apps (-Yes): checks access, takes its own registry''s images by digest, uploads the keys unseen, then deploys' {
  $keys = New-FakeKeyFiles
  try {
    $r = Invoke-AgentsProvision $protectedFake @{ Yes = $true; ImageTag = 'abc123'; ExchangeApiKeyFile = $keys.Api; ExchangePrivateKeyFile = $keys.Pem } 'apps' $true
  }
  finally { Remove-Item $keys.Dir -Recurse -Force }
  if ($r.Error) { throw "$($r.Error) -- $($r.Output)" }
  $calls = $r.Calls.Replace('"', '') # Windows logs arguments with spaces in quotes
  foreach ($call in @('role assignment list --all', 'role assignment list --scope /subscriptions/00000000-0000-0000-0000-000000000001 --include-inherited',
      'acr repository show --name crcixcitest1',
      "keyvault secret set --vault-name kvcixcitest1 --name revolutx-api-key --file $($keys.Api)",
      "keyvault secret set --vault-name kvcixcitest1 --name revolutx-private-key --file $($keys.Pem)",
      '--content-type Exchange key')) {
    if (-not $calls.Contains($call)) { throw "no '$call' in: $($r.Calls)" }
  }
  if ($calls.Contains('acr import') -or $calls.Contains('crcixdev1')) { throw "copied or read images from another registry: $($r.Calls)" }
  if ($calls.IndexOf('keyvault secret set') -gt $calls.IndexOf('deployment sub create')) { throw 'uploaded the keys after the deployment that mounts them' }
  if ($r.Output.Contains($keys.Marker) -or $r.Calls.Contains($keys.Marker)) { throw 'showed a key' }
  if ($calls.Contains('cosmosdb keys')) { throw "read the account key for this PC's paper engine" }
  foreach ($expected in @('This environment is protected (real money)', 'The engine stands by')) {
    if (-not $r.Output.Contains($expected)) { throw "missing '$expected' in: $($r.Output)" }
  }
}

$citestGroup = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-cix-citest'
Check 'provision.ps1 protected: anyone but the owner and its own identities with a role on the group, in it or above it, stops -Yes' {
  $row = { param($Role, $Scope, $Id, $Name, $Type) "{`"roleDefinitionName`":`"$Role`",`"scope`":`"$Scope`",`"principalId`":`"$Id`",`"principalName`":`"$Name`",`"principalType`":`"$Type`"}" }
  $roles = '[' + ((
      (& $row 'Contributor' '/subscriptions/00000000-0000-0000-0000-000000000001' 'p1' 'cix-agents-deploy-dev' 'ServicePrincipal'),
      (& $row 'AcrPush' "$citestGroup/providers/Microsoft.ContainerRegistry/registries/crcixcitest1" 'p2' 'cix-agents-deploy-citest' 'ServicePrincipal'),
      (& $row 'Reader' '/providers/Microsoft.Management/managementGroups/mg1' 'p3' 'ops' 'Group'),
      (& $row 'Key Vault Secrets User' "$citestGroup/providers/Microsoft.KeyVault/vaults/kvcixcitest1" 'e1' 'e1' 'ServicePrincipal'),
      (& $row 'Owner' '/subscriptions/00000000-0000-0000-0000-000000000001' $ownerId 'owner@example.com' 'User'),
      (& $row 'Contributor' '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-cix-dev' 'p4' 'dev-only' 'ServicePrincipal'),
      (& $row 'Contributor' '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-cix-citestother' 'p5' 'look-alike' 'ServicePrincipal')) -join ',') + ']'
  $identities = '[{"name":"id-cix-citest-engine","principalId":"e1"},{"name":"id-someone-else","principalId":"p2"}]'
  $r = Invoke-AgentsProvision @{ 'role assignment list' = $roles; 'identity list' = $identities } @{ Yes = $true; WhatIfOnly = $true } 'none' $true
  foreach ($expected in @('Contributor on /subscriptions/00000000-0000-0000-0000-000000000001: cix-agents-deploy-dev (ServicePrincipal)',
      "AcrPush on $citestGroup/providers/Microsoft.ContainerRegistry/registries/crcixcitest1: cix-agents-deploy-citest (ServicePrincipal)",
      'Reader on /providers/Microsoft.Management/managementGroups/mg1: ops (Group)', 'run without -Yes')) {
    if (-not $r.Error -or -not $r.Error.Contains($expected)) { throw "missing '$expected' in: $($r.Error)" }
  }
  foreach ($never in @('Key Vault Secrets User', 'owner@example.com', 'dev-only', 'look-alike')) {
    if ($r.Error.Contains($never)) { throw "listed '$never': $($r.Error)" }
  }
  if ($r.Calls -match '(?m)\bdeployment\b') { throw 'went on to the preview' }

  $r = Invoke-AgentsProvision @{ 'identity list' = $identities } @{ Yes = $true; WhatIfOnly = $true } 'none' $true
  if ($r.Error) { throw "$($r.Error) -- $($r.Output)" }
  if (-not $r.Output.Contains('Preview only: nothing was changed.')) { throw "no preview in: $($r.Output)" }
}

# The live deploy's identity (ADR-0019): its own roles on the registry, the engine and the jobs are expected; nothing else it holds.
Check 'provision.ps1 protected: the live deploy''s expected roles pass, anything else it holds is listed' {
  $row = { param($Role, $Scope, $Id, $Name = 'cix-agents-deploy-citest') "{`"roleDefinitionName`":`"$Role`",`"scope`":`"$Scope`",`"principalId`":`"$Id`",`"principalName`":`"$Name`",`"principalType`":`"ServicePrincipal`"}" }
  $registry = "$citestGroup/providers/Microsoft.ContainerRegistry/registries/crcixcitest1"
  $roles = '[' + ((
      (& $row 'AcrPush' $registry 'p2'), (& $row 'CIX agents deployer (citest)' $registry 'p2'),
      (& $row 'CIX agents deployer (citest)' "$citestGroup/providers/Microsoft.App/containerApps/ca-cix-citest-engine" 'p2'),
      (& $row 'CIX agents deployer (citest)' "$citestGroup/providers/Microsoft.App/jobs/caj-cix-citest-analyst" 'p2'),
      (& $row 'CIX agents deployer (citest)' "$citestGroup/providers/Microsoft.KeyVault/vaults/kvcixcitest1" 'p2'),
      (& $row 'Contributor' $citestGroup 'p2'),
      (& $row 'AcrPush' $registry 'p9' 'someone-else')) -join ',') + ']'
  $role = { param($Actions) "[{`"permissions`":[{`"actions`":$Actions,`"notActions`":[],`"dataActions`":[],`"notDataActions`":[]}],`"assignableScopes`":[`"$citestGroup`"]}]" }
  $trust = '[{"subject":"repo:owner@11/repo@22:environment:citest","issuer":"https://token.actions.githubusercontent.com","audiences":["api://AzureADTokenExchange"]}]'
  $deployer = @{ 'ad sp list' = '[{"id":"p2","appId":"a2"}]'; 'role definition list' = (& $role $agentsActions); 'ad app federated-credential' = $trust }
  $fake = @{ 'role assignment list' = $roles } + $deployer
  $r = Invoke-AgentsProvision $fake @{ Yes = $true; WhatIfOnly = $true } 'none' $true
  foreach ($expected in @("CIX agents deployer (citest) on $citestGroup/providers/Microsoft.KeyVault/vaults/kvcixcitest1", "Contributor on ${citestGroup}:", "AcrPush on ${registry}: someone-else")) {
    if (-not $r.Error -or -not $r.Error.Contains($expected)) { throw "missing '$expected' in: $($r.Error)" }
  }
  foreach ($never in @('ca-cix-citest-engine', 'caj-cix-citest-analyst', "CIX agents deployer (citest) on ${registry}:", "AcrPush on ${registry}: cix-agents-deploy-citest")) {
    if ($r.Error.Contains($never)) { throw "listed '$never': $($r.Error)" }
  }

  # Its expected roles alone pass; none pass once its role grants more, another service principal has its name, or it can
  # sign in some other way.
  $mine = '[' + ((& $row 'AcrPush' $registry 'p2'), (& $row 'CIX agents deployer (citest)' "$citestGroup/providers/Microsoft.App/jobs/caj-cix-citest-trader" 'p2') -join ',') + ']'
  $r = Invoke-AgentsProvision (@{ 'role assignment list' = $mine } + $deployer) @{ Yes = $true; WhatIfOnly = $true } 'none' $true
  if ($r.Error) { throw "$($r.Error) -- $($r.Output)" }
  foreach ($change in @(@{ 'role definition list' = (& $role '["Microsoft.App/containerApps/read","Microsoft.App/containerApps/listSecrets/action"]') },
      @{ 'ad sp list' = '[{"id":"p2","appId":"a2"},{"id":"p7","appId":"a7"}]' }, @{ 'role definition list' = '[]' },
      @{ 'ad app show' = '{"passwordCredentials":[{"keyId":"k"}],"keyCredentials":[]}' }, @{ 'ad sp show' = '{"id":"p2","keyCredentials":[{"keyId":"k"}]}' },
      @{ 'ad sp owner' = '[{"id":"someone-else"}]' }, @{ 'rest --method get' = '{"value":[{"id":"role"}]}' },
      @{ 'ad app federated-credential' = $trust.Replace(':environment:citest', ':ref:refs/heads/main') },
      @{ 'ad app federated-credential' = $trust.Substring(0, $trust.Length - 1) + ',' + $trust.Substring(1).Replace(':environment:citest', ':pull_request') })) {
    $variant = @{ 'role assignment list' = $mine }
    foreach ($k in $deployer.Keys) { $variant[$k] = $deployer[$k] }
    foreach ($k in $change.Keys) { $variant[$k] = $change[$k] }
    $r = Invoke-AgentsProvision $variant @{ Yes = $true; WhatIfOnly = $true } 'none' $true
    if (-not $r.Error -or -not $r.Error.Contains("AcrPush on ${registry}: cix-agents-deploy-citest")) { throw "didn't list the deployer's roles: $($r.Error)" }
  }
}

foreach ($case in @(
    @{ Name = 'an exchange key file for an unprotected environment'; Protected = $false; Deploy = 'apps'; Arguments = @{ ExchangeApiKeyFile = 'KEYFILE' }; Says = 'are for a protected environment only' },
    @{ Name = 'key files without the apps'; Protected = $true; Deploy = 'platform'; Arguments = @{ ExchangeApiKeyFile = 'KEYFILE' }; Says = 'go with agents.deploy apps' },
    @{ Name = 'a key file with a byte-order mark'; Protected = $true; Deploy = 'apps'; Arguments = @{ ExchangeApiKeyFile = 'BOMFILE' }; Says = 'starts with a UTF-8 byte-order mark' },
    @{ Name = 'a key file that is not there'; Protected = $true; Deploy = 'apps'; Arguments = @{ ExchangePrivateKeyFile = 'no-such-key.pem' }; Says = 'no-such-key.pem: no such file' },
    @{ Name = 'no exchange keys given or in Key Vault'; Protected = $true; Deploy = 'apps'; Arguments = @{ ImageTag = 'abc123' }; Says = 'has no revolutx-api-key' },
    @{ Name = 'a protected environment without secrets/claude_token'; Protected = $true; Deploy = 'apps'; Fake = @{ 'acr list' = $protectedFake['acr list']; 'keyvault secret list' = '[]' }; Arguments = @{ ImageTag = 'abc123'; ExchangeApiKeyFile = 'KEYFILE'; ExchangePrivateKeyFile = 'KEYFILE' }; Says = 'has no claude-token'; NoLocalToken = $true })) {
  Check "provision.ps1 refuses $($case.Name), before any change" {
    $keys = New-FakeKeyFiles
    $arguments = @{ Yes = $true }
    foreach ($k in $case.Arguments.Keys) { $arguments[$k] = switch ($case.Arguments[$k]) { 'KEYFILE' { $keys.Api } 'BOMFILE' { $keys.Bom } default { $_ } } }
    $fakeAnswers = if ($case['Fake']) { $case.Fake } else { $protectedFake }
    # Skipped where a developer has secrets/claude_token (it is never in the repo), as below.
    if ($case['NoLocalToken'] -and (Test-Path (Join-CixPath $repo 'secrets' 'claude_token'))) { Remove-Item $keys.Dir -Recurse -Force; return }
    try { $r = Invoke-AgentsProvision $fakeAnswers $arguments $case.Deploy $case.Protected }
    finally { Remove-Item $keys.Dir -Recurse -Force }
    if (-not $r.Error -or -not $r.Error.Contains($case.Says)) { throw "got: $($r.Error)" }
    if ($r.Calls -match '(?m)\b(create|import|secret set)\b') { throw "it changed something before refusing: $($r.Calls)" }
  }
}

# An environment deployed before 2026-10-28 sits on its own VNet (a billed load balancer and IP): provision.ps1 rebuilds it.
$vnetId = "$citestGroup/providers/Microsoft.Network/virtualNetworks/vnet-cix-citest"
$vnetFake = @{
  'resource list' = '[' + ((@("$citestGroup/providers/Microsoft.App/managedEnvironments/cae-cix-citest", "$citestGroup/providers/Microsoft.App/containerApps/ca-cix-citest-engine",
          "$citestGroup/providers/Microsoft.App/jobs/caj-cix-citest-trader", "$citestGroup/providers/Microsoft.App/jobs/caj-cix-citest-requests",
          "$citestGroup/providers/Microsoft.App/jobs/caj-cix-citest-analyst", $vnetId) | ForEach-Object { "{`"id`":`"$_`"}" }) -join ',') + ']'
  'resource show' = "{`"properties`":{`"vnetConfiguration`":{`"infrastructureSubnetId`":`"$vnetId/subnets/snet-apps`",`"internal`":true}}}"
  'lock list'     = '[]'
}
Check 'provision.ps1 agents apps rebuilds an environment on a VNet: apps, environment, then VNet, before the deployment' {
  $r = Invoke-AgentsProvision $vnetFake @{ Yes = $true; SkipEngineConfig = $true; ImageTag = 'abc123' }
  if ($r.Error) { throw "$($r.Error) -- $($r.Output)" }
  $calls = $r.Calls.Replace('"', '')
  $positions = @('Microsoft.App/containerApps/ca-cix-citest-engine', 'Microsoft.App/jobs/caj-cix-citest-trader', 'Microsoft.App/jobs/caj-cix-citest-requests',
    'Microsoft.App/jobs/caj-cix-citest-analyst', 'Microsoft.App/managedEnvironments/cae-cix-citest', 'Microsoft.Network/virtualNetworks/vnet-cix-citest') |
    ForEach-Object { $calls.IndexOf("resource delete --ids $citestGroup/providers/$_ ") }
  if (@($positions | Where-Object { $_ -lt 0 }).Count -gt 0) { throw "not everything was deleted: $($r.Calls)" }
  for ($i = 1; $i -lt $positions.Count; $i++) { if ($positions[$i] -lt $positions[$i - 1]) { throw "deleted out of order: $($r.Calls)" } }
  if ($positions[-1] -gt $calls.IndexOf('deployment sub create')) { throw 'deployed before the old environment was gone' }
  if (-not $r.Output.Contains('setup-ci-deploy.ps1 -Environment citest -For agents again')) { throw "no reminder about CI's roles in: $($r.Output)" }
  if (-not $r.Output.Contains("The images now are cix-engine@$digest5")) { throw "the images to redeploy weren't shown before deleting: $($r.Output)" }
}

Check 'provision.ps1 agents apps on a VNet: a preview deletes nothing, and -Yes never rebuilds the protected environment' {
  $r = Invoke-AgentsProvision $vnetFake @{ WhatIfOnly = $true; ImageTag = 'abc123' }
  if ($r.Error) { throw "$($r.Error) -- $($r.Output)" }
  if (-not $r.Output.Contains('The deployment would first delete ca-cix-citest-engine, caj-cix-citest-trader')) { throw "no notice in: $($r.Output)" }
  if ($r.Calls.Contains('resource delete')) { throw "a preview deleted something: $($r.Calls)" }
  $r = Invoke-AgentsProvision $vnetFake @{ Yes = $true; ImageTag = 'abc123' } 'apps' $true
  if (-not $r.Error -or -not $r.Error.Contains('run without -Yes, to confirm it yourself')) { throw "got: $($r.Error) -- $($r.Output)" }
  if ($r.Calls -match '(?m)\b(resource delete|deployment|import|secret set)\b') { throw "it changed something before refusing: $($r.Calls)" }
  $r = Invoke-AgentsProvision $vnetFake @{ Yes = $true; SkipEngineConfig = $true } 'platform'
  if (-not $r.Error -or -not $r.Error.Contains('set it to apps, so the rebuild recreates them')) { throw "got: $($r.Error)" }
  if ($r.Calls.Contains('resource delete')) { throw "deleted apps platform wouldn't recreate: $($r.Calls)" }
}

Check 'provision.ps1 agents apps on a VNet refuses, changing nothing, when an app it wouldn''t recreate or a lock is in the group' {
  $extra = $vnetFake['resource list'].Replace(']', ",{`"id`":`"$citestGroup/providers/Microsoft.App/containerApps/someone-elses`"}]")
  $r = Invoke-AgentsProvision @{ 'resource list' = $extra; 'resource show' = $vnetFake['resource show'] } @{ Yes = $true; SkipEngineConfig = $true; ImageTag = 'abc123' }
  if (-not $r.Error -or -not $r.Error.Contains('also holds someone-elses')) { throw "got: $($r.Error)" }
  if ($r.Calls -match '(?m)\b(resource delete|deployment)\b') { throw "changed something: $($r.Calls)" }
  $locked = @{}; foreach ($k in $vnetFake.Keys) { $locked[$k] = $vnetFake[$k] }
  $locked['lock list'] = '[{"name":"keep"}]'
  $r = Invoke-AgentsProvision $locked @{ Yes = $true; SkipEngineConfig = $true; ImageTag = 'abc123' }
  if (-not $r.Error -or -not $r.Error.Contains('has locks (keep)')) { throw "got: $($r.Error)" }
  if ($r.Calls -match '(?m)\b(resource delete|deployment)\b') { throw "changed something: $($r.Calls)" }
}

Check 'provision.ps1 agents apps leaves an environment without a VNet as it is' {
  $r = Invoke-AgentsProvision @{ 'resource list' = $vnetFake['resource list']; 'resource show' = '{"properties":{"vnetConfiguration":null,"publicNetworkAccess":"Disabled"}}' } @{ Yes = $true; SkipEngineConfig = $true; ImageTag = 'abc123' }
  if ($r.Error) { throw "$($r.Error) -- $($r.Output)" }
  if ($r.Calls.Contains('resource delete')) { throw "deleted something: $($r.Calls)" }
  if (-not $r.Calls.Contains("resource show --ids $citestGroup/providers/Microsoft.App/managedEnvironments/cae-cix-citest")) { throw "didn't look at the environment: $($r.Calls)" }
}

Check 'provision.ps1 agents apps on a VNet keeps a VNet that isn''t its own, and deletes nothing if the dashboard''s settings can''t be read' {
  $foreign = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-network/providers/Microsoft.Network/virtualNetworks/vnet-hub'
  $fake = @{}; foreach ($k in $vnetFake.Keys) { $fake[$k] = $vnetFake[$k] }
  $fake['resource show'] = "{`"properties`":{`"vnetConfiguration`":{`"infrastructureSubnetId`":`"$foreign/subnets/apps`"}}}"
  $r = Invoke-AgentsProvision $fake @{ Yes = $true; SkipEngineConfig = $true; ImageTag = 'abc123' }
  if ($r.Error) { throw "$($r.Error) -- $($r.Output)" }
  if (-not $r.Calls.Contains('resource delete --ids ' + "$citestGroup/providers/Microsoft.App/managedEnvironments/cae-cix-citest")) { throw "the environment wasn't rebuilt: $($r.Calls)" }
  if ($r.Calls.Contains("resource delete --ids $foreign")) { throw 'deleted a VNet the template never made' }
  $fake = @{}; foreach ($k in $vnetFake.Keys) { $fake[$k] = $vnetFake[$k] }
  $fake['staticwebapp show'] = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-cix-citest/providers/Microsoft.Web/staticSites/stapp-cix-citest'
  $fake['rest --method post'] = 'not json'
  $r = Invoke-AgentsProvision $fake @{ Yes = $true; SkipEngineConfig = $true; ImageTag = 'abc123' }
  if (-not $r.Error -or -not $r.Error.Contains("Couldn't read the dashboard's settings")) { throw "got: $($r.Error) -- $($r.Calls)" }
  if ($r.Calls.Contains('resource delete')) { throw "deleted the apps before a check that failed: $($r.Calls)" }
}

Check 'provision.ps1 agents platform: no budget without an address that gets mail, and nothing for the apps' {
  $guest = "{`"id`":`"$ownerId`",`"mail`":null,`"userPrincipalName`":`"owner_gmail.com#EXT#@cixtest.onmicrosoft.com`"}"
  $r = Invoke-AgentsProvision @{ 'ad signed-in-user' = $guest } @{ Yes = $true; SkipEngineConfig = $true } 'platform'
  if ($r.Error) { throw "$($r.Error) -- $($r.Output)" }
  if (-not $r.Output.Contains('no budget is created. Pass -BudgetEmail')) { throw "no warning in: $($r.Output)" }
  foreach ($never in @('ad app', 'acr ')) { if ($r.Calls.Contains($never)) { throw "platform ran '$never'" } }
  # Only the names in Key Vault are listed (for a cosmos-key an earlier template left): no secret is set, read or deleted.
  $vaultCalls = @(($r.Calls -split "`n") | Where-Object { $_ -match 'keyvault' -and $_ -notmatch '^\s*keyvault secret list ' })
  if ($vaultCalls.Count -gt 0) { throw "platform ran $($vaultCalls -join '; ')" }
}

Check 'provision.ps1 agents registry: no Key Vault, no apps, nothing deleted; it names the platform''s leftovers of this environment only' {
  $left = '[{"name":"cae-cix-citest","type":"Microsoft.App/managedEnvironments","tags":{"cix-environment":"citest"}},' +
    '{"name":"kvcixcitest1","type":"Microsoft.KeyVault/vaults","tags":{"cix-environment":"citest"}},' +
    '{"name":"id-cix-citest-trader","type":"Microsoft.ManagedIdentity/userAssignedIdentities","tags":{"cix-environment":"citest"}},' +
    '{"name":"crcixcitest1","type":"Microsoft.ContainerRegistry/registries","tags":{"cix-environment":"citest"}},' +
    '{"name":"stapp-cix-citest","type":"Microsoft.Web/staticSites","tags":{"cix-environment":"citest"}},' +
    '{"name":"alert-cix-citest-engine-events","type":"Microsoft.Insights/scheduledQueryRules","tags":{"cix-environment":"citest"}},' +
    '{"name":"kvsomeoneelse","type":"Microsoft.KeyVault/vaults","tags":{}}]'
  $r = Invoke-AgentsProvision @{ 'resource list' = $left } @{ Yes = $true; SkipEngineConfig = $true } 'registry'
  if ($r.Error) { throw "$($r.Error) -- $($r.Output)" }
  foreach ($expected in @('Engine and agents (registry, in polandcentral)', 'the container registry alone', 'Registry:  crcixcitest1.azurecr.io',
      'cae-cix-citest (Microsoft.App/managedEnvironments)', 'kvcixcitest1 (Microsoft.KeyVault/vaults)', 'id-cix-citest-trader (Microsoft.ManagedIdentity/userAssignedIdentities)', 'alert-cix-citest-engine-events (Microsoft.Insights/scheduledQueryRules)', "'Removing the paper platform'")) {
    # Whitespace aside: Windows PowerShell wraps a long warning at the console's width.
    if (-not ($r.Output -replace '\s', '').Contains(($expected -replace '\s', ''))) { throw "missing '$expected' in: $($r.Output)" }
  }
  foreach ($never in @('crcixcitest1 (', 'stapp-cix-citest (', 'kvsomeoneelse', 'Key Vault: ')) { if ($r.Output.Contains($never)) { throw "said '$never': $($r.Output)" } }
  foreach ($never in @('keyvault', 'provider show', 'ad app', 'acr ', ' delete')) { if ($r.Calls.Contains($never)) { throw "registry ran '$never': $($r.Calls)" } }
  if (-not $r.Calls.Contains('deployment sub create')) { throw "nothing deployed: $($r.Calls)" }
}

Check 'agents registry deploys the platform''s registry alone, by the same name, and none of the rest' {
  $modules = Join-CixPath $repo 'infra' 'modules'
  $alone = [IO.File]::ReadAllText((Join-CixPath $modules 'agents-registry.bicep'))
  $platform = [IO.File]::ReadAllText((Join-CixPath $modules 'agents-platform.bicep'))
  $types = @([regex]::Matches($alone, "(?m)^resource \w+ '([^@']+)@") | ForEach-Object { $_.Groups[1].Value })
  Expect ($types -join ',') 'Microsoft.ContainerRegistry/registries,Microsoft.Consumption/budgets' 'resources'
  $block = { param($text) $i = $text.IndexOf("resource registry 'Microsoft.ContainerRegistry/registries@"); $text.Substring($i, $text.IndexOf("`n}", $i) - $i) }
  Expect (& $block $alone) (& $block $platform) 'the registry, as agents-platform.bicep has it'
  $main = [IO.File]::ReadAllText((Join-CixPath $repo 'infra' 'main.bicep'))
  if ($main -notmatch "(?m)^var hasPlatform = agentsDeploy == 'platform' \|\| agentsDeploy == 'apps'\r?$") { throw 'hasPlatform is not platform or apps' }
  foreach ($module in 'agentsPlatform', 'engineAlerts', 'engineCosmosAccess') {
    if ($main -notmatch "(?m)^module $module '[^']+' = if \(hasPlatform[\s&)]") { throw "$module isn't deployed with the platform alone" }
  }
  if ($main -notmatch "(?m)^module agentsRegistry 'modules/agents-registry\.bicep' = if \(agentsDeploy == 'registry'\)") { throw 'the registry alone is not deployed for registry' }
}

Check 'a budget starting in a past month is refused only while it does not exist' {
  $s = Read-CixEnvironment -Name dev
  $later = [datetime]::new(2027, 1, 15)
  $r = Invoke-WithFakeAz @{ GroupExists = 'true'; Extra = @{ 'consumption budget' = '[]' } } { Assert-CixBudgetStart -Settings $s -Today $later }
  if (-not $r.Error -or -not $r.Error.Contains('Set it to 2027-01-01')) { throw "got: $($r.Error)" }
  $r = Invoke-WithFakeAz @{ GroupExists = 'true'; Extra = @{ 'consumption budget' = '[{"name":"budget-cix-dev"}]' } } { Assert-CixBudgetStart -Settings $s -Today $later }
  if ($r.Error) { throw "refused an existing budget: $($r.Error)" }
  $r = Invoke-WithFakeAz @{ GroupExists = 'true'; Extra = @{ 'consumption budget' = '[]' } } { Assert-CixBudgetStart -Settings $s -Today ([datetime]::new(2026, 11, 30)) }
  if ($r.Error -or $r.Calls.Contains('consumption')) { throw "checked a current start date: $($r.Error) $($r.Calls)" }
}

$engineApp = '[{"appId":"55555555-5555-5555-5555-555555555555","displayName":"cix-engine-citest","identifierUris":["api://55555555-5555-5555-5555-555555555555"]}]'
Check 'provision.ps1 agents apps adopts an engine app registration that is yours alone' {
  $r = Invoke-AgentsProvision @{ 'ad app list' = $engineApp; 'ad sp list' = '[{"id":"sp"}]' } @{ Yes = $true; SkipEngineConfig = $true; ImageTag = 'abc123' }
  if ($r.Error) { throw "$($r.Error) -- $($r.Output)" }
  # The app role is set up on it as on a new one (--app-roles); its identifier URI is left alone.
  foreach ($never in @('ad app create', 'ad app update --id 55555555-5555-5555-5555-555555555555 --identifier-uris', 'ad sp create', 'ad app owner add')) { if ($r.Calls.Contains($never)) { throw "ran '$never'" } }
  if (-not $r.Calls.Contains('ad app owner list --id 55555555-5555-5555-5555-555555555555')) { throw "owners not checked: $($r.Calls)" }
}

Check 'provision.ps1 agents apps ignores app registrations whose name only starts the same' {
  $r = Invoke-AgentsProvision @{ 'ad app list' = $engineApp.Replace('"cix-engine-citest"', '"cix-engine-citest-old"') } @{ Yes = $true; SkipEngineConfig = $true; ImageTag = 'abc123' }
  if ($r.Error) { throw "$($r.Error) -- $($r.Output)" }
  if (-not $r.Calls.Contains('ad app create --display-name cix-engine-citest ')) { throw "didn't create its own: $($r.Calls)" }
}

foreach ($case in @(
    @{ Overrides = @{ 'keyvault list' = '[]' }; Arguments = @{ Yes = $true; SkipEngineConfig = $true; ImageTag = 'abc123' }; Says = "Deploy with agents.deploy 'platform' first" },
    @{ Overrides = @{}; Arguments = @{ Yes = $true; SkipEngineConfig = $true }; Says = 'pass -ImageTag' },
    @{ Overrides = @{}; Arguments = @{ Yes = $true; SkipEngineConfig = $true; ImageTag = 'nope' }; Says = 'has no cix-engine image tagged nope' },
    @{ Overrides = @{ 'provider show' = '{"resourceTypes":[{"resourceType":"managedEnvironments","locations":["Germany West Central"]}]}' }; Arguments = @{ Yes = $true; SkipEngineConfig = $true; ImageTag = 'abc123' }; Says = 'Set agents.location to germanywestcentral' },
    @{ Overrides = @{ 'bicep' = 'Bicep CLI version 0.31.1' }; Arguments = @{ Yes = $true; SkipEngineConfig = $true; ImageTag = 'abc123' }; Says = "run 'az bicep upgrade'" },
    @{ Overrides = @{ 'ad app list' = $engineApp; 'ad app owner' = "[{`"id`":`"$ownerId`"},{`"id`":`"someone-else`"}]" }; Arguments = @{ Yes = $true; SkipEngineConfig = $true; ImageTag = 'abc123' }; Says = 'has other owners (someone-else)' },
    @{ Overrides = @{ 'ad app list' = $engineApp; 'ad app owner' = '[]' }; Arguments = @{ Yes = $true; SkipEngineConfig = $true; ImageTag = 'abc123' }; Says = "has no owner. Refusing to use it: make yourself its owner (az ad app owner add --id 55555555-5555-5555-5555-555555555555 --owner-object-id $ownerId)" },
    @{ Overrides = @{ 'ad signed-in-user' = '{"userPrincipalName":"ci@example.com"}' }; Arguments = @{ Yes = $true; SkipEngineConfig = $true; ImageTag = 'abc123' }; Says = 'Sign in to Azure as a user' },
    @{ Overrides = @{ 'acr repository list' = '[]' }; Arguments = @{ Yes = $true; SkipEngineConfig = $true; ImageTag = 'abc123' }; Says = 'has no cix-engine images yet' },
    @{ Overrides = @{ 'acr repository show' = 'not-a-digest' }; Arguments = @{ Yes = $true; SkipEngineConfig = $true; ImageTag = 'abc123' }; Says = 'has no image cix-engine:abc123' })) {
  Check "provision.ps1 agents apps refuses: $($case.Says)" {
    $r = Invoke-AgentsProvision $case.Overrides $case.Arguments
    if (-not $r.Error -or -not $r.Error.Contains($case.Says)) { throw "got: $($r.Error)" }
    if ($r.Calls.Contains('deployment sub create')) { throw 'deployed anyway' }
    if ($r.Calls.Contains('ad app create') -or $r.Calls.Contains('keyvault secret set')) { throw 'changed Entra or Key Vault before refusing' }
  }
}

Check 'the stocks templates: their own account, no deletes, pull-only on the registry, and the key from the vault' {
  $dir = Join-CixPath $repo 'infra' 'stocks'
  $all = (Get-ChildItem $dir -Recurse -Filter *.bicep | ForEach-Object { [IO.File]::ReadAllText($_.FullName) }) -join "`n"
  $platform = [IO.File]::ReadAllText((Join-CixPath $dir 'modules' 'stocks-platform.bicep'))
  $job = [IO.File]::ReadAllText((Join-CixPath $dir 'modules' 'stocks-job.bicep'))
  $pull = [IO.File]::ReadAllText((Join-CixPath $dir 'modules' 'stocks-registry-pull.bicep'))
  if ($all -match '(?i)items/delete|\{item\}/delete|items/\*|containers/\*|sqlDatabases/\*|databaseAccounts/\*') { throw 'a Cosmos DB role allows deletes or wildcards' }
  if ($all -match '(?i)rg-shared|cosmos-shared|Read-CixSharedSettings') { throw 'the stocks templates reference the shared (crypto) Cosmos DB account' }
  if ($platform -notmatch "EnableServerless") { throw 'the stocks account should be serverless' }
  if ($platform -notmatch 'disableKeyBasedMetadataWriteAccess: true') { throw 'keys could change the database or containers' }
  if ($job -match 'listKeys') { throw 'the job gets an account key; it signs in with its identity' }
  if ($job -notmatch "keyVaultUrl: '\$\{vault\.properties\.vaultUri\}secrets/\$\{eodhdSecret\}'") { throw 'the EODHD key should come from the vault' }
  if ($pull -notmatch "acrPull = '7f951dda-4ed3-4680-a7ca-43fe172d538d'" -or ([regex]::Matches($pull, 'roleAssignments@')).Count -ne 1) { throw 'the registry grant should be AcrPull alone' }
}

# --- provision-stocks.ps1: the stocks advisory's own group, key, image and job (ADR-0023) -----------------------------------
$stocksHead = "$(& git -C $repo rev-parse HEAD)".Trim()
$stocksDigest = "sha256:$('a' * 64)"
$stocksJobId = '/subscriptions/x/resourceGroups/rg-cix-stocks/providers/Microsoft.App/jobs/caj-cix-stocks-daily'
$stocksEndpoint = 'https://cosmos-cix-stocks-x.documents.azure.com:443/'
$fakeEodhdKey = @('fake', 'eodhd', '9c41') -join '.' # built at run time; must never appear in output or on a command line
$newStocks = @{
  'bicep'                   = 'Bicep CLI version 0.33.0'
  'provider show'           = '{"resourceTypes":[{"resourceType":"jobs","locations":["Poland Central"]},{"resourceType":"containerApps","locations":["Poland Central"]},{"resourceType":"managedEnvironments","locations":["Poland Central"]}]}'
  'ad signed-in-user'       = '{"id":"11111111-2222-3333-4444-555555555555","mail":"owner@example.com"}'
  'acr list'                = '[{"name":"crcixdevabc123","tags":{"cix-environment":"dev"}}]'
  'resource list'           = '[]'
  'consumption budget list' = '[{"name":"budget-cix-stocks"}]' # in place: a budget start in a past month is refused only for a new budget, so these checks don't depend on the date
  'deployment sub create'   = "{`"properties`":{`"outputs`":{`"cosmosAccountName`":{`"value`":`"cosmos-cix-stocks-x`"},`"cosmosEndpoint`":{`"value`":`"$stocksEndpoint`"},`"databaseName`":{`"value`":`"cix-stocks`"},`"keyVaultName`":{`"value`":`"kvcixstocksx`"},`"registryName`":{`"value`":`"crcixdevabc123`"},`"jobName`":{`"value`":`"caj-cix-stocks-daily`"}}}}"
  'keyvault secret list'    = '[]'
  'group show'              = '{"name":"rg-cix-stocks","tags":{"cix-component":"stocks"}}'
  'acr build'               = "{`"runId`":`"ca1`",`"status`":`"Succeeded`",`"outputImages`":[{`"registry`":`"crcixdevabc123.azurecr.io`",`"repository`":`"cix-stocks`",`"tag`":`"$stocksHead-20261031120000`",`"digest`":`"$stocksDigest`"}]}"
  'resource show'           = $stocksJobId
  'staticwebapp show'       = '/subscriptions/x/resourceGroups/rg-cix-dev/providers/Microsoft.Web/staticSites/stapp-cix-dev'
  'rest'                    = '{"properties":{"COSMOS_ENDPOINT":"https://cosmos-shared-x.documents.azure.com:443/"}}'
}
function Invoke-ProvisionStocks([hashtable]$Overrides = @{}, [hashtable]$Arguments = @{ Yes = $true }) {
  $extra = @{}; foreach ($k in $newStocks.Keys) { $extra[$k] = $newStocks[$k] }
  foreach ($k in $Overrides.Keys) { $extra[$k] = $Overrides[$k] }
  $keyDir = Join-Path ([IO.Path]::GetTempPath()) "cix-test-$([guid]::NewGuid().ToString('N'))"
  New-Item -ItemType Directory -Path $keyDir | Out-Null
  $keyFile = Join-Path $keyDir 'eodhd.txt'
  [IO.File]::WriteAllText($keyFile, "$fakeEodhdKey`n")
  # An empty secrets folder: the script never finds (or reads) the token setup-secrets.ps1 wrote on this machine.
  $secretsDir = Join-Path $keyDir 'secrets'
  New-Item -ItemType Directory -Path $secretsDir | Out-Null
  $before = $env:CIX_SECRETS_DIR
  $env:CIX_SECRETS_DIR = $secretsDir
  try {
    return Invoke-WithFakeAz @{ GroupExists = 'true'; Extra = $extra } {
      & (Join-Path $azureTools 'provision-stocks.ps1') -EodhdKeyFile $keyFile @Arguments
    }
  }
  finally { $env:CIX_SECRETS_DIR = $before; Remove-Item $keyDir -Recurse -Force -ErrorAction SilentlyContinue }
}

Check 'provision-stocks.ps1 (-Yes) first run: deploys, stores the key unseen, builds the commit, deploys the job, gives the dashboard read access' {
  $r = Invoke-ProvisionStocks
  if ($r.Error) { throw "failed: $($r.Error) -- $($r.Output)" }
  if (([regex]::Matches($r.Calls, 'deployment sub create')).Count -ne 2) { throw "expected two deployments (resources, then the job): $($r.Calls)" }
  if ($r.Calls -notmatch 'keyvault secret set --vault-name kvcixstocksx --name eodhd-api-token --file ') { throw "the key wasn't stored from a file: $($r.Calls)" }
  if ($r.Output.Contains($fakeEodhdKey) -or $r.Calls.Contains($fakeEodhdKey)) { throw 'the EODHD key was printed or put on a command line' }
  if ($r.Calls -notmatch "acr build --registry crcixdevabc123 --image cix-stocks:$stocksHead-\d{14} --file stocks/Dockerfile .*--no-logs ") { throw "the commit's image wasn't built in the dev registry, waiting for the run: $($r.Calls)" }
  if ($r.Calls -match '--no-wait') { throw 'az acr build --no-wait prints no run, so there is no digest to deploy' }
  if ($r.Calls -match 'acr repository show ') { throw 'looked the image up by tag, which anyone with push rights could move' }
  if ($r.Calls -notmatch "acr repository update --name crcixdevabc123 --image cix-stocks:$stocksHead-20261031120000 --write-enabled false --delete-enabled false") { throw 'the built tag was not locked' }
  if ($r.Calls -notmatch 'cosmosdb keys list --resource-group rg-cix-stocks --name cosmos-cix-stocks-x --type read-only-keys') { throw 'the dashboard should get the read-only key of the stocks account only' }
  if ($r.Calls -notmatch 'rest --method put --url https://management\.azure\.com/subscriptions/x/resourceGroups/rg-cix-dev/providers/Microsoft\.Web/staticSites/stapp-cix-dev/config/appsettings\S* --body @') { throw "the dashboard's settings weren't written from a file: $($r.Calls)" }
  if ($r.Output.Contains($sample) -or $r.Calls.Contains($sample)) { throw 'the read-only key was printed or put on a command line' }
  if ($r.Calls -match '/start\?') { throw 'started a run without -RunNow' }
  foreach ($group in 'rg-cix-prod', 'rg-shared') { if ($r.Calls -match "deployment group create .*$group") { throw "touched $group" } }
}

Check 'provision-stocks.ps1 lets the dashboard''s own writer identity, and no other, create portfolio submissions' {
  $writerApp = 'aaaaaaaa-1111-2222-3333-444444444444'
  $settings = "{`"properties`":{`"COSMOS_ENDPOINT`":`"https://cosmos-shared-x.documents.azure.com:443/`",`"COSMOS_WRITER_CLIENT_ID`":`"$writerApp`",`"COSMOS_WRITER_SECRET`":`"$sample`"}}"
  $sp = { param($name, $app) "{`"id`":`"bbbbbbbb-1111-2222-3333-444444444444`",`"appId`":`"$app`",`"displayName`":`"$name`"}" }
  $r = Invoke-ProvisionStocks @{ 'rest' = $settings; 'ad sp show' = (& $sp 'cix-dashboard-writer-dev' $writerApp) }
  if ($r.Error) { throw "failed: $($r.Error) -- $($r.Output)" }
  if ($r.Calls -notmatch "ad sp show --id $writerApp") { throw "the writer wasn't looked up by the dashboard's own setting: $($r.Calls)" }
  if ($r.Output -notmatch 'Dashboard writer: cix-dashboard-writer-dev') { throw "no writer found: $($r.Output)" }
  if ($r.Output.Contains($sample) -or $r.Calls.Contains($sample)) { throw "the dashboard's settings were printed" }

  # Another identity under the setting (a name that isn't the writer's, the name in other case, another app's): no grant.
  foreach ($other in @(@('someone-else', $writerApp), @('CIX-dashboard-writer-dev', $writerApp), @('cix-dashboard-writer-dev', 'cccccccc-1111-2222-3333-444444444444'))) {
    $r = Invoke-ProvisionStocks @{ 'rest' = $settings; 'ad sp show' = (& $sp $other[0] $other[1]) }
    if ($r.Error) { throw "failed: $($r.Error)" }
    if ($r.Output -notmatch "doesn't name cix-dashboard-writer-dev" -or $r.Output -match 'Dashboard writer: ') { throw "granted another identity ($($other -join ', ')): $($r.Output)" }
  }

  # No writer set up on the dashboard, or a setting that isn't a client id: no lookup, no grant, and the owner is told.
  foreach ($missing in @('{"properties":{}}', '{"properties":{"COSMOS_WRITER_CLIENT_ID":"not-a-guid"}}')) {
    $r = Invoke-ProvisionStocks @{ 'rest' = $missing }
    if ($r.Error) { throw "failed: $($r.Error)" }
    if ($r.Calls -match 'ad sp show') { throw "looked up a writer that isn't set: $($r.Calls)" }
    if ($r.Output -notmatch 'No dashboard writer found' -or $r.Output -match 'Dashboard writer: ') { throw "no warning for a missing writer: $($r.Output)" }
  }
}

Check 'provision-stocks.ps1 run again changes nothing that is in place: no build, no job deployment, no key, no settings' {
  $job = "{`"id`":`"$stocksJobId`",`"properties`":{`"template`":{`"containers`":[{`"image`":`"crcixdevabc123.azurecr.io/cix-stocks@$stocksDigest`"}]}}}"
  $settings = "{`"properties`":{`"STOCKS_COSMOS_ENDPOINT`":`"$stocksEndpoint`",`"STOCKS_COSMOS_DATABASE`":`"cix-stocks`",`"STOCKS_COSMOS_READONLY_KEY`":`"$sample`"}}"
  $r = Invoke-ProvisionStocks @{
    'resource list'            = "[{`"id`":`"$stocksJobId`",`"type`":`"Microsoft.App/jobs`",`"name`":`"caj-cix-stocks-daily`"}]"
    'resource show'            = $job
    'keyvault secret list'     = '[{"name":"eodhd-api-token"}]'
    'acr repository show'      = "{`"digest`":`"$stocksDigest`",`"tags`":[`"$stocksHead-20261030120000`"]}"
    'rest'                     = $settings
  }
  if ($r.Error) { throw "failed: $($r.Error) -- $($r.Output)" }
  if (([regex]::Matches($r.Calls, 'deployment sub create')).Count -ne 1) { throw "expected the resources' deployment only: $($r.Calls)" }
  foreach ($call in 'acr build', 'keyvault secret set', 'rest --method put') { if ($r.Calls.Contains($call)) { throw "called $call" } }
}

Check 'provision-stocks.ps1 rebuilds when the job runs another commit''s image' {
  $job = "{`"id`":`"$stocksJobId`",`"properties`":{`"template`":{`"containers`":[{`"image`":`"crcixdevabc123.azurecr.io/cix-stocks@sha256:$('b' * 64)`"}]}}}"
  $r = Invoke-ProvisionStocks @{
    'resource list'        = "[{`"id`":`"$stocksJobId`",`"type`":`"Microsoft.App/jobs`",`"name`":`"caj-cix-stocks-daily`"}]"
    'resource show'        = $job
    'keyvault secret list' = '[{"name":"eodhd-api-token"}]'
    'acr repository show'  = "{`"digest`":`"sha256:$('b' * 64)`",`"tags`":[`"$('0' * 40)-20261030120000`"]}"
  }
  if ($r.Error) { throw "failed: $($r.Error) -- $($r.Output)" }
  if ($r.Calls -notmatch 'acr build ') { throw 'did not build the new commit' }
  if (([regex]::Matches($r.Calls, 'deployment sub create')).Count -ne 2) { throw "expected the job to be redeployed: $($r.Calls)" }
}

Check 'provision-stocks.ps1 deploys nothing when the image build fails' {
  $r = Invoke-ProvisionStocks @{ 'acr build' = '{"runId":"ca2","status":"Failed","outputImages":[]}' }
  if (-not $r.Error -or -not $r.Error.Contains("didn't succeed")) { throw "got: $($r.Error)" }
  if (([regex]::Matches($r.Calls, 'deployment sub create')).Count -ne 1) { throw "the job was deployed anyway: $($r.Calls)" }
  if ($r.Calls -match 'acr repository update') { throw 'locked a failed build' }
}

Check 'provision-stocks.ps1 refuses a resource group that is not the stocks advisory''s' {
  $r = Invoke-ProvisionStocks @{ 'group show' = '{"name":"rg-cix-stocks","tags":{"cix-environment":"dev"}}' }
  if (-not $r.Error -or -not $r.Error.Contains("isn't the stocks advisory's")) { throw "got: $($r.Error)" }
  if ($r.Calls -match 'deployment sub ') { throw 'deployed anyway' }
}

Check 'provision-stocks.ps1 -WhatIfOnly previews and changes nothing' {
  $r = Invoke-ProvisionStocks @{} @{ WhatIfOnly = $true }
  if ($r.Error) { throw "failed: $($r.Error)" }
  if ($r.Calls -notmatch 'deployment sub what-if') { throw 'no preview' }
  foreach ($call in 'deployment sub create', 'keyvault secret set', 'acr build', 'rest --method put') { if ($r.Calls.Contains($call)) { throw "called $call" } }
}

Check 'the stocks analyst template: its own identity, the Claude token alone, and no EODHD key' {
  $job = [IO.File]::ReadAllText((Join-CixPath $repo 'infra' 'stocks' 'modules' 'stocks-analyst-job.bicep'))
  if ($job -notmatch "keyVaultUrl: '\$\{vault\.properties\.vaultUri\}secrets/\$\{claudeSecret\}'") { throw 'the Claude token should come from the vault' }
  if ($job -match 'listKeys') { throw 'the analyst gets an account key; it signs in with its identity' }
  if ($job -match 'initContainers' -or $job -cmatch 'eodhd' -or $job -cmatch '\bsecretName\b') { throw 'the analyst job should never reach the EODHD key (the nightly run writes the brief)' }
  if ($job -notmatch 'names\.analystIdentity' -or $job -match 'names\.jobIdentity') { throw 'the analyst should run as its own identity, not the nightly job''s' }
  if (([regex]::Matches($job, "secretRef:")).Count -ne 1) { throw 'the analyst should get one secret, the Claude token' }
  if ($job -notmatch 'replicaRetryLimit: 0') { throw 'a failed analyst run should not be retried at once (it records why; the next slot tries again)' }
  $platform = [IO.File]::ReadAllText((Join-CixPath $repo 'infra' 'stocks' 'modules' 'stocks-platform.bicep'))
  $role = $platform.Substring($platform.IndexOf('resource analystRole'), $platform.IndexOf('resource analystAssignment') - $platform.IndexOf('resource analystRole'))
  if ($role -match 'delete' -or $role -notmatch 'assignableScopes: \[analysisScope\]') { throw 'the analyst should write its own analysis container alone, without delete' }
  $read = $platform.Substring($platform.IndexOf('resource analystReadRole'), $platform.IndexOf('resource analystReadAssignment') - $platform.IndexOf('resource analystReadRole'))
  if ($read -notmatch 'assignableScopes: \[adviceScope\]' -or $read -match '/create|/upsert|/replace|/delete') { throw 'the analyst should only read the advice the owner trades from' }
  $run = [IO.File]::ReadAllText((Join-CixPath $repo 'stocks' 'analyst' 'run.sh'))
  if ($run -notmatch 'denied="Bash,Read,Edit,Write' -or $run -notmatch '--strict-mcp-config' -or $run -notmatch '--tools "WebSearch,WebFetch"') { throw 'Claude should have web search and fetch alone: no shell, file or MCP tools' }
  if ($run -notmatch 'host=\(env -u CLAUDE_CODE_OAUTH_TOKEN -u ANTHROPIC_API_KEY ') { throw 'the host processes should not get the Claude token' }
}

$fakeClaudeToken = (@('sk', 'ant', 'oat01') -join '-') + '-' + ('x9' * 20) # built at run time; never in output or on a command line
function Invoke-ProvisionStocksWithToken([hashtable]$Overrides = @{}, [string]$Token = $fakeClaudeToken, [hashtable]$Arguments = @{ Yes = $true }) {
  $dir = Join-Path ([IO.Path]::GetTempPath()) "cix-test-$([guid]::NewGuid().ToString('N'))"
  New-Item -ItemType Directory -Path $dir | Out-Null
  $file = Join-Path $dir 'claude_token'
  [IO.File]::WriteAllText($file, "$Token`n")
  try { return Invoke-ProvisionStocks $Overrides ($Arguments + @{ ClaudeTokenFile = $file }) }
  finally { Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue }
}
$withAnalyst = $newStocks['deployment sub create'].Replace('"jobName"', '"analystJobName":{"value":"caj-cix-stocks-analyst"},"jobName"')

Check 'provision-stocks.ps1 stores the Claude token unseen and deploys the analyst job with the image and the pinned Claude Code' {
  $r = Invoke-ProvisionStocksWithToken @{ 'deployment sub create' = $withAnalyst }
  if ($r.Error) { throw "failed: $($r.Error) -- $($r.Output)" }
  if ($r.Calls -notmatch 'keyvault secret set --vault-name kvcixstocksx --name claude-token --file ') { throw "the token wasn't stored from a file: $($r.Calls)" }
  if ($r.Output.Contains($fakeClaudeToken) -or $r.Calls.Contains($fakeClaudeToken)) { throw 'the Claude token was printed or put on a command line' }
  if ($r.Calls -notmatch 'acr build .*--build-arg CLAUDE_CODE_VERSION=2\.1\.316 ') { throw "Claude Code's version wasn't passed to the build: $($r.Calls)" }
  if (($r.Output -replace '\s+', ' ') -notmatch 'Deployed caj-cix-stocks-analyst') { throw "the analyst job wasn't deployed: $($r.Output)" }
  if ($r.Calls -match '/start\?') { throw 'started a run without -RunNow or -RunAnalystNow' }
}

Check 'provision-stocks.ps1 refuses a Claude token file that holds something else, and stores nothing' {
  $r = Invoke-ProvisionStocksWithToken @{} 'not-a-token value'
  if (-not $r.Error -or -not $r.Error.Contains("doesn't hold one Claude setup token")) { throw "got: $($r.Error)" }
  if ($r.Calls -match 'name claude-token') { throw 'stored it anyway' }
  if ($r.Error.Contains('not-a-token')) { throw 'the file''s content was shown' }
}

Check 'provision-stocks.ps1 without a Claude token deploys the nightly job alone, and says so' {
  $r = Invoke-ProvisionStocks
  if ($r.Error) { throw "failed: $($r.Error)" }
  if ($r.Calls -match 'name claude-token') { throw 'stored a token it was not given' }
  if (($r.Output -replace '\s+', ' ') -notmatch "the analyst job isn't deployed") { throw "no warning: $($r.Output)" }
}

Check 'provision-stocks.ps1 keeps a Claude token already in the vault, and deploys the analyst once it is there' {
  $job = "{`"id`":`"$stocksJobId`",`"properties`":{`"template`":{`"containers`":[{`"image`":`"crcixdevabc123.azurecr.io/cix-stocks@$stocksDigest`"}]}}}"
  $r = Invoke-ProvisionStocks @{
    'resource list'         = "[{`"id`":`"$stocksJobId`",`"type`":`"Microsoft.App/jobs`",`"name`":`"caj-cix-stocks-daily`"}]"
    'resource show'         = $job
    'keyvault secret list'  = '[{"name":"eodhd-api-token"},{"name":"claude-token"}]'
    'acr repository show'   = "{`"digest`":`"$stocksDigest`",`"tags`":[`"$stocksHead-20261030120000`"]}"
    'deployment sub create' = $withAnalyst
  }
  if ($r.Error) { throw "failed: $($r.Error) -- $($r.Output)" }
  if ($r.Calls -match 'keyvault secret set') { throw 'replaced a secret without being asked' }
  if ($r.Calls -match 'acr build') { throw 'rebuilt the image the job runs already' }
  if (([regex]::Matches($r.Calls, 'deployment sub create')).Count -ne 2) { throw "the analyst job should be deployed with the running image: $($r.Calls)" }
}

Check 'provision-stocks.ps1 -ReplaceClaudeToken -Yes without a token file stops before changing anything' {
  $r = Invoke-ProvisionStocks @{} @{ Yes = $true; ReplaceClaudeToken = $true }
  if (-not $r.Error -or -not $r.Error.Contains('needs the new token in a file')) { throw "got: $($r.Error)" }
  if ($r.Calls -match 'deployment sub create|keyvault secret set') { throw "changed something first: $($r.Calls)" }
}

Check 'provision-stocks.ps1 -KeepImage does not deploy a new analyst on an image that may be from before it' {
  $job = "{`"id`":`"$stocksJobId`",`"properties`":{`"template`":{`"containers`":[{`"image`":`"crcixdevabc123.azurecr.io/cix-stocks@$stocksDigest`"}]}}}"
  $r = Invoke-ProvisionStocks @{
    'resource list'         = "[{`"id`":`"$stocksJobId`",`"type`":`"Microsoft.App/jobs`",`"name`":`"caj-cix-stocks-daily`"}]"
    'resource show'         = $job
    'keyvault secret list'  = '[{"name":"eodhd-api-token"},{"name":"claude-token"}]'
    'deployment sub create' = $withAnalyst
  } @{ Yes = $true; KeepImage = $true }
  if ($r.Error) { throw "failed: $($r.Error) -- $($r.Output)" }
  if (($r.Output -replace '\s+', ' ') -notmatch "the analyst isn't deployed now") { throw "no warning: $($r.Output)" }
  if (($r.Output -replace '\s+', ' ') -match 'Deployed caj-cix-stocks-analyst') { throw 'deployed the analyst on the kept image' }
}

$analystJobId = $stocksJobId.Replace('caj-cix-stocks-daily', 'caj-cix-stocks-analyst')
$withBothJobs = "[{`"id`":`"$stocksJobId`",`"type`":`"Microsoft.App/jobs`",`"name`":`"caj-cix-stocks-daily`"},{`"id`":`"$analystJobId`",`"type`":`"Microsoft.App/jobs`",`"name`":`"caj-cix-stocks-analyst`"},{`"id`":`"/x/vault`",`"type`":`"Microsoft.KeyVault/vaults`",`"name`":`"kvcixstocksx`"}]"

Check 'provision-stocks.ps1 recovers an analyst whose Claude token was deleted: no analyst until the token is back' {
  $job = "{`"id`":`"$stocksJobId`",`"properties`":{`"template`":{`"containers`":[{`"image`":`"crcixdevabc123.azurecr.io/cix-stocks@$stocksDigest`"}]}}}"
  $r = Invoke-ProvisionStocks @{
    'resource list'        = $withBothJobs
    'resource show'        = $job
    'keyvault secret list' = '[{"name":"eodhd-api-token"}]'
    'acr repository show'  = "{`"digest`":`"$stocksDigest`",`"tags`":[`"$stocksHead-20261030120000`"]}"
  }
  if ($r.Error) { throw "failed: $($r.Error) -- $($r.Output)" }
  if (($r.Output -replace '\s+', ' ') -notmatch "Claude token isn't in the vault") { throw "no warning: $($r.Output)" }
  if (($r.Output -replace '\s+', ' ') -match 'Deployed caj-cix-stocks-analyst') { throw 'deployed the analyst without its token' }
}

Check 'provision-stocks.ps1 -RunNow -RunAnalystNow starts the nightly run alone, since the analyst needs its brief' {
  $job = "{`"id`":`"$stocksJobId`",`"properties`":{`"template`":{`"containers`":[{`"image`":`"crcixdevabc123.azurecr.io/cix-stocks@$stocksDigest`"}]}}}"
  $r = Invoke-ProvisionStocks @{
    'resource list'         = $withBothJobs
    'resource show'         = $job
    'keyvault secret list'  = '[{"name":"eodhd-api-token"},{"name":"claude-token"}]'
    'acr repository show'   = "{`"digest`":`"$stocksDigest`",`"tags`":[`"$stocksHead-20261030120000`"]}"
    'deployment sub create' = $withAnalyst
  } @{ Yes = $true; RunNow = $true; RunAnalystNow = $true }
  if ($r.Error) { throw "failed: $($r.Error) -- $($r.Output)" }
  if ($r.Calls -notmatch 'caj-cix-stocks-daily/start\?') { throw "the nightly run wasn't started: $($r.Calls)" }
  if ($r.Calls -match 'caj-cix-stocks-analyst/start\?') { throw 'started the analyst before its brief exists' }
  if (($r.Output -replace '\s+', ' ') -notmatch 'once that run has finished') { throw "no explanation: $($r.Output)" }
}

Check 'provision.ps1 keeps the Stocks tab''s settings through a dashboard deployment' {
  $script = [IO.File]::ReadAllText((Join-Path $azureTools 'provision.ps1'))
  if ($script -notmatch [regex]::Escape("`$_ -like 'STOCKS_COSMOS_*'")) { throw 'STOCKS_COSMOS_* is not kept' }
}

# Without secrets/claude_token (it is never in the repo; skipped where a developer has one), a vault without claude-token stops.
if (-not (Test-Path (Join-CixPath $repo 'secrets' 'claude_token'))) {
  Check 'provision.ps1 agents apps refuses: no claude-token in the vault and none to upload' {
    $r = Invoke-AgentsProvision @{ 'keyvault secret list' = '[{"name":"other-secret"}]' } @{ Yes = $true; SkipEngineConfig = $true; ImageTag = 'abc123' }
    if (-not $r.Error -or -not $r.Error.Contains('has no claude-token. Run tools/setup-secrets.ps1')) { throw "got: $($r.Error)" }
    if ($r.Calls.Contains('ad app create') -or $r.Calls.Contains('deployment sub create')) { throw 'went on anyway' }
  }
}

Check 'provision.ps1 on dev previews CIX with no database, claims none and writes no engine settings' {
  # dev's budget is in place: a budget start in a past month is refused only for a new budget, so this check doesn't depend on the date
  $devFake = @{}; foreach ($k in $agentsFake.Keys) { $devFake[$k] = $agentsFake[$k] }
  $devFake['consumption budget'] = '[{"name":"budget-cix-dev"}]'
  $r = Invoke-WithFakeAz @{ GroupExists = 'true'; CosmosAccounts = $sharedAccount; GroupList = '[]'; DatabaseExists = $true; Extra = $devFake } {
    & (Join-Path $azureTools 'provision.ps1') -Environment dev -WhatIfOnly
  }
  if ($r.Error) { throw $r.Error }
  foreach ($expected in @('no database of its own', "==> CIX (rg-cix-dev, no database of its own)", 'Preview only: nothing was changed.')) {
    if (-not $r.Output.Contains($expected)) { throw "missing '$expected' in: $($r.Output)" }
  }
  if ($r.Calls -match 'cosmosdb sql database show|--tag cix-database') { throw "it checked a database claim: $($r.Calls)" }
}

Write-Host ''
if ($failures.Count -gt 0) { Write-Host "$($failures.Count) check(s) failed: $($failures -join '; ')" -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed.'
