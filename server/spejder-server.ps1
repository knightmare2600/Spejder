#!/usr/bin/env pwsh
# spejder-server.ps1 - Ingest + onboarding applet for the Spejder provisioning runtime
#
# Runs on the OPERATOR / build-environment host (macOS, Linux or Windows), under
# PowerShell Core - the one runtime the estate standardises on everywhere, so a
# single cross-platform script serves all three with no per-platform variants
# and no Python dependency to chase onto the Windows boxes.
#
# (The appliance-side scripts - hwcollect.sh, spejder-report.sh - stay bash:
# they run only inside the Linux initramfs, a single platform, and pwsh Core
# has no business being dragged into a minimal stateless image.)
#
# Two modes:
#   serve     Receive hardware inventory JSON posted by booted Spejder scouts
#             and drop each as inventory/<MAC>.json in the repo (gitignored).
#
#   onboard   Plain-ANSI text UI: list received inventory, classify each node,
#             and OFFER to write (or print) a per-MAC iPXE autodeploy stanza
#             into the boot web root's autodeploy/ directory, or remove one
#             again when a box is finished.
#
# No external modules; .NET BCL only (System.Net.Sockets.TcpListener, ConvertFrom-Json).
#
# Nothing happens to a machine without the operator choosing it. There is no
# autonomous handoff and no automatic cleanup: creating and removing autodeploy
# files are both explicit menu actions.
#
# Version history:
# 0.1.0 - Initial Python version (serve + onboard). [history preserved]
# 0.2.0 - Port to PowerShell Core, replacing the Python implementation, to match
#          the estate's cross-platform pwsh build environment. Behaviour,
#          classification heuristic and iPXE stanzas unchanged. Windows
#          HttpListener URL-ACL guidance added.
# 0.3.0 - serve now requires -ListenIP and binds a single validated local
#          interface instead of all interfaces (-BindAddress '+'). Removed the
#          Windows-specific URL-ACL messaging in favour of a generic bind-failure
#          handler. -ListenIP is checked against this host's IPv4 addresses.
# 0.4.0 - Replace HttpListener with a raw TcpListener socket + minimal HTTP
#          reader/writer. HttpListener routes through Windows http.sys, which
#          demands a URL-ACL reservation even on high ports (confirmed live:
#          "Access is denied" binding an explicit LAN IP). A plain socket binds
#          as an ordinary user on every OS. Honours Expect: 100-continue; the
#          client's remote address now logs correctly.
# 0.4.1 - Cosmetic: drop the stray trailing slash from the "Writing to" startup
#          line so the displayed path is not mixed-separator on Windows.

param(
  [Parameter(Position = 0)]
  [ValidateSet('serve', 'onboard')]
  [string]$Mode,

  # serve: the local IPv4 to listen on. Required, and validated against this
  # host's interfaces - the ingestor binds one interface, never all of them.
  [string]$ListenIP,
  [int]$Port = 8080,
  [string]$InventoryDir,
  [string]$AutodeployDir
)

# Defensive-by-absence: do NOT enable StrictMode - missing JSON properties must
# read as $null (matching the former Python .get()), not throw.

##############################################################################
# Solarized dark palette - chosen for deuteranopes (red/green colourblind),
# matching hwcollect.sh / spejder-report.sh exactly.
##############################################################################
$ESC = [char]27
$CY = "$ESC[38;5;37m"   # Cyan   - information
$GR = "$ESC[38;5;64m"   # Green  - success / ok
$YL = "$ESC[38;5;136m"  # Yellow - warning / prompt
$OR = "$ESC[38;5;166m"  # Orange - non-fatal notice
$RD = "$ESC[38;5;160m"  # Red    - error / fatal
$BO = "$ESC[1m"         # Bold
$RS = "$ESC[0m"         # Reset

function Write-Info   { param($m) Write-Host "$CY[INFO]$RS    $m" }
function Write-Ok     { param($m) Write-Host "$GR[OK]$RS      $m" }
function Write-Warn   { param($m) Write-Host "$YL[WARN]$RS    $m" }
function Write-Notice { param($m) Write-Host "$OR[NOTICE]$RS  $m" }
function Write-Err    { param($m) Write-Host "$RD[ERROR]$RS   $m" }

##############################################################################
# Defaults that depend on the script location
##############################################################################
if (-not $InventoryDir) {
  $InventoryDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'inventory'
}
if (-not $AutodeployDir) {
  $AutodeployDir = Join-Path $PSScriptRoot 'autodeploy'
}

# A MAC in hexhyp form (00-0c-29-be-ef-69) and nothing else - this is both the
# inventory filename stem and the ${mac:hexhyp} the boot menu chains on.
$MacPattern = '^[0-9a-f]{2}(-[0-9a-f]{2}){5}$'

function Get-SafeMac {
  param($Raw)
  if (-not $Raw) { return $null }
  $mac = $Raw.ToString().Trim().ToLower() -replace ':', '-'
  if ($mac -match $MacPattern) { return $mac }
  return $null
}

##############################################################################
# Autodeploy stanza templates
#
# Copied verbatim from example_music_infra bootstrap/web/menu.ipxe so the logic
# is not reinvented. menu.ipxe sets ${boot-url}, ${arch} and ${site-prefix}
# before it chains autodeploy/${mac:hexhyp}.ipxe (line ~553), and the chained
# script inherits that variable scope - so these stanzas use them directly.
#
# Single-quoted here-strings keep the iPXE ${...} tokens literal (no PowerShell
# interpolation).
##############################################################################

$script:ProfileLabels = [ordered]@{
  klargoring = 'Proxmox VE   (Projekt klargoring)'
  saekkevogn = 'Proxmox Backup Server (Projekt Saekkevogn)'
  pfsense    = 'pfSense CE 2.7.2'
  localboot  = 'Boot local disk (installed box)'
}

function Get-StanzaBody {
  param([string]$Key)
  switch ($Key) {
    'klargoring' {
      return @'
iseq ${arch} arm64 && goto arm64 || goto amd64

:amd64
kernel ${boot-url}/proxmox/klargoring/amd64/vmlinuz toml_url=${boot-url}/proxmox/${site-prefix}-answer.toml toml_url_degraded=${boot-url}/proxmox/${site-prefix}-degraded.toml confirm-wipe no-reboot
initrd ${boot-url}/proxmox/klargoring/amd64/installer-initrd.img
boot

:arm64
kernel ${boot-url}/proxmox/klargoring/arm64/vmlinuz-arm64 toml_url=${boot-url}/proxmox/${site-prefix}-answer.toml toml_url_degraded=${boot-url}/proxmox/${site-prefix}-degraded.toml confirm-wipe no-reboot
initrd ${boot-url}/proxmox/klargoring/arm64/installer-initrd-arm64.img
boot
'@
    }
    'saekkevogn' {
      return @'
iseq ${arch} arm64 && goto arm64 || goto amd64

:amd64
kernel ${boot-url}/proxmox/saekkevogn/amd64/vmlinuz toml_url=${boot-url}/proxmox/${site-prefix}-answer.toml toml_url_degraded=${boot-url}/proxmox/${site-prefix}-degraded.toml confirm-wipe no-reboot
initrd ${boot-url}/proxmox/saekkevogn/amd64/installer-initrd.img
boot

:arm64
kernel ${boot-url}/proxmox/saekkevogn/arm64/vmlinuz-arm64 toml_url=${boot-url}/proxmox/${site-prefix}-answer.toml toml_url_degraded=${boot-url}/proxmox/${site-prefix}-degraded.toml confirm-wipe no-reboot
initrd ${boot-url}/proxmox/saekkevogn/arm64/installer-initrd-arm64.img
boot
'@
    }
    'pfsense' {
      return @'
iseq ${arch} arm64 && echo pfSense is amd64 only && sleep 5 && exit ||
sanboot --no-describe ${boot-url}/pfsense/2.7.2-CE/boot.iso || exit
'@
    }
    'localboot' {
      return @'
sanboot --no-describe --drive 0x80 || exit
'@
    }
    default { return '' }
  }
}

function Get-AutodeployBody {
  param([string]$Mac, [string]$Key)
  $label = $script:ProfileLabels[$Key]
  $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
  # Double-quoted here-string: $Mac/$label/$stamp interpolate; the iPXE ${...}
  # tokens in the comment are escaped with a backtick to stay literal.
  $header = @"
#!ipxe
# Spejder autodeploy - MAC $Mac - profile: $label
# Generated $stamp by spejder-server.ps1.
# Chained from menu.ipxe (autodeploy/`${mac:hexhyp}.ipxe); inherits
# `${boot-url} `${arch} `${site-prefix}. REMOVE this file once the box is
# installed, or it will redeploy on the next PXE boot.

"@
  return $header + (Get-StanzaBody $Key)
}

##############################################################################
# Inventory parsing + classification
#
# Defensive throughout - hwcollect emits empty fields for absent hardware or
# missing tools rather than aborting, so every accessor tolerates missing data.
##############################################################################

function Get-DmiField {
  param([string]$Text, [string]$Section, [string]$Key)
  $inSection = $false
  foreach ($line in ($Text -split "`n")) {
    if ($line -and ($line -notmatch '^[\t ]')) {
      $inSection = $line.ToLower().Contains($Section.ToLower())
      continue
    }
    if ($inSection) {
      $s = $line.Trim()
      if ($s.ToLower().StartsWith($Key.ToLower() + ':')) {
        return $s.Substring($s.IndexOf(':') + 1).Trim()
      }
    }
  }
  return ''
}

function Get-NicCount {
  param($Facts)
  $net = $Facts.network
  if ($null -eq $net) { return 0 }
  $n = 0
  foreach ($iface in $net) {
    if ($iface.link_type -eq 'loopback') { continue }
    if ($iface.address) { $n++ }
  }
  return $n
}

function Convert-Size {
  param($Value)
  if ($null -eq $Value) { return [long]0 }
  if ($Value -is [int] -or $Value -is [long] -or $Value -is [double]) {
    return [long]$Value
  }
  $str = $Value.ToString().Trim()
  if (-not $str) { return [long]0 }
  $mult = @{ 'K' = 1KB; 'M' = 1MB; 'G' = 1GB; 'T' = 1TB; 'P' = 1PB }
  $last = $str.Substring($str.Length - 1)
  if ($mult.ContainsKey($last)) {
    $num = $str.Substring(0, $str.Length - 1)
    try { return [long]([double]$num * $mult[$last]) } catch { return [long]0 }
  }
  try { return [long]$str } catch { return [long]0 }
}

function Get-DiskSummary {
  param($Facts)
  $bd = $Facts.blockdevices
  $devices = $null
  if ($bd -and $bd.blockdevices) { $devices = $bd.blockdevices }
  if ($null -eq $devices) { return @{ Count = 0; Bytes = [long]0 } }
  $count = 0
  $total = [long]0
  foreach ($d in $devices) {
    if ($d.type -ne 'disk') { continue }
    $count++
    $total += Convert-Size $d.size
  }
  return @{ Count = $count; Bytes = $total }
}

function Format-Capacity {
  param([long]$Bytes)
  $tb = $Bytes / 1TB
  if ($tb -ge 1) { return ('{0:N1} TiB' -f $tb) }
  $gb = $Bytes / 1GB
  return ('{0:N0} GiB' -f $gb)
}

function Get-Summary {
  param($Facts)
  $dmi = [string]$Facts.dmidecode
  $disk = Get-DiskSummary $Facts
  return [pscustomobject]@{
    Hostname  = [string]$Facts.hostname
    Mac       = [string]$Facts.primary_mac
    Ip        = [string]$Facts.primary_ip
    Vendor    = Get-DmiField $dmi 'System Information' 'Manufacturer'
    Product   = Get-DmiField $dmi 'System Information' 'Product Name'
    Serial    = Get-DmiField $dmi 'System Information' 'Serial Number'
    Cpu       = Get-DmiField $dmi 'Processor Information' 'Version'
    Bmc       = [bool]([string]$Facts.ipmi_fru).Trim()
    Nics      = Get-NicCount $Facts
    DiskCount = $disk.Count
    DiskBytes = $disk.Bytes
  }
}

function Get-Classification {
  # Transparent heuristic; the operator always overrides. Returns a hashtable
  # with Key (profile or $null) and a human-readable Reason.
  param($S)
  $tb = $S.DiskBytes / 1TB
  if ($S.Bmc -and $S.DiskCount -ge 4 -and $tb -ge 20) {
    return @{ Key = 'saekkevogn'; Reason = ('BMC present, {0} disks, {1:N0} TiB total - bulk capacity suits a backup server' -f $S.DiskCount, $tb) }
  }
  if ($S.Bmc -and $S.DiskCount -ge 2) {
    return @{ Key = 'klargoring'; Reason = ('BMC present, {0} disks - server-class, suits a Proxmox VE hypervisor' -f $S.DiskCount) }
  }
  if ((-not $S.Bmc) -and $S.Nics -ge 2 -and $tb -lt 2) {
    return @{ Key = 'pfsense'; Reason = ('No BMC, {0} NICs, modest storage - suits an edge firewall' -f $S.Nics) }
  }
  return @{ Key = $null; Reason = 'No strong match - choose a profile by hand' }
}

##############################################################################
# serve mode
##############################################################################

function Read-HttpRequest {
  # Minimal HTTP/1.1 reader over a raw socket stream: request line, headers,
  # then Content-Length bytes of body. Honours Expect: 100-continue. Enough for
  # the scout's one GET and one POST; no chunked transfer is expected (the scout
  # always sends Content-Length).
  param($Stream)
  $headerBytes = [System.Collections.Generic.List[byte]]::new()
  $one = [byte[]]::new(1)
  while ($true) {
    $n = $Stream.Read($one, 0, 1)
    if ($n -le 0) { break }
    $headerBytes.Add($one[0])
    $c = $headerBytes.Count
    if ($c -ge 4 -and
        $headerBytes[$c - 4] -eq 13 -and $headerBytes[$c - 3] -eq 10 -and
        $headerBytes[$c - 2] -eq 13 -and $headerBytes[$c - 1] -eq 10) { break }
  }
  if ($headerBytes.Count -eq 0) { return $null }

  $lines = ([System.Text.Encoding]::ASCII.GetString($headerBytes.ToArray())) -split "`r`n"
  $parts = $lines[0] -split '\s+'
  $method = if ($parts.Count -ge 1) { $parts[0] } else { '' }
  $path = if ($parts.Count -ge 2) { $parts[1] } else { '' }

  $contentLength = 0
  $expectContinue = $false
  foreach ($line in $lines) {
    if ($line -match '^(?i)content-length:\s*(\d+)') { $contentLength = [int]$Matches[1] }
    elseif ($line -match '^(?i)expect:\s*100-continue') { $expectContinue = $true }
  }

  if ($contentLength -gt 16MB) {
    return @{ Method = $method; Path = $path; Body = ''; ContentLength = $contentLength; TooBig = $true }
  }

  $body = ''
  if ($contentLength -gt 0) {
    if ($expectContinue) {
      $cont = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 100 Continue`r`n`r`n")
      $Stream.Write($cont, 0, $cont.Length)
      $Stream.Flush()
    }
    $bodyBytes = [byte[]]::new($contentLength)
    $read = 0
    while ($read -lt $contentLength) {
      $n = $Stream.Read($bodyBytes, $read, $contentLength - $read)
      if ($n -le 0) { break }
      $read += $n
    }
    $body = [System.Text.Encoding]::UTF8.GetString($bodyBytes, 0, $read)
  }
  return @{ Method = $method; Path = $path; Body = $body; ContentLength = $contentLength; TooBig = $false }
}

function Send-HttpResponse {
  param($Stream, [int]$Code, [string]$Reason, [string]$Text)
  $body = [System.Text.Encoding]::UTF8.GetBytes($Text + "`n")
  $head = "HTTP/1.1 $Code $Reason`r`n" +
          "Content-Type: text/plain; charset=utf-8`r`n" +
          "Content-Length: $($body.Length)`r`n" +
          "Connection: close`r`n`r`n"
  $headBytes = [System.Text.Encoding]::ASCII.GetBytes($head)
  $Stream.Write($headBytes, 0, $headBytes.Length)
  $Stream.Write($body, 0, $body.Length)
  $Stream.Flush()
}

function Invoke-ServeClient {
  param($Client)
  $remote = $Client.Client.RemoteEndPoint.Address
  $stream = $Client.GetStream()
  $stream.ReadTimeout = 10000

  $req = Read-HttpRequest $stream
  if ($null -eq $req) { return }

  if ($req.TooBig) {
    Send-HttpResponse $stream 400 'Bad Request' 'missing or oversized body'
    return
  }

  if ($req.Method -eq 'GET') {
    if ($req.Path -eq '/' -or $req.Path -eq '/health') {
      Send-HttpResponse $stream 200 'OK' 'spejder-server ready'
    }
    else {
      Send-HttpResponse $stream 404 'Not Found' 'not found'
    }
    return
  }

  if ($req.Method -ne 'POST') {
    Send-HttpResponse $stream 405 'Method Not Allowed' 'method not allowed'
    return
  }

  if ($req.Path -ne '/inventory') {
    Send-HttpResponse $stream 404 'Not Found' 'post inventory JSON to /inventory'
    return
  }

  if ($req.ContentLength -le 0) {
    Send-HttpResponse $stream 400 'Bad Request' 'missing or oversized body'
    return
  }

  try {
    $facts = $req.Body | ConvertFrom-Json -ErrorAction Stop
  }
  catch {
    Send-HttpResponse $stream 400 'Bad Request' 'body is not valid JSON'
    Write-Notice "Rejected non-JSON POST from $remote"
    return
  }

  $mac = Get-SafeMac $facts.primary_mac
  if (-not $mac) {
    Send-HttpResponse $stream 400 'Bad Request' 'JSON has no valid primary_mac'
    Write-Notice "Rejected POST with no valid MAC from $remote"
    return
  }

  $dest = Join-Path $InventoryDir "$mac.json"
  $tmp = "$dest.tmp"
  # Write the validated raw body (faithful to the wire) atomically via rename.
  Set-Content -LiteralPath $tmp -Value $req.Body -Encoding utf8NoBOM -NoNewline
  Move-Item -LiteralPath $tmp -Destination $dest -Force

  Send-HttpResponse $stream 200 'OK' "stored $mac.json"
  $hostName = if ($facts.hostname) { $facts.hostname } else { '?' }
  Write-Ok "Received inventory from $remote -> $mac.json  (hostname: $hostName)"
}

function Get-LocalIPv4Map {
  # Returns an ordered map of local IPv4 address -> interface name, for every
  # interface that is Up. Used to validate -ListenIP and to name the interface.
  $map = [ordered]@{}
  foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
    if ($nic.OperationalStatus -ne [System.Net.NetworkInformation.OperationalStatus]::Up) { continue }
    foreach ($ua in $nic.GetIPProperties().UnicastAddresses) {
      if ($ua.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
        $map[$ua.Address.ToString()] = $nic.Name
      }
    }
  }
  return $map
}

function Invoke-Serve {
  $local = Get-LocalIPv4Map

  if (-not $ListenIP) {
    Write-Err 'serve requires -ListenIP <address> - the local IPv4 to listen on.'
    Write-Err 'Available local IPv4 addresses on this host:'
    foreach ($kv in $local.GetEnumerator()) { Write-Err "  $($kv.Key)  ($($kv.Value))" }
    return
  }

  if (-not $local.Contains($ListenIP)) {
    Write-Err "$ListenIP is not a local IPv4 address on this host."
    Write-Err 'Available local IPv4 addresses:'
    foreach ($kv in $local.GetEnumerator()) { Write-Err "  $($kv.Key)  ($($kv.Value))" }
    return
  }

  $iface = $local[$ListenIP]
  New-Item -ItemType Directory -Path $InventoryDir -Force | Out-Null

  # Plain TCP socket - deliberately NOT HttpListener, which routes through the
  # Windows http.sys broker and demands a URL-ACL reservation even on high
  # ports. A socket on 8080 binds as an ordinary user on every OS, no ceremony.
  $ipObj = [System.Net.IPAddress]::Parse($ListenIP)
  $listener = [System.Net.Sockets.TcpListener]::new($ipObj, $Port)
  try {
    $listener.Start()
  }
  catch {
    Write-Err "Could not bind ${ListenIP}:$Port"
    Write-Err $_.Exception.Message
    Write-Err 'Check the IP is local and the port is free.'
    return
  }

  Write-Info "Inventory ingest listening on http://${ListenIP}:$Port/inventory  (interface: $iface)"
  Write-Info "Writing to $InventoryDir"
  Write-Info 'Scouts: run spejder-report.sh on each booted box and point it here.'
  Write-Info 'Press Ctrl-C to stop when onboarding is done.'

  try {
    while ($true) {
      # Async accept with a short wait so Ctrl-C is handled between iterations.
      $task = $listener.AcceptTcpClientAsync()
      while (-not $task.Wait(500)) { }
      $client = $task.Result
      try {
        Invoke-ServeClient $client
      }
      catch {
        Write-Notice "Request error: $($_.Exception.Message)"
      }
      finally {
        $client.Close()
      }
    }
  }
  finally {
    $listener.Stop()
    Write-Host ''
    Write-Ok 'Ingest stopped.'
  }
}

##############################################################################
# onboard mode (plain-ANSI text UI)
##############################################################################

function Get-Inventory {
  param([string]$Dir)
  $nodes = @()
  if (-not (Test-Path $Dir)) { return , $nodes }
  Get-ChildItem -LiteralPath $Dir -Filter '*.json' | Sort-Object Name | ForEach-Object {
    try {
      $facts = Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
      Write-Notice "Skipping unreadable $($_.Name)"
      return
    }
    $summ = Get-Summary $facts
    $nodes += [pscustomobject]@{
      Mac     = $_.BaseName
      Summary = $summ
      Class   = (Get-Classification $summ)
    }
  }
  return , $nodes
}

function Test-Autodeploy {
  param([string]$Mac)
  return (Test-Path -LiteralPath (Join-Path $AutodeployDir "$Mac.ipxe"))
}

function Ask {
  param([string]$Label)
  return (Read-Host "$YL$Label$RS").Trim()
}

function Show-Node {
  param([int]$Index, $Node)
  $s = $Node.Summary
  $cls = $Node.Class
  $flag = if (Test-Autodeploy $Node.Mac) { "$GR[autodeploy set]$RS" } else { '' }
  $label = if ($cls.Key) { $script:ProfileLabels[$cls.Key] } else { 'none' }
  $disks = if ($s.DiskCount) { "$($s.DiskCount)x ($(Format-Capacity $s.DiskBytes))" } else { 'none' }
  $bmc = if ($s.Bmc) { "${GR}yes${RS}" } else { 'no' }
  $cpu = if ($s.Cpu) { $s.Cpu } else { '?' }
  $vendor = if ($s.Vendor) { $s.Vendor } else { '?' }

  Write-Host ("{0}{1,2}{2}  {3}{4}{5}  {6}" -f $BO, $Index, $RS, $CY, $Node.Mac, $RS, $flag)
  Write-Host ("      {0} {1}" -f $vendor, $s.Product).TrimEnd()
  Write-Host ("      CPU: {0}   NICs: {1}   Disks: {2}   BMC: {3}" -f $cpu, $s.Nics, $disks, $bmc)
  Write-Host ("      ${YL}Suggested:${RS} {0}  -  {1}" -f $label, $cls.Reason)
  Write-Host ''
}

function Select-Profile {
  $keys = @($script:ProfileLabels.Keys)
  Write-Host ''
  for ($i = 0; $i -lt $keys.Count; $i++) {
    Write-Host ("  {0}{1}{2}) {3}" -f $BO, ($i + 1), $RS, $script:ProfileLabels[$keys[$i]])
  }
  Write-Host ("  {0}0{1}) cancel" -f $BO, $RS)
  $sel = Ask 'Profile'
  if ($sel -notmatch '^\d+$') { return $null }
  $n = [int]$sel
  if ($n -eq 0 -or $n -gt $keys.Count) { return $null }
  return $keys[$n - 1]
}

function Write-AutodeployFile {
  param([string]$Mac, [string]$Key)
  New-Item -ItemType Directory -Path $AutodeployDir -Force | Out-Null
  $dest = Join-Path $AutodeployDir "$Mac.ipxe"
  # utf8NoBOM is mandatory: a BOM before '#!ipxe' breaks iPXE script parsing.
  Set-Content -LiteralPath $dest -Value (Get-AutodeployBody $Mac $Key) -Encoding utf8NoBOM -NoNewline
  Write-Ok "Wrote $dest"
  Write-Notice 'That box will deploy on its NEXT PXE boot. Remove this file (option R) once it is installed.'
}

function Remove-AutodeployFile {
  param([string]$Mac)
  $dest = Join-Path $AutodeployDir "$Mac.ipxe"
  if (Test-Path -LiteralPath $dest) {
    Remove-Item -LiteralPath $dest
    Write-Ok "Removed $dest - box will fall through to the normal menu / local disk."
  }
  else {
    Write-Warn "No autodeploy file for $Mac to remove."
  }
}

function Invoke-Onboard {
  while ($true) {
    $nodes = @(Get-Inventory $InventoryDir)
    Write-Host ''
    Write-Host "$BO=== Spejder onboarding ===$RS"
    Write-Host "inventory: $InventoryDir"
    Write-Host "autodeploy: $AutodeployDir"
    Write-Host ''
    if ($nodes.Count -eq 0) {
      Write-Warn "No inventory received yet. Run 'spejder-server.ps1 serve' and report from the scouts first."
    }
    else {
      for ($i = 0; $i -lt $nodes.Count; $i++) {
        Show-Node ($i + 1) $nodes[$i]
      }
    }
    Write-Host ("{0}C{1}) create/replace an autodeploy file   {0}P{1}) print a stanza to screen" -f $BO, $RS)
    Write-Host ("{0}R{1}) remove an autodeploy file           {0}Q{1}) quit" -f $BO, $RS)
    $action = (Ask 'Action').ToLower()

    if ($action -eq 'q' -or $action -eq '') {
      Write-Ok 'Done.'
      return
    }
    if ($action -notin @('c', 'p', 'r')) {
      Write-Warn 'Unknown action.'
      continue
    }
    if ($nodes.Count -eq 0) {
      Write-Warn 'Nothing to act on yet.'
      continue
    }

    $sel = Ask ("Node number (1-{0})" -f $nodes.Count)
    if ($sel -notmatch '^\d+$' -or [int]$sel -lt 1 -or [int]$sel -gt $nodes.Count) {
      Write-Warn 'Not a valid node number.'
      continue
    }
    $node = $nodes[[int]$sel - 1]

    if ($action -eq 'r') {
      Remove-AutodeployFile $node.Mac
      continue
    }

    $profile = Select-Profile
    if (-not $profile) {
      Write-Notice 'Cancelled.'
      continue
    }

    if ($action -eq 'c') {
      Write-AutodeployFile $node.Mac $profile
    }
    else {
      Write-Host ''
      Write-Host "$CY----- autodeploy/$($node.Mac).ipxe -----$RS"
      Write-Host (Get-AutodeployBody $node.Mac $profile) -NoNewline
      Write-Host "$CY--------------------------------$RS"
    }
  }
}

##############################################################################
# Entry point
##############################################################################

switch ($Mode) {
  'serve' { Invoke-Serve }
  'onboard' { Invoke-Onboard }
  default {
    Write-Host 'Usage: spejder-server.ps1 <serve|onboard> [options]'
    Write-Host ''
    Write-Host '  serve    -ListenIP <addr> [-Port 8080] [-InventoryDir <path>]'
    Write-Host '  onboard  [-InventoryDir <path>] [-AutodeployDir <path>]'
    exit 2
  }
}
