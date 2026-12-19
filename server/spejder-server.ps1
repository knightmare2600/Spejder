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
#   onboard   Coloured, framed text UI: list received inventory, classify each node,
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
# 0.5.0 - Polish the text UI (no new modules; .NET BCL only). Colour is now
#          auto-disabled when output is redirected or NO_COLOR is set. onboard
#          gains a framed banner, a cleared-screen redraw with a persistent
#          status line, a per-node status glyph, and single-keypress action
#          selection (with a line-input fallback when stdin is redirected).
#          serve gains a banner and a running received-counter. Logic,
#          classification and iPXE stanzas unchanged.
#          Also fixed a pre-existing multi-node bug: Get-Inventory accumulated
#          with "+=" inside a ForEach-Object child scope, merging every file
#          into one array-valued node; rewritten with a foreach keyword loop.
# 0.6.0 - onboard: arrow-key (and j/k) navigation of the node list, with the
#          action keys acting on the highlighted node. Keys are case-insensitive
#          (c == C). A redirected / non-interactive stdin falls back to the
#          type-the-number flow. Action handling is shared between both paths.
# 0.7.0 - Show RAM in each node card. Read from the memory_total_kib field
#          (hwcollect >= 0.3.0), falling back to summing dmidecode memory
#          devices for older inventory. Display only - the classification
#          heuristic is deliberately unchanged and does not consider RAM.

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

# Colour is on unless output is redirected (a pipe/file) or NO_COLOR is set -
# so logs captured to a file stay clean and the honour the NO_COLOR convention.
$script:UseColor = $true
try { if ([Console]::IsOutputRedirected) { $script:UseColor = $false } } catch { }
if ($env:NO_COLOR) { $script:UseColor = $false }
function Paint { param([string]$Seq) if ($script:UseColor) { $Seq } else { '' } }

$CY = Paint "$ESC[38;5;37m"   # Cyan   - information
$GR = Paint "$ESC[38;5;64m"   # Green  - success / ok
$YL = Paint "$ESC[38;5;136m"  # Yellow - warning / prompt
$OR = Paint "$ESC[38;5;166m"  # Orange - non-fatal notice
$RD = Paint "$ESC[38;5;160m"  # Red    - error / fatal
$BO = Paint "$ESC[1m"         # Bold
$DM = Paint "$ESC[2m"         # Dim    - secondary text (paths, hints)
$RV = Paint "$ESC[7m"         # Reverse - the selected row in the node list
$RS = Paint "$ESC[0m"         # Reset

# Formatters return the coloured string; writers print it. Splitting the two
# lets onboard stash a result in a status line and redraw it after a clear.
function Fmt-Info   { param($m) "$CY[INFO]$RS    $m" }
function Fmt-Ok     { param($m) "$GR[OK]$RS      $m" }
function Fmt-Warn   { param($m) "$YL[WARN]$RS    $m" }
function Fmt-Notice { param($m) "$OR[NOTICE]$RS  $m" }
function Fmt-Err    { param($m) "$RD[ERROR]$RS   $m" }
function Write-Info   { param($m) Write-Host (Fmt-Info   $m) }
function Write-Ok     { param($m) Write-Host (Fmt-Ok     $m) }
function Write-Warn   { param($m) Write-Host (Fmt-Warn   $m) }
function Write-Notice { param($m) Write-Host (Fmt-Notice $m) }
function Write-Err    { param($m) Write-Host (Fmt-Err    $m) }

##############################################################################
# Terminal / TUI helpers - BCL only, no modules and no raw-screen control.
# Line input is kept for multi-character entry (node numbers, profiles); only
# the single-choice action menu reads a keypress, and that falls back to a line
# read when stdin is redirected or the host has no key reader.
##############################################################################

function Get-TuiWidth {
  $w = 80
  try { $cw = [Console]::WindowWidth; if ($cw -ge 40) { $w = $cw } } catch { }
  if ($w -gt 100) { $w = 100 }
  return $w
}

function Clear-Tui {
  # Only clear a real screen; skip when redirected (would litter a captured log).
  $redir = $true
  try { $redir = [Console]::IsOutputRedirected } catch { }
  if ($redir) { return }
  try { Write-Host -NoNewline "$ESC[2J$ESC[3J$ESC[H" } catch { }
}

function Write-Banner {
  param([string]$Title)
  $w = Get-TuiWidth
  $inner = $w - 2
  $pad = $inner - 1 - $Title.Length
  if ($pad -lt 0) { $pad = 0 }
  Write-Host ("$CY{0}$RS" -f ('┌' + ('─' * $inner) + '┐'))
  Write-Host ("$CY│$RS $BO{0}$RS{1}$CY│$RS" -f $Title, (' ' * $pad))
  Write-Host ("$CY{0}$RS" -f ('└' + ('─' * $inner) + '┘'))
}

function Write-Rule {
  Write-Host ("$DM{0}$RS" -f ('─' * (Get-TuiWidth)))
}

function Read-MenuKey {
  # Single keypress for a one-of-N menu. Falls back to a line read when stdin is
  # redirected or ReadKey is unavailable. Returns the lowercased character, or
  # '' for Enter (treated as quit by the caller).
  param([string]$Prompt, [string[]]$Valid)
  $canKey = $true
  try { if ([Console]::IsInputRedirected) { $canKey = $false } } catch { $canKey = $false }
  Write-Host -NoNewline "$YL$Prompt$RS "
  if ($canKey) {
    try {
      while ($true) {
        $k = [Console]::ReadKey($true)
        if ($k.Key -eq 'Enter') { Write-Host ''; return '' }
        $ch = ([string]$k.KeyChar).ToLower()
        if ($Valid -contains $ch) { Write-Host $ch; return $ch }
        # ignore any other key
      }
    }
    catch {
      # no console key reader - fall through to a line read
    }
  }
  $line = [Console]::In.ReadLine()
  if ($null -eq $line) { return 'q' }
  return $line.Trim().ToLower()
}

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

function Get-DmiMemoryBytes {
  # Fallback RAM source: sum the installed "Memory Device" sizes in a dmidecode
  # dump. Used only when the clean memory_total_kib field is absent (older
  # inventory collected before hwcollect 0.3.0). "No Module Installed" slots do
  # not match the digits pattern and are skipped.
  param([string]$Text)
  if (-not $Text) { return [long]0 }
  $total = [long]0
  $inMem = $false
  foreach ($line in ($Text -split "`n")) {
    if ($line -and ($line -notmatch '^[\t ]')) {
      $inMem = ($line.Trim() -ieq 'Memory Device')
      continue
    }
    if ($inMem) {
      $s = $line.Trim()
      if ($s -match '^(?i)Size:\s*(\d+)\s*(KB|MB|GB|TB)\b') {
        $n = [double]$Matches[1]
        switch ($Matches[2].ToUpper()) {
          'KB' { $total += [long]($n * 1KB) }
          'MB' { $total += [long]($n * 1MB) }
          'GB' { $total += [long]($n * 1GB) }
          'TB' { $total += [long]($n * 1TB) }
        }
      }
    }
  }
  return $total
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
  # RAM: prefer the clean memory_total_kib field (hwcollect >= 0.3.0); fall back
  # to summing dmidecode memory devices for inventory collected before that.
  $memKib = $Facts.memory_total_kib
  if ($null -ne $memKib -and ([double]$memKib) -gt 0) {
    $memBytes = [long]([double]$memKib * 1KB)
  }
  else {
    $memBytes = Get-DmiMemoryBytes $dmi
  }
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
    MemBytes  = $memBytes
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
  $script:Received++
  $stamp = (Get-Date).ToString('HH:mm:ss')
  Write-Ok ("$DM{0}$RS  #{1}  from {2} -> {3}  (hostname: {4})" -f $stamp, $script:Received, $remote, "$mac.json", $hostName)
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
  $script:Received = 0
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

  Clear-Tui
  Write-Banner 'SPEJDER INGEST'
  Write-Host ''
  Write-Info "Listening on $BO`http://${ListenIP}:$Port/inventory$RS  ($DM`interface: $iface$RS)"
  Write-Info "Writing to  $DM$InventoryDir$RS"
  Write-Info 'Scouts: run spejder-report.sh on each booted box and point it here.'
  Write-Info 'Press Ctrl-C to stop when onboarding is done.'
  Write-Rule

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
  if (-not (Test-Path -LiteralPath $Dir)) { return @() }
  $files = @(Get-ChildItem -LiteralPath $Dir -Filter '*.json' | Sort-Object Name)
  # A foreach KEYWORD loop shares this function's scope, so the emitted objects
  # are collected correctly. (ForEach-Object runs its block in a child scope,
  # where "$nodes += ..." does not accumulate into the caller - which silently
  # merged every file into one array-valued node.)
  $nodes = foreach ($f in $files) {
    try {
      $facts = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
      Write-Notice "Skipping unreadable $($f.Name)"
      continue
    }
    $summ = Get-Summary $facts
    [pscustomobject]@{
      Mac     = $f.BaseName
      Summary = $summ
      Class   = (Get-Classification $summ)
    }
  }
  return @($nodes)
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
  param([int]$Index, $Node, [bool]$Selected)
  $s = $Node.Summary
  $cls = $Node.Class
  $set = Test-Autodeploy $Node.Mac
  # Status glyph: green = armed, cyan = a profile is suggested, dim = no match.
  $dot = if ($set) { "$GR●$RS" } elseif ($cls.Key) { "$CY●$RS" } else { "$DM●$RS" }
  $flag = if ($set) { "   $GR[autodeploy set]$RS" } else { '' }
  $label = if ($cls.Key) { $script:ProfileLabels[$cls.Key] } else { 'none' }
  $disks = if ($s.DiskCount) { "$($s.DiskCount)x ($(Format-Capacity $s.DiskBytes))" } else { 'none' }
  $ram = if ($s.MemBytes -gt 0) { Format-Capacity $s.MemBytes } else { '?' }
  $bmc = if ($s.Bmc) { "${GR}yes${RS}" } else { "${DM}no${RS}" }
  $cpu = if ($s.Cpu) { $s.Cpu } else { '?' }
  $vendor = if ($s.Vendor) { $s.Vendor } else { '?' }

  # The selected row gets a ▸ marker and a reverse-video MAC so it reads at a
  # glance; unselected rows are indented to line up under it.
  if ($Selected) {
    $head = "$BO▸$RS $dot  $BO{0,2}$RS  $RV {1} $RS$flag"
  }
  else {
    $head = "  $dot  $BO{0,2}$RS  $CY{1}$RS$flag"
  }
  Write-Host ($head -f $Index, $Node.Mac)
  Write-Host ("        {0} {1}" -f $vendor, $s.Product).TrimEnd()
  Write-Host ("        CPU: {0}   RAM: {1}   NICs: {2}   Disks: {3}   BMC: {4}" -f $cpu, $ram, $s.Nics, $disks, $bmc)
  Write-Host ("        {0}→ Suggested:{1} {2}  {3}— {4}{5}" -f $YL, $RS, $label, $DM, $cls.Reason, $RS)
  Write-Host ''
}

function Select-Profile {
  $keys = @($script:ProfileLabels.Keys)
  Write-Host ''
  Write-Host "$BO  Choose a profile:$RS"
  for ($i = 0; $i -lt $keys.Count; $i++) {
    Write-Host ("    {0}{1}{2}) {3}" -f "$BO$CY", ($i + 1), $RS, $script:ProfileLabels[$keys[$i]])
  }
  Write-Host ("    {0}0{1}) cancel" -f "$BO$CY", $RS)
  $sel = Ask '  Profile'
  if ($sel -notmatch '^\d+$') { return $null }
  $n = [int]$sel
  if ($n -eq 0 -or $n -gt $keys.Count) { return $null }
  return $keys[$n - 1]
}

# Write-/Remove- return the status line(s) for onboard to stash and redraw,
# rather than printing directly (a clear would otherwise wipe the result).
function Write-AutodeployFile {
  param([string]$Mac, [string]$Key)
  New-Item -ItemType Directory -Path $AutodeployDir -Force | Out-Null
  $dest = Join-Path $AutodeployDir "$Mac.ipxe"
  # utf8NoBOM is mandatory: a BOM before '#!ipxe' breaks iPXE script parsing.
  Set-Content -LiteralPath $dest -Value (Get-AutodeployBody $Mac $Key) -Encoding utf8NoBOM -NoNewline
  return @(
    (Fmt-Ok "Wrote $dest"),
    (Fmt-Notice 'That box will deploy on its NEXT PXE boot. Remove it (option R) once it is installed.')
  )
}

function Remove-AutodeployFile {
  param([string]$Mac)
  $dest = Join-Path $AutodeployDir "$Mac.ipxe"
  if (Test-Path -LiteralPath $dest) {
    Remove-Item -LiteralPath $dest
    return @((Fmt-Ok "Removed $dest - box will fall through to the normal menu / local disk."))
  }
  return @((Fmt-Warn "No autodeploy file for $Mac to remove."))
}

function Read-NavKey {
  # One keystroke for the interactive node list, mapped to a token:
  # up / down / c / p / r / q. Arrow keys are decoded by .NET's console driver
  # on every platform; j/k mirror them; Esc maps to q. All letters are taken
  # lowercased, so 'c' and 'C' are the same. Any other key returns '' (ignored).
  $k = [Console]::ReadKey($true)
  switch ($k.Key) {
    'UpArrow'   { return 'up' }
    'DownArrow' { return 'down' }
    'Escape'    { return 'q' }
    default {
      $ch = ([string]$k.KeyChar).ToLower()
      if ($ch -eq 'k') { return 'up' }
      if ($ch -eq 'j') { return 'down' }
      if (@('c', 'p', 'r', 'q') -contains $ch) { return $ch }
      return ''
    }
  }
}

function Invoke-NodeAction {
  # Run action c/p/r against one node; return status line(s) for the redraw.
  param([string]$Action, $Node)
  if ($Action -eq 'r') { return @(Remove-AutodeployFile $Node.Mac) }
  $profile = Select-Profile
  if (-not $profile) { return @((Fmt-Notice 'Cancelled.')) }
  if ($Action -eq 'c') { return @(Write-AutodeployFile $Node.Mac $profile) }
  # print: show the stanza and pause so it survives the next redraw
  Write-Host ''
  Write-Rule
  Write-Host ("$CY  autodeploy/{0}.ipxe$RS" -f $Node.Mac)
  Write-Rule
  Write-Host (Get-AutodeployBody $Node.Mac $profile)
  Write-Rule
  [void](Ask 'Press Enter to continue')
  return @()
}

function Show-OnboardHeader {
  param($Nodes, [int]$Cursor, [string[]]$Status, [string]$Hint)
  Clear-Tui
  Write-Banner 'SPEJDER ONBOARDING'
  Write-Host ("$DM inventory : {0}$RS" -f $InventoryDir)
  Write-Host ("$DM autodeploy: {0}$RS" -f $AutodeployDir)
  Write-Host ''
  if ($Nodes.Count -eq 0) {
    Write-Warn "No inventory received yet - run 'spejder-server.ps1 serve' and report from the scouts first."
    Write-Host ''
  }
  else {
    for ($i = 0; $i -lt $Nodes.Count; $i++) {
      Show-Node ($i + 1) $Nodes[$i] ($i -eq $Cursor)
    }
  }
  Write-Rule
  Write-Host $Hint
  Write-Rule
  if ($Status.Count) {
    Write-Host ''
    foreach ($line in $Status) { Write-Host $line }
  }
  Write-Host ''
}

function Invoke-OnboardInteractive {
  # Arrow-key (or j/k) navigation of the node list; the action keys act on the
  # highlighted node. Used when a real console key reader is available.
  $cursor = 0
  $status = @()
  $hint = (" {0}↑/↓{1} move    {0}C{1} create    {0}P{1} print    {0}R{1} remove    {0}Q{1} quit" -f "$BO$CY", $RS)
  while ($true) {
    $nodes = @(Get-Inventory $InventoryDir)
    if ($nodes.Count -eq 0) { $cursor = 0 }
    elseif ($cursor -ge $nodes.Count) { $cursor = $nodes.Count - 1 }
    elseif ($cursor -lt 0) { $cursor = 0 }
    Show-OnboardHeader -Nodes $nodes -Cursor $cursor -Status $status -Hint $hint
    $status = @()
    $key = Read-NavKey
    switch ($key) {
      'up'   { if ($nodes.Count) { $cursor = ($cursor - 1 + $nodes.Count) % $nodes.Count } }
      'down' { if ($nodes.Count) { $cursor = ($cursor + 1) % $nodes.Count } }
      'q'    { Write-Host ''; Write-Ok 'Done.'; return }
      { @('c', 'p', 'r') -contains $_ } {
        if ($nodes.Count) { $status = @(Invoke-NodeAction $key $nodes[$cursor]) }
        else { $status = @((Fmt-Warn 'Nothing to act on yet.')) }
      }
      default { }
    }
  }
}

function Invoke-OnboardLineInput {
  # Fallback for a redirected / non-interactive stdin: type an action key, then
  # a node number. Keys are case-insensitive (Read-MenuKey lowercases them).
  $status = @()
  $hint = (" {0}[C]{1} create/replace    {0}[P]{1} print stanza    {0}[R]{1} remove    {0}[Q]{1} quit" -f "$BO$CY", $RS)
  while ($true) {
    $nodes = @(Get-Inventory $InventoryDir)
    Show-OnboardHeader -Nodes $nodes -Cursor -1 -Status $status -Hint $hint
    $status = @()
    $action = Read-MenuKey 'Action' @('c', 'p', 'r', 'q')
    if ($action -eq 'q' -or $action -eq '') { Write-Host ''; Write-Ok 'Done.'; return }
    if ($action -notin @('c', 'p', 'r')) { $status = @((Fmt-Warn 'Unknown action.')); continue }
    if ($nodes.Count -eq 0) { $status = @((Fmt-Warn 'Nothing to act on yet.')); continue }
    $sel = Ask ("Node number (1-{0})" -f $nodes.Count)
    if ($sel -notmatch '^\d+$' -or [int]$sel -lt 1 -or [int]$sel -gt $nodes.Count) {
      $status = @((Fmt-Warn 'Not a valid node number.'))
      continue
    }
    $status = @(Invoke-NodeAction $action $nodes[[int]$sel - 1])
  }
}

function Invoke-Onboard {
  $canKeys = $false
  try { $canKeys = (-not [Console]::IsInputRedirected) } catch { $canKeys = $false }
  if ($canKeys) { Invoke-OnboardInteractive } else { Invoke-OnboardLineInput }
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
