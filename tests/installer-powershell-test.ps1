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

  $paramsFile = Join-Path $fixture 'custom.params.env'
  Set-Content -LiteralPath $paramsFile -Value @(
    'FILTER_PROFILE=security-only',
    'PVE_FIREWALL=yes',
    'PVE_FIREWALL_DNS_CIDRS="10.20.0.0/24"',
    'PVE_FIREWALL_ADMIN_CIDRS="10.20.0.10/32"',
    "VM_HOSTNAME=mosdns-edge`t# inline comment after tab"
  ) -Encoding Ascii

  $badParamsFile = Join-Path $fixture 'bad.params.env'
  Set-Content -LiteralPath $badParamsFile -Value @(
    'UNKNOWN_POST_AUDIT_KEY=1'
  ) -Encoding Ascii

  $cases = @(
    @{ Mode = 'Vm'; PveHost = '10.0.0.2'; TemplateVmid = 9053; Vmid = 153; VmPublicKey = $publicKey },
    @{ Mode = 'Vm'; PveHost = '10.0.0.2'; TemplateVmid = 9053; Vmid = 153; VmPublicKey = $publicKey; InstallMcp = 'yes'; McpVersion = 'v0.2.0'; McpListen = '10.10.10.53:8765'; McpAcl = '10.10.10.0/24' },
    @{ Mode = 'Lxc'; PveHost = '10.0.0.2'; Vmid = 154; VmPublicKey = $publicKey; Vlan = 10; ParamsFile = $paramsFile; PveFirewall = 'yes'; CleanRemoteStaging = $true },
    @{ Mode = 'Upgrade'; TargetHost = '10.10.10.53' },
    @{ Mode = 'Upgrade'; TargetHost = @('10.10.10.54', '10.10.10.53'); User = 'root'; KeepConfig = $true; WithZabbix = $true; WithMcp = $true; NoRestart = $true },
    @{ Mode = 'Upgrade'; TargetHost = '10.10.10.53'; KitArchive = $archive; KitSha256 = $hash }
  )
  foreach ($settings in $cases) {
    & $installer -DryRun @settings
    if ($LASTEXITCODE -ne 0) { throw "Installer dry run $($settings.Mode) exited with status $LASTEXITCODE" }
  }

  $vm = @{ Mode = 'Vm'; PveHost = '10.0.0.2'; Vmid = 153; TemplateVmid = 9053; VmPublicKey = $publicKey; DryRun = $true }
  $lxc = @{ Mode = 'Lxc'; PveHost = '10.0.0.2'; Vmid = 154; VmPublicKey = $publicKey; DryRun = $true }
  $plan = & $installer @vm 6>&1 | Out-String
  if ($LASTEXITCODE -ne 0 -or $plan -notmatch 'FILTER_PROFILE=default') { throw 'Wrong default profile' }
  $plan = & $installer @vm -FilterProfile security-only 6>&1 | Out-String
  if ($LASTEXITCODE -ne 0 -or $plan -notmatch 'FILTER_PROFILE=security-only') { throw 'Missing VM security profile' }
  $plan = & $installer @lxc -ParamsFile $paramsFile 6>&1 | Out-String
  if ($LASTEXITCODE -ne 0 -or $plan -notmatch 'FILTER_PROFILE=security-only') { throw 'Missing LXC security profile' }
  $plan = & $installer @lxc -ParamsFile $paramsFile -FilterProfile default 6>&1 | Out-String
  if ($LASTEXITCODE -ne 0 -or $plan -notmatch 'FILTER_PROFILE=default') { throw 'Profile override ignored' }
  & $installer @vm -FilterProfile 'unknown'
  if ($LASTEXITCODE -ne 1) { throw 'Invalid -FilterProfile accepted' }
  $badProfile = Join-Path $fixture 'bad-profile.env'
  Set-Content -LiteralPath $badProfile -Value 'FILTER_PROFILE=unknown' -Encoding Ascii
  & $installer @lxc -ParamsFile $badProfile
  if ($LASTEXITCODE -ne 1) { throw 'Invalid FILTER_PROFILE accepted' }
  & $installer -Mode Upgrade -DryRun -TargetHost 10.10.10.53 -FilterProfile security-only
  if ($LASTEXITCODE -ne 1) { throw 'Upgrade silently accepted -FilterProfile' }

  & {
    foreach ($name in @('Get-KitRelativePath', 'Format-EnvLine', 'Write-ParamsFile')) {
      $definition = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
      }, $false)
      . ([scriptblock]::Create($definition.Extent.Text))
    }
    $script:RepoRoot = $repo
    $script:RemoteFinal = '/tmp/installer-fixture'
    if ('mosdns/update-lists.security-only.conf' -notin (Get-KitRelativePath)) { throw 'Profile missing from upload' }
    foreach ($kind in 'Vm', 'Lxc') {
      $script:Cfg = @{ Mode = $kind; FilterProfile = 'security-only' }
      $generated = Join-Path $fixture "$kind.params"
      Write-ParamsFile $generated
      if ('FILTER_PROFILE=security-only' -notin (Get-Content -LiteralPath $generated)) { throw "Missing $kind profile in staged parameters" }
    }
  }

  $badHash = '0' * 64
  if ($hash -eq $badHash) { $badHash = '1' * 64 }
  & $installer -Mode Upgrade -DryRun -TargetHost 10.10.10.53 -KitArchive $archive -KitSha256 $badHash
  if ($LASTEXITCODE -ne 1) { throw 'Expected installer exit status 1 on mismatched -KitSha256' }
  & $installer -Mode Vm -DryRun -PveHost 10.0.0.2 -Vmid 153 -VmPublicKey $publicKey -InstallMcp yes -McpAcl '0.0.0.0/0'
  if ($LASTEXITCODE -ne 1) { throw 'Expected installer exit status 1 on unsafe -McpAcl 0.0.0.0/0' }
  & $installer -Mode Vm -DryRun -PveHost 10.0.0.2 -Vmid 153 -VmPublicKey $publicKey -InstallMcp yes -McpAcl '10.0.0.0/0'
  if ($LASTEXITCODE -ne 1) { throw 'Expected installer exit status 1 on unsafe -McpAcl 10.0.0.0/0' }
  $zbxArgs = @{ Mode = 'Vm'; DryRun = $true; PveHost = '192.0.2.2'; Vmid = 153
    VmPublicKey = $publicKey; InstallZabbixAgent = 'yes'; ZabbixServer = '192.0.2.0/24' }
  & $installer @zbxArgs
  if ($LASTEXITCODE -ne 1) { throw 'Inherited a CIDR as ServerActive' }
  & $installer @zbxArgs -ZabbixServerActive '192.0.2.3:10051'
  if ($LASTEXITCODE -ne 0) { throw 'Rejected a separate active endpoint with passive CIDR' }
  & $installer @zbxArgs -ZabbixServerActive '192.0.2.3,2001:db8::/64'
  if ($LASTEXITCODE -ne 1) { throw 'Accepted an explicit CIDR in ServerActive' }
  foreach ($invalidList in @('192.0.2.1/00', '::/000', '192.0.2.1/0.0.0.0', '192.0.2.1/32,')) {
    foreach ($option in @('McpAcl', 'ZabbixServer', 'ZabbixServerActive')) {
      $invalidArgs = @{}
      $invalidArgs[$option] = $invalidList
      & $installer -Mode Vm -DryRun -PveHost 192.0.2.2 -Vmid 153 -VmPublicKey $publicKey @invalidArgs
      if ($LASTEXITCODE -ne 1) { throw "Accepted invalid -$option $invalidList" }
    }
  }
  foreach ($badListen in @('127.0.0.1:8765;id', 'localhost:65536', '127.0.0.1', 'localhost:', ':0', '::1:8765', 'unix://')) {
    & $installer -Mode Vm -DryRun -PveHost 192.0.2.2 -Vmid 153 -VmPublicKey $publicKey -InstallMcp yes -McpListen $badListen
    if ($LASTEXITCODE -ne 1) { throw "Accepted invalid -McpListen $badListen" }
  }
  foreach ($validListen in @('unix:///run/mcp.sock', '/run/mcp.sock', '[::1]:65535', ':8765', 'localhost:1')) {
    & $installer -Mode Vm -DryRun -PveHost 192.0.2.2 -Vmid 153 -VmPublicKey $publicKey -InstallMcp yes -McpListen $validListen
    if ($LASTEXITCODE -ne 0) { throw "Rejected valid -McpListen $validListen" }
  }
  & $installer -Mode Vm -DryRun -PveHost 10.0.0.2 -Vmid 153 -VmPublicKey $publicKey -PveFirewall yes -PveFirewallDnsCidrs '0.0.0.0/0'
  if ($LASTEXITCODE -ne 1) { throw 'Expected installer exit status 1 on unsafe -PveFirewallDnsCidrs 0.0.0.0/0' }
  & $installer -Mode Vm -DryRun -PveHost 10.0.0.2 -Vmid 153 -VmPublicKey $publicKey -PveFirewall yes -PveFirewallDnsCidrs '192.168.0.0/0'
  if ($LASTEXITCODE -ne 1) { throw 'Expected installer exit status 1 on unsafe -PveFirewallDnsCidrs 192.168.0.0/0' }
  & $installer -Mode Lxc -DryRun -PveHost 10.0.0.2 -Vmid 154 -VmPublicKey $publicKey -PveFirewall yes -ParentNic eth0
  if ($LASTEXITCODE -ne 1) { throw 'Expected installer exit status 1 on -Mode Lxc -PveFirewall yes -ParentNic eth0' }
  & $installer -Mode Lxc -DryRun -PveHost 10.0.0.2 -Vmid 154 -VmPublicKey $publicKey -ParamsFile $badParamsFile
  if ($LASTEXITCODE -ne 1) { throw 'Expected installer exit status 1 on unknown key in -ParamsFile' }
  & $installer -Mode Lxc -DryRun -PveHost 10.0.0.2 -Vmid 154 -VmPublicKey $publicKey -ParamsFile (Join-Path $fixture 'missing.params.env')
  if ($LASTEXITCODE -ne 1) { throw 'Expected installer exit status 1 on missing -ParamsFile' }

  & {
    foreach ($name in @('Initialize-Transport', 'ConvertTo-CommandLine', 'Invoke-OpenSshProcess')) {
      $definition = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
      }, $false)
      if ($null -eq $definition) { throw "Missing installer function $name" }
      . ([scriptblock]::Create($definition.Extent.Text))
    }
    $scriptText = Get-Content -LiteralPath $installer -Raw
    if ($scriptText -notmatch '\$script:OpenSshAsksPassword\s*=\s*\$false') {
      throw 'Install-MosdnsPve.ps1 must initialize $script:OpenSshAsksPassword'
    }
    $liveLines = New-Object System.Collections.Generic.List[string]
    function Write-InstallerLine { param([string]$Message) $liveLines.Add($Message) }
    function Test-PoshSshAvailable { return $false }
    $script:Transport = ''
    $script:Cfg = @{ KeyFile = $publicKey }
    Remove-Variable -Scope Script -Name OpenSshAsksPassword -ErrorAction SilentlyContinue
    $script:OpenSshAsksPassword = $false
    Initialize-Transport
    if ($script:Transport -ne 'openssh') { throw 'Initialize-Transport did not select openssh without Posh-SSH' }
    $executable = (Get-Process -Id $PID).Path
    $quick = @'
[Console]::WriteLine('stdout fixture')
[Console]::Error.WriteLine('stderr fixture')
exit 7
'@
    $quickArgs = @('-NoProfile', '-EncodedCommand', [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($quick)))
    foreach ($live in @($false, $true)) {
      $liveLines.Clear()
      $result = Invoke-OpenSshProcess -FileName $executable -ArgumentList $quickArgs -TimeoutSec 10 -Live:$live
      if ($result.ExitCode -ne 7 -or $result.Stdout.Trim() -ne 'stdout fixture' -or $result.Stderr.Trim() -ne 'stderr fixture') {
        throw "Failed to capture output and exit status (Live=$live)"
      }
      if ($live -and (($liveLines -notcontains 'stdout fixture') -or ($liveLines -notcontains 'stderr fixture'))) {
        throw 'Live OpenSSH mode did not forward both stdout and stderr lines'
      }
    }
    $liveLines.Clear()
    $slow = @'
[Console]::WriteLine($PID)
$timer = [Diagnostics.Stopwatch]::StartNew()
while ($timer.ElapsedMilliseconds -lt 4500) {
  [Console]::WriteLine('stream fixture')
  Start-Sleep -Milliseconds 20
}
'@
    $slowArgs = @('-NoProfile', '-EncodedCommand', [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($slow)))
    $timedOut = $false
    try { Invoke-OpenSshProcess -FileName $executable -ArgumentList $slowArgs -TimeoutSec 2 -Live | Out-Null }
    catch [TimeoutException] { $timedOut = $true }
    if (-not $timedOut -or $liveLines.Count -eq 0) { throw 'Continuous output did not hit the OpenSSH deadline' }
    if ($null -ne (Get-Process -Id ([int]$liveLines[0]) -ErrorAction SilentlyContinue)) {
      throw 'The local process was still running after the timeout'
    }
    $timedOut = $false
    try { Invoke-OpenSshProcess -FileName $executable -ArgumentList $slowArgs -TimeoutSec 1 | Out-Null }
    catch [TimeoutException] { $timedOut = $true }
    if (-not $timedOut) { throw 'The buffered process did not hit the OpenSSH deadline' }
  }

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
    foreach ($name in @('Invoke-GuestVerify', 'ConvertFrom-AssignmentText', 'Test-IPv4Address')) {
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
      $tcpName = $case['LocalName']
      $tcpExpected = $case['LocalExpected']
      $tcpExternalStatus = 'NOERROR'
      $tcpExternalAnswer = '192.0.2.1'
      if ($case['TcpFallback']) {
        $tcpName = 'probe.home.arpa'
        $tcpExpected = ''
        $tcpExternalStatus = 'SKIPPED'
        $tcpExternalAnswer = ''
      }
      return [pscustomobject]@{
        Stdout = @(
          'mosdns_upgrade=yes'
          'service=started'
          "api=$($case.Api)"
          "dns_local_name=$($case['LocalName'])"
          "dns_local_expected=$($case['LocalExpected'])"
          "dns_local_status=$($case.Udp)"
          "dns_local_answer=$($case['UdpAnswer'])"
          'dns_external_status=NOERROR'
          'dns_external_answer=192.0.2.1'
          "dns_tcp_local_name=$tcpName"
          "dns_tcp_local_expected=$tcpExpected"
          "dns_tcp_local_status=$($case.Tcp)"
          "dns_tcp_local_answer=$($case['TcpAnswer'])"
          "dns_tcp_external_status=$tcpExternalStatus"
          "dns_tcp_external_answer=$tcpExternalAnswer"
        ) -join "`n"
      }
    }
    function Add-Check { }
    $script:RepoRoot = $repo
    $script:Cfg = @{ NoRestart = $false }
    foreach ($case in @(
      @{ Api = 'ok'; Udp = 'NXDOMAIN'; Tcp = 'NXDOMAIN'; Expected = $true },
      @{ Api = 'fail'; Udp = 'NXDOMAIN'; Tcp = 'NXDOMAIN'; Expected = $false },
      @{ Api = 'ok'; Udp = 'NXDOMAIN'; Tcp = 'TIMEOUT'; Expected = $false },
      @{
        Api = 'ok'; LocalName = 'dns.home.arpa'; LocalExpected = '192.0.2.1,192.0.2.2'
        Udp = 'NOERROR'; UdpAnswer = '192.0.2.1,192.0.2.2'
        Tcp = 'NOERROR'; TcpAnswer = '192.0.2.1,192.0.2.2'; Expected = $true
      },
      @{
        Api = 'ok'; LocalName = 'dns.home.arpa'; LocalExpected = '192.0.2.1'
        Udp = 'NOERROR'; UdpAnswer = '192.0.2.1'; Tcp = 'NXDOMAIN'; Expected = $false
      },
      @{
        Api = 'ok'; LocalName = 'dns.home.arpa'; LocalExpected = '192.0.2.1'
        Udp = 'NOERROR'; UdpAnswer = '192.0.2.2'
        Tcp = 'NOERROR'; TcpAnswer = '192.0.2.1'; Expected = $false
      },
      @{
        Api = 'ok'; LocalName = 'dns.home.arpa'; LocalExpected = '192.0.2.1'
        Udp = 'NOERROR'; Tcp = 'NOERROR'; TcpAnswer = '192.0.2.1'; Expected = $false
      },
      @{
        Api = 'ok'; LocalName = 'dns.home.arpa'; LocalExpected = '192.0.2.1'
        Udp = 'NOERROR'; UdpAnswer = '192.0.2.1'
        Tcp = 'NXDOMAIN'; TcpFallback = $true; Expected = $true
      }
    )) {
      $accepted = $true
      try { Invoke-GuestVerify }
      catch { $accepted = $false }
      if ($accepted -ne $case.Expected) {
        throw "Unexpected upgrade result for API=$($case.Api), UDP=$($case.Udp) $($case['UdpAnswer']), TCP=$($case.Tcp) $($case['TcpAnswer'])"
      }
    }
  }

  & {
    foreach ($name in @('Invoke-Install', 'Invoke-VmProvision', 'Invoke-NameLookup', 'Invoke-NodeLookup',
        'Invoke-GuestLookup', 'Test-DnsAnswer', 'Test-IPv4Address', 'Add-DnsRow', 'Format-DnsValue',
        'ConvertFrom-DnsReport', 'ConvertFrom-LooseJson', 'Get-Note')) {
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
    function Get-VmAddress { return $script:Cfg['Ip'] }
    function Invoke-ServiceCheck { }
    function Invoke-ApiCheck { }
    function Invoke-LxcProvision { $steps.Add('lxc-firstboot'); return $scenario.Net }
    function Invoke-NodeCommand {
      param([string]$Body, [switch]$Live)
      $steps.Add($Body)
      $node = $Body -like 'sh ./remote/dns-check.sh *'
      $guest = $Body -like 'sh ./remote/*-query.sh dns *'
      if ($node -or $guest) {
        if ($Body -notmatch "'(udp|tcp)'$") { throw 'Probe did not specify UDP or TCP' }
        $protocol = $Matches[1]
        $reportedProtocol = $protocol
        $status = 'NOERROR'
        $tool = 'dig'
        $code = 0
        $answer = '203.0.113.80'
        if ($Body -like "*'dns.home.arpa'*") { $answer = $script:Cfg['Ip'] }
        elseif ($Body -notlike "*'example.com'*") { $status = 'NXDOMAIN'; $answer = '' }
        if ($node -and $scenario.Node -eq 'missing-tool') {
          $status = 'NO_TOOL'
          $tool = 'none'
          $code = 3
        }
        elseif ($node -and $scenario.Node -eq 'no-route') { $status = 'TIMEOUT' }
        elseif ($protocol -eq 'tcp') {
          if ($scenario.Tcp -eq 'timeout') { $status = 'TIMEOUT' }
          elseif ($scenario.Tcp -eq 'wrong-answer' -and $node) { $answer = '192.0.2.99' }
          elseif ($scenario.Tcp -eq 'wrong-transport') { $reportedProtocol = 'udp' }
        }
        $stdout = "tool=$tool`ntransport=$reportedProtocol`nstatus=$status`nanswer=$answer`n"
        if ($guest -and $scenario.Mode -eq 'Vm') {
          $guestCode = 0
          if ($scenario.Tcp -eq 'failed-guest-command' -and $protocol -eq 'tcp') { $guestCode = 1 }
          $stdout = @{ exitcode = $guestCode; 'out-data' = $stdout } | ConvertTo-Json -Compress
        }
        return [pscustomobject]@{ Stdout = $stdout; ExitCode = $code }
      }
      return [pscustomobject]@{ Stdout = 'absent'; ExitCode = 0 }
    }
    $DryRun = $false
    $script:RemoteFinal = '/fixture'
    $script:Cfg = @{
      Mode = 'Vm'; Vmid = 153; TemplateVmid = 9053; Hostname = 'mosdns'; Storage = 'local-lvm'
      Ip = '192.0.2.53'; Cidr = 24; Gateway = '192.0.2.1'
    }
    $script:ExternalName = 'example.com'
    $scenarios = @(
      @{ Mode = 'Vm'; Net = 'virtio'; Node = 'ok'; Tcp = 'ok'; Expected = $true; Fallback = 0 },
      @{ Mode = 'Vm'; Net = 'virtio'; Node = 'ok'; Tcp = 'timeout'; Expected = $false; Fallback = 0 },
      @{ Mode = 'Vm'; Net = 'virtio'; Node = 'missing-tool'; Tcp = 'ok'; Expected = $true; Fallback = 4 },
      @{ Mode = 'Vm'; Net = 'virtio'; Node = 'missing-tool'; Tcp = 'failed-guest-command'; Expected = $false; Fallback = 4 },
      @{ Mode = 'Lxc'; Net = 'veth'; Node = 'ok'; Tcp = 'wrong-transport'; Expected = $false; Fallback = 0 },
      @{ Mode = 'Lxc'; Net = 'macvlan'; Node = 'no-route'; Tcp = 'ok'; Expected = $true; Fallback = 4 },
      @{ Mode = 'Lxc'; Net = 'macvlan'; Node = 'ok'; Tcp = 'wrong-answer'; Expected = $false; Fallback = 0 }
    )
    foreach ($scenario in $scenarios) {
      $script:Cfg['Mode'] = $scenario.Mode
      $script:Cfg['Ip'] = if ($scenario.Mode -eq 'Vm') { '192.0.2.53' } else { '198.51.100.54' }
      $steps = [System.Collections.Generic.List[string]]::new()
      $enableOnboot = "pct set '153' --onboot 1"
      if ($scenario.Mode -eq 'Vm') { $enableOnboot = "qm set '153' --onboot 1" }
      $accepted = $true
      try { Invoke-Install }
      catch { $accepted = $false }
      if ($accepted -ne $scenario.Expected) { throw "Unexpected DNS result for $($scenario.Mode), $($scenario.Tcp)" }
      if ($scenario.Mode -eq 'Vm') {
        $clone = @($steps | Where-Object { $_ -like './deploy-clone.sh *' })
        if ($clone.Count -ne 1 -or $clone[0] -notmatch ' --start --defer-onboot$') {
          throw 'VM installer must launch the clone with automatic startup deferred'
        }
      }
      $node = @($steps | Where-Object { $_ -like 'sh ./remote/dns-check.sh *' })
      $guest = @($steps | Where-Object { $_ -like 'sh ./remote/*-query.sh dns *' })
      if ($node.Count -ne 4 -or $guest.Count -ne $scenario.Fallback) { throw 'Unexpected number of DNS checks' }
      $onbootIndex = $steps.IndexOf($enableOnboot)
      if (-not $scenario.Expected -and $onbootIndex -ge 0) { throw 'Guest with failed DNS entered automatic startup' }
      if ($scenario.Expected -and $onbootIndex -ne $steps.Count - 1) { throw 'Automatic startup must follow successful DNS checks' }
    }
  }

  # Rolling Upgrade по массиву узлов: успех на двух узлах и мгновенный стоп при отказе первого.
  & {
    $definition = $ast.Find({
      param($node)
      $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-Install'
    }, $false)
    if ($null -eq $definition) { throw 'Missing Invoke-Install function' }
    . ([scriptblock]::Create($definition.Extent.Text))
    $events = [System.Collections.Generic.List[string]]::new()
    $script:FailHost = ''
    function Resolve-InstallerSetting { }
    function Initialize-Transport { }
    function Write-InstallerLine { param([string]$Message) }
    function Add-Check { }
    function New-UpgradeKitArchive { return [pscustomobject]@{ Path = 'kit.tar.gz'; Sha256 = ('a' * 64) } }
    function Connect-Node { $events.Add("connect:$($script:Cfg['PveHost'])") }
    function Close-NodeSession { $events.Add("close:$($script:Cfg['PveHost'])") }
    function Invoke-NodeCommand { param([string]$Body) return [pscustomobject]@{ ExitCode = 0; Stdout = '' } }
    function Invoke-GuestUpgrade {
      param([pscustomobject]$Package, [string]$HostLabel)
      $events.Add("upgrade:$HostLabel")
      if ($HostLabel -eq $script:FailHost) { throw "boom:$HostLabel" }
    }
    $DryRun = $false; $WhatIfPreference = $false
    $script:Cfg = @{ Mode = 'Upgrade'; PveHost = '10.10.10.54'; TargetHosts = @('10.10.10.54', '10.10.10.53') }
    Invoke-Install
    $want = @('connect:10.10.10.54', 'upgrade:10.10.10.54', 'close:10.10.10.54', 'connect:10.10.10.53', 'upgrade:10.10.10.53', 'close:10.10.10.53')
    if (($events -join ',') -ne ($want -join ',')) {
      throw "Rolling upgrade sequence mismatch: $($events -join ',')"
    }

    $events.Clear()
    $script:FailHost = '10.10.10.54'
    $aborted = $false
    try { Invoke-Install } catch { $aborted = $true }
    if (-not $aborted -or ($events -contains 'connect:10.10.10.53')) {
      throw "Rolling upgrade did not abort before touching primary after secondary failure: $($events -join ',')"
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
