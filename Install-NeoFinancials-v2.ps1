#Requires -Version 3.0
<#
.SYNOPSIS
  Neo Financials installer (Tomcat 8 + Java 8, Windows Server) - v2, template based.

.WHAT IT DOES
  Works on the Neo folder it sits in (any drive, any folder) that contains Neo_Tomcat, NeoBackups, SQLData and the JDK installer:
    - installs Java 8 on the drive you choose (<drive>:\Java\jdk1.8.0_151)
    - sets the Tomcat HTTP port in server.xml (default 80 = clients use only the server IP)
    - creates the Tomcat Windows service
    - puts the server IP into webapps\NeoFin\Neo.jnlp
    - puts the server IP and company name into webapps\ROOT\index.html and faq.html
    - optionally opens the firewall port
  It does NOT install NeoService or NeoLoggerService, and does not touch any .props file.

.USAGE
  Put the Neo folder anywhere (any drive, any folder) and keep this script and Install-Neo.bat
  inside it. Double-click Install-Neo.bat, or run in an elevated Command Prompt:
    powershell.exe -ExecutionPolicy Bypass -File "<folder>\Install-NeoFinancials-v2.ps1"
  The only drive question is where to install Java.

  Nothing is started until the very end, and only if you say yes.
#>
[CmdletBinding()]
param([string]$TemplatePath)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# CONFIG - edit here if names differ
# ---------------------------------------------------------------------------
$Cfg = @{
    TomcatFolder  = 'Neo_Tomcat'
    ServiceFolder = 'NeoService'
    LoggerFolder  = 'NeoLoggerService'
    WebApp        = 'NeoFin'

    JdkInstallerPattern = 'jdk*.exe'

    JvmMsMB = 512      # Tomcat initial heap MB, 0 = default
    JvmMxMB = 1024     # Tomcat max heap MB,     0 = default
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
function Step($m) { Write-Host ""; Write-Host "==> $m" -ForegroundColor Cyan }
function Ok($m)   { Write-Host "    [OK]   $m" -ForegroundColor Green }
function Warn($m) { Write-Host "    [WARN] $m" -ForegroundColor Yellow }

function Ask([string]$Prompt, [string]$Default) {
    if ($Default) { $a = Read-Host "$Prompt [$Default]" } else { $a = Read-Host $Prompt }
    if ([string]::IsNullOrWhiteSpace($a)) { return $Default }
    return $a.Trim()
}
function AskRequired([string]$Prompt, [string]$Default) {
    do { $v = Ask $Prompt $Default } while ([string]::IsNullOrWhiteSpace($v))
    return $v
}
function AskYesNo([string]$Prompt, [bool]$DefaultYes = $true) {
    $d = if ($DefaultYes) { 'Y/n' } else { 'y/N' }
    $a = Read-Host "$Prompt ($d)"
    if ([string]::IsNullOrWhiteSpace($a)) { return $DefaultYes }
    return $a.Trim().ToLower().StartsWith('y')
}
function Test-PortInUse([int]$Port) {
    return [bool](netstat -ano | Select-String -Pattern "[:\.]$Port\s+.*LISTENING")
}
function Set-PropValue([string]$File, [string]$Key, [string]$Value) {
    if (-not (Test-Path $File)) { Warn "File not found: $File"; return }
    $found = $false
    $pattern = '^(\s*' + [regex]::Escape($Key) + '\s*[=:]\s*).*$'
    $out = foreach ($line in (Get-Content -Path $File)) {
        $m = [regex]::Match($line, $pattern)
        if ($m.Success) { $found = $true; $m.Groups[1].Value + $Value } else { $line }
    }
    if ($found) { Set-Content -Path $File -Value $out -Encoding ASCII; Ok "$([IO.Path]::GetFileName($File)): $Key updated" }
    else { Warn "$([IO.Path]::GetFileName($File)): key '$Key' not found (fix the key names in `$Cfg or edit by hand)" }
}
function Replace-InFile([string]$File, [string]$Old, [string]$New) {
    if (-not (Test-Path $File)) { return }
    $t = [IO.File]::ReadAllText($File)
    if ($t.Contains($Old)) { [IO.File]::WriteAllText($File, $t.Replace($Old, $New)); Ok "$([IO.Path]::GetFileName($File)): '$Old' -> '$New'" }
    else { Warn "$([IO.Path]::GetFileName($File)): '$Old' not found" }
}
function Update-HtmlFile([string]$File, [string]$Ip, [string]$NewName, [string]$OldName) {
    # 1) replaces {{SERVER_IP}} / {{COMPANY_NAME}} placeholders
    # 2) replaces the IP of every URL host written as //x.x.x.x (e.g. href="//10.0.0.5/NeoFin")
    # 3) replaces the old company name text if you gave one
    if (-not (Test-Path $File)) { return }
    Copy-Item $File "$File.bak" -Force
    $orig = [IO.File]::ReadAllText($File)
    $t = $orig.Replace('{{SERVER_IP}}', $Ip).Replace('{{COMPANY_NAME}}', $NewName)
    $ipPattern = '(?<=//)\d{1,3}(?:\.\d{1,3}){3}'
    $ipHits = [regex]::Matches($t, $ipPattern).Count
    $t = [regex]::Replace($t, $ipPattern, $Ip)
    $nameHits = 0
    if ($OldName) {
        $namePattern = [regex]::Escape($OldName)
        $nameHits = [regex]::Matches($t, $namePattern, 'IgnoreCase').Count
        $t = [regex]::Replace($t, $namePattern, $NewName.Replace('$', '$$'), 'IgnoreCase')
    }
    if ($OldName -and $nameHits -eq 0) { Warn "$([IO.Path]::GetFileName($File)): old company name '$OldName' not found in this file" }
    if ($t -ne $orig) {
        [IO.File]::WriteAllText($File, $t)
        Ok "$([IO.Path]::GetFileName($File)): IP links updated: $ipHits, company name replaced: $nameHits (backup: .bak)"
    } else {
        Warn "$([IO.Path]::GetFileName($File)): nothing changed - no //IP links, placeholders or old company name found"
    }
}
function Update-Jnlp([string]$File, [string]$NewIp, [int]$HttpPort) {
    # Neo.jnlp: finds the IP addresses written as //x.x.x.x and replaces the web server's one with the new IP.
    # One IP found -> replaced automatically. Several -> you choose which. With HTTP port 80, ':8080' after the IP is dropped.
    if (-not (Test-Path $File)) { Warn "Neo.jnlp not found: $File"; return }
    Copy-Item $File "$File.bak" -Force
    $t = [IO.File]::ReadAllText($File)
    $found = @([regex]::Matches($t, '(?<=//)\d{1,3}(?:\.\d{1,3}){3}') | ForEach-Object { $_.Value } | Select-Object -Unique)
    if ($found.Count -eq 0) { Warn "Neo.jnlp: no //IP address found - change the address by hand"; return }
    $targets = $found
    if ($found.Count -gt 1) {
        Write-Host "    IP addresses found in Neo.jnlp: $($found -join ', ')"
        $ans = AskRequired "Which one(s) are this web server? (comma separated; they will be replaced with $NewIp)" $found[0]
        $targets = @($ans -split '[,\s]+' | Where-Object { $_ })
    }
    $orig = $t
    foreach ($ip in $targets) { $t = [regex]::Replace($t, '//' + [regex]::Escape($ip) + '(?!\d)', "//$NewIp") }
    # port: with 80 the port is removed from the address, otherwise the chosen port is written
    $hostWithPort = if ($HttpPort -eq 80) { "//$NewIp" } else { "//${NewIp}:$HttpPort" }
    $t = [regex]::Replace($t, '//' + [regex]::Escape($NewIp) + '(?::\d+)?(?=[/"''\s])', $hostWithPort)
    if ($t -ne $orig) { [IO.File]::WriteAllText($File, $t); Ok "Neo.jnlp: $($targets -join ', ') -> $NewIp (backup: Neo.jnlp.bak)" }
    else { Warn "Neo.jnlp: nothing changed (already $NewIp?)" }
}

# ---------------------------------------------------------------------------
# 0. Admin + template
# ---------------------------------------------------------------------------
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "Run this script from an elevated (Run as administrator) PowerShell."
}
Write-Host "=== Neo Financials installer v2 ===" -ForegroundColor White

Step "Locating template"
# No -TemplatePath given: use the folder this script is sitting in (e.g. C:\Neo or E:\Neo)
if (-not $TemplatePath -and $PSScriptRoot -and (Test-Path (Join-Path $PSScriptRoot $Cfg.TomcatFolder))) { $TemplatePath = $PSScriptRoot }
if (-not $TemplatePath) { $TemplatePath = AskRequired "Full path of the Neo folder" "" }
$TemplatePath = $TemplatePath.Trim('"').TrimEnd('\')
if (-not (Test-Path $TemplatePath)) { throw "Template path not found: $TemplatePath" }

$tplTomcat  = Join-Path $TemplatePath $Cfg.TomcatFolder
$jdkInstaller = Get-ChildItem -Path $TemplatePath -Filter $Cfg.JdkInstallerPattern -File -ErrorAction SilentlyContinue | Select-Object -First 1
$tplIndex   = Join-Path $TemplatePath 'index.html'

$missing = @()
if (-not (Test-Path $tplTomcat))  { $missing += $Cfg.TomcatFolder }
if ($missing.Count) { throw "Template is missing: $($missing -join ', ')" }
if (-not $jdkInstaller)          { Warn "No JDK installer in template - an existing JDK folder will be asked for" }
Ok "Template looks good"

# ---------------------------------------------------------------------------
# 1. Questions
# ---------------------------------------------------------------------------
Step "Installation settings"
$disks = @(Get-WmiObject Win32_LogicalDisk -Filter "DriveType=3")
# The Neo folder is wherever this script (and the .bat) sits - any drive, any folder. Nothing is copied.
$neoDir    = $TemplatePath
$tomcatDir = Join-Path $neoDir $Cfg.TomcatFolder
$inPlace   = $true
$drive     = if ($neoDir -match '^[A-Za-z]:') { $neoDir.Substring(0,1).ToUpper() } else { 'C' }
Write-Host "    Neo folder: $neoDir"
if ($neoDir -match '\s') { Warn "The folder path contains spaces - a path without spaces is safer for the Tomcat service" }

do {
    $svcName = AskRequired "Tomcat Windows service name (no spaces)" "Neo_Tomcat"
    $bad = $svcName -match '\s'
    if ($bad) { Warn "No spaces allowed" }
    if (Get-Service -Name $svcName -ErrorAction SilentlyContinue) { Warn "Service $svcName already exists"; $bad = $true }
} while ($bad)
$svcDesc = Ask "Service description" "Tomcat for Neo Financials"

$ips = @()
Get-WmiObject Win32_NetworkAdapterConfiguration -Filter "IPEnabled=true" | ForEach-Object {
    $_.IPAddress | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' } | ForEach-Object { $ips += $_ }
}
if ($ips.Count -gt 1) { Write-Host "    Detected IPs: $($ips -join ', ')" }
$serverIp   = AskRequired "Server IP to use" ($(if ($ips.Count) { $ips[0] } else { "" }))

$httpPort     = [int](Ask "HTTP port (80 = clients use just the server IP, no port)" "80")
if ($httpPort -ne 80 -and (Test-PortInUse $httpPort)) { Warn "Port $httpPort is already in use" }
if ($httpPort -eq 80 -and (Test-PortInUse 80)) { Warn "Port 80 is busy - often IIS (World Wide Web Publishing Service) or another web server. Stop it first or Tomcat will not start." }
$baseUrl = if ($httpPort -eq 80) { "http://$serverIp/$($Cfg.WebApp)/" } else { "http://${serverIp}:$httpPort/$($Cfg.WebApp)/" }


if ($jdkInstaller) {
    $installJdk = $true
    Write-Host ""
    Write-Host "    Java installation" -ForegroundColor White
    Write-Host "    Available drives:"
    foreach ($d in $disks) { Write-Host ("      {0}  free {1:N1} GB of {2:N1} GB" -f $d.DeviceID, ($d.FreeSpace/1GB), ($d.Size/1GB)) }
    $hasC = ($disks | Where-Object { $_.DeviceID -eq 'C:' }) -ne $null
    $defJdkDrive = if ($hasC) { 'C' } else { $drive }     # suggestion only - you choose
    do {
        $jdkDrive = (AskRequired "In which drive do you want to install Java? (letter only)" $defJdkDrive).TrimEnd(':').ToUpper()
        $jdkDriveOk = ($disks | Where-Object { $_.DeviceID -eq "${jdkDrive}:" }) -ne $null
        if (-not $jdkDriveOk) { Warn "Drive ${jdkDrive}: not found - choose one from the list above" }
    } until ($jdkDriveOk)
    $jdkDir = "${jdkDrive}:\Java\jdk1.8.0_151"            # outside Program Files
    Write-Host "    Java will be installed to $jdkDir"
}
else { $jdkDir = AskRequired "Existing JDK folder" $env:JAVA_HOME; $installJdk = $false }


Write-Host ""
Write-Host "    Company name on the Neo web page (index.html / faq.html)" -ForegroundColor White
$checkFiles = @("$tomcatDir\webapps\ROOT\index.html", "$tomcatDir\webapps\ROOT\faq.html", "$neoDir\index.html") | Where-Object { Test-Path $_ }
$oldCompany = ""
while ($true) {
    $oldCompany = Ask "Step 1 - EXISTING company name (the name shown on the page now, e.g. AV Trader; Enter to skip)" ""
    if (-not $oldCompany) { break }
    if (-not $checkFiles) { break }    # files are not on this server yet, cannot check
    $report = @()
    foreach ($f in $checkFiles) {
        $n = [regex]::Matches([IO.File]::ReadAllText($f), [regex]::Escape($oldCompany), 'IgnoreCase').Count
        if ($n -gt 0) { $report += ("{0} ({1}x)" -f (Split-Path $f -Leaf), $n) }
    }
    if ($report.Count -gt 0) { Write-Host "    Found '$oldCompany' in: $($report -join ', ')" -ForegroundColor Green; break }
    Warn "'$oldCompany' was not found in $(($checkFiles | ForEach-Object { Split-Path $_ -Leaf }) -join ', ')"
    if (-not (AskYesNo "Type the existing name again?" $true)) { break }
}
$companyName = ""
if ($oldCompany) { $companyName = AskRequired "Step 2 - NEW company name for this server (will replace '$oldCompany')" "" }
else { $companyName = Ask "NEW company name (only used where {{COMPANY_NAME}} is written in the files; Enter to skip)" "" }

Write-Host ""
Write-Host "    Summary" -ForegroundColor White
Write-Host "      Neo folder : $neoDir"
Write-Host "      Java     : $jdkDir (install: $installJdk)"
Write-Host "      Service  : $svcName   IP $serverIp   HTTP port $httpPort"
if ($oldCompany -or $companyName) { Write-Host "      Company  : '$oldCompany' -> '$companyName'" }
if (-not (AskYesNo "Proceed?" $true)) { Write-Host "Cancelled."; return }

# ---------------------------------------------------------------------------
# 2. Folder structure
# ---------------------------------------------------------------------------
Step "Creating folder structure"
foreach ($d in @($neoDir, "$neoDir\NeoBackups", "$neoDir\SQLData\Main", "$neoDir\SQLData\Neo_CUR_TST")) {
    New-Item -ItemType Directory -Force -Path $d | Out-Null
}
$logFile = Join-Path $neoDir ("install-log-{0:yyyyMMdd-HHmmss}.txt" -f (Get-Date))
try { Start-Transcript -Path $logFile | Out-Null } catch { }

if (-not $inPlace) {
    robocopy $TemplatePath $neoDir /E /XD SQLData tmp /XF *.lck *.log /NFL /NDL /NJH /NJS /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "robocopy failed (exit $LASTEXITCODE)" }
}
foreach ($d in @("$tomcatDir\logs", "$tomcatDir\temp")) {
    New-Item -ItemType Directory -Force -Path $d | Out-Null
}
if ($inPlace) { Ok "Using $neoDir as it is" } else { Ok "Template copied to $neoDir" }

# ---------------------------------------------------------------------------
# 3. Java
# ---------------------------------------------------------------------------
Step "Java"
if ($installJdk) {
    if (Test-Path (Join-Path $jdkDir "bin\java.exe")) { Ok "Java already in $jdkDir - skipping" }
    else {
        $jdkLog = Join-Path $neoDir "jdk-install.log"
        $jdkArgs = @('/s', "INSTALLDIR=$jdkDir", '/L', "`"$jdkLog`"")
        Write-Host "    Installing $($jdkInstaller.Name) silently..."
        $p = Start-Process -FilePath $jdkInstaller.FullName -ArgumentList $jdkArgs -Wait -PassThru
        if ($p.ExitCode -ne 0) { throw "JDK installer exit code $($p.ExitCode). See $jdkLog" }
        Ok "JDK installed to $jdkDir"
    }
}
$jvmDll = @("$jdkDir\jre\bin\server\jvm.dll", "$jdkDir\jre\bin\client\jvm.dll", "$jdkDir\bin\server\jvm.dll", "$jdkDir\bin\client\jvm.dll") |
          Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $jvmDll) { throw "jvm.dll not found under $jdkDir" }
Ok "jvm.dll: $jvmDll"

# ---------------------------------------------------------------------------
# 4. server.xml
# ---------------------------------------------------------------------------
Step "Configuring ports in server.xml"
$serverXml = Join-Path $tomcatDir "conf\server.xml"
Copy-Item $serverXml "$serverXml.bak" -Force
$xml = New-Object System.Xml.XmlDocument
$xml.PreserveWhitespace = $true
$xml.Load($serverXml)
# only the HTTP port is changed; shutdown, AJP and redirect ports stay as they are in server.xml
$http = $xml.SelectNodes("//Connector") | Where-Object { $_.GetAttribute('protocol') -match 'http' } | Select-Object -First 1
if ($http) { $http.SetAttribute("port", "$httpPort"); $xml.Save($serverXml); Ok "server.xml: HTTP port set to $httpPort (backup: server.xml.bak)" }
else { Warn "HTTP connector not found in server.xml - set the port by hand" }

# ---------------------------------------------------------------------------
# 5. Tomcat Windows service
# ---------------------------------------------------------------------------
Step "Installing Windows service $svcName"
$binDir = Join-Path $tomcatDir "bin"
$svcExe = Get-ChildItem $binDir -Filter "tomcat*.exe" -File | Where-Object { $_.Name -notmatch 'w\.exe$' } | Select-Object -First 1
if (-not $svcExe) { throw "tomcat*.exe (e.g. tomcat8.exe) not found in $binDir" }

$logPath   = Join-Path $tomcatDir "logs"
$classpath = "$binDir\bootstrap.jar;$binDir\tomcat-juli.jar"
$jvmOpts = @(
    "-Dcatalina.home=$tomcatDir",
    "-Dcatalina.base=$tomcatDir",
    "-Djava.endorsed.dirs=$tomcatDir\endorsed",
    "-Djava.io.tmpdir=$tomcatDir\temp",
    "-Djava.util.logging.manager=org.apache.juli.ClassLoaderLogManager",
    "-Djava.util.logging.config.file=$tomcatDir\conf\logging.properties"
) -join ';'

$svcArgs = @(
    "//IS//$svcName",
    "--DisplayName=$svcName",
    "--Description=$svcDesc",
    "--Install=$($svcExe.FullName)",
    "--Startup=auto",
    "--Jvm=$jvmDll",
    "--Classpath=$classpath",
    "--JvmOptions=$jvmOpts",
    "--StartMode=jvm",
    "--StartClass=org.apache.catalina.startup.Bootstrap",
    "--StartParams=start",
    "--StartPath=$tomcatDir",
    "--StopMode=jvm",
    "--StopClass=org.apache.catalina.startup.Bootstrap",
    "--StopParams=stop",
    "--StopPath=$tomcatDir",
    "--LogPath=$logPath",
    "--LogPrefix=commons-daemon",
    "--LogLevel=Info",
    "--StdOutput=auto",
    "--StdError=auto"
)
if ($Cfg.JvmMsMB -gt 0) { $svcArgs += "--JvmMs=$($Cfg.JvmMsMB)" }
if ($Cfg.JvmMxMB -gt 0) { $svcArgs += "--JvmMx=$($Cfg.JvmMxMB)" }
& $svcExe.FullName @svcArgs
if ($LASTEXITCODE -ne 0) { throw "Service creation failed (exit $LASTEXITCODE)" }
if (-not (Get-Service -Name $svcName -ErrorAction SilentlyContinue)) { throw "Service $svcName was not created" }
Ok "Service $svcName created (Local System, not started)"

# ---------------------------------------------------------------------------
# 6. App configuration
# ---------------------------------------------------------------------------
Step "Configuring NeoFin"
$webappDir = Join-Path $tomcatDir "webapps\$($Cfg.WebApp)"
if (-not (Test-Path $webappDir)) { Warn "$webappDir not found in template" }

Update-Jnlp "$webappDir\Neo.jnlp" $serverIp $httpPort

Step "Updating index.html and faq.html"
$htmlFiles = @("$tomcatDir\webapps\ROOT\index.html", "$tomcatDir\webapps\ROOT\faq.html", "$neoDir\index.html") | Where-Object { Test-Path $_ }
if (-not $htmlFiles) { Warn "No index.html / faq.html found in webapps\ROOT or $neoDir" }
foreach ($f in $htmlFiles) { Update-HtmlFile $f $serverIp $companyName $oldCompany }


# ---------------------------------------------------------------------------
# 8. Firewall, start
# ---------------------------------------------------------------------------
Step "Finishing up"
$fwName = "Neo Tomcat $httpPort"
netsh advfirewall firewall show rule name="$fwName" 2>&1 | Out-Null
if ($LASTEXITCODE -eq 0) {
    Ok "Firewall rule '$fwName' already exists - nothing to do"
} elseif (AskYesNo "Windows Firewall: allow incoming TCP port $httpPort so other PCs can reach Neo? (recommended)" $true) {
    netsh advfirewall firewall add rule name="$fwName" dir=in action=allow protocol=TCP localport=$httpPort | Out-Null
    Ok "Firewall rule '$fwName' added"
} else {
    Warn "No firewall rule added. Other PCs can only connect if port $httpPort is already allowed. On AWS also check the EC2 security group."
}

Write-Host "    Tomcat service: $svcName  [$((Get-Service -Name $svcName).Status)]"

if (AskYesNo "Start the Tomcat service now?" $false) {
    Start-Service -Name $svcName
    Start-Sleep -Seconds 8
    if ((Get-Service -Name $svcName).Status -eq 'Running') { Ok "$svcName is running" } else { Warn "$svcName not running - check $logPath" }
    if (AskYesNo "Open $baseUrl in the browser?" $true) { Start-Process $baseUrl }
}

Write-Host ""
Write-Host "=== Installation finished ===" -ForegroundColor Green
Write-Host "  Install : $neoDir"
Write-Host "  Link    : $baseUrl"
Write-Host "  Log     : $logFile"
try { Stop-Transcript | Out-Null } catch { }
