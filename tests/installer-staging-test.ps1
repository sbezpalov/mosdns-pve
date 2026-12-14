# Exercise the staging functions without starting the installer or opening SSH.
Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$installer = Join-Path $root 'installer/Install-MosdnsPve.ps1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile($installer, [ref]$null, [ref]$null)
$functions = @('Read-ExampleDefault', 'Format-EnvLine', 'Write-ParamsFile', 'Initialize-StageDirectory', 'Copy-TextUnix', 'Get-TailText', 'Get-KitRelativePath', 'Get-UpgradeKitRelativePath', 'New-UpgradeKitArchive', 'Clear-StageDirectory')
foreach ($name in $functions) {
  $definition = $ast.Find({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
  }, $false)
  if ($null -eq $definition) { throw "Missing installer function $name" }
  . ([scriptblock]::Create($definition.Extent.Text))
}

$tempParent = (Resolve-Path -LiteralPath ([IO.Path]::GetTempPath())).Path
$fixture = Join-Path $tempParent ('mosdns-stage-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $fixture | Out-Null
$tempVars = @{}
try {
  foreach ($envName in @('TMP', 'TEMP', 'TMPDIR')) {
    $tempVars[$envName] = [Environment]::GetEnvironmentVariable($envName)
    [Environment]::SetEnvironmentVariable($envName, $fixture)
  }
  if ([IO.Path]::GetTempPath().TrimEnd([IO.Path]::DirectorySeparatorChar) -ne $fixture) {
    throw 'The installer temporary directory is outside the test fixture'
  }

  $script:UseSudo = $false
  Initialize-StageDirectory
  $firstInstall = $script:Stage
  $firstRemote = $script:RemoteFinal
  Set-Content -LiteralPath (Join-Path $firstInstall 'marker') -Value 'first'
  Initialize-StageDirectory
  if ($script:Stage -eq $firstInstall -or $script:RemoteFinal -eq $firstRemote) {
    throw 'Two installations reused a staging directory'
  }
  Clear-StageDirectory
  if (-not (Test-Path -LiteralPath (Join-Path $firstInstall 'marker') -PathType Leaf)) {
    throw 'A second installation removed the first staging directory'
  }

  $script:RepoRoot = Join-Path $fixture 'kit'
  foreach ($dir in @('lib', 'cloud-init', 'mosdns/conf.d', 'vm', 'installer/remote')) {
    New-Item -ItemType Directory -Path (Join-Path $script:RepoRoot $dir) -Force | Out-Null
  }
  $privateFiles = @('mosdns/conf.d/dns-proxy.conf', 'mosdns/threat-feed.token', 'vm/test.key', 'vm/test.pem',
    'vm/test.ppk', 'vm/.env', 'vm/.env.prod', 'vm/params.env', 'mosdns/settings.local')
  $publicFiles = @('mosdns/conf.d/forward-foreign.yaml', 'vm/inco-enterprise-ca.pem')
  foreach ($rel in ($privateFiles + $publicFiles)) {
    Set-Content -LiteralPath (Join-Path $script:RepoRoot $rel) -Value 'fixture'
  }
  foreach ($selector in @('Get-KitRelativePath', 'Get-UpgradeKitRelativePath')) {
    $selected = @(& $selector)
    foreach ($rel in $privateFiles) {
      if ($selected -contains $rel) { throw "$selector included private file: $rel" }
    }
    foreach ($rel in $publicFiles) {
      if ($selected -notcontains $rel) { throw "$selector omitted required file: $rel" }
    }
  }
  $script:RepoRoot = $root
  # Read only the checked-in defaults, even when invoked by another script.
  $ParamsFile = ''
  $defaults = Read-ExampleDefault
  if (-not $defaults.ContainsKey('INSTALL_ZABBIX_AGENT') -or $defaults['INSTALL_ZABBIX_AGENT'] -ne 'no') {
    throw 'Read-ExampleDefault missing INSTALL_ZABBIX_AGENT default'
  }
  $paramsOut = Join-Path $fixture 'params.env'
  $script:RemoteFinal = '/root/mosdns-pve-install-test'
  $script:Cfg = @{
    Mode = 'Lxc'; Vmid = '154'; TemplateVmid = '9053'; TemplateName = 'mosdns-alpine-tpl'
    Storage = 'local-lvm'; Snippet = 'local'; Bridge = 'vmbr0'; Vlan = ''; CpuType = 'host'
    Cores = '1'; Memory = '512'; DiskSize = '2G'; Ip = '10.10.10.53'; Cidr = '24'
    Gateway = '10.10.10.1'; Hostname = 'mosdns'; Nameserver = '77.88.8.8'; SearchDomain = 'home.arpa'
    Version = 'latest'; LocalDns = '77.88.8.8 77.88.8.1'; RouterDns = '10.10.10.1'; PtrNets = '10.10.10.0/24'
    BlockAaaa = 'no'; EnableLan = 'no'; HostsFile = ''; AlpineBranch = 'latest-stable'
    AlpineArch = 'x86_64'; Workdir = '/var/tmp/mosdns-pve'; InstallZabbix = 'yes'
    InstallMcp = 'yes'; McpVersion = 'v0.2.0'; McpListen = '10.10.10.53:8765'; McpAcl = '10.10.10.0/24'
  }
  Write-ParamsFile -Destination $paramsOut
  $paramsLines = Get-Content -LiteralPath $paramsOut
  if ($paramsLines -notcontains 'INSTALL_ZABBIX_AGENT=yes' -or $paramsLines -notcontains 'INSTALL_MCP=yes') {
    throw 'Write-ParamsFile did not emit INSTALL_ZABBIX_AGENT=yes or INSTALL_MCP=yes'
  }
  $pveRels = @(Get-KitRelativePath)
  foreach ($reqFile in @('zabbix/zabbix_agent2.d/mosdns.conf', 'zabbix/install-agent.sh', 'zabbix/libexec/mosdns-metrics.sh', 'vm/install-mcp.sh', 'mcp/scripts/gen-self-signed-cert.sh', 'mcp/openrc/mosdns-mcp')) {
    if ($pveRels -notcontains $reqFile) {
      throw "Get-KitRelativePath missing $reqFile"
    }
  }
  $kitRels = @(Get-UpgradeKitRelativePath)
  foreach ($uFile in @('zabbix/zabbix_agent2.d/mosdns.conf', 'vm/install-mcp.sh', 'mcp/openrc/mosdns-mcp')) {
    if ($kitRels -notcontains $uFile) {
      throw "Get-UpgradeKitRelativePath missing $uFile"
    }
  }

  $script:Cfg = @{ KitArchive = ''; KitSha256 = '' }
  $builtArchive = New-UpgradeKitArchive
  if (-not (Test-Path -LiteralPath $builtArchive.Path -PathType Leaf)) {
    throw 'New-UpgradeKitArchive did not create archive'
  }
  $builtHash = (Get-FileHash -LiteralPath $builtArchive.Path -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($builtArchive.Sha256 -notmatch '^[0-9a-f]{64}$' -or $builtArchive.Sha256 -ne $builtHash) {
    throw 'New-UpgradeKitArchive SHA-256 mismatch'
  }
  $tarExe = 'tar'
  if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -and -not [string]::IsNullOrWhiteSpace($env:SystemRoot)) {
    $winTar = Join-Path $env:SystemRoot 'System32\tar.exe'
    if (Test-Path -LiteralPath $winTar -PathType Leaf) { $tarExe = $winTar }
  }
  $tarList = & $tarExe -tzf $builtArchive.Path
  if ($LASTEXITCODE -ne 0 -or ($tarList -notcontains 'config.yaml') -or ($tarList -notcontains 'zabbix/zabbix_agent2.d/mosdns.conf')) {
    throw 'New-UpgradeKitArchive archive missing expected kit entries'
  }
  Clear-StageDirectory

  $sourceArchive = Join-Path $fixture 'source.tar.gz'
  Set-Content -LiteralPath $sourceArchive -Value 'offline fixture'
  $hash = (Get-FileHash -LiteralPath $sourceArchive -Algorithm SHA256).Hash.ToLowerInvariant()
  $script:Cfg = @{ KitArchive = $sourceArchive; KitSha256 = $hash }
  $firstUpgrade = New-UpgradeKitArchive
  $secondUpgrade = New-UpgradeKitArchive
  if ($secondUpgrade.Path -eq $firstUpgrade.Path) {
    throw 'Two upgrades reused the archive staging directory'
  }
  Clear-StageDirectory
  if ((Get-FileHash -LiteralPath $firstUpgrade.Path -Algorithm SHA256).Hash.ToLowerInvariant() -ne $hash) {
    throw 'A second upgrade modified the first archive'
  }
  Write-Output 'Installer staging is isolated'
}
finally {
  foreach ($envName in $tempVars.Keys) {
    [Environment]::SetEnvironmentVariable($envName, $tempVars[$envName])
  }
  $resolvedFixture = (Resolve-Path -LiteralPath $fixture).Path
  if ($resolvedFixture -ne [IO.Path]::GetFullPath($fixture)) { throw 'Unexpected test fixture path' }
  Remove-Item -LiteralPath $resolvedFixture -Recurse -Force
}
