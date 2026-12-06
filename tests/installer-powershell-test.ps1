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
[void][System.Management.Automation.Language.Parser]::ParseFile($installer, [ref]$null, [ref]$parseErrors)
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

  & (Join-Path $PSScriptRoot 'installer-staging-test.ps1')
  Write-Output "Installer smoke passed on PowerShell $($PSVersionTable.PSVersion)"
}
finally {
  $resolved = (Resolve-Path -LiteralPath $fixture).Path
  if ($resolved -ne $fixture) { throw 'Unexpected installer test fixture path' }
  Remove-Item -LiteralPath $resolved -Recurse -Force
}
exit 0
