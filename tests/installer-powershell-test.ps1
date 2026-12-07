# Exercise the installer in dry-run mode with an isolated local fixture.
Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
$installer = Join-Path $repo 'installer/Install-MosdnsPve.ps1'
$bytes = [IO.File]::ReadAllBytes($installer)
if ($bytes.Length -lt 3 -or $bytes[0] -ne 0xEF -or $bytes[1] -ne 0xBB -or $bytes[2] -ne 0xBF) {
  throw 'Install-MosdnsPve.ps1 must keep UTF-8 BOM for Windows PowerShell 5.1'
}
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($installer, [ref]$null, [ref]$parseErrors)
if ($parseErrors) { throw ($parseErrors | Out-String) }

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('mosdns installer test ' + [guid]::NewGuid().ToString('N'))
$fixture = (New-Item -ItemType Directory -Path $fixture).FullName
try {
  $publicKey = Join-Path $fixture 'test.pub'
  Set-Content -LiteralPath $publicKey -Value 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA ci@test' -Encoding Ascii

  $archive = Join-Path $fixture 'kit.tar.gz'
  $tar = 'tar'
  if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
    $tar = Join-Path $env:SystemRoot 'System32/tar.exe'
  }
  & $tar -czf $archive -C $repo config.yaml update-lists.sh
  if ($LASTEXITCODE -ne 0) { throw "tar exited with status $LASTEXITCODE" }
  $hash = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()

  $cases = @(
    @{ Mode = 'Vm'; PveHost = '10.0.0.2'; TemplateVmid = 9053; Vmid = 153; VmPublicKey = $publicKey },
    @{ Mode = 'Lxc'; PveHost = '10.0.0.2'; Vmid = 154; VmPublicKey = $publicKey; Vlan = 10 },
    @{ Mode = 'Upgrade'; TargetHost = '10.10.10.53' },
    @{ Mode = 'Upgrade'; TargetHost = '10.10.10.53'; User = 'root'; KeepConfig = $true; WithZabbix = $true; NoRestart = $true },
    @{ Mode = 'Upgrade'; TargetHost = '10.10.10.53'; KitArchive = $archive; KitSha256 = $hash }
  )
  foreach ($settings in $cases) {
    & $installer -DryRun @settings
    if ($LASTEXITCODE -ne 0) { throw "Installer dry run $($settings.Mode) exited with status $LASTEXITCODE" }
  }

  $badHash = '0' * 64
  if ($hash -eq $badHash) { $badHash = '1' * 64 }
  & $installer -Mode Upgrade -DryRun -TargetHost 10.10.10.53 -KitArchive $archive -KitSha256 $badHash
  if ($LASTEXITCODE -ne 1) { throw 'Expected installer exit status 1 on mismatched -KitSha256' }

  & {
    foreach ($name in @('Invoke-ApiCheck', 'ConvertFrom-LooseJson', 'Get-Note')) {
      $definition = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
      }, $false)
      if ($null -eq $definition) { throw "Missing installer function $name" }
      . ([scriptblock]::Create($definition.Extent.Text))
    }
    function Invoke-NodeCommand { return $script:ApiFixtureReply }
    function Add-Check { }
    $script:Cfg = @{ Vmid = 153 }
    $script:RemoteFinal = '/fixture'
    $apiCases = @(
      @{ Payload = "mosdns_metrics=ok`n"; Transport = 0; Expected = $true },
      @{ Payload = "# HELP sample_counter A counter`nsample_counter 1`n"; Transport = 0; Expected = $false },
      @{ Payload = "mosdns_metrics=ok`n"; Transport = 1; Expected = $false }
    )
    foreach ($kind in @('vm', 'lxc')) {
      foreach ($case in $apiCases) {
        $stdout = $case.Payload
        if ($kind -eq 'vm') {
          $stdout = @{ exitcode = 0; 'out-data' = $stdout } | ConvertTo-Json -Compress
        }
        $script:ApiFixtureReply = [pscustomobject]@{ ExitCode = $case.Transport; Stdout = $stdout }
        $accepted = $true
        try { Invoke-ApiCheck -Kind $kind }
        catch { $accepted = $false }
        if ($accepted -ne $case.Expected) { throw "Unexpected API validation result for $kind" }
      }
    }
  }

  & {
    foreach ($name in @('Invoke-GuestVerify', 'ConvertFrom-AssignmentText')) {
      $definition = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
      }, $false)
      if ($null -eq $definition) { throw "Missing installer function $name" }
      . ([scriptblock]::Create($definition.Extent.Text))
    }
    function Invoke-NodeCommand {
      param([string]$Body)
      $validator = $Body.IndexOf('mosdns_api_ok()')
      $report = $Body.IndexOf('api_status=fail')
      if ($validator -lt 0 -or $report -le $validator) { throw 'Missing API validator in the SSH script' }
      return [pscustomobject]@{
        Stdout = "mosdns_upgrade=yes`nservice=started`napi=$api`ndns_local_status=NXDOMAIN`ndns_external_status=NOERROR`ndns_external_answer=192.0.2.1`n"
      }
    }
    function Add-Check { }
    $script:RepoRoot = $repo
    $script:Cfg = @{ NoRestart = $false }
    foreach ($api in @('ok', 'fail')) {
      $accepted = $true
      try { Invoke-GuestVerify }
      catch { $accepted = $false }
      if ($accepted -ne ($api -eq 'ok')) { throw "Unexpected API result during upgrade for $api" }
    }
  }

  & {
    foreach ($name in @('Invoke-Install', 'Invoke-VmProvision')) {
      $definition = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
      }, $false)
      if ($null -eq $definition) { throw "Missing installer function $name" }
      . ([scriptblock]::Create($definition.Extent.Text))
    }
    function Resolve-InstallerSetting { }
    function Initialize-Transport { }
    function Connect-Node { }
    function Assert-NodeReady { }
    function Initialize-StageDirectory { }
    function Copy-KitToStage { }
    function Send-StageToNode { }
    function Write-InstallerLine { }
    function Add-Check { }
    function Wait-GuestAgent { }
    function Invoke-CloudInitWait { }
    function Get-VmAddress { return '192.0.2.53' }
    function Invoke-ServiceCheck { }
    function Invoke-ApiCheck { }
    function Invoke-NameLookup {
      $steps.Add('dns-check')
      if ($dnsFails) { throw 'Fixture DNS check failed' }
    }
    function Invoke-NodeCommand {
      param([string]$Body, [switch]$Live)
      $steps.Add($Body)
      return [pscustomobject]@{ Stdout = 'absent'; ExitCode = 0 }
    }
    $DryRun = $false
    $script:RemoteFinal = '/fixture'
    $script:Cfg = @{
      Mode = 'Vm'; Vmid = 153; TemplateVmid = 9053; Hostname = 'mosdns'; Storage = 'local-lvm'
      Ip = '192.0.2.53'; Cidr = 24; Gateway = '192.0.2.1'
    }
    $enableOnboot = "qm set '153' --onboot 1"
    foreach ($dnsFails in @($true, $false)) {
      $steps = [System.Collections.Generic.List[string]]::new()
      try {
        Invoke-Install
        if ($dnsFails) { throw 'VM install accepted failed DNS' }
      }
      catch {
        if (-not $dnsFails -or $_.Exception.Message -ne 'Fixture DNS check failed') { throw }
      }
      $clone = @($steps | Where-Object { $_ -like './deploy-clone.sh *' })
      if ($clone.Count -ne 1 -or $clone[0] -notmatch ' --start --defer-onboot$') {
        throw 'VM installer must launch the clone with automatic startup deferred'
      }
      $onbootIndex = $steps.IndexOf($enableOnboot)
      if ($dnsFails -and $onbootIndex -ge 0) { throw 'Failed VM entered automatic startup' }
      if (-not $dnsFails -and $onbootIndex -le $steps.IndexOf('dns-check')) {
        throw 'Automatic startup must be enabled after successful DNS checks'
      }
    }
  }

  & (Join-Path $PSScriptRoot 'installer-staging-test.ps1')
  Write-Output "Installer smoke passed on PowerShell $($PSVersionTable.PSVersion)"
}
finally {
  $resolved = (Resolve-Path -LiteralPath $fixture).Path
  if ($resolved -ne $fixture) { throw 'Unexpected installer test fixture path' }
  Remove-Item -LiteralPath $resolved -Recurse -Force
}
exit 0
