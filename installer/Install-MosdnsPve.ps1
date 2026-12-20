#Requires -Version 5.1
<#
.SYNOPSIS
  Установщик Easy Home DNS с Windows на узел Proxmox VE.
.DESCRIPTION
  Копирует комплект на узел и запускает уже существующие скрипты.
  Режим Vm: build-template.sh и deploy-clone.sh.
  Режим Lxc: шаблон Alpine через pveam, контейнер через pct, файлы из lib/render-user-data.sh.
  Режим Upgrade: безопасное обновление комплекта на уже развёрнутой VM/LXC по SSH через mosdns-upgrade с проверкой SHA-256 и откатом.
  Пароль узла запрашивается через Read-Host -AsSecureString и никуда не записывается.
.PARAMETER FilterProfile
  Для новой VM или LXC укажите default (штатные настройки) или security-only
  (HaGeZi TIF Mini и Spamhaus DROP IPv4/IPv6 без автоматической блокировки рекламы).
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
  [string]$Mode,
  [string]$PveHost,
  [ValidateRange(1, 65535)]
  [int]$Port = 22,
  [string]$User = 'root',
  [string]$KeyFile,
  [string]$Vmid,
  [string]$TemplateVmid,
  [string]$Storage,
  [string]$SnippetStorage,
  [string]$Bridge,
  [string]$Vlan,
  [string]$Ip,
  [string]$Cidr,
  [string]$Gateway,
  [string]$LocalDns,
  [string]$Hostname,
  [string]$PtrNets,
  [string]$VmPublicKey,
  [string]$ParentNic,
  [string]$VztmplStorage,
  [ValidateSet('', 'yes', 'no')]
  [string]$InstallZabbixAgent,
  [string]$ZabbixServer,
  [string]$ZabbixServerActive,
  [string]$ZabbixHostname,
  [ValidateSet('', 'yes', 'no')]
  [string]$InstallMcp,
  [string]$McpVersion,
  [string]$McpListen,
  [string]$McpAcl,
  [string[]]$TargetHost,
  [string]$KitArchive,
  [string]$KitSha256,
  [string]$ParamsFile,
  [ValidateSet('', 'yes', 'no')]
  [string]$PveFirewall,
  [string]$PveFirewallDnsCidrs,
  [string]$PveFirewallAdminCidrs,
  [switch]$KeepConfig,
  [switch]$WithZabbix,
  [switch]$WithMcp,
  [switch]$NoRestart,
  [switch]$RemoteDryRun,
  [switch]$CleanRemoteStaging,
  [switch]$Force,
  [switch]$DryRun,
  [string]$FilterProfile
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
if (Get-Variable -Name PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue) {
  $PSNativeCommandUseErrorActionPreference = $false
}

$script:RepoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$script:ExpectedPveVersion = '9.2.32'
$script:ExternalName = 'example.com'
$script:Checks = New-Object System.Collections.Generic.List[object]
$script:Secrets = New-Object System.Collections.Generic.List[Security.SecureString]
$script:ExitCode = 0
$script:Session = $null
$script:Credential = $null
$script:UseSudo = $false
$script:Escalator = ''
$script:RemoteShell = 'bash'
$script:Stage = ''
$script:UploadPath = ''
$script:RemoteFinal = ''
$script:RemotePromoted = $false
$script:UploadCreated = $false
$script:Transport = ''
$script:OpenSshAsksPassword = $false
$script:Cfg = @{}
$script:Bound = @{}
foreach ($boundName in @($PSBoundParameters.Keys)) {
  $script:Bound[$boundName] = $true
}

function Write-InstallerLine {
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'Ход установки показывается оператору в консоли.')]
  param(
    [Parameter(Mandatory = $true)]
    [AllowEmptyString()]
    [string]$Message,
    [ValidateSet('Info', 'Warn', 'Fail')]
    [string]$Level = 'Info'
  )
  $color = 'Cyan'
  if ($Level -eq 'Warn') { $color = 'Yellow' }
  if ($Level -eq 'Fail') { $color = 'Red' }
  Write-Host $Message -ForegroundColor $color
}

function Add-Check {
  param(
    [Parameter(Mandatory = $true)][string]$Name,
    [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Value,
    [Parameter(Mandatory = $true)][string]$Status
  )
  [void]$script:Checks.Add([pscustomobject]@{
      Проверка = $Name
      Значение = $Value
      Статус   = $Status
    })
}

function Get-TailText {
  param([string]$Text, [int]$Max = 2500)
  if ([string]::IsNullOrEmpty($Text)) { return '' }
  $clean = $Text.Trim()
  if ($clean.Length -le $Max) { return $clean }
  return $clean.Substring($clean.Length - $Max, $Max)
}

function Test-ConsoleInteractive {
  if (-not [Environment]::UserInteractive) { return $false }
  try {
    if ([Console]::IsInputRedirected) { return $false }
  }
  catch {
    return $false
  }
  return $true
}

function Protect-Secret {
  param([Security.SecureString]$Secret)
  if ($null -ne $Secret) {
    [void]$script:Secrets.Add($Secret)
  }
  return $Secret
}

function Clear-InstallerSecret {
  foreach ($secret in $script:Secrets) {
    if ($null -ne $secret) { $secret.Dispose() }
  }
  $script:Secrets.Clear()
  $script:Credential = $null
}

function Read-OrDefault {
  param([string]$Label, [string]$Current)
  $suffix = ''
  if ($Current.Length -gt 0) { $suffix = " [$Current]" }
  $entered = Read-Host ($Label + $suffix)
  if ([string]::IsNullOrWhiteSpace($entered)) { return $Current }
  return $entered.Trim()
}

function Read-YesNo {
  param([string]$Prompt, [bool]$DefaultYes)
  $hint = 'y/N'
  if ($DefaultYes) { $hint = 'Y/n' }
  $entered = Read-Host "$Prompt [$hint]"
  if ([string]::IsNullOrWhiteSpace($entered)) { return $DefaultYes }
  switch ($entered.Trim().ToLowerInvariant()) {
    { $_ -in @('y', 'yes', 'д', 'да') } { return $true }
    { $_ -in @('n', 'no', 'н', 'нет') } { return $false }
    default { throw 'Ответьте Y или N.' }
  }
}

function Test-IPv4Address {
  param([string]$Value)
  $parts = $Value.Split('.')
  if ($parts.Count -ne 4) { return $false }
  foreach ($part in $parts) {
    if ($part -notmatch '^(0|[1-9][0-9]{0,2})$') { return $false }
    if ([int]$part -gt 255) { return $false }
  }
  return $true
}

function Test-IPv4Cidr {
  param([string]$Value)
  $parts = $Value.Split('/')
  if ($parts.Count -ne 2) { return $false }
  if (-not (Test-IPv4Address $parts[0])) { return $false }
  if ($parts[1] -notmatch '^(0|[1-9][0-9]?)$') { return $false }
  return ([int]$parts[1] -le 32)
}

function Test-PveId {
  param([string]$Value)
  return $Value -match '^[1-9][0-9]{2,8}$'
}

function Assert-SafeToken {
  param([string]$Name, [string]$Value)
  if ($Value -match "['\r\n\0]") {
    throw "Значение $Name содержит символ, который нельзя передать в команду на узле."
  }
}

function Read-ExampleDefault {
  $fallback = @{
    VMID            = '9053'
    TEMPLATE_NAME   = 'mosdns-alpine-tpl'
    STORAGE         = 'local-lvm'
    SNIPPET_STORAGE = 'local'
    BRIDGE          = 'vmbr0'
    VLAN_TAG        = ''
    CPU_TYPE        = 'host'
    CORES           = '1'
    MEMORY          = '512'
    DISK_SIZE       = '2G'
    VM_IP           = '10.10.10.53'
    VM_CIDR         = '24'
    GATEWAY         = '10.10.10.1'
    VM_HOSTNAME     = 'mosdns'
    VM_NAMESERVER   = '77.88.8.8'
    SEARCH_DOMAIN   = 'home.arpa'
    MOSDNS_VERSION  = 'latest'
    LOCAL_DNS            = '77.88.8.8 77.88.8.1'
    ROUTER_DNS           = ''
    PTR_NETS             = '10.10.10.0/24'
    BLOCK_AAAA           = 'no'
    FILTER_PROFILE       = 'default'
    ENABLE_LAN_ZONE      = 'no'
    HOSTS_FILE           = ''
    ALPINE_BRANCH        = 'latest-stable'
    ALPINE_ARCH          = 'x86_64'
    WORKDIR              = '/var/tmp/mosdns-pve'
    INSTALL_ZABBIX_AGENT = 'no'
    ZABBIX_SERVER        = ''
    ZABBIX_SERVER_ACTIVE = ''
    ZABBIX_HOSTNAME      = ''
    INSTALL_MCP          = 'no'
    MCP_VERSION          = 'latest'
    MCP_LISTEN           = '127.0.0.1:8765'
    MCP_ACL              = '127.0.0.1/32,::1/128'
    PVE_FIREWALL         = 'no'
    PVE_FIREWALL_DNS_CIDRS   = ''
    PVE_FIREWALL_ADMIN_CIDRS = ''
    PVE_FIREWALL_ZABBIX_CIDRS = ''
    PVE_FIREWALL_MCP_CIDRS   = ''
  }
  $sources = New-Object System.Collections.Generic.List[string]
  $examplePath = Join-Path $script:RepoRoot 'params.env.example'
  if (Test-Path -LiteralPath $examplePath) { [void]$sources.Add($examplePath) }
  if (-not [string]::IsNullOrWhiteSpace($ParamsFile)) {
    if (-not (Test-Path -LiteralPath $ParamsFile -PathType Leaf)) {
      throw "Файл параметров не найден: $ParamsFile"
    }
    [void]$sources.Add($ParamsFile)
  }
  $knownExtra = @('SSH_PUBKEY_FILE', 'DOCKER_NETWORK', 'DOCKER_PARENT', 'DOCKER_SUBNET', 'DOCKER_IP_RANGE', 'DOCKER_PUBLISH_IP', 'MOSDNS_APPLY_PARAMS', 'UPDATE_LISTS_INTERVAL')
  $utf8 = New-Object System.Text.UTF8Encoding $false
  foreach ($path in $sources) {
    $isUserParams = ($path -ne $examplePath)
    foreach ($raw in [System.IO.File]::ReadAllLines($path, $utf8)) {
      $line = $raw.Trim()
      if ($line.Length -eq 0 -or $line.StartsWith('#')) { continue }
      if ($line -match '^export\s+(.+)$') { $line = $Matches[1].Trim() }
      $eq = $line.IndexOf('=')
      if ($eq -lt 1) {
        if ($isUserParams) { throw "Некорректная строка в файле параметров ${path}: $raw" }
        continue
      }
      $key = $line.Substring(0, $eq).Trim()
      if (-not $fallback.ContainsKey($key)) {
        if ($isUserParams -and ($key -notin $knownExtra)) {
          throw "Неизвестный параметр '$key' в файле параметров $path"
        }
        continue
      }
      $value = $line.Substring($eq + 1).Trim()
      if ($value.Length -eq 0 -or $value.StartsWith('#')) {
        $fallback[$key] = ''
        continue
      }
      if ($value.StartsWith("'")) {
        $end = $value.IndexOf("'", 1)
        if ($end -lt 0) {
          if ($isUserParams) { throw "Незакрытая кавычка для '$key' в $path" }
          continue
        }
        $fallback[$key] = $value.Substring(1, $end - 1)
        continue
      }
      if ($value.StartsWith('"')) {
        $end = $value.IndexOf('"', 1)
        if ($end -lt 0) {
          if ($isUserParams) { throw "Незакрытая кавычка для '$key' в $path" }
          continue
        }
        $fallback[$key] = $value.Substring(1, $end - 1)
        continue
      }
      if ($value -match '\s+#') {
        $value = ($value -split '\s+#', 2)[0].Trim()
      }
      $fallback[$key] = $value
    }
  }
  return $fallback
}

function Resolve-Setting {
  param(
    [string]$Name,
    [string]$Label,
    [string]$Current,
    [switch]$Required,
    [switch]$WasBound
  )
  if ($WasBound) { return $Current }
  if (Test-ConsoleInteractive) {
    $value = Read-OrDefault -Label $Label -Current $Current
    if ($Required -and [string]::IsNullOrWhiteSpace($value)) {
      throw "Нужно указать: $Label"
    }
    return $value
  }
  if ($Required -and [string]::IsNullOrWhiteSpace($Current)) {
    throw "Неинтерактивный запуск: укажите $Name."
  }
  return $Current
}

function Read-DeployMode {
  Write-InstallerLine 'Режим работы:'
  Write-InstallerLine '  1) LXC-контейнер. Ожидается Proxmox VE 9.2.32. Сеть: macvlan, иначе veth.'
  Write-InstallerLine '  2) Виртуальная машина Alpine: qm и cloud-init из скриптов комплекта.'
  Write-InstallerLine '  3) Обновление (Upgrade): обновить комплект на уже развёрнутой VM/LXC по SSH (mosdns-upgrade + SHA-256).'
  while ($true) {
    $rawMode = Read-Host 'Номер режима'
    if ($null -eq $rawMode) { $rawMode = '' }
    $answer = $rawMode.Trim()
    switch ($answer) {
      { $_ -in @('1', 'lxc', 'Lxc') } { return 'Lxc' }
      { $_ -in @('2', 'vm', 'Vm') } { return 'Vm' }
      { $_ -in @('3', 'upgrade', 'Upgrade') } { return 'Upgrade' }
      default { Write-InstallerLine 'Введите 1, 2 или 3.' 'Warn' }
    }
  }
}

function Resolve-ModeName {
  param([string]$Value)
  switch ($Value.ToLowerInvariant()) {
    'lxc' { return 'Lxc' }
    'vm' { return 'Vm' }
    'upgrade' { return 'Upgrade' }
    default { throw "Режим должен быть Lxc, Vm или Upgrade, сейчас: $Value" }
  }
}

function Test-PublicKeyFile {
  param([string]$Path)
  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
    throw "Файл публичного ключа не найден: $Path"
  }
  $item = Get-Item -LiteralPath $Path
  if ($item.Length -gt 1MB) { throw 'Файл публичного ключа слишком большой.' }
  $utf8 = New-Object System.Text.UTF8Encoding $false
  $text = [System.IO.File]::ReadAllText($Path, $utf8)
  if ($text -match 'PRIVATE KEY') {
    throw 'Для VM нужен публичный ключ (*.pub), а не приватный.'
  }
  $pattern = '(?m)^(ssh-(rsa|ed25519|dss)|ecdsa-sha2-[A-Za-z0-9]+|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com) [A-Za-z0-9+/=]+'
  if ($text -notmatch $pattern) {
    throw "В файле не найден публичный ключ OpenSSH: $Path"
  }
}

function Test-PrivateKeyFile {
  param([string]$Path)
  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
    throw "Файл приватного ключа не найден: $Path"
  }
  $item = Get-Item -LiteralPath $Path
  if ($item.Length -gt 1MB) { throw 'Файл приватного ключа слишком большой.' }
  $utf8 = New-Object System.Text.UTF8Encoding $false
  $text = [System.IO.File]::ReadAllText($Path, $utf8)
  if ($text.StartsWith('PuTTY-User-Key-File')) {
    throw 'Ключ в формате PuTTY. Сохраните его как OpenSSH (puttygen) и укажите этот файл в -KeyFile.'
  }
  if ($text -notmatch 'PRIVATE KEY|openssh-key-v1') {
    throw 'KeyFile должен быть приватным ключом OpenSSH.'
  }
}

function Resolve-InstallerSetting {
  $defaults = Read-ExampleDefault
  $modeValue = $Mode
  if (-not $script:Bound.ContainsKey('Mode')) {
    if (-not (Test-ConsoleInteractive)) {
      throw 'Неинтерактивный запуск: укажите -Mode Lxc, -Mode Vm или -Mode Upgrade.'
    }
    $modeValue = Read-DeployMode
  }
  $modeValue = Resolve-ModeName $modeValue

  if ($modeValue -eq 'Upgrade') {
    if ($script:Bound.ContainsKey('FilterProfile')) {
      throw 'Параметр -FilterProfile доступен только для Vm и Lxc. Upgrade сохраняет update-lists.conf на госте.'
    }
    if (($DryRun -or $WhatIfPreference) -and $RemoteDryRun) {
      throw 'Укажите либо -DryRun (локальный план без SSH), либо -RemoteDryRun (проверка на VM/LXC по SSH).'
    }
    $rawTargets = @()
    if ($script:Bound.ContainsKey('TargetHost') -and $null -ne $TargetHost) {
      foreach ($item in @($TargetHost)) {
        if (-not [string]::IsNullOrWhiteSpace($item)) {
          foreach ($part in ($item -split ',')) {
            $trimmed = $part.Trim()
            if (-not [string]::IsNullOrWhiteSpace($trimmed)) { $rawTargets += $trimmed }
          }
        }
      }
    }
    $hasTarget = $rawTargets.Count -gt 0
    $hasPve = $script:Bound.ContainsKey('PveHost') -and -not [string]::IsNullOrWhiteSpace($PveHost)
    if ($hasTarget -and $hasPve -and (($rawTargets -join ',') -ne $PveHost.Trim())) {
      throw 'В режиме Upgrade указаны разные значения -TargetHost и -PveHost. Укажите один адрес.'
    }
    $targetList = New-Object System.Collections.Generic.List[string]
    $seenTargets = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    if ($hasTarget) {
      foreach ($t in $rawTargets) {
        if ($seenTargets.Add($t)) { [void]$targetList.Add($t) }
      }
    }
    elseif ($hasPve) {
      foreach ($part in ($PveHost.Trim() -split ',')) {
        $trimmed = $part.Trim()
        if (-not [string]::IsNullOrWhiteSpace($trimmed) -and $seenTargets.Add($trimmed)) {
          [void]$targetList.Add($trimmed)
        }
      }
    }
    else {
      $single = Resolve-Setting -Name '-TargetHost' -Label 'Адрес VM/LXC mosdns' -Current '' -Required -WasBound:$false
      [void]$targetList.Add($single)
    }
    if ($targetList.Count -eq 0) { throw 'Не указан ни один адрес VM/LXC в -TargetHost.' }
    $hostValue = $targetList[0]
    $portValue = [string]$Port
    if (-not $script:Bound.ContainsKey('Port') -and (Test-ConsoleInteractive)) {
      $portValue = Read-OrDefault -Label 'SSH-порт' -Current $portValue
    }
    $userValue = 'alpine'
    if ($script:Bound.ContainsKey('User')) {
      $userValue = $User
    }
    elseif (Test-ConsoleInteractive) {
      $userValue = Read-OrDefault -Label 'Логин SSH на VM/LXC (alpine для VM, root для LXC)' -Current $userValue
    }
    foreach ($targetItem in $targetList) {
      if ($targetItem -notmatch '^[A-Za-z0-9_.:-]{1,253}$') { throw "Недопустимый адрес VM/LXC: $targetItem" }
      Assert-SafeToken -Name 'адрес' -Value $targetItem
    }
    if ($portValue -notmatch '^[0-9]+$' -or [int]$portValue -lt 1 -or [int]$portValue -gt 65535) {
      throw 'SSH-порт должен быть 1..65535.'
    }
    if ($userValue -notmatch '^[A-Za-z_][A-Za-z0-9_-]{0,31}$') { throw "Недопустимый логин SSH: $userValue" }
    Assert-SafeToken -Name 'логин' -Value $userValue
    if (-not [string]::IsNullOrWhiteSpace($KeyFile)) {
      Test-PrivateKeyFile $KeyFile
    }

    $kitSha = ''
    if (-not [string]::IsNullOrWhiteSpace($KitSha256)) {
      if ([string]::IsNullOrWhiteSpace($KitArchive)) {
        throw '-KitSha256 применим только вместе с -KitArchive.'
      }
      if ($KitSha256 -notmatch '^[0-9a-fA-F]{64}$') {
        throw '-KitSha256 должен содержать 64 шестнадцатеричных символа.'
      }
      $kitSha = $KitSha256.ToLowerInvariant()
    }
    $kitArchivePath = ''
    $kitArchiveHash = ''
    if (-not [string]::IsNullOrWhiteSpace($KitArchive)) {
      if (-not (Test-Path -LiteralPath $KitArchive -PathType Leaf)) {
        throw "Архив комплекта не найден: $KitArchive"
      }
      $archiveItem = Get-Item -LiteralPath $KitArchive
      if ($archiveItem.Length -le 0) {
        throw "Архив комплекта пуст: $KitArchive"
      }
      if ($archiveItem.Length -gt 64MB) {
        throw "Архив комплекта слишком большой (> 64 МБ): $KitArchive"
      }
      $actualHash = (Get-FileHash -LiteralPath $archiveItem.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
      if (-not [string]::IsNullOrWhiteSpace($kitSha) -and $actualHash -ne $kitSha) {
        throw "SHA-256 архива не совпадает: ожидалось $kitSha, получено $actualHash."
      }
      $kitArchivePath = $archiveItem.FullName
      $kitArchiveHash = $actualHash
    }

    $script:Cfg = @{
      Mode         = 'Upgrade'
      PveHost      = $hostValue
      TargetHosts  = @($targetList.ToArray())
      Port         = [int]$portValue
      User         = $userValue
      KeyFile      = $KeyFile
      KitArchive   = $kitArchivePath
      KitSha256    = $kitArchiveHash
      KeepConfig   = [bool]$KeepConfig
      WithZabbix   = [bool]$WithZabbix
      WithMcp      = [bool]$WithMcp
      NoRestart    = [bool]$NoRestart
      RemoteDryRun = [bool]$RemoteDryRun
    }
    return
  }

  foreach ($upgradeParam in @('TargetHost', 'KitArchive', 'KitSha256', 'KeepConfig', 'WithZabbix', 'WithMcp', 'NoRestart', 'RemoteDryRun')) {
    if ($script:Bound.ContainsKey($upgradeParam)) {
      throw "Параметр -$upgradeParam поддерживается только в режиме -Mode Upgrade."
    }
  }

  $hostValue = Resolve-Setting -Name '-PveHost' -Label 'Адрес узла Proxmox' -Current $PveHost -Required -WasBound:$script:Bound.ContainsKey('PveHost')
  $portValue = [string]$Port
  if (-not $script:Bound.ContainsKey('Port') -and (Test-ConsoleInteractive)) {
    $portValue = Read-OrDefault -Label 'SSH-порт' -Current $portValue
  }
  $userValue = $User
  if (-not $script:Bound.ContainsKey('User') -and (Test-ConsoleInteractive)) {
    $userValue = Read-OrDefault -Label 'Логин SSH' -Current $userValue
  }
  $templateDefault = [string]$defaults['VMID']
  $templateValue = $TemplateVmid
  if (-not $script:Bound.ContainsKey('TemplateVmid')) { $templateValue = $templateDefault }
  if ($modeValue -eq 'Vm') {
    $templateValue = Resolve-Setting -Name '-TemplateVmid' -Label 'VMID шаблона' -Current $templateValue -Required -WasBound:$script:Bound.ContainsKey('TemplateVmid')
  }
  $vmidValue = Resolve-Setting -Name '-Vmid' -Label $(if ($modeValue -eq 'Lxc') { 'CTID контейнера' } else { 'VMID новой VM' }) -Current $Vmid -Required -WasBound:$script:Bound.ContainsKey('Vmid')
  $storageValue = Resolve-Setting -Name '-Storage' -Label 'Хранилище диска' -Current $(if ($script:Bound.ContainsKey('Storage')) { $Storage } else { [string]$defaults['STORAGE'] }) -Required -WasBound:$script:Bound.ContainsKey('Storage')
  $snippetValue = Resolve-Setting -Name '-SnippetStorage' -Label 'Хранилище snippets' -Current $(if ($script:Bound.ContainsKey('SnippetStorage')) { $SnippetStorage } else { [string]$defaults['SNIPPET_STORAGE'] }) -Required -WasBound:$script:Bound.ContainsKey('SnippetStorage')
  $bridgeValue = Resolve-Setting -Name '-Bridge' -Label 'Мост' -Current $(if ($script:Bound.ContainsKey('Bridge')) { $Bridge } else { [string]$defaults['BRIDGE'] }) -Required -WasBound:$script:Bound.ContainsKey('Bridge')
  $vlanValue = Resolve-Setting -Name '-Vlan' -Label 'VLAN (пусто = без VLAN)' -Current $(if ($script:Bound.ContainsKey('Vlan')) { $Vlan } else { [string]$defaults['VLAN_TAG'] }) -WasBound:$script:Bound.ContainsKey('Vlan')
  $ipValue = Resolve-Setting -Name '-Ip' -Label 'IP' -Current $(if ($script:Bound.ContainsKey('Ip')) { $Ip } else { [string]$defaults['VM_IP'] }) -Required -WasBound:$script:Bound.ContainsKey('Ip')
  $cidrValue = Resolve-Setting -Name '-Cidr' -Label 'Маска CIDR' -Current $(if ($script:Bound.ContainsKey('Cidr')) { $Cidr } else { [string]$defaults['VM_CIDR'] }) -Required -WasBound:$script:Bound.ContainsKey('Cidr')
  $gwValue = Resolve-Setting -Name '-Gateway' -Label 'Шлюз' -Current $(if ($script:Bound.ContainsKey('Gateway')) { $Gateway } else { [string]$defaults['GATEWAY'] }) -Required -WasBound:$script:Bound.ContainsKey('Gateway')
  $dnsValue = Resolve-Setting -Name '-LocalDns' -Label 'Локальные DNS через пробел' -Current $(if ($script:Bound.ContainsKey('LocalDns')) { $LocalDns } else { [string]$defaults['LOCAL_DNS'] }) -Required -WasBound:$script:Bound.ContainsKey('LocalDns')
  $profileValue = Resolve-Setting -Name '-FilterProfile' -Label 'Фильтрация (default — штатная, security-only — фиды угроз без антирекламы)' -Current $(if ($script:Bound.ContainsKey('FilterProfile')) { $FilterProfile } else { [string]$defaults['FILTER_PROFILE'] }) -Required -WasBound:$script:Bound.ContainsKey('FilterProfile')
  if ($profileValue -cnotin @('default', 'security-only')) {
    throw 'Для -FilterProfile или FILTER_PROFILE укажите default или security-only.'
  }
  $hostnameValue = Resolve-Setting -Name '-Hostname' -Label 'Имя узла VM' -Current $(if ($script:Bound.ContainsKey('Hostname')) { $Hostname } else { [string]$defaults['VM_HOSTNAME'] }) -Required -WasBound:$script:Bound.ContainsKey('Hostname')
  $ptrNetsValue = Resolve-Setting -Name '-PtrNets' -Label 'PTR-сети через пробел' -Current $(if ($script:Bound.ContainsKey('PtrNets')) { $PtrNets } else { [string]$defaults['PTR_NETS'] }) -Required -WasBound:$script:Bound.ContainsKey('PtrNets')
  $pubValue = Resolve-Setting -Name '-VmPublicKey' -Label 'Путь к публичному SSH-ключу для VM' -Current $VmPublicKey -Required -WasBound:$script:Bound.ContainsKey('VmPublicKey')
  $parentValue = $ParentNic
  if ($modeValue -eq 'Lxc') {
    $parentValue = Resolve-Setting -Name '-ParentNic' -Label 'Физический интерфейс для macvlan (пусто = определить)' -Current $ParentNic -WasBound:$script:Bound.ContainsKey('ParentNic')
  }
  $vztmplValue = $VztmplStorage
  if ([string]::IsNullOrWhiteSpace($vztmplValue)) { $vztmplValue = $snippetValue }

  if ($hostValue -notmatch '^[A-Za-z0-9_.:-]{1,253}$') { throw "Недопустимый адрес узла: $hostValue" }
  if ($portValue -notmatch '^[0-9]+$' -or [int]$portValue -lt 1 -or [int]$portValue -gt 65535) {
    throw "SSH-порт должен быть 1..65535."
  }
  if ($userValue -notmatch '^[A-Za-z_][A-Za-z0-9_-]{0,31}$') { throw "Недопустимый логин SSH: $userValue" }
  if (-not (Test-PveId $vmidValue)) { throw "Идентификатор должен быть числом 100..999999999." }
  if ($modeValue -eq 'Vm') {
    if (-not (Test-PveId $templateValue)) { throw "VMID шаблона должен быть числом 100..999999999." }
    if ($templateValue -eq $vmidValue) { throw 'VMID новой VM должен отличаться от VMID шаблона.' }
  }
  if ($storageValue -notmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$') { throw "Недопустимое хранилище: $storageValue" }
  if ($snippetValue -notmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$') { throw "Недопустимое хранилище snippets: $snippetValue" }
  if ($vztmplValue -notmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$') { throw "Недопустимое хранилище шаблонов: $vztmplValue" }
  if ($bridgeValue -notmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,14}$') { throw "Недопустимое имя моста: $bridgeValue" }
  if (-not [string]::IsNullOrWhiteSpace($vlanValue)) {
    if ($vlanValue -notmatch '^[0-9]+$' -or [int]$vlanValue -lt 1 -or [int]$vlanValue -gt 4094) {
      throw 'VLAN должен быть пустым или числом 1..4094.'
    }
  }
  if (-not [string]::IsNullOrWhiteSpace($parentValue) -and $parentValue -notmatch '^[A-Za-z0-9][A-Za-z0-9_.:-]{0,14}$') {
    throw "Недопустимое имя интерфейса: $parentValue"
  }
  if (-not (Test-IPv4Address $ipValue)) { throw "IP не похож на IPv4: $ipValue" }
  if ($cidrValue -notmatch '^[0-9]+$' -or [int]$cidrValue -lt 8 -or [int]$cidrValue -gt 30) {
    throw 'CIDR должен быть числом 8..30.'
  }
  if (-not (Test-IPv4Address $gwValue)) { throw "Шлюз не похож на IPv4: $gwValue" }
  $dnsCount = 0
  foreach ($token in ($dnsValue -split '\s+')) {
    if ([string]::IsNullOrWhiteSpace($token)) { continue }
    $dnsCount++
    $check = $token
    if ($check.StartsWith('tcp://')) { $check = $check.Substring(6) }
    if (-not (Test-IPv4Address $check)) { throw "Локальный DNS не похож на IPv4: $token" }
  }
  if ($dnsCount -lt 1) { throw 'Список локальных DNS пуст.' }
  if ($hostnameValue -notmatch '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$') { throw "Недопустимое имя узла: $hostnameValue" }
  $ptrCount = 0
  foreach ($token in ($ptrNetsValue -split '\s+')) {
    if ([string]::IsNullOrWhiteSpace($token)) { continue }
    $ptrCount++
    if (-not (Test-IPv4Cidr $token)) { throw "PTR-сеть не похожа на CIDR IPv4: $token" }
  }
  if ($ptrCount -lt 1) { throw 'Список PTR-сетей пуст.' }
  Test-PublicKeyFile $pubValue
  if (-not [string]::IsNullOrWhiteSpace($KeyFile)) {
    Test-PrivateKeyFile $KeyFile
    if ((Resolve-Path -LiteralPath $KeyFile).Path -eq (Resolve-Path -LiteralPath $pubValue).Path) {
      throw 'KeyFile и публичный ключ VM не могут быть одним файлом.'
    }
  }
  foreach ($pair in @(
      @('адрес', $hostValue), @('логин', $userValue), @('идентификатор', $vmidValue),
      @('хранилище', $storageValue), @('IP', $ipValue), @('шлюз', $gwValue),
      @('DNS', $dnsValue), @('интерфейс', $parentValue), @('имя узла', $hostnameValue),
      @('PTR-сети', $ptrNetsValue)
    )) {
    Assert-SafeToken -Name $pair[0] -Value $pair[1]
  }

  $disk = [string]$defaults['DISK_SIZE']
  $diskGb = ''
  if ($disk -match '^([1-9][0-9]*)G$') { $diskGb = $Matches[1] }
  if ([string]::IsNullOrWhiteSpace($diskGb)) {
    throw "DISK_SIZE в params.env.example должен быть в гигабайтах, например 2G."
  }
  $installZabbix = 'no'
  if ($defaults.ContainsKey('INSTALL_ZABBIX_AGENT') -and -not [string]::IsNullOrWhiteSpace([string]$defaults['INSTALL_ZABBIX_AGENT'])) {
    $installZabbix = [string]$defaults['INSTALL_ZABBIX_AGENT']
  }
  if ($script:Bound.ContainsKey('InstallZabbixAgent') -and -not [string]::IsNullOrWhiteSpace($InstallZabbixAgent)) {
    $installZabbix = $InstallZabbixAgent
  }
  if ($installZabbix -notin @('yes', 'no')) {
    throw 'INSTALL_ZABBIX_AGENT должен быть yes или no.'
  }
  $zabbixServer = if ($script:Bound.ContainsKey('ZabbixServer')) { $ZabbixServer } else { [string]$defaults['ZABBIX_SERVER'] }
  $zabbixServerActive = if ($script:Bound.ContainsKey('ZabbixServerActive')) { $ZabbixServerActive } else { [string]$defaults['ZABBIX_SERVER_ACTIVE'] }
  $zabbixHostname = if ($script:Bound.ContainsKey('ZabbixHostname')) { $ZabbixHostname } else { [string]$defaults['ZABBIX_HOSTNAME'] }
  foreach ($zPair in @(@('ZABBIX_SERVER', $zabbixServer), @('ZABBIX_SERVER_ACTIVE', $zabbixServerActive))) {
    $zName = $zPair[0]; $zVal = $zPair[1]
    if (-not [string]::IsNullOrWhiteSpace($zVal)) {
      Assert-SafeToken -Name $zName -Value $zVal
      if ($zVal -match 'CHANGE_ME|#') { throw "$zName не должен содержать CHANGE_ME или #." }
      foreach ($tok in ($zVal -split ',')) {
        if ([string]::IsNullOrWhiteSpace($tok) -or $tok -match '/(0+|0\.0\.0\.0)$' -or $tok -notmatch '^[A-Za-z0-9.:_/-]{1,253}$') {
          throw "$zName содержит недопустимый адрес: $tok"
        }
      }
    }
  }
  $activeEndpoint = if ([string]::IsNullOrWhiteSpace($zabbixServerActive)) { $zabbixServer } else { $zabbixServerActive }
  if ($installZabbix -eq 'yes' -and $activeEndpoint -match '/') {
    throw 'ZABBIX_SERVER_ACTIVE: укажите адрес сервера активных проверок без CIDR (-ZabbixServerActive).'
  }
  if (-not [string]::IsNullOrWhiteSpace($zabbixHostname)) {
    Assert-SafeToken -Name 'ZABBIX_HOSTNAME' -Value $zabbixHostname
    if ($zabbixHostname -match 'CHANGE_ME|#' -or $zabbixHostname -notmatch '^[A-Za-z0-9][A-Za-z0-9._ -]{0,127}$') {
      throw "ZABBIX_HOSTNAME недопустим: $zabbixHostname"
    }
  }
  $installMcp = if ($script:Bound.ContainsKey('InstallMcp') -and -not [string]::IsNullOrWhiteSpace($InstallMcp)) { $InstallMcp } else { [string]$defaults['INSTALL_MCP'] }
  if ([string]::IsNullOrWhiteSpace($installMcp)) { $installMcp = 'no' }
  if ($installMcp -notin @('yes', 'no')) { throw 'INSTALL_MCP должен быть yes или no.' }
  $mcpVersion = if ($script:Bound.ContainsKey('McpVersion') -and -not [string]::IsNullOrWhiteSpace($McpVersion)) { $McpVersion.Trim() } else { [string]$defaults['MCP_VERSION'] }
  if ($mcpVersion -ne 'latest' -and $mcpVersion -notmatch '^v[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9._-]+)?$') {
    throw "MCP_VERSION должен быть latest или vX.Y.Z: $mcpVersion"
  }
  $mcpListen = if ($script:Bound.ContainsKey('McpListen') -and -not [string]::IsNullOrWhiteSpace($McpListen)) { $McpListen.Trim() } else { [string]$defaults['MCP_LISTEN'] }
  Assert-SafeToken -Name 'MCP_LISTEN' -Value $mcpListen
  if ($installMcp -eq 'yes' -and $mcpListen -cnotmatch '^(?:/|unix://.)') {
    if ($mcpListen -notmatch '^(?:[A-Za-z0-9._-]*|\[[0-9A-Fa-f:.]+\]):([1-9][0-9]{0,4})$' -or [int]$Matches[1] -gt 65535) {
      throw 'MCP_LISTEN требует host:port с портом 1–65535 или путь Unix-сокета'
    }
  }
  if ([string]::IsNullOrWhiteSpace($mcpListen) -or $mcpListen -notmatch '^[A-Za-z0-9._:/\[\]-]+$') { throw "MCP_LISTEN недопустим: $mcpListen" }
  $mcpAcl = if ($script:Bound.ContainsKey('McpAcl') -and -not [string]::IsNullOrWhiteSpace($McpAcl)) { $McpAcl.Trim() } else { [string]$defaults['MCP_ACL'] }
  Assert-SafeToken -Name 'MCP_ACL' -Value $mcpAcl
  if ([string]::IsNullOrWhiteSpace($mcpAcl)) { throw 'MCP_ACL не должен быть пустым.' }
  foreach ($aclItem in ($mcpAcl -split ',')) {
    $trimmedAcl = $aclItem.Trim()
    if ([string]::IsNullOrWhiteSpace($trimmedAcl)) { throw 'MCP_ACL содержит пустой элемент.' }
    if ($trimmedAcl -match '/(0+|0\.0\.0\.0)$') { throw "MCP_ACL: $trimmedAcl открывает доступ всем узлам." }
    if ($trimmedAcl -notmatch '^[A-Za-z0-9.:_/-]{1,253}$') { throw "MCP_ACL: недопустимый элемент $trimmedAcl." }
  }
  $pveFirewall = if ($script:Bound.ContainsKey('PveFirewall') -and -not [string]::IsNullOrWhiteSpace($PveFirewall)) { $PveFirewall } else { [string]$defaults['PVE_FIREWALL'] }
  if ([string]::IsNullOrWhiteSpace($pveFirewall)) { $pveFirewall = 'no' }
  if ($pveFirewall -notin @('yes', 'no')) { throw 'PVE_FIREWALL должен быть yes или no.' }
  $pveFirewallDnsCidrs = if ($script:Bound.ContainsKey('PveFirewallDnsCidrs')) { $PveFirewallDnsCidrs.Trim() } else { [string]$defaults['PVE_FIREWALL_DNS_CIDRS'] }
  $pveFirewallAdminCidrs = if ($script:Bound.ContainsKey('PveFirewallAdminCidrs')) { $PveFirewallAdminCidrs.Trim() } else { [string]$defaults['PVE_FIREWALL_ADMIN_CIDRS'] }
  $pveFirewallZabbixCidrs = [string]$defaults['PVE_FIREWALL_ZABBIX_CIDRS']
  $pveFirewallMcpCidrs = [string]$defaults['PVE_FIREWALL_MCP_CIDRS']
  foreach ($fwPair in @(
      @('PVE_FIREWALL_DNS_CIDRS', $pveFirewallDnsCidrs),
      @('PVE_FIREWALL_ADMIN_CIDRS', $pveFirewallAdminCidrs),
      @('PVE_FIREWALL_ZABBIX_CIDRS', $pveFirewallZabbixCidrs),
      @('PVE_FIREWALL_MCP_CIDRS', $pveFirewallMcpCidrs)
    )) {
    $fwName = $fwPair[0]; $fwVal = $fwPair[1]
    if ([string]::IsNullOrWhiteSpace($fwVal)) { continue }
    Assert-SafeToken -Name $fwName -Value $fwVal
    if ($fwVal -match '#') { throw "$fwName не должен содержать #." }
    foreach ($item in (($fwVal -replace ',', ' ') -split '\s+')) {
      if ([string]::IsNullOrWhiteSpace($item)) { continue }
      if ($item -in @('0.0.0.0/0', '::/0') -or $item.EndsWith('/0')) { throw "${fwName}: $item открывает доступ всем узлам." }
      if (-not ((Test-IPv4Cidr $item) -or (Test-IPv4Address $item))) {
        throw "$fwName содержит недопустимый IPv4/CIDR: $item"
      }
    }
  }
  if ($pveFirewall -eq 'yes' -and [string]::IsNullOrWhiteSpace($pveFirewallDnsCidrs) -and [string]::IsNullOrWhiteSpace($ptrNetsValue)) {
    throw 'Для -PveFirewall yes укажите -PveFirewallDnsCidrs или -PtrNets.'
  }
  if ($modeValue -eq 'Lxc' -and $pveFirewall -eq 'yes' -and -not [string]::IsNullOrWhiteSpace($parentValue)) {
    throw 'PVE_FIREWALL=yes несовместим с -ParentNic (macvlan не фильтруется PVE Firewall); используйте veth без -ParentNic.'
  }
  $script:Cfg = @{
    Mode          = $modeValue
    PveHost       = $hostValue
    Port          = [int]$portValue
    User          = $userValue
    KeyFile       = $KeyFile
    Vmid          = $vmidValue
    TemplateVmid  = $templateValue
    Storage       = $storageValue
    Snippet       = $snippetValue
    Vztmpl        = $vztmplValue
    Bridge        = $bridgeValue
    Vlan          = $vlanValue
    Ip            = $ipValue
    Cidr          = $cidrValue
    Gateway       = $gwValue
    LocalDns      = $dnsValue
    FilterProfile = $profileValue
    RouterDns     = [string]$defaults['ROUTER_DNS']
    PublicKey     = $pubValue
    ParentNic     = $parentValue
    Hostname      = $hostnameValue
    Nameserver    = [string]$defaults['VM_NAMESERVER']
    SearchDomain  = [string]$defaults['SEARCH_DOMAIN']
    Version       = [string]$defaults['MOSDNS_VERSION']
    Cores         = [string]$defaults['CORES']
    Memory        = [string]$defaults['MEMORY']
    DiskSize      = $disk
    DiskGb        = $diskGb
    TemplateName  = [string]$defaults['TEMPLATE_NAME']
    CpuType       = [string]$defaults['CPU_TYPE']
    PtrNets       = $ptrNetsValue
    BlockAaaa     = [string]$defaults['BLOCK_AAAA']
    EnableLan     = [string]$defaults['ENABLE_LAN_ZONE']
    HostsFile     = [string]$defaults['HOSTS_FILE']
    AlpineBranch  = [string]$defaults['ALPINE_BRANCH']
    AlpineArch    = [string]$defaults['ALPINE_ARCH']
    Workdir       = [string]$defaults['WORKDIR']
    InstallZabbix      = $installZabbix
    ZabbixServer       = $zabbixServer
    ZabbixServerActive = $zabbixServerActive
    ZabbixHostname     = $zabbixHostname
    InstallMcp         = $installMcp
    McpVersion         = $mcpVersion
    McpListen          = $mcpListen
    McpAcl             = $mcpAcl
    PveFirewall           = $pveFirewall
    PveFirewallDnsCidrs   = $pveFirewallDnsCidrs
    PveFirewallAdminCidrs = $pveFirewallAdminCidrs
    PveFirewallZabbixCidrs = $pveFirewallZabbixCidrs
    PveFirewallMcpCidrs   = $pveFirewallMcpCidrs
    CleanRemoteStaging    = [bool]$CleanRemoteStaging
  }
  if ($script:Cfg['Hostname'] -notmatch '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$') {
    throw 'VM_HOSTNAME в params.env.example недопустим.'
  }
  if (-not (Test-IPv4Address $script:Cfg['Nameserver'])) {
    throw 'VM_NAMESERVER в params.env.example недопустим.'
  }
}

function Format-EnvLine {
  param([string]$Name, [string]$Value)
  if ($Name -notmatch '^[A-Z_][A-Z0-9_]*$') { throw "Недопустимое имя параметра $Name." }
  if ($Value -match "[\r\n\0]") { throw "Значение $Name содержит перевод строки." }
  if ($Value -match '^[A-Za-z0-9_./:+-]*$') { return "$Name=$Value" }
  if ($Value.IndexOf("'") -ge 0) { throw "Значение $Name содержит одинарную кавычку." }
  return "$Name='$Value'"
}

function Show-ResultTable {
  if ($script:Checks.Count -eq 0) { return }
  $rows = New-Object object[] $script:Checks.Count
  for ($i = 0; $i -lt $script:Checks.Count; $i++) {
    $rows[$i] = $script:Checks[$i]
  }
  $text = $rows | Format-Table -AutoSize | Out-String -Width 220
  Write-InstallerLine $text.TrimEnd()
}

function Show-Plan {
  $cfg = $script:Cfg
  $auth = 'пароль будет запрошен в этой сессии и не попадёт в план'
  if (-not [string]::IsNullOrWhiteSpace($cfg['KeyFile'])) { $auth = "ключ $($cfg['KeyFile'])" }
  if ($cfg['Mode'] -eq 'Upgrade') {
    $sourceDesc = "локальный комплект $($script:RepoRoot) -> .tar.gz + SHA-256"
    if (-not [string]::IsNullOrWhiteSpace($cfg['KitArchive'])) {
      $sourceDesc = "архив $($cfg['KitArchive']) (SHA-256: $($cfg['KitSha256'].Substring(0, 16))...)"
    }
    $flags = New-Object System.Collections.Generic.List[string]
    if ($cfg['KeepConfig']) { [void]$flags.Add('--keep-config') }
    if ($cfg['WithZabbix']) { [void]$flags.Add('--with-zabbix') }
    if ($cfg['WithMcp']) { [void]$flags.Add('--with-mcp') }
    if ($cfg['NoRestart']) { [void]$flags.Add('--no-restart') }
    $flagsText = 'стандартные'
    if ($flags.Count -gt 0) { $flagsText = ($flags -join ' ') }
    $targetsSummary = ($cfg['TargetHosts'] -join ', ')
    Write-InstallerLine 'Режим проверки: по SSH ничего не отправляется и на VM/LXC ничего не меняется.'
    Write-InstallerLine "Режим Upgrade, цели: $targetsSummary (порт $($cfg['Port'])), логин $($cfg['User']), вход: $auth."
    Write-InstallerLine "Источник: $sourceDesc. Флаги mosdns-upgrade: $flagsText."
    Add-Check -Name 'Режим' -Value 'Upgrade' -Status 'ПЛАН'
    Add-Check -Name 'Цель' -Value "$($cfg['User'])@[$targetsSummary]:$($cfg['Port'])" -Status 'ПЛАН'
    Add-Check -Name 'Источник' -Value $sourceDesc -Status 'ПЛАН'
    Add-Check -Name 'Обновление' -Value "mosdns-upgrade ($flagsText)" -Status 'ПЛАН'
    Add-Check -Name 'DNS UDP/TCP' -Value 'проверка после обновления' -Status 'ПЛАН'
    Add-Check -Name 'API mosdns' -Value '127.0.0.1:9099, только внутри' -Status 'ПЛАН'
    return
  }
  $idLabel = 'VMID'
  $commands = "build-template.sh, deploy-clone.sh --vmid $($cfg['Vmid']) --start --defer-onboot, qm set $($cfg['Vmid']) --onboot 1 после проверок"
  $net = "virtio, мост $($cfg['Bridge'])"
  if ($cfg['Mode'] -eq 'Lxc') {
    $idLabel = 'CTID'
    $commands = "pveam, pct create, render-user-data.sh, mosdns-firstboot, pct set $($cfg['Vmid']) --onboot 1 после проверок"
    $net = "macvlan, иначе veth в $($cfg['Bridge'])"
  }
  Write-InstallerLine 'Режим проверки: на узел ничего не копируется и ничего не создаётся.'
  Write-InstallerLine "На узле ожидается pve-manager $($script:ExpectedPveVersion). Другая версия не останавливает установку."
  Write-InstallerLine "Режим $($cfg['Mode']), узел $($cfg['PveHost']):$($cfg['Port']), логин $($cfg['User']), вход: $auth."
  Write-InstallerLine "Идентификатор $($cfg['Vmid']), адрес $($cfg['Ip'])/$($cfg['Cidr']), шлюз $($cfg['Gateway'])."
  Write-InstallerLine "Сеть: $net. Команды комплекта: $commands."
  Write-InstallerLine "FILTER_PROFILE=$($cfg['FilterProfile'])"
  Add-Check -Name 'Режим' -Value $cfg['Mode'] -Status 'ПЛАН'
  Add-Check -Name $idLabel -Value $cfg['Vmid'] -Status 'ПЛАН'
  Add-Check -Name 'IP' -Value $cfg['Ip'] -Status 'ПЛАН'
  Add-Check -Name 'DNS UDP/TCP, порт 53' -Value 'проверка после запуска' -Status 'ПЛАН'
  Add-Check -Name 'API mosdns' -Value '127.0.0.1:9099, только внутри' -Status 'ПЛАН'
}

function Test-PoshSshAvailable {
  $found = Get-Module -ListAvailable -Name Posh-SSH |
    Where-Object { $_.Version -ge [version]'3.0.0' } |
    Select-Object -First 1
  return $null -ne $found
}

function Initialize-Transport {
  $cfg = $script:Cfg
  if (-not [string]::IsNullOrWhiteSpace($cfg['KeyFile']) -and (Test-PoshSshAvailable)) {
    Import-Module Posh-SSH -ErrorAction Stop
    $script:Transport = 'posh'
    $phrase = New-Object Security.SecureString
    if (Test-ConsoleInteractive) {
      Write-InstallerLine 'Если ключ зашифрован, введите парольную фразу. Пустой ввод оставляет ключ без фразы.'
      $entered = Read-Host -AsSecureString -Prompt 'Парольная фраза ключа'
      if ($null -ne $entered -and $entered.Length -gt 0) {
        $phrase.Dispose()
        $phrase = $entered
      }
      elseif ($null -ne $entered) { $entered.Dispose() }
    }
    Protect-Secret $phrase | Out-Null
    $script:Credential = New-Object System.Management.Automation.PSCredential($cfg['User'], $phrase)
    return
  }
  if (-not [string]::IsNullOrWhiteSpace($cfg['KeyFile'])) {
    $script:Transport = 'openssh'
    Write-InstallerLine 'Posh-SSH (>= 3.0) не установлен. Для ключа используется ssh/scp. Зашифрованный ключ в этом режиме не поддерживается: добавьте его в ssh-agent или установите модуль.' 'Warn'
    return
  }
  if (Test-PoshSshAvailable) {
    Import-Module Posh-SSH -ErrorAction Stop
    $script:Transport = 'posh'
    Write-InstallerLine 'Пароль не записывается в журнал, транскрипт, историю команд и аргументы.'
    $pwdPrompt = 'Пароль узла Proxmox'
    if ($cfg['Mode'] -eq 'Upgrade') { $pwdPrompt = 'Пароль SSH для VM/LXC' }
    $password = Protect-Secret (Read-Host -AsSecureString -Prompt $pwdPrompt)
    if ($null -eq $password -or $password.Length -eq 0) { throw 'Пароль пустой.' }
    $script:Credential = New-Object System.Management.Automation.PSCredential($cfg['User'], $password)
    return
  }
  $ssh = Get-Command ssh -ErrorAction SilentlyContinue
  $scp = Get-Command scp -ErrorAction SilentlyContinue
  if ($null -eq $ssh -or $null -eq $scp) {
    throw "Нет модуля Posh-SSH и нет ssh/scp. Установите модуль: Install-Module Posh-SSH -Scope CurrentUser"
  }
  if (-not (Test-ConsoleInteractive)) {
    throw "Неинтерактивный запуск без ключа требует Posh-SSH: Install-Module Posh-SSH -Scope CurrentUser. Либо укажите -KeyFile."
  }
  Write-InstallerLine 'Модуль Posh-SSH не установлен, поэтому пароль нельзя передать безопасно из скрипта.' 'Warn'
  Write-InstallerLine 'Установите его командой: Install-Module Posh-SSH -Scope CurrentUser' 'Warn'
  Write-InstallerLine 'Без модуля клиент ssh спросит пароль сам, отдельно на каждую команду. В аргументы скрипта пароль не попадает.' 'Warn'
  if (-not (Read-YesNo -Prompt 'Продолжить и вводить пароль в запросах ssh' -DefaultYes $false)) {
    throw 'Остановлено. Установите Posh-SSH или укажите -KeyFile.'
  }
  $script:Transport = 'openssh'
  $script:OpenSshAsksPassword = $true
}

function ConvertTo-CommandLine {
  param([string[]]$ArgumentList)
  $parts = New-Object System.Collections.Generic.List[string]
  foreach ($arg in $ArgumentList) {
    if ($arg.Length -gt 0 -and $arg -notmatch '[\s"]') {
      [void]$parts.Add($arg)
      continue
    }
    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append('"')
    $slashes = 0
    foreach ($ch in $arg.ToCharArray()) {
      if ($ch -eq '\') { $slashes++; continue }
      if ($ch -eq '"') {
        [void]$builder.Append('\', ($slashes * 2 + 1))
        [void]$builder.Append('"')
        $slashes = 0
        continue
      }
      if ($slashes -gt 0) { [void]$builder.Append('\', $slashes); $slashes = 0 }
      [void]$builder.Append($ch)
    }
    if ($slashes -gt 0) { [void]$builder.Append('\', ($slashes * 2)) }
    [void]$builder.Append('"')
    [void]$parts.Add($builder.ToString())
  }
  return ($parts -join ' ')
}

function Get-SshPrefix {
  $cfg = $script:Cfg
  $prefix = @(
    '-o', 'StrictHostKeyChecking=accept-new',
    '-o', 'ConnectTimeout=20',
    '-o', 'ServerAliveInterval=15',
    '-o', 'ServerAliveCountMax=120'
  )
  if (-not [string]::IsNullOrWhiteSpace($cfg['KeyFile'])) {
    $prefix += @('-i', $cfg['KeyFile'], '-o', 'IdentitiesOnly=yes', '-o', 'BatchMode=yes')
  }
  elseif (-not $script:OpenSshAsksPassword) {
    $prefix += @('-o', 'BatchMode=yes')
  }
  return $prefix
}

function Get-OpenSshToolPath {
  param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('ssh', 'scp')]
    [string]$Name
  )
  # Штатный OpenSSH Windows парсит командную строку предсказуемо. MSYS-сборка из Git
  # (попадает в PATH раньше System32) ломает сложные кавычки в удалённой команде
  # («unterminated quoted string»), поэтому System32 предпочтителен.
  if (-not [string]::IsNullOrWhiteSpace($env:SystemRoot)) {
    $winTool = Join-Path $env:SystemRoot "System32\OpenSSH\$Name.exe"
    if (Test-Path -LiteralPath $winTool -PathType Leaf) { return $winTool }
  }
  return (Get-Command $Name -ErrorAction Stop).Source
}

function Invoke-OpenSshProcess {
  param(
    [Parameter(Mandatory = $true)][string]$FileName,
    [Parameter(Mandatory = $true)][string[]]$ArgumentList,
    [Parameter(Mandatory = $true)][int]$TimeoutSec,
    [switch]$Live
  )
  $utf8 = New-Object System.Text.UTF8Encoding $false
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $FileName
  $psi.Arguments = ConvertTo-CommandLine $ArgumentList
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.StandardOutputEncoding = $utf8
  $psi.CreateNoWindow = -not $script:OpenSshAsksPassword
  $psi.RedirectStandardError = -not $script:OpenSshAsksPassword
  if ($psi.RedirectStandardError) { $psi.StandardErrorEncoding = $utf8 }
  $proc = New-Object System.Diagnostics.Process
  $proc.StartInfo = $psi
  $started = $false
  $timeoutMs = $TimeoutSec * 1000
  $timeoutMessage = "Превышено время ожидания команды на узле ($TimeoutSec с)."
  $timer = [System.Diagnostics.Stopwatch]::StartNew()
  try {
    [void]$proc.Start()
    $started = $true
    $errTask = $null
    $outTask = $null
    $stdout = ''
    $stderr = ''
    if ($Live) {
      $outLines = New-Object System.Collections.Generic.List[string]
      $errLines = New-Object System.Collections.Generic.List[string]
      $outLineTask = $proc.StandardOutput.ReadLineAsync()
      $errLineTask = $null
      if ($psi.RedirectStandardError) { $errLineTask = $proc.StandardError.ReadLineAsync() }
      while ($null -ne $outLineTask -or $null -ne $errLineTask) {
        $pending = New-Object System.Collections.Generic.List[System.Threading.Tasks.Task]
        if ($null -ne $outLineTask) { [void]$pending.Add($outLineTask) }
        if ($null -ne $errLineTask) { [void]$pending.Add($errLineTask) }
        $remaining = [int]($timeoutMs - $timer.ElapsedMilliseconds)
        if ($remaining -le 0) { throw [TimeoutException]::new($timeoutMessage) }
        if ([System.Threading.Tasks.Task]::WaitAny($pending.ToArray(), $remaining) -lt 0) {
          throw [TimeoutException]::new($timeoutMessage)
        }
        if ($null -ne $outLineTask -and $outLineTask.IsCompleted) {
          $line = $outLineTask.Result
          if ($null -eq $line) {
            $outLineTask = $null
          }
          else {
            [void]$outLines.Add($line)
            Write-InstallerLine $line
            $outLineTask = $proc.StandardOutput.ReadLineAsync()
          }
        }
        if ($null -ne $errLineTask -and $errLineTask.IsCompleted) {
          $line = $errLineTask.Result
          if ($null -eq $line) {
            $errLineTask = $null
          }
          else {
            [void]$errLines.Add($line)
            Write-InstallerLine $line
            $errLineTask = $proc.StandardError.ReadLineAsync()
          }
        }
      }
      $stdout = ($outLines -join "`n")
      $stderr = ($errLines -join "`n")
    }
    else {
      $outTask = $proc.StandardOutput.ReadToEndAsync()
      if ($psi.RedirectStandardError) { $errTask = $proc.StandardError.ReadToEndAsync() }
    }

    $remaining = $timeoutMs - $timer.ElapsedMilliseconds
    if ($remaining -le 0 -or -not $proc.WaitForExit([int]$remaining)) {
      throw [TimeoutException]::new($timeoutMessage)
    }
    $readTasks = @($outTask, $errTask).Where({ $null -ne $_ })
    if ($readTasks.Count -gt 0) {
      $remaining = $timeoutMs - $timer.ElapsedMilliseconds
      if ($remaining -le 0 -or
          -not [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]$readTasks, [int]$remaining)) {
        throw [TimeoutException]::new($timeoutMessage)
      }
    }
    if (-not $Live) {
      if ($null -ne $outTask) { $stdout = $outTask.Result }
      if ($null -ne $errTask) { $stderr = $errTask.Result }
    }
    $text = $stdout
    if (-not [string]::IsNullOrWhiteSpace($stderr)) {
      if ([string]::IsNullOrWhiteSpace($text)) { $text = $stderr } else { $text = $text + "`n" + $stderr }
    }
    return [pscustomobject]@{ ExitCode = $proc.ExitCode; Stdout = $stdout; Stderr = $stderr; Text = $text }
  }
  finally {
    if ($started -and -not $proc.HasExited) {
      try {
        $proc.Kill()
        [void]$proc.WaitForExit(1000)
      }
      catch { Write-Verbose 'Не удалось остановить локальный процесс SSH.' }
    }
    $proc.Dispose()
  }
}

function Get-PoshBound {
  $cfg = $script:Cfg
  $bound = @{
    ComputerName      = $cfg['PveHost']
    Port              = $cfg['Port']
    Credential        = $script:Credential
    AcceptKey         = $true
    ConnectionTimeout = 30
  }
  if (-not [string]::IsNullOrWhiteSpace($cfg['KeyFile'])) {
    $bound['KeyFile'] = $cfg['KeyFile']
  }
  return $bound
}

function Invoke-NodeCommand {
  param(
    [Parameter(Mandatory = $true)][string]$Body,
    [int]$TimeoutSec = 60,
    [string]$WorkingDirectory = '',
    [switch]$Live,
    [switch]$AllowFail,
    [switch]$AsUser
  )
  $prefix = @'
set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
'@
  $cdLine = ''
  if (-not [string]::IsNullOrWhiteSpace($WorkingDirectory)) {
    Assert-SafeToken -Name 'каталог' -Value $WorkingDirectory
    $cdLine = "cd -- '$WorkingDirectory' || exit 1`n"
  }
  $full = $prefix + "`n" + $cdLine + $Body + "`n"
  $full = $full -replace "`r`n", "`n" -replace "`r", "`n"
  $utf8 = New-Object System.Text.UTF8Encoding $false
  $payload = [Convert]::ToBase64String($utf8.GetBytes($full))
  $escalate = (-not [string]::IsNullOrWhiteSpace($script:Escalator)) -and (-not $AsUser)
  if ($escalate) {
    $remote = "printf '%s' '$payload' | base64 -d | $($script:Escalator) $($script:RemoteShell)"
  }
  else {
    $remote = "printf '%s' '$payload' | base64 -d | $($script:RemoteShell)"
  }
  if ($script:Transport -eq 'posh') {
    $invoke = @{
      SessionId = $script:Session.SessionId
      Command   = $remote
      TimeOut   = $TimeoutSec
    }
    if ($Live) {
      $invoke['ShowStandardOutputStream'] = $true
      $invoke['ShowErrorOutputStream'] = $true
    }
    $raw = Invoke-SSHCommand @invoke
    if ($raw -is [System.Array]) { $raw = $raw[0] }
    if ($null -eq $raw) { throw 'Команда на узле не вернула результат.' }
    $stdout = ''
    $stderr = ''
    $outProp = $raw.PSObject.Properties['Output']
    if ($null -ne $outProp -and $null -ne $outProp.Value) { $stdout = @($outProp.Value) -join "`n" }
    $errProp = $raw.PSObject.Properties['Error']
    if ($null -ne $errProp -and $null -ne $errProp.Value) { $stderr = @($errProp.Value) -join "`n" }
    $codeProp = $raw.PSObject.Properties['ExitStatus']
    $code = 1
    if ($null -ne $codeProp -and $null -ne $codeProp.Value) { $code = [int]$codeProp.Value }
    $text = $stdout
    if (-not [string]::IsNullOrWhiteSpace($stderr)) {
      if ([string]::IsNullOrWhiteSpace($text)) { $text = $stderr } else { $text = $text + "`n" + $stderr }
    }
    $result = [pscustomobject]@{ ExitCode = $code; Stdout = $stdout; Stderr = $stderr; Text = $text }
  }
  else {
    $cfg = $script:Cfg
    $ssh = Get-OpenSshToolPath -Name 'ssh'
    $sshArgs = @(Get-SshPrefix) + @('-p', [string]$cfg['Port'], '--', "$($cfg['User'])@$($cfg['PveHost'])", $remote)
    $result = Invoke-OpenSshProcess -FileName $ssh -ArgumentList $sshArgs -TimeoutSec $TimeoutSec -Live:$Live
  }
  if (-not $AllowFail -and $result.ExitCode -ne 0) {
    throw "Команда на узле завершилась с кодом $($result.ExitCode).`n$(Get-TailText $result.Text)"
  }
  return $result
}

function Connect-Node {
  $cfg = $script:Cfg
  if ($script:Transport -eq 'posh') {
    $bound = Get-PoshBound
    $bound['KeepAliveInterval'] = 15
    $created = New-SSHSession @bound
    if ($created -is [System.Array]) { $created = $created[0] }
    $script:Session = $created
    return
  }
  $ssh = Get-Command ssh -ErrorAction SilentlyContinue
  if ($null -eq $ssh) { throw 'Не найден клиент ssh.' }
  Write-InstallerLine "Подключение OpenSSH к $($cfg['PveHost']):$($cfg['Port']). Новый ключ узла принимается один раз (accept-new)."
}

function Close-NodeSession {
  if ($null -eq $script:Session) { return }
  $remover = Get-Command Remove-SSHSession -ErrorAction SilentlyContinue
  if ($null -ne $remover) {
    try { Remove-SSHSession -SessionId $script:Session.SessionId | Out-Null }
    catch { Write-InstallerLine 'Не удалось закрыть SSH-сессию.' 'Warn' }
  }
  $script:Session = $null
}

function ConvertFrom-AssignmentText {
  param([string]$Text)
  $map = @{}
  foreach ($raw in @($Text -split '\r?\n')) {
    $line = $raw.Trim()
    $eq = $line.IndexOf('=')
    if ($eq -lt 1) { continue }
    $key = $line.Substring(0, $eq)
    if ($key -notmatch '^[A-Za-z0-9_]+$') { continue }
    $map[$key] = $line.Substring($eq + 1)
  }
  return $map
}

function Read-PveVersion {
  param([string]$Line)
  if ($Line -match 'pve-manager/([0-9]+\.[0-9]+\.[0-9]+)') { return $Matches[1] }
  return ''
}

function Assert-NodeReady {
  $probePath = Join-Path $script:RepoRoot 'installer/remote/probe-host.sh'
  $utf8 = New-Object System.Text.UTF8Encoding $false
  $body = [System.IO.File]::ReadAllText($probePath, $utf8)
  $result = Invoke-NodeCommand -Body $body -TimeoutSec 60
  $facts = ConvertFrom-AssignmentText $result.Stdout
  if (-not $facts.ContainsKey('pveversion') -or [string]::IsNullOrWhiteSpace([string]$facts['pveversion'])) {
    throw 'На узле нет pveversion. Это не узел Proxmox VE либо в PATH нет служебных команд.'
  }
  $versionLine = [string]$facts['pveversion']
  $parsed = Read-PveVersion $versionLine
  if ($parsed -eq $script:ExpectedPveVersion) {
    Add-Check -Name 'Версия PVE' -Value $parsed -Status 'OK'
  }
  else {
    $shown = $versionLine
    if (-not [string]::IsNullOrWhiteSpace($parsed)) { $shown = $parsed }
    Add-Check -Name 'Версия PVE' -Value "$shown, ожидается $($script:ExpectedPveVersion)" -Status 'ПРЕДУПРЕЖДЕНИЕ'
    Write-InstallerLine "Версия Proxmox ($shown) отличается от $($script:ExpectedPveVersion). Установка продолжится." 'Warn'
  }
  $uid = [string]$facts['uid']
  if ($uid -eq '0') {
    $script:UseSudo = $false
    $script:Escalator = ''
    Add-Check -Name 'Права' -Value 'root' -Status 'OK'
  }
  elseif ([string]$facts['sudo'] -eq 'yes') {
    $script:UseSudo = $true
    $script:Escalator = 'sudo -n'
    Add-Check -Name 'Права' -Value 'sudo без пароля' -Status 'OK'
    Write-InstallerLine 'Вход не от root. Команды qm, pct и скрипты комплекта пойдут через sudo -n. Пароль в sudo не передаётся.'
  }
  else {
    throw 'Нужен вход root или sudo без пароля (NOPASSWD). Пароль в sudo этот установщик не отправляет.'
  }
  $need = @('pvesm')
  if ($script:Cfg['Mode'] -eq 'Vm') { $need += @('qm') } else { $need += @('pct', 'pveam') }
  $missing = @()
  foreach ($tool in $need) {
    if (-not $facts.ContainsKey($tool) -or [string]$facts[$tool] -ne 'yes') { $missing += $tool }
  }
  if ($missing.Count -gt 0) {
    throw ("На узле нет команд: " + ($missing -join ', '))
  }
  Add-Check -Name 'Доступ SSH' -Value $versionLine -Status 'OK'
}

function Copy-TextUnix {
  param([string]$Source, [string]$Destination)
  $utf8 = New-Object System.Text.UTF8Encoding $false
  $text = [System.IO.File]::ReadAllText($Source, $utf8)
  $text = $text -replace "`r`n", "`n" -replace "`r", "`n"
  $parent = [System.IO.Path]::GetDirectoryName($Destination)
  if (-not (Test-Path -LiteralPath $parent)) {
    New-Item -ItemType Directory -Path $parent | Out-Null
  }
  [System.IO.File]::WriteAllText($Destination, $text, $utf8)
}

function Get-KitRelativePath {
  $rels = New-Object System.Collections.Generic.List[string]
  foreach ($name in @('build-template.sh', 'deploy-clone.sh', 'update-lists.sh', 'config.yaml')) {
    [void]$rels.Add($name)
  }
  foreach ($dir in @('lib', 'cloud-init', 'mosdns', 'vm')) {
    $full = Join-Path $script:RepoRoot $dir
    foreach ($file in @(Get-ChildItem -LiteralPath $full -Recurse -File)) {
      $rel = $file.FullName.Substring($script:RepoRoot.Length).TrimStart('\', '/')
      $unixRel = $rel -replace '\\', '/'
      if ($unixRel -match '(^|/)__pycache__(/|$)|\.py[cod]$|\.(token|key|ppk|local)$|(^|/)(dns-proxy\.conf|params\.env|\.env(\..*)?)$') { continue }
      if ($unixRel -match '\.pem$' -and $unixRel -ne 'vm/inco-enterprise-ca.pem') { continue }
      [void]$rels.Add($unixRel)
    }
  }
  $remote = Join-Path $script:RepoRoot 'installer/remote'
  foreach ($file in @(Get-ChildItem -LiteralPath $remote -File -Filter '*.sh')) {
    [void]$rels.Add('installer/remote/' + $file.Name)
  }
  foreach ($opt in @(
      'zabbix/libexec/mosdns-metrics.sh', 'zabbix/install-agent.sh', 'zabbix/zabbix_agent2.d/mosdns.conf',
      'mcp/scripts/gen-self-signed-cert.sh', 'mcp/openrc/mosdns-mcp', 'mcp/logrotate-mosdns-mcp', 'mcp/mosdns-mcp.env.example'
    )) {
    $optFull = Join-Path $script:RepoRoot ($opt -replace '/', [System.IO.Path]::DirectorySeparatorChar)
    if (Test-Path -LiteralPath $optFull -PathType Leaf) {
      [void]$rels.Add($opt)
    }
  }
  return $rels
}

function Write-ParamsFile {
  param([string]$Destination)
  $cfg = $script:Cfg
  $vmid = $cfg['Vmid']
  if ($cfg['Mode'] -eq 'Vm') { $vmid = $cfg['TemplateVmid'] }
  $pub = $script:RemoteFinal + '/vm-admin.pub'
  $lines = @(
    '# Сгенерировано installer/Install-MosdnsPve.ps1. Пароля узла здесь нет.',
    (Format-EnvLine 'VMID' $vmid),
    (Format-EnvLine 'TEMPLATE_NAME' $cfg['TemplateName']),
    (Format-EnvLine 'STORAGE' $cfg['Storage']),
    (Format-EnvLine 'SNIPPET_STORAGE' $cfg['Snippet']),
    (Format-EnvLine 'BRIDGE' $cfg['Bridge']),
    (Format-EnvLine 'VLAN_TAG' $cfg['Vlan']),
    (Format-EnvLine 'CPU_TYPE' $cfg['CpuType']),
    (Format-EnvLine 'CORES' $cfg['Cores']),
    (Format-EnvLine 'MEMORY' $cfg['Memory']),
    (Format-EnvLine 'DISK_SIZE' $cfg['DiskSize']),
    (Format-EnvLine 'VM_IP' $cfg['Ip']),
    (Format-EnvLine 'VM_CIDR' $cfg['Cidr']),
    (Format-EnvLine 'GATEWAY' $cfg['Gateway']),
    (Format-EnvLine 'VM_HOSTNAME' $cfg['Hostname']),
    (Format-EnvLine 'VM_NAMESERVER' $cfg['Nameserver']),
    (Format-EnvLine 'SEARCH_DOMAIN' $cfg['SearchDomain']),
    (Format-EnvLine 'SSH_PUBKEY_FILE' $pub),
    (Format-EnvLine 'MOSDNS_VERSION' $cfg['Version']),
    (Format-EnvLine 'LOCAL_DNS' $cfg['LocalDns']),
    (Format-EnvLine 'ROUTER_DNS' $cfg['RouterDns']),
    (Format-EnvLine 'PTR_NETS' $cfg['PtrNets']),
    (Format-EnvLine 'BLOCK_AAAA' $cfg['BlockAaaa']),
    (Format-EnvLine 'FILTER_PROFILE' $cfg['FilterProfile']),
    (Format-EnvLine 'ENABLE_LAN_ZONE' $cfg['EnableLan']),
    (Format-EnvLine 'HOSTS_FILE' $cfg['HostsFile']),
    (Format-EnvLine 'ALPINE_BRANCH' $cfg['AlpineBranch']),
    (Format-EnvLine 'ALPINE_ARCH' $cfg['AlpineArch']),
    (Format-EnvLine 'WORKDIR' $cfg['Workdir']),
    (Format-EnvLine 'INSTALL_ZABBIX_AGENT' $cfg['InstallZabbix']),
    (Format-EnvLine 'ZABBIX_SERVER' $cfg['ZabbixServer']),
    (Format-EnvLine 'ZABBIX_SERVER_ACTIVE' $cfg['ZabbixServerActive']),
    (Format-EnvLine 'ZABBIX_HOSTNAME' $cfg['ZabbixHostname']),
    (Format-EnvLine 'INSTALL_MCP' $cfg['InstallMcp']),
    (Format-EnvLine 'MCP_VERSION' $cfg['McpVersion']),
    (Format-EnvLine 'MCP_LISTEN' $cfg['McpListen']),
    (Format-EnvLine 'MCP_ACL' $cfg['McpAcl']),
    (Format-EnvLine 'PVE_FIREWALL' $cfg['PveFirewall']),
    (Format-EnvLine 'PVE_FIREWALL_DNS_CIDRS' $cfg['PveFirewallDnsCidrs']),
    (Format-EnvLine 'PVE_FIREWALL_ADMIN_CIDRS' $cfg['PveFirewallAdminCidrs']),
    (Format-EnvLine 'PVE_FIREWALL_ZABBIX_CIDRS' $cfg['PveFirewallZabbixCidrs']),
    (Format-EnvLine 'PVE_FIREWALL_MCP_CIDRS' $cfg['PveFirewallMcpCidrs'])
  )
  $utf8 = New-Object System.Text.UTF8Encoding $false
  $text = ($lines -join "`n") + "`n"
  [System.IO.File]::WriteAllText($Destination, $text, $utf8)
}

function Initialize-StageDirectory {
  $stamp = [DateTime]::UtcNow.ToString('yyyyMMddHHmmss')
  $runId = [guid]::NewGuid().ToString('N')
  $leaf = "mosdns-pve-install-$stamp-$runId"
  $script:RemoteFinal = "/root/$leaf"
  $script:RemotePromoted = $false
  $script:UploadCreated = $false
  if ($script:UseSudo) {
    $created = (Invoke-NodeCommand -Body 'mktemp -d /tmp/mosdns-pve-upload.XXXXXXXXXX' -TimeoutSec 30 -AsUser).Stdout.Trim()
    if ($created -notmatch '^/tmp/mosdns-pve-upload\.[A-Za-z0-9._-]+$') {
      throw "Не удалось создать временный каталог на узле: $created"
    }
    $script:UploadPath = $created
  }
  else {
    $script:UploadPath = $script:RemoteFinal
  }
  $local = Join-Path ([System.IO.Path]::GetTempPath()) $leaf
  $script:Stage = (New-Item -ItemType Directory -Path $local).FullName
}

function Copy-KitToStage {
  foreach ($rel in @(Get-KitRelativePath)) {
    $source = Join-Path $script:RepoRoot ($rel -replace '/', [System.IO.Path]::DirectorySeparatorChar)
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) {
      throw "В комплекте нет файла: $rel"
    }
    $destRel = $rel
    if ($rel.StartsWith('installer/remote/')) {
      $destRel = 'remote/' + [System.IO.Path]::GetFileName($rel)
    }
    $dest = Join-Path $script:Stage ($destRel -replace '/', [System.IO.Path]::DirectorySeparatorChar)
    Copy-TextUnix -Source $source -Destination $dest
  }
  Copy-TextUnix -Source $script:Cfg['PublicKey'] -Destination (Join-Path $script:Stage 'vm-admin.pub')
  Write-ParamsFile -Destination (Join-Path $script:Stage 'params.env')
}

function Send-StageToNode {
  $subDirs = @('lib', 'cloud-init', 'mosdns/conf.d', 'mosdns/lists', 'vm', 'remote', 'zabbix/libexec', 'zabbix/zabbix_agent2.d', 'mcp/scripts', 'mcp/openrc') |
    ForEach-Object { "'$($script:UploadPath)/$_'" }
  $reserve = ''
  if (-not $script:UseSudo) { $reserve = "mkdir -m 700 -- '$($script:UploadPath)' && " }
  $prepareDirs = $reserve + "mkdir -p -- '$($script:UploadPath)' $($subDirs -join ' ') && chmod 700 -- '$($script:UploadPath)'"
  Invoke-NodeCommand -Body $prepareDirs -TimeoutSec 30 -AsUser | Out-Null
  $script:UploadCreated = $true
  if ($script:Transport -eq 'posh') {
    $common = Get-PoshBound
    $common['OperationTimeout'] = 600
    $common['Destination'] = $script:UploadPath
    foreach ($item in @(Get-ChildItem -LiteralPath $script:Stage -Force)) {
      $common['Path'] = $item.FullName
      Set-SCPItem @common
    }
  }
  else {
    $cfg = $script:Cfg
    $scp = Get-OpenSshToolPath -Name 'scp'
    $hostSpec = $cfg['PveHost']
    if ($hostSpec -match ':') { $hostSpec = "[$hostSpec]" }
    $target = "$($cfg['User'])@${hostSpec}:$($script:UploadPath)/"
    $items = @(Get-ChildItem -LiteralPath $script:Stage -Force | ForEach-Object { $_.FullName })
    $scpArgs = @(Get-SshPrefix) + @('-r', '-P', [string]$cfg['Port'], '--') + $items + @($target)
    $sent = Invoke-OpenSshProcess -FileName $scp -ArgumentList $scpArgs -TimeoutSec 600
    if ($sent.ExitCode -ne 0) {
      throw "scp завершился с кодом $($sent.ExitCode).`n$(Get-TailText $sent.Text)"
    }
  }
  $prepare = "bash '$($script:UploadPath)/remote/prepare-kit.sh' '$($script:RemoteFinal)' '$($script:UploadPath)'"
  Invoke-NodeCommand -Body $prepare -TimeoutSec 120 | Out-Null
  $script:RemotePromoted = $true
  Write-InstallerLine "Комплект на узле: $($script:RemoteFinal)"
}

function Clear-StageDirectory {
  if ([string]::IsNullOrWhiteSpace($script:Stage)) { return }
  if (Test-Path -LiteralPath $script:Stage) {
    Remove-Item -LiteralPath $script:Stage -Recurse -Force -ErrorAction SilentlyContinue
  }
  $script:Stage = ''
}

function Get-ExportBlock {
  param([hashtable]$Values)
  $lines = New-Object System.Collections.Generic.List[string]
  foreach ($key in @($Values.Keys)) {
    if ($key -notmatch '^[A-Z][A-Z0-9_]*$') { throw "Недопустимое имя переменной $key." }
    $value = [string]$Values[$key]
    Assert-SafeToken -Name $key -Value $value
    [void]$lines.Add("export $key='$value'")
  }
  return ($lines -join "`n")
}

function Invoke-VmProvision {
  $cfg = $script:Cfg
  $dir = $script:RemoteFinal
  $cloneState = Invoke-NodeCommand -Body "sh ./remote/qm-query.sh exists '$($cfg['Vmid'])'" -WorkingDirectory $dir -TimeoutSec 60
  if ($cloneState.Stdout.Trim() -ne 'absent') {
    throw "VMID $($cfg['Vmid']) уже занят ($($cloneState.Stdout.Trim())). Удаление автоматически не выполняется."
  }
  $templateState = (Invoke-NodeCommand -Body "sh ./remote/qm-query.sh exists '$($cfg['TemplateVmid'])'" -WorkingDirectory $dir -TimeoutSec 60).Stdout.Trim()
  $build = $true
  if ($templateState -eq 'template') {
    $skip = $false
    if ($Force) {
      $skip = $true
    }
    elseif (Test-ConsoleInteractive) {
      $skip = Read-YesNo -Prompt "Шаблон VMID $($cfg['TemplateVmid']) уже есть. Пропустить сборку и использовать его" -DefaultYes $true
    }
    else {
      throw "Шаблон VMID $($cfg['TemplateVmid']) уже есть. Укажите -Force, чтобы использовать его, либо другой -TemplateVmid."
    }
    if (-not $skip) {
      throw 'Пересоздание шаблона автоматически не выполняется: build-template.sh не заменяет существующий VMID. Удалите VM на узле вручную, если нужна новая сборка.'
    }
    $build = $false
    Add-Check -Name 'Шаблон' -Value $cfg['TemplateVmid'] -Status 'OK'
    Write-InstallerLine "Сборка шаблона $($cfg['TemplateVmid']) пропущена."
  }
  elseif ($templateState -eq 'vm') {
    throw "VMID $($cfg['TemplateVmid']) занят обычной VM, это не шаблон. Удаление автоматически не выполняется."
  }
  elseif ($templateState -ne 'absent') {
    throw "Не удалось понять состояние VMID $($cfg['TemplateVmid']): $templateState"
  }
  if ($build) {
    Write-InstallerLine 'Запуск build-template.sh. Загрузка образа Alpine может занять несколько минут.'
    Invoke-NodeCommand -Body './build-template.sh' -WorkingDirectory $dir -TimeoutSec 1800 -Live | Out-Null
    Add-Check -Name 'Шаблон' -Value $cfg['TemplateVmid'] -Status 'OK'
  }
  $name = $cfg['Hostname']
  $deploy = "./deploy-clone.sh --template '$($cfg['TemplateVmid'])' --vmid '$($cfg['Vmid'])' --target-storage '$($cfg['Storage'])' --name '$name' --hostname '$name' --ip '$($cfg['Ip'])' --cidr '$($cfg['Cidr'])' --gw '$($cfg['Gateway'])' --start --defer-onboot"
  Write-InstallerLine "Запуск deploy-clone.sh для VMID $($cfg['Vmid'])."
  Invoke-NodeCommand -Body $deploy -WorkingDirectory $dir -TimeoutSec 600 -Live | Out-Null
  Add-Check -Name 'VMID' -Value $cfg['Vmid'] -Status 'OK'
}

function Wait-GuestAgent {
  $deadline = [DateTime]::UtcNow.AddMinutes(20)
  $attempt = 0
  while ([DateTime]::UtcNow -lt $deadline) {
    $attempt++
    $ping = Invoke-NodeCommand -Body "sh ./remote/qm-query.sh ping '$($script:Cfg['Vmid'])'" -WorkingDirectory $script:RemoteFinal -TimeoutSec 30 -AllowFail
    if ($ping.ExitCode -eq 0) {
      Add-Check -Name 'qemu-guest-agent' -Value 'отвечает' -Status 'OK'
      return
    }
    Write-InstallerLine "Ожидание qemu-guest-agent, попытка $attempt."
    Start-Sleep -Seconds 10
  }
  throw 'qemu-guest-agent не ответил за 20 минут.'
}

function ConvertFrom-LooseJson {
  param([string]$Text)
  if ([string]::IsNullOrWhiteSpace($Text)) { throw 'Пустой ответ qm.' }
  $objAt = $Text.IndexOf('{')
  $arrAt = $Text.IndexOf('[')
  $start = -1
  if ($objAt -ge 0 -and ($arrAt -lt 0 -or $objAt -lt $arrAt)) { $start = $objAt }
  elseif ($arrAt -ge 0) { $start = $arrAt }
  if ($start -lt 0) { throw "Ответ qm не JSON: $(Get-TailText $Text 500)" }
  return ($Text.Substring($start) | ConvertFrom-Json)
}

function Get-Note {
  param($Object, [string]$Name)
  if ($null -eq $Object) { return $null }
  $prop = $Object.PSObject.Properties[$Name]
  if ($null -eq $prop) { return $null }
  return $prop.Value
}

function Invoke-CloudInitWait {
  Write-InstallerLine 'Ожидание окончания cloud-init внутри VM.'
  $raw = Invoke-NodeCommand -Body "sh ./remote/qm-query.sh cloudinit '$($script:Cfg['Vmid'])'" -WorkingDirectory $script:RemoteFinal -TimeoutSec 1000 -AllowFail
  $parsed = ConvertFrom-LooseJson $raw.Stdout
  $code = Get-Note $parsed 'exitcode'
  $out = [string](Get-Note $parsed 'out-data')
  if ($null -eq $code -or [int]$code -ne 0 -or $out -notmatch 'status:\s*done') {
    throw "cloud-init не завершился успешно.`n$(Get-TailText ($out + "`n" + $raw.Text))"
  }
  Add-Check -Name 'cloud-init' -Value 'done' -Status 'OK'
}

function Get-VmAddress {
  $raw = Invoke-NodeCommand -Body "sh ./remote/qm-query.sh interfaces '$($script:Cfg['Vmid'])'" -WorkingDirectory $script:RemoteFinal -TimeoutSec 60
  $parsed = ConvertFrom-LooseJson $raw.Stdout
  $found = New-Object System.Collections.Generic.List[string]
  foreach ($iface in @($parsed)) {
    foreach ($addr in @(Get-Note $iface 'ip-addresses')) {
      if ($null -eq $addr) { continue }
      $kind = [string](Get-Note $addr 'ip-address-type')
      $value = [string](Get-Note $addr 'ip-address')
      if ($kind -eq 'ipv4' -and $value) { [void]$found.Add($value) }
    }
  }
  $expected = [string]$script:Cfg['Ip']
  if (-not $found.Contains($expected)) {
    $seen = 'нет адресов'
    if ($found.Count -gt 0) { $seen = ($found -join ', ') }
    throw "У VM нет адреса $expected. Гостевой агент видит: $seen"
  }
  Add-Check -Name 'IP VM' -Value $expected -Status 'OK'
  return $expected
}

function Invoke-ServiceCheck {
  param([string]$Kind)
  $id = $script:Cfg['Vmid']
  if ($Kind -eq 'vm') {
    $raw = Invoke-NodeCommand -Body "sh ./remote/qm-query.sh service '$id'" -WorkingDirectory $script:RemoteFinal -TimeoutSec 90 -AllowFail
    $parsed = ConvertFrom-LooseJson $raw.Stdout
    $code = Get-Note $parsed 'exitcode'
    $out = [string](Get-Note $parsed 'out-data')
    $ok = ($null -ne $code -and [int]$code -eq 0 -and $out -match 'started')
    $text = $out.Trim()
  }
  else {
    $raw = Invoke-NodeCommand -Body "sh ./remote/lxc-query.sh service '$id'" -WorkingDirectory $script:RemoteFinal -TimeoutSec 60 -AllowFail
    $ok = ($raw.ExitCode -eq 0 -and $raw.Stdout -match 'started')
    $text = $raw.Text.Trim()
  }
  if (-not $ok) { throw "Служба mosdns не в состоянии started.`n$(Get-TailText $text)" }
  Add-Check -Name 'Служба mosdns' -Value 'started' -Status 'OK'
}

function Invoke-ApiCheck {
  param([string]$Kind)
  $id = $script:Cfg['Vmid']
  if ($Kind -eq 'vm') {
    $raw = Invoke-NodeCommand -Body "sh ./remote/qm-query.sh api '$id'" -WorkingDirectory $script:RemoteFinal -TimeoutSec 60 -AllowFail
    $parsed = ConvertFrom-LooseJson $raw.Stdout
    $code = Get-Note $parsed 'exitcode'
    $out = [string](Get-Note $parsed 'out-data')
    $ok = ($raw.ExitCode -eq 0 -and $null -ne $code -and [int]$code -eq 0 -and $out.Trim() -ceq 'mosdns_metrics=ok')
  }
  else {
    $raw = Invoke-NodeCommand -Body "sh ./remote/lxc-query.sh api '$id'" -WorkingDirectory $script:RemoteFinal -TimeoutSec 60 -AllowFail
    $ok = ($raw.ExitCode -eq 0 -and ([string]$raw.Stdout).Trim() -ceq 'mosdns_metrics=ok')
  }
  $status = 'ОШИБКА'
  if ($ok) { $status = 'OK' }
  Add-Check -Name 'API mosdns' -Value '127.0.0.1:9099, только внутри' -Status $status
  if (-not $ok) { throw 'Проверка API 127.0.0.1:9099 внутри гостя не прошла.' }
}

function ConvertFrom-DnsReport {
  param([string]$Text)
  $tool = ''
  $transport = ''
  $status = ''
  $answers = New-Object System.Collections.Generic.List[string]
  foreach ($raw in @($Text -split '\r?\n')) {
    $line = $raw.Trim()
    if ($line -match '^tool=(.*)$') { $tool = $Matches[1] }
    elseif ($line -match '^transport=(udp|tcp)$') { $transport = $Matches[1] }
    elseif ($line -match '^status=(.*)$') { $status = $Matches[1] }
    elseif ($line -match '^answer=(.*)$') {
      $answer = $Matches[1]
      if (Test-IPv4Address $answer) { [void]$answers.Add($answer) }
    }
  }
  return [pscustomobject]@{ Tool = $tool; Transport = $transport; Status = $status; Answers = $answers }
}

function Test-DnsAnswer {
  param($Report, [string]$Expected, [string]$Transport)
  if ($null -eq $Report) { return $false }
  if ($Report.Transport -cne $Transport -or $Report.Status -cne 'NOERROR') { return $false }
  $answers = @($Report.Answers)
  if ($answers.Count -lt 1) { return $false }
  if (-not [string]::IsNullOrWhiteSpace($Expected) -and ($answers -notcontains $Expected)) { return $false }
  return $true
}

function Format-DnsValue {
  param($Report)
  if ($null -eq $Report) { return 'нет ответа' }
  $answers = @($Report.Answers)
  $shown = '-'
  if ($answers.Count -gt 0) { $shown = ($answers -join ', ') }
  $tool = [string]$Report.Tool
  if ([string]::IsNullOrWhiteSpace($tool)) { $tool = 'нет' }
  return "$($Report.Status); $shown ($tool)"
}

function Invoke-NodeLookup {
  param([string]$Address, [string]$Name, [ValidateSet('udp', 'tcp')][string]$Transport)
  $raw = Invoke-NodeCommand -Body "sh ./remote/dns-check.sh '$Address' '$Name' '$Transport'" -WorkingDirectory $script:RemoteFinal -TimeoutSec 40 -AllowFail
  $report = ConvertFrom-DnsReport $raw.Stdout
  if ($raw.ExitCode -ne 0 -and -not ($raw.ExitCode -eq 3 -and $report.Tool -eq 'none' -and $report.Transport -ceq $Transport)) {
    throw "Проверка DNS с узла не выполнилась.`n$(Get-TailText $raw.Text)"
  }
  return $report
}

function Invoke-GuestLookup {
  param([string]$Kind, [string]$Address, [string]$Name, [ValidateSet('udp', 'tcp')][string]$Transport)
  $id = $script:Cfg['Vmid']
  if ($Kind -eq 'lxc') {
    $raw = Invoke-NodeCommand -Body "sh ./remote/lxc-query.sh dns '$id' '$Name' '$Address' '$Transport'" -WorkingDirectory $script:RemoteFinal -TimeoutSec 40 -AllowFail
    if ($raw.ExitCode -ne 0) {
      return ConvertFrom-DnsReport "tool=pct`nstatus=UNKNOWN"
    }
    return ConvertFrom-DnsReport $raw.Stdout
  }
  $raw = Invoke-NodeCommand -Body "sh ./remote/qm-query.sh dns '$id' '$Name' '$Address' '$Transport'" -WorkingDirectory $script:RemoteFinal -TimeoutSec 60 -AllowFail
  if ($raw.ExitCode -ne 0) { return ConvertFrom-DnsReport "tool=qm`nstatus=UNKNOWN" }
  try {
    $parsed = ConvertFrom-LooseJson $raw.Stdout
  }
  catch {
    return ConvertFrom-DnsReport "tool=qm`nstatus=UNKNOWN"
  }
  $code = Get-Note $parsed 'exitcode'
  if ($null -eq $code -or [int]$code -ne 0) { return ConvertFrom-DnsReport "tool=qm`nstatus=UNKNOWN" }
  return ConvertFrom-DnsReport ([string](Get-Note $parsed 'out-data'))
}

function Add-DnsRow {
  param([string]$Title, $Report, [bool]$Ok, [string]$FailStatus)
  $status = 'OK'
  if (-not $Ok) { $status = $FailStatus }
  Add-Check -Name $Title -Value (Format-DnsValue $Report) -Status $status
}

function Invoke-NameLookup {
  param([string]$Kind, [string]$Address, [string]$NetMode)
  $pairs = @(
    @{ Title = 'локальное имя'; Name = 'dns.home.arpa'; Expected = $Address },
    @{ Title = 'внешний домен'; Name = $script:ExternalName; Expected = '' }
  )
  $failed = $false
  foreach ($transport in @('udp', 'tcp')) {
    foreach ($pair in $pairs) {
      $title = "DNS $($transport.ToUpperInvariant())/53 $($pair['Title'])"
      $fromNode = Invoke-NodeLookup -Address $Address -Name $pair['Name'] -Transport $transport
      $nodeOk = Test-DnsAnswer -Report $fromNode -Expected $pair['Expected'] -Transport $transport
      $macvlanMiss = ($NetMode -eq 'macvlan' -and $fromNode.Status -eq 'TIMEOUT' -and $fromNode.Transport -ceq $transport)
      if (-not $nodeOk -and ($macvlanMiss -or $fromNode.Tool -eq 'none')) {
        $inside = Invoke-GuestLookup -Kind $Kind -Address $Address -Name $pair['Name'] -Transport $transport
        $insideOk = Test-DnsAnswer -Report $inside -Expected $pair['Expected'] -Transport $transport
        $nodeStatus = 'ОШИБКА'
        if ($insideOk) { $nodeStatus = 'ПРЕДУПРЕЖДЕНИЕ' }
        Add-DnsRow -Title "$title с узла" -Report $fromNode -Ok $false -FailStatus $nodeStatus
        Add-DnsRow -Title "$title из гостя" -Report $inside -Ok $insideOk -FailStatus 'ОШИБКА'
        if (-not $insideOk) { $failed = $true }
      }
      else {
        Add-DnsRow -Title "$title с узла" -Report $fromNode -Ok $nodeOk -FailStatus 'ОШИБКА'
        if (-not $nodeOk) { $failed = $true }
      }
    }
  }
  if ($failed) { throw 'Проверка DNS не прошла.' }
}

function Invoke-LxcProvision {
  $cfg = $script:Cfg
  $exports = Get-ExportBlock @{
    KIT_DIR          = $script:RemoteFinal
    CTID             = $cfg['Vmid']
    STORAGE          = $cfg['Storage']
    VZTMPL_STORAGE   = $cfg['Vztmpl']
    BRIDGE           = $cfg['Bridge']
    VLAN_TAG         = $cfg['Vlan']
    PARENT_NIC       = $cfg['ParentNic']
    ALPINE_ARCH      = $cfg['AlpineArch']
    VM_IP            = $cfg['Ip']
    VM_CIDR          = $cfg['Cidr']
    GATEWAY          = $cfg['Gateway']
    VM_HOSTNAME      = $cfg['Hostname']
    VM_NAMESERVER    = $cfg['Nameserver']
    SEARCH_DOMAIN    = $cfg['SearchDomain']
    SSH_PUBKEY_FILE  = ($script:RemoteFinal + '/vm-admin.pub')
    MOSDNS_VERSION   = $cfg['Version']
    CORES                = $cfg['Cores']
    MEMORY               = $cfg['Memory']
    DISK_GB              = $cfg['DiskGb']
    INSTALL_ZABBIX_AGENT = $cfg['InstallZabbix']
    ZABBIX_SERVER        = $cfg['ZabbixServer']
    ZABBIX_SERVER_ACTIVE = $cfg['ZabbixServerActive']
    ZABBIX_HOSTNAME      = $cfg['ZabbixHostname']
    INSTALL_MCP          = $cfg['InstallMcp']
    MCP_VERSION          = $cfg['McpVersion']
    MCP_LISTEN           = $cfg['McpListen']
    MCP_ACL              = $cfg['McpAcl']
    PTR_NETS             = $cfg['PtrNets']
    LOCAL_DNS            = $cfg['LocalDns']
    ROUTER_DNS           = $cfg['RouterDns']
    BLOCK_AAAA           = $cfg['BlockAaaa']
    FILTER_PROFILE       = $cfg['FilterProfile']
    ENABLE_LAN_ZONE      = $cfg['EnableLan']
    HOSTS_FILE           = $cfg['HostsFile']
    PVE_FIREWALL             = $cfg['PveFirewall']
    PVE_FIREWALL_DNS_CIDRS   = $cfg['PveFirewallDnsCidrs']
    PVE_FIREWALL_ADMIN_CIDRS = $cfg['PveFirewallAdminCidrs']
    PVE_FIREWALL_ZABBIX_CIDRS = $cfg['PveFirewallZabbixCidrs']
    PVE_FIREWALL_MCP_CIDRS   = $cfg['PveFirewallMcpCidrs']
  }
  Write-InstallerLine 'Запуск LXC: шаблон Alpine, pct create, установка mosdns. Это может занять несколько минут.'
  $raw = Invoke-NodeCommand -Body ($exports + "`nbash ./remote/lxc-deploy.sh") -WorkingDirectory $script:RemoteFinal -TimeoutSec 2400 -Live
  $facts = ConvertFrom-AssignmentText $raw.Stdout
  $net = ''
  if ($facts.ContainsKey('result_net')) { $net = [string]$facts['result_net'] }
  if ($net -ne 'macvlan' -and $net -ne 'veth') {
    throw "Скрипт LXC не сообщил тип сети.`n$(Get-TailText $raw.Text)"
  }
  $parent = ''
  if ($facts.ContainsKey('result_parent')) { $parent = [string]$facts['result_parent'] }
  $netValue = $net
  if ($net -eq 'macvlan') { $netValue = "macvlan $parent" }
  if ($net -eq 'veth') { $netValue = "veth $($cfg['Bridge'])" }
  $netStatus = 'OK'
  if ($net -eq 'veth') { $netStatus = 'ПРЕДУПРЕЖДЕНИЕ' }
  Add-Check -Name 'CTID' -Value $cfg['Vmid'] -Status 'OK'
  Add-Check -Name 'Сеть LXC' -Value $netValue -Status $netStatus
  Add-Check -Name 'IP контейнера' -Value $cfg['Ip'] -Status 'OK'
  return $net
}

function Get-UpgradeKitRelativePath {
  $rels = New-Object System.Collections.Generic.List[string]
  foreach ($name in @('config.yaml', 'update-lists.sh')) {
    [void]$rels.Add($name)
  }
  foreach ($dir in @('vm', 'mosdns')) {
    $full = Join-Path $script:RepoRoot $dir
    foreach ($file in @(Get-ChildItem -LiteralPath $full -Recurse -File)) {
      $rel = $file.FullName.Substring($script:RepoRoot.Length).TrimStart('\', '/')
      $unixRel = $rel -replace '\\', '/'
      if ($unixRel -match '(^|/)__pycache__(/|$)|\.py[cod]$|\.(token|key|ppk|local)$|(^|/)(dns-proxy\.conf|params\.env|\.env(\..*)?)$') { continue }
      if ($unixRel -match '\.pem$' -and $unixRel -ne 'vm/inco-enterprise-ca.pem') { continue }
      [void]$rels.Add($unixRel)
    }
  }
  foreach ($opt in @(
      'zabbix/libexec/mosdns-metrics.sh', 'zabbix/install-agent.sh', 'zabbix/zabbix_agent2.d/mosdns.conf',
      'mcp/scripts/gen-self-signed-cert.sh', 'mcp/openrc/mosdns-mcp', 'mcp/logrotate-mosdns-mcp', 'mcp/mosdns-mcp.env.example'
    )) {
    $optFull = Join-Path $script:RepoRoot ($opt -replace '/', [System.IO.Path]::DirectorySeparatorChar)
    if (Test-Path -LiteralPath $optFull -PathType Leaf) {
      [void]$rels.Add($opt)
    }
  }
  return $rels
}

function New-UpgradeKitArchive {
  $runId = [guid]::NewGuid().ToString('N')
  $stageDir = Join-Path ([System.IO.Path]::GetTempPath()) "mosdns-pve-upgrade-$runId"
  $script:Stage = (New-Item -ItemType Directory -Path $stageDir).FullName

  $archiveDest = Join-Path $stageDir 'mosdns-pve-kit.tar.gz'
  if (-not [string]::IsNullOrWhiteSpace($script:Cfg['KitArchive'])) {
    Copy-Item -LiteralPath $script:Cfg['KitArchive'] -Destination $archiveDest -Force
    return [pscustomobject]@{ Path = $archiveDest; Sha256 = $script:Cfg['KitSha256'] }
  }

  $kitDir = Join-Path $stageDir 'kit'
  New-Item -ItemType Directory -Path $kitDir | Out-Null
  foreach ($rel in @(Get-UpgradeKitRelativePath)) {
    $source = Join-Path $script:RepoRoot ($rel -replace '/', [System.IO.Path]::DirectorySeparatorChar)
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) {
      throw "В комплекте нет файла: $rel"
    }
    $dest = Join-Path $kitDir ($rel -replace '/', [System.IO.Path]::DirectorySeparatorChar)
    Copy-TextUnix -Source $source -Destination $dest
  }

  # Предпочитаем штатный bsdtar Windows: GNU tar из Git/MSYS в PATH трактует «C:\...» как удалённый хост.
  $tarSource = ''
  if (-not [string]::IsNullOrWhiteSpace($env:SystemRoot)) {
    $winTar = Join-Path $env:SystemRoot 'System32\tar.exe'
    if (Test-Path -LiteralPath $winTar -PathType Leaf) {
      $tarSource = $winTar
    }
  }
  if ([string]::IsNullOrWhiteSpace($tarSource)) {
    $tar = Get-Command tar -ErrorAction SilentlyContinue
    if ($null -eq $tar) {
      throw 'Для упаковки комплекта требуется утилита tar (Windows tar.exe) либо укажите готовый архив через -KitArchive.'
    }
    $tarSource = $tar.Source
  }
  $entries = @('config.yaml', 'update-lists.sh', 'vm', 'mosdns')
  if (Test-Path -LiteralPath (Join-Path $kitDir 'zabbix') -PathType Container) {
    $entries += 'zabbix'
  }
  if (Test-Path -LiteralPath (Join-Path $kitDir 'mcp') -PathType Container) {
    $entries += 'mcp'
  }
  $prevEap = $ErrorActionPreference
  $prevCopyfile = $env:COPYFILE_DISABLE
  Push-Location -LiteralPath $stageDir
  try {
    $ErrorActionPreference = 'Continue'
    $env:COPYFILE_DISABLE = '1'
    $tarOutput = & $tarSource --format ustar -czf 'mosdns-pve-kit.tar.gz' -C 'kit' @entries 2>&1
    $tarExit = $LASTEXITCODE
  }
  finally {
    if ($null -eq $prevCopyfile) {
      Remove-Item Env:\COPYFILE_DISABLE -ErrorAction SilentlyContinue
    } else {
      $env:COPYFILE_DISABLE = $prevCopyfile
    }
    $ErrorActionPreference = $prevEap
    Pop-Location
  }
  if ($tarExit -ne 0 -or -not (Test-Path -LiteralPath $archiveDest -PathType Leaf)) {
    throw "Не удалось упаковать комплект в tar.gz.`n$(Get-TailText (($tarOutput | Out-String)))"
  }
  $archiveInfo = Get-Item -LiteralPath $archiveDest
  if ($archiveInfo.Length -le 0) {
    throw 'Собранный архив комплекта оказался пустым.'
  }
  $sha = (Get-FileHash -LiteralPath $archiveDest -Algorithm SHA256).Hash.ToLowerInvariant()
  return [pscustomobject]@{ Path = $archiveDest; Sha256 = $sha }
}

function Assert-GuestReady {
  $script:RemoteShell = 'sh'
  $script:Escalator = ''
  $script:UseSudo = $false
  $probePath = Join-Path $script:RepoRoot 'installer/remote/probe-guest.sh'
  $utf8 = New-Object System.Text.UTF8Encoding $false
  $body = [System.IO.File]::ReadAllText($probePath, $utf8)
  $result = Invoke-NodeCommand -Body $body -TimeoutSec 60 -AsUser
  $facts = ConvertFrom-AssignmentText $result.Stdout

  if (-not $facts.ContainsKey('mosdns_dir') -or [string]$facts['mosdns_dir'] -ne 'yes') {
    throw 'На целевом узле нет /etc/mosdns/config.yaml. Проверьте, что указан адрес VM/LXC с mosdns, а не хост Proxmox VE.'
  }
  $uid = ''
  if ($facts.ContainsKey('uid')) { $uid = [string]$facts['uid'] }
  $doasVal = ''
  if ($facts.ContainsKey('doas')) { $doasVal = [string]$facts['doas'] }
  $sudoVal = ''
  if ($facts.ContainsKey('sudo')) { $sudoVal = [string]$facts['sudo'] }

  if ($uid -eq '0') {
    $script:Escalator = ''
    $script:UseSudo = $false
    Add-Check -Name 'Права' -Value 'root' -Status 'OK'
  }
  elseif ($doasVal -eq 'yes') {
    $script:Escalator = 'doas -n'
    $script:UseSudo = $true
    Add-Check -Name 'Права' -Value 'doas без пароля' -Status 'OK'
  }
  elseif ($sudoVal -eq 'yes') {
    $script:Escalator = 'sudo -n'
    $script:UseSudo = $true
    Add-Check -Name 'Права' -Value 'sudo без пароля' -Status 'OK'
  }
  else {
    throw 'Нужен вход root либо doas/sudo без пароля на VM/LXC.'
  }

  $missing = @()
  foreach ($tool in @('tar', 'sha256sum', 'awk', 'dig', 'curl', 'python3', 'flock')) {
    if (-not $facts.ContainsKey($tool) -or [string]$facts[$tool] -ne 'yes') {
      $missing += $tool
    }
  }
  if ($missing.Count -gt 0) {
    throw ("На VM/LXC отсутствуют обязательные команды: " + ($missing -join ', '))
  }

  $hostLabel = $script:Cfg['PveHost']
  if ($facts.ContainsKey('hostname') -and -not [string]::IsNullOrWhiteSpace([string]$facts['hostname'])) {
    $hostLabel = [string]$facts['hostname']
  }
  $osLabel = 'linux'
  if ($facts.ContainsKey('os') -and -not [string]::IsNullOrWhiteSpace([string]$facts['os'])) {
    $osLabel = [string]$facts['os']
  }
  Add-Check -Name 'Доступ SSH' -Value "$hostLabel ($osLabel)" -Status 'OK'
}

function Send-UpgradeArchiveToGuest {
  param([Parameter(Mandatory = $true)][string]$ArchivePath)
  $created = (Invoke-NodeCommand -Body 'mktemp -d /tmp/mosdns-pve-upgrade.XXXXXXXXXX' -TimeoutSec 30 -AsUser).Stdout.Trim()
  if ($created -notmatch '^/tmp/mosdns-pve-upgrade\.[A-Za-z0-9._-]+$') {
    throw "Не удалось создать временный каталог на VM/LXC: $created"
  }
  $script:UploadPath = $created
  $script:RemotePromoted = $false
  Invoke-NodeCommand -Body "chmod 700 -- '$created'" -TimeoutSec 20 -AsUser | Out-Null

  if ($script:Transport -eq 'posh') {
    $common = Get-PoshBound
    $common['OperationTimeout'] = 300
    $common['Destination'] = $created
    $common['Path'] = $ArchivePath
    Set-SCPItem @common
  }
  else {
    $cfg = $script:Cfg
    $scp = Get-OpenSshToolPath -Name 'scp'
    $hostSpec = $cfg['PveHost']
    if ($hostSpec -match ':') { $hostSpec = "[$hostSpec]" }
    $target = "$($cfg['User'])@${hostSpec}:$created/"
    $scpArgs = @(Get-SshPrefix) + @('-P', [string]$cfg['Port'], '--', $ArchivePath, $target)
    $sent = Invoke-OpenSshProcess -FileName $scp -ArgumentList $scpArgs -TimeoutSec 300
    if ($sent.ExitCode -ne 0) {
      throw "scp завершился с кодом $($sent.ExitCode).`n$(Get-TailText $sent.Text)"
    }
  }
  return ($created + '/' + [System.IO.Path]::GetFileName($ArchivePath))
}

function Invoke-GuestVerify {
  $verifyPath = Join-Path $script:RepoRoot 'installer/remote/guest-verify.sh'
  $apiCheckPath = Join-Path $script:RepoRoot 'installer/remote/api-check.sh'
  $utf8 = New-Object System.Text.UTF8Encoding $false
  $body = [System.IO.File]::ReadAllText($apiCheckPath, $utf8) + "`n" + [System.IO.File]::ReadAllText($verifyPath, $utf8)
  $raw = Invoke-NodeCommand -Body $body -TimeoutSec 60
  $facts = ConvertFrom-AssignmentText $raw.Stdout

  $failed = $false
  $upgradeOk = ($facts.ContainsKey('mosdns_upgrade') -and [string]$facts['mosdns_upgrade'] -eq 'yes')
  $upgradeStatus = 'ОШИБКА'
  $upgradeVal = 'нет'
  if ($upgradeOk) {
    $upgradeStatus = 'OK'
    $upgradeVal = '/usr/local/sbin/mosdns-upgrade'
  }
  else {
    $failed = $true
  }
  Add-Check -Name 'mosdns-upgrade' -Value $upgradeVal -Status $upgradeStatus

  if ($facts.ContainsKey('mosdns_version') -and -not [string]::IsNullOrWhiteSpace([string]$facts['mosdns_version'])) {
    Add-Check -Name 'Версия mosdns' -Value ([string]$facts['mosdns_version']) -Status 'OK'
  }

  $svc = 'unknown'
  if ($facts.ContainsKey('service')) { $svc = [string]$facts['service'] }
  $noRestart = [bool]$script:Cfg['NoRestart']
  if ($svc -eq 'started') {
    Add-Check -Name 'Служба mosdns' -Value 'started' -Status 'OK'
  }
  elseif ($noRestart) {
    Add-Check -Name 'Служба mosdns' -Value "$svc (-NoRestart)" -Status 'ПРЕДУПРЕЖДЕНИЕ'
  }
  else {
    Add-Check -Name 'Служба mosdns' -Value $svc -Status 'ОШИБКА'
    $failed = $true
  }

  $api = 'fail'
  if ($facts.ContainsKey('api')) { $api = [string]$facts['api'] }
  if ($api -eq 'ok') {
    Add-Check -Name 'API mosdns' -Value '127.0.0.1:9099, только внутри' -Status 'OK'
  }
  elseif ($noRestart -and $svc -ne 'started') {
    Add-Check -Name 'API mosdns' -Value 'служба не перезапускалась (-NoRestart)' -Status 'ПРЕДУПРЕЖДЕНИЕ'
  }
  else {
    Add-Check -Name 'API mosdns' -Value 'проверка 127.0.0.1:9099 завершилась ошибкой' -Status 'ОШИБКА'
    $failed = $true
  }

  foreach ($transport in @('UDP', 'TCP')) {
    $prefix = 'dns_'
    if ($transport -eq 'TCP') { $prefix = 'dns_tcp_' }
    $localName = [string]$facts[($prefix + 'local_name')]
    $localExpected = [string]$facts[($prefix + 'local_expected')]
    $localSt = [string]$facts[($prefix + 'local_status')]
    $localAns = [string]$facts[($prefix + 'local_answer')]
    $extSt = [string]$facts[($prefix + 'external_status')]
    $extAns = [string]$facts[($prefix + 'external_answer')]
    if (-not $localSt) { $localSt = 'UNKNOWN' }
    if (-not $extSt) { $extSt = 'UNKNOWN' }
    $localOk = $localSt -cin @('NOERROR', 'NXDOMAIN')
    $localValue = "$localName $localSt".Trim()
    if ($localExpected) {
      $localOk = $localSt -ceq 'NOERROR' -and $localAns -ceq $localExpected
      $actual = $localAns
      if (-not $actual) { $actual = 'нет A-записей' }
      $localValue = "$localValue, $actual (ожидается $localExpected)"
    }
    $rows = @(
      @{ Name = "DNS $transport локально"; Value = $localValue; Ok = $localOk }
    )
    if ($extSt -cne 'SKIPPED') {
      $rows += @{ Name = "DNS $transport внешний домен"; Value = "$extSt, $extAns"; Ok = ($extSt -ceq 'NOERROR' -and (Test-IPv4Address $extAns)) }
    }
    foreach ($row in $rows) {
      if ($row['Ok']) {
        Add-Check -Name $row['Name'] -Value $row['Value'] -Status 'OK'
      }
      elseif ($noRestart -and $svc -ne 'started') {
        Add-Check -Name $row['Name'] -Value "$($row['Value']) (-NoRestart)" -Status 'ПРЕДУПРЕЖДЕНИЕ'
      }
      else {
        Add-Check -Name $row['Name'] -Value $row['Value'] -Status 'ОШИБКА'
        $failed = $true
      }
    }
  }

  if ($failed) {
    throw 'Проверка mosdns после обновления не прошла.'
  }
}

function Invoke-GuestUpgrade {
  param(
    [Parameter(Mandatory = $true)][pscustomobject]$Package,
    [string]$HostLabel = ''
  )
  Assert-GuestReady
  Write-InstallerLine "Копирование архива комплекта на VM/LXC $(if ($HostLabel) { $HostLabel } else { $script:Cfg['PveHost'] })."
  $remoteArchive = Send-UpgradeArchiveToGuest -ArchivePath $Package.Path

  $exports = Get-ExportBlock @{
    UPGRADE_ARCHIVE     = $remoteArchive
    UPGRADE_SHA256      = $Package.Sha256
    UPGRADE_DRY_RUN     = $(if ($script:Cfg['RemoteDryRun']) { '1' } else { '0' })
    UPGRADE_KEEP_CONFIG = $(if ($script:Cfg['KeepConfig']) { '1' } else { '0' })
    UPGRADE_WITH_ZABBIX = $(if ($script:Cfg['WithZabbix']) { '1' } else { '0' })
    UPGRADE_WITH_MCP    = $(if ($script:Cfg['WithMcp']) { '1' } else { '0' })
    UPGRADE_NO_RESTART  = $(if ($script:Cfg['NoRestart']) { '1' } else { '0' })
  }
  $upgradeScriptPath = Join-Path $script:RepoRoot 'installer/remote/guest-upgrade.sh'
  $utf8 = New-Object System.Text.UTF8Encoding $false
  $upgradeBody = [System.IO.File]::ReadAllText($upgradeScriptPath, $utf8)
  Write-InstallerLine 'Запуск mosdns-upgrade на VM/LXC.'
  Invoke-NodeCommand -Body ($exports + "`n" + $upgradeBody) -TimeoutSec 300 -Live | Out-Null

  if ($script:Cfg['RemoteDryRun']) {
    Add-Check -Name 'Обновление' -Value "dry-run на $($script:Cfg['PveHost']) (без изменений)" -Status 'OK'
    return
  }
  Add-Check -Name 'Обновление' -Value "mosdns-upgrade выполнен ($($script:Cfg['PveHost']))" -Status 'OK'
  Invoke-GuestVerify
}

function Invoke-Install {
  Resolve-InstallerSetting
  $preview = $false
  if ($DryRun) { $preview = $true }
  if ($WhatIfPreference) { $preview = $true }
  if ($preview) {
    Show-Plan
    return
  }
  Initialize-Transport
  if ($script:Cfg['Mode'] -eq 'Upgrade') {
    $targets = @($script:Cfg['TargetHosts'])
    $pkg = New-UpgradeKitArchive
    Write-InstallerLine "Архив комплекта подготовлен (SHA-256: $($pkg.Sha256))."
    Add-Check -Name 'SHA-256 архива' -Value ($pkg.Sha256.Substring(0, 16) + '...') -Status 'OK'
    for ($i = 0; $i -lt $targets.Count; $i++) {
      $target = $targets[$i]
      $script:Cfg['PveHost'] = $target
      $script:UploadPath = ''
      $script:RemotePromoted = $false
      if ($targets.Count -gt 1) {
        Write-InstallerLine "Шаг rolling-обновления $($i + 1)/$($targets.Count): $target"
      }
      Connect-Node
      try {
        Invoke-GuestUpgrade -Package $pkg -HostLabel $target
      }
      finally {
        if (-not [string]::IsNullOrWhiteSpace($script:UploadPath) -and $script:UploadPath -match '^/tmp/mosdns-pve-upgrade\.[A-Za-z0-9._-]+$') {
          try { Invoke-NodeCommand -Body "rm -rf -- '$($script:UploadPath)'" -TimeoutSec 15 -AsUser -AllowFail | Out-Null }
          catch { Write-Verbose 'Не удалось удалить временный каталог загрузки на узле.' }
          $script:UploadPath = ''
        }
        Close-NodeSession
      }
    }
    return
  }
  Connect-Node
  Assert-NodeReady
  Initialize-StageDirectory
  Copy-KitToStage
  Write-InstallerLine 'Копирование комплекта на узел.'
  Send-StageToNode
  $cfg = $script:Cfg
  if ($cfg['Mode'] -eq 'Vm') {
    Invoke-VmProvision
    Wait-GuestAgent
    Invoke-CloudInitWait
    $address = Get-VmAddress
    Invoke-ServiceCheck -Kind 'vm'
    Invoke-ApiCheck -Kind 'vm'
    Invoke-NameLookup -Kind 'vm' -Address $address -NetMode 'virtio'
    Invoke-NodeCommand -Body "qm set '$($cfg['Vmid'])' --onboot 1" | Out-Null
    Add-Check -Name 'Автозапуск VM' -Value 'включён' -Status 'OK'
  }
  else {
    $net = Invoke-LxcProvision
    Invoke-ServiceCheck -Kind 'lxc'
    Invoke-ApiCheck -Kind 'lxc'
    Invoke-NameLookup -Kind 'lxc' -Address $cfg['Ip'] -NetMode $net
    Invoke-NodeCommand -Body "pct set '$($cfg['Vmid'])' --onboot 1" | Out-Null
    Add-Check -Name 'Автозапуск LXC' -Value 'включён' -Status 'OK'
  }
  if ($cfg.ContainsKey('CleanRemoteStaging') -and $cfg['CleanRemoteStaging']) {
    if ($script:RemoteFinal -match '^/root/mosdns-pve-install-[0-9]{14}-[0-9a-f]{32}$') {
      Invoke-NodeCommand -Body "rm -rf -- '$($script:RemoteFinal)'" -TimeoutSec 15 -AllowFail | Out-Null
      Add-Check -Name 'Временные файлы PVE' -Value 'очищены (-CleanRemoteStaging)' -Status 'OK'
    }
  }
  else {
    Write-InstallerLine "Каталог на узле оставлен для повторного запуска: $($script:RemoteFinal)"
  }
}

$failed = $false
try {
  Invoke-Install
}
catch {
  $failed = $true
  $message = $_.Exception.Message
  if ([string]::IsNullOrWhiteSpace($message)) { $message = 'Неизвестная ошибка установщика.' }
  Write-InstallerLine $message 'Fail'
  Add-Check -Name 'Установка' -Value (Get-TailText $message 400) -Status 'ОШИБКА'
}
finally {
  if (-not $script:RemotePromoted -and -not [string]::IsNullOrWhiteSpace($script:UploadPath)) {
    $cleanSudoTmp = ($script:UploadPath -match '^/tmp/mosdns-pve-(upload|upgrade)\.[A-Za-z0-9._-]+$' -and ($script:UseSudo -or $script:Cfg['Mode'] -eq 'Upgrade'))
    $cleanRootTmp = ($script:UploadCreated -and -not $script:UseSudo -and $script:UploadPath -match '^/root/mosdns-pve-install-[0-9]{14}-[0-9a-f]{32}$')
    if ($cleanSudoTmp -or $cleanRootTmp) {
      try { Invoke-NodeCommand -Body "rm -rf -- '$($script:UploadPath)'" -TimeoutSec 15 -AsUser -AllowFail | Out-Null }
      catch { Write-Verbose 'Не удалось удалить временный каталог загрузки на узле.' }
    }
  }
  Close-NodeSession
  Clear-InstallerSecret
  Clear-StageDirectory
}

foreach ($row in $script:Checks) {
  if ($row.Статус -eq 'ОШИБКА') { $failed = $true }
}
if ($failed) { $script:ExitCode = 1 }
Show-ResultTable
if ($failed) {
  Write-InstallerLine 'Есть ошибки.' 'Fail'
}
exit $script:ExitCode
