# Exercise the staging functions without starting the installer or opening SSH.
Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$installer = Join-Path $root 'installer/Install-MosdnsPve.ps1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile($installer, [ref]$null, [ref]$null)
$functions = @('Initialize-StageDirectory', 'Get-UpgradeKitRelativePath', 'New-UpgradeKitArchive', 'Clear-StageDirectory')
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

  $script:RepoRoot = $root
  $kitRels = @(Get-UpgradeKitRelativePath)
  if ($kitRels -notcontains 'zabbix/zabbix_agent2.d/mosdns.conf') {
    throw 'Get-UpgradeKitRelativePath missing zabbix/zabbix_agent2.d/mosdns.conf'
  }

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
