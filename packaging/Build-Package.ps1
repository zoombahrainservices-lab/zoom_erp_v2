# Builds a Windows setup that runs Zoom Accounting without Docker.
# The computer that builds the package needs Rust and Flutter.
# The computer that installs it does not.
#
#   powershell -ExecutionPolicy Bypass -File .\packaging\Build-Package.ps1

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$Stage = Join-Path $Root 'dist\stage\ZoomAccounting'
$Logs = Join-Path $Root 'dist\build-logs'
$Cache = Join-Path $PSScriptRoot 'cache'
$PostgresZip = Join-Path $Cache 'postgresql-18.4-1-windows-x64-binaries.zip'
$PostgresZipLength = 337444127
$PostgresUrl = 'https://get.enterprisedb.com/postgresql/postgresql-18.4-1-windows-x64-binaries.zip'

function Write-Step([string]$Message) {
    Write-Host ''
    Write-Host $Message
}

function Copy-Tree([string]$Source, [string]$Destination, [string[]]$ExcludeDirectories) {
    New-Item -ItemType Directory -Force -Path $Destination | Out-Null
    $arguments = @($Source, $Destination, '/E', '/NFL', '/NDL', '/NJH', '/NJS', '/nc', '/ns', '/np', '/XF', '*.pdb', '*.lib', '*.a', '*.exp')
    if ($ExcludeDirectories -and $ExcludeDirectories.Count -gt 0) {
        $arguments += '/XD'
        $arguments += $ExcludeDirectories
    }
    & robocopy.exe @arguments | Out-Null
    if ($LASTEXITCODE -ge 8) {
        throw "Could not copy $Source (robocopy exit $LASTEXITCODE)."
    }
}

function Start-LoggedBuild([string]$File, [string]$Arguments, [string]$WorkingDirectory, [string]$Stdout, [string]$Stderr) {
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = $File
    $info.Arguments = $Arguments
    $info.WorkingDirectory = $WorkingDirectory
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $info
    [void]$process.Start()
    $outStream = [System.IO.File]::Create($Stdout)
    $errStream = [System.IO.File]::Create($Stderr)
    return @{
        Process = $process
        OutTask = $process.StandardOutput.BaseStream.CopyToAsync($outStream)
        ErrTask = $process.StandardError.BaseStream.CopyToAsync($errStream)
        OutStream = $outStream
        ErrStream = $errStream
    }
}

function Wait-LoggedBuild($Started, [string]$Name, [string]$OutputLog, [string]$ErrorLog) {
    [void]$Started.Process.WaitForExit()
    try { [void]$Started.OutTask.Wait(10000) } catch {}
    try { [void]$Started.ErrTask.Wait(10000) } catch {}
    $Started.OutStream.Dispose()
    $Started.ErrStream.Dispose()
    $code = $Started.Process.ExitCode
    if ($code -ne 0) {
        Show-LogTail $ErrorLog
        Show-LogTail $OutputLog
        throw "$Name build failed with exit code $code."
    }
}

function Show-LogTail([string]$Path) {
    if (Test-Path -LiteralPath $Path) {
        Write-Host "---- $Path ----"
        Get-Content -LiteralPath $Path -Tail 40
    }
}

$machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
$env:Path = (@($userPath, $machinePath, $env:Path) | Where-Object { $_ }) -join ';'
$cargoBin = Join-Path $env:USERPROFILE '.cargo\bin'
if (Test-Path -LiteralPath (Join-Path $cargoBin 'cargo.exe')) {
    $env:Path = "$cargoBin;$env:Path"
}
$cargo = Get-Command cargo.exe -ErrorAction SilentlyContinue
$flutter = Get-Command flutter.bat -ErrorAction SilentlyContinue
if (-not $cargo) { throw 'cargo.exe was not found. Install Rust before building the package.' }
if (-not $flutter) { throw 'flutter.bat was not found. Install Flutter before building the package.' }

New-Item -ItemType Directory -Force -Path $Logs, $Cache | Out-Null

if (-not (Test-Path -LiteralPath $PostgresZip) -or (Get-Item -LiteralPath $PostgresZip).Length -ne $PostgresZipLength) {
    Write-Step 'Downloading PostgreSQL 18.4.'
    & curl.exe -L --fail --retry 2 --retry-delay 2 -o $PostgresZip $PostgresUrl
    if ($LASTEXITCODE -ne 0) { throw 'Could not download PostgreSQL.' }
    if ((Get-Item -LiteralPath $PostgresZip).Length -ne $PostgresZipLength) {
        throw 'The PostgreSQL download was incomplete.'
    }
}

Write-Step 'Building the backend, the window, and preparing PostgreSQL.'
$cargoOut = Join-Path $Logs 'cargo.out.log'
$cargoErr = Join-Path $Logs 'cargo.err.log'
$flutterOut = Join-Path $Logs 'flutter.out.log'
$flutterErr = Join-Path $Logs 'flutter.err.log'
$manifest = Join-Path $Root 'backend\Cargo.toml'
$cargoArgs = "build --release --manifest-path `"$manifest`" --bin zoom-accounting-backend --bin zoom-accounting-admin"
$cargoBuild = Start-LoggedBuild -File $cargo.Source -Arguments $cargoArgs -WorkingDirectory (Join-Path $Root 'backend') -Stdout $cargoOut -Stderr $cargoErr
$flutterArgs = "/d /c `"$($flutter.Source)`" build windows --release"
$flutterBuild = Start-LoggedBuild -File $env:ComSpec -Arguments $flutterArgs -WorkingDirectory (Join-Path $Root 'desktop') -Stdout $flutterOut -Stderr $flutterErr

$extract = Join-Path $Cache 'pgsql-18.4'
$marker = Get-ChildItem -Path $extract -Filter postgres.exe -Recurse -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -match '\\bin\\postgres\.exe$' } |
    Select-Object -First 1
if (-not $marker) {
    if (Test-Path -LiteralPath $extract) { Remove-Item -LiteralPath $extract -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $extract | Out-Null
    & tar.exe -xf $PostgresZip -C $extract
    if ($LASTEXITCODE -ne 0) { throw 'Could not extract PostgreSQL.' }
    $marker = Get-ChildItem -Path $extract -Filter postgres.exe -Recurse |
        Where-Object { $_.FullName -match '\\bin\\postgres\.exe$' } |
        Select-Object -First 1
}
if (-not $marker) { throw 'postgres.exe was not in the PostgreSQL archive.' }
$pgsqlRoot = Split-Path -Parent (Split-Path -Parent $marker.FullName)

Wait-LoggedBuild $cargoBuild 'Backend' $cargoOut $cargoErr
Wait-LoggedBuild $flutterBuild 'Window' $flutterOut $flutterErr

$release = Join-Path $Root 'desktop\build\windows\x64\runner\Release'
$backendExe = Join-Path $Root 'backend\target\release\zoom-accounting-backend.exe'
$adminExe = Join-Path $Root 'backend\target\release\zoom-accounting-admin.exe'
foreach ($required in @($release, $backendExe, $adminExe)) {
    if (-not (Test-Path -LiteralPath $required)) { throw "Missing build output $required" }
}

Write-Step 'Assembling the package.'
if (Test-Path -LiteralPath $Stage) { Remove-Item -LiteralPath $Stage -Recurse -Force }
$appDir = Join-Path $Stage 'app'
$pgsqlDir = Join-Path $Stage 'pgsql'
Copy-Tree $release $appDir @()
Copy-Item -LiteralPath $backendExe -Destination (Join-Path $appDir 'zoom-accounting-backend.exe') -Force
Copy-Item -LiteralPath $adminExe -Destination (Join-Path $appDir 'zoom-accounting-admin.exe') -Force
Copy-Tree (Join-Path $pgsqlRoot 'bin') (Join-Path $pgsqlDir 'bin') @()
$lib = Join-Path $pgsqlRoot 'lib'
if (Test-Path -LiteralPath $lib) {
    Copy-Tree $lib (Join-Path $pgsqlDir 'lib') @()
}
Copy-Tree (Join-Path $pgsqlRoot 'share') (Join-Path $pgsqlDir 'share') @('doc', 'man')
foreach ($licenseName in @('LICENSE', 'COPYRIGHT', 'README')) {
    $license = Join-Path $pgsqlRoot $licenseName
    if (Test-Path -LiteralPath $license) {
        Copy-Item -LiteralPath $license -Destination (Join-Path $pgsqlDir $licenseName) -Force
    }
}

$runtimeDlls = @(
    'vcruntime140.dll',
    'vcruntime140_1.dll',
    'msvcp140.dll',
    'msvcp140_1.dll',
    'msvcp140_2.dll'
)
foreach ($dll in $runtimeDlls) {
    $source = Join-Path $env:WINDIR "System32\$dll"
    if (Test-Path -LiteralPath $source) {
        Copy-Item -LiteralPath $source -Destination (Join-Path $appDir $dll) -Force
        Copy-Item -LiteralPath $source -Destination (Join-Path $pgsqlDir "bin\$dll") -Force
    }
}

foreach ($name in @(
    'Start-ZoomAccounting.ps1',
    'Start Zoom Accounting.vbs',
    'Start Zoom Accounting.cmd',
    'Create Shortcuts.ps1',
    'Create Shortcuts.cmd',
    'READ-ME.txt'
)) {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination (Join-Path $Stage $name) -Force
}

Write-Step 'Checking that a new local database can be created.'
$verify = Join-Path $Root 'dist\verify-data'
if (Test-Path -LiteralPath $verify) { Remove-Item -LiteralPath $verify -Recurse -Force }
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Stage 'Start-ZoomAccounting.ps1') -DataRoot $verify -InitializeOnly
$verifyCode = $LASTEXITCODE
if ($verifyCode -ne 0) {
    Show-LogTail (Join-Path $verify 'logs\launcher.log')
    Show-LogTail (Join-Path $verify 'logs\postgres.err.log')
    throw "The packaged database check failed with exit code $verifyCode."
}
Remove-Item -LiteralPath $verify -Recurse -Force

Write-Step 'Creating the zip.'
$portable = Join-Path $Root 'dist\ZoomAccounting-Portable.zip'
if (Test-Path -LiteralPath $portable) { Remove-Item -LiteralPath $portable -Force }
& tar.exe -a -cf $portable -C (Join-Path $Root 'dist\stage') ZoomAccounting
if ($LASTEXITCODE -ne 0) { throw 'Could not create the zip.' }

$iscc = @(
    (Join-Path $Cache 'innosetup\ISCC.exe'),
    "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe",
    "$env:ProgramFiles\Inno Setup 6\ISCC.exe"
) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $iscc) {
    Write-Step 'Installing the setup compiler.'
    $inno = Join-Path $Cache 'innosetup-6.4.3.exe'
    $innoDir = Join-Path $Cache 'innosetup'
    if (-not (Test-Path -LiteralPath $inno) -or (Get-Item -LiteralPath $inno).Length -lt 1000000) {
        & curl.exe -L --fail --retry 2 --retry-delay 2 -o $inno 'https://github.com/jrsoftware/issrc/releases/download/is-6_4_3/innosetup-6.4.3.exe'
    }
    if ((Test-Path -LiteralPath $inno) -and (Get-Item -LiteralPath $inno).Length -gt 1000000) {
        New-Item -ItemType Directory -Force -Path $innoDir | Out-Null
        & $inno /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- "/DIR=$innoDir"
        $iscc = @(
            (Join-Path $innoDir 'ISCC.exe'),
            "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe",
            "$env:ProgramFiles\Inno Setup 6\ISCC.exe"
        ) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    }
}

$setup = Join-Path $Root 'dist\ZoomAccounting-Setup.exe'
if ($iscc) {
    Write-Step 'Creating the setup program.'
    & $iscc (Join-Path $PSScriptRoot 'ZoomAccounting.iss')
    if ($LASTEXITCODE -ne 0) { throw 'The setup compiler failed.' }
} else {
    Write-Host 'The setup compiler is not installed. The zip package was still created.'
}

Write-Step 'Package ready.'
Get-Item -LiteralPath $portable, $setup -ErrorAction SilentlyContinue |
    Select-Object FullName, Length |
    Format-Table -AutoSize
