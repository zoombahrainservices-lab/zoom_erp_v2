# Starts the private database, the local API, and the Zoom Accounting window.
# Books stay in %LOCALAPPDATA%\ZoomAccounting. Nothing listens beyond this computer.

param(
    [string]$DataRoot = $(Join-Path $env:LOCALAPPDATA 'ZoomAccounting'),
    [switch]$InitializeOnly
)

$ErrorActionPreference = 'Stop'
$script:DatabasePort = 55432
$script:SecretValues = @()
$script:MutexOwned = $false
$script:PostgresProcess = $null
$script:BackendProcess = $null
$script:PostgresStdoutTask = $null
$script:PostgresStderrTask = $null
$script:PostgresStdout = $null
$script:PostgresStderr = $null
$script:BackendStdoutTask = $null
$script:BackendStderrTask = $null
$script:BackendStdout = $null
$script:BackendStderr = $null
$script:Job = [IntPtr]::Zero

function Hide-Secrets([string]$Text) {
    if (-not $Text) { return '' }
    foreach ($secret in $script:SecretValues) {
        if ($secret) {
            $Text = $Text.Replace($secret, '[redacted]')
        }
    }
    return $Text
}

function Write-Log([string]$Message) {
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), (Hide-Secrets $Message)
    Add-Content -LiteralPath $script:LauncherLog -Value $line -Encoding UTF8
    Write-Host $Message
}

function Get-Tail([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    $lines = @(Get-Content -LiteralPath $Path -Tail 25 -ErrorAction SilentlyContinue)
    return (Hide-Secrets ($lines -join "`n"))
}

function Open-StartNotice([string]$Text) {
    if ($InitializeOnly) { return }
    Add-Type -AssemblyName System.Windows.Forms
    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'Zoom Accounting'
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.ControlBox = $false
    $form.TopMost = $true
    $form.ClientSize = New-Object System.Drawing.Size(460, 96)
    $label = New-Object System.Windows.Forms.Label
    $label.Text = $Text
    $label.Dock = [System.Windows.Forms.DockStyle]::Fill
    $label.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $form.Controls.Add($label)
    $form.Show()
    $form.Refresh()
    [System.Windows.Forms.Application]::DoEvents()
    $script:StartForm = $form
    $script:StartLabel = $label
}

function Update-StartNotice([string]$Text) {
    if (-not $script:StartLabel) { return }
    $script:StartLabel.Text = $Text
    $script:StartForm.Refresh()
    [System.Windows.Forms.Application]::DoEvents()
}

function Close-StartNotice {
    if (-not $script:StartForm) { return }
    try { $script:StartForm.Close() } catch {}
    try { $script:StartForm.Dispose() } catch {}
    $script:StartForm = $null
    $script:StartLabel = $null
}

function Show-Problem([string]$Message) {
    if ($InitializeOnly) {
        Write-Host $Message
        return
    }
    Close-StartNotice
    Add-Type -AssemblyName System.Windows.Forms
    [void][System.Windows.Forms.MessageBox]::Show(
        $Message,
        'Zoom Accounting',
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Warning)
}

function New-HexSecret {
    $bytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($bytes)
    } finally {
        $rng.Dispose()
    }
    $builder = [System.Text.StringBuilder]::new($bytes.Length * 2)
    foreach ($byte in $bytes) {
        [void]$builder.Append($byte.ToString('x2'))
    }
    $builder.ToString()
}

function Set-PrivateDirectory([string]$Path) {
    $security = New-Object System.Security.AccessControl.DirectorySecurity
    $security.SetAccessRuleProtection($true, $false)
    $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
    $inherit = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
    $propagation = [System.Security.AccessControl.PropagationFlags]::None
    $security.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
        $sid, 'FullControl', $inherit, $propagation, 'Allow')))
    $system = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
    $security.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
        $system, 'FullControl', $inherit, $propagation, 'Allow')))
    Set-Acl -LiteralPath $Path -AclObject $security
}

function Write-PrivateText([string]$Path, [string]$Text) {
    $security = New-Object System.Security.AccessControl.FileSecurity
    $security.SetAccessRuleProtection($true, $false)
    $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
    $security.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
        $sid, 'FullControl', 'Allow')))
    $system = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
    $security.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
        $system, 'FullControl', 'Allow')))
    $stream = New-Object System.IO.FileStream(
        $Path,
        [System.IO.FileMode]::Create,
        [System.IO.FileAccess]::Write,
        [System.IO.FileShare]::None,
        4096,
        [System.IO.FileOptions]::None,
        $security)
    $writer = New-Object System.IO.StreamWriter($stream, (New-Object System.Text.UTF8Encoding $false))
    try {
        $writer.Write($Text)
    } finally {
        $writer.Dispose()
    }
}

function Read-SecretFile([string]$Path) {
    $map = @{}
    foreach ($line in [System.IO.File]::ReadAllLines($Path)) {
        $trimmed = $line.Trim()
        if ($trimmed.Length -eq 0 -or $trimmed.StartsWith('#')) { continue }
        $separator = $trimmed.IndexOf('=')
        if ($separator -lt 1) { continue }
        $map[$trimmed.Substring(0, $separator).Trim()] = $trimmed.Substring($separator + 1).Trim()
    }
    $map
}

function Remember-Secrets($Map) {
    foreach ($name in @(
        'DATABASE_PASSWORD',
        'DATABASE_MIGRATOR_PASSWORD',
        'POSTGRES_SUPERUSER_PASSWORD',
        'SESSION_MAC_KEY'
    )) {
        if ($Map.ContainsKey($name) -and $Map[$name]) {
            $script:SecretValues += $Map[$name]
        }
    }
}

function Clear-DatabaseEnvironment {
    foreach ($name in @(
        'BACKEND_BIND',
        'DATABASE_HOST',
        'DATABASE_PORT',
        'DATABASE_NAME',
        'DATABASE_USER',
        'DATABASE_PASSWORD',
        'DATABASE_MIGRATOR_USER',
        'DATABASE_MIGRATOR_PASSWORD',
        'DATABASE_CONNECT_TIMEOUT_SECS',
        'DATABASE_QUERY_TIMEOUT_SECS',
        'SESSION_MAC_KEY',
        'POSTGRES_SUPERUSER',
        'POSTGRES_SUPERUSER_PASSWORD',
        'POSTGRES_ADMIN_USER',
        'POSTGRES_ADMIN_PASSWORD',
        'POSTGRES_PASSWORD',
        'PGPASSWORD',
        'PGHOST',
        'PGPORT',
        'PGUSER',
        'PGDATABASE'
    )) {
        Remove-Item -Path "Env:$name" -ErrorAction SilentlyContinue
    }
}

function Enter-MigratorEnvironment($Secrets) {
    Clear-DatabaseEnvironment
    $env:DATABASE_HOST = $Secrets['DATABASE_HOST']
    $env:DATABASE_PORT = $Secrets['DATABASE_PORT']
    $env:DATABASE_NAME = $Secrets['DATABASE_NAME']
    $env:DATABASE_USER = $Secrets['DATABASE_USER']
    $env:DATABASE_PASSWORD = $Secrets['DATABASE_PASSWORD']
    $env:DATABASE_MIGRATOR_USER = $Secrets['DATABASE_MIGRATOR_USER']
    $env:DATABASE_MIGRATOR_PASSWORD = $Secrets['DATABASE_MIGRATOR_PASSWORD']
    $env:SESSION_MAC_KEY = $Secrets['SESSION_MAC_KEY']
    $env:DATABASE_CONNECT_TIMEOUT_SECS = $Secrets['DATABASE_CONNECT_TIMEOUT_SECS']
    $env:DATABASE_QUERY_TIMEOUT_SECS = $Secrets['DATABASE_QUERY_TIMEOUT_SECS']
}

function Test-TcpOpen([string]$HostName, [int]$Port) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $wait = $client.BeginConnect($HostName, $Port, $null, $null)
        $opened = $wait.AsyncWaitHandle.WaitOne(400)
        if (-not $opened) { return $false }
        $client.EndConnect($wait)
        return $true
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

function Initialize-ProcessJob {
    if ('ZoomProcessJob' -as [type]) {
        $script:Job = [ZoomProcessJob]::Create()
        return
    }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class ZoomProcessJob {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr CreateJobObject(IntPtr attributes, string name);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetInformationJobObject(IntPtr job, int infoClass, IntPtr info, uint length);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr handle);
    const int ExtendedLimit = 9;
    const uint KillOnJobClose = 0x2000;
    [StructLayout(LayoutKind.Sequential)]
    struct BasicLimit {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct IoCounters {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct ExtendedLimitInfo {
        public BasicLimit BasicLimitInformation;
        public IoCounters IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }
    public static IntPtr Create() {
        IntPtr job = CreateJobObject(IntPtr.Zero, null);
        if (job == IntPtr.Zero) return IntPtr.Zero;
        ExtendedLimitInfo info = new ExtendedLimitInfo();
        info.BasicLimitInformation.LimitFlags = KillOnJobClose;
        int size = Marshal.SizeOf(typeof(ExtendedLimitInfo));
        IntPtr pointer = Marshal.AllocHGlobal(size);
        try {
            Marshal.StructureToPtr(info, pointer, false);
            if (!SetInformationJobObject(job, ExtendedLimit, pointer, (uint)size)) {
                CloseHandle(job);
                return IntPtr.Zero;
            }
        } finally {
            Marshal.FreeHGlobal(pointer);
        }
        return job;
    }
}
'@
    $script:Job = [ZoomProcessJob]::Create()
}

function Add-ProcessToJob($Process) {
    if ($script:Job -eq [IntPtr]::Zero -or -not $Process) { return }
    [void][ZoomProcessJob]::AssignProcessToJobObject($script:Job, $Process.Handle)
}

function Start-HiddenLoggedProcess(
    [string]$FilePath,
    [string]$Arguments,
    [string]$WorkingDirectory,
    [string]$StdoutLog,
    [string]$StderrLog,
    $EnvironmentMap
) {
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = $FilePath
    $info.Arguments = $Arguments
    $info.WorkingDirectory = $WorkingDirectory
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    if ($EnvironmentMap) {
        foreach ($name in @(
            'DATABASE_MIGRATOR_USER', 'DATABASE_MIGRATOR_PASSWORD',
            'POSTGRES_SUPERUSER', 'POSTGRES_SUPERUSER_PASSWORD',
            'POSTGRES_ADMIN_USER', 'POSTGRES_ADMIN_PASSWORD', 'POSTGRES_PASSWORD',
            'PGPASSWORD', 'PGHOST', 'PGPORT', 'PGUSER', 'PGDATABASE'
        )) {
            if ($info.EnvironmentVariables.ContainsKey($name)) {
                [void]$info.EnvironmentVariables.Remove($name)
            }
        }
        foreach ($key in @($EnvironmentMap.Keys)) {
            $info.EnvironmentVariables[$key] = [string]$EnvironmentMap[$key]
        }
    }
    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $info
    [void]$process.Start()
    Add-ProcessToJob $process
    $stdout = [System.IO.File]::Create($StdoutLog)
    $stderr = [System.IO.File]::Create($StderrLog)
    return @{
        Process = $process
        StdoutTask = $process.StandardOutput.BaseStream.CopyToAsync($stdout)
        StderrTask = $process.StandardError.BaseStream.CopyToAsync($stderr)
        Stdout = $stdout
        Stderr = $stderr
    }
}

function Close-LoggedProcess($Started) {
    if (-not $Started) { return }
    if ($Started.StdoutTask) { try { [void]$Started.StdoutTask.Wait(2000) } catch {} }
    if ($Started.StderrTask) { try { [void]$Started.StderrTask.Wait(2000) } catch {} }
    if ($Started.Stdout) { try { $Started.Stdout.Dispose() } catch {} }
    if ($Started.Stderr) { try { $Started.Stderr.Dispose() } catch {} }
}

function Wait-LoopbackOnly([int]$Port) {
    $deadline = (Get-Date).AddSeconds(15)
    $lastError = "The local database did not listen on port $Port."
    while ((Get-Date) -lt $deadline) {
        try {
            Assert-LoopbackOnly $Port
            return
        } catch {
            $lastError = $_.Exception.Message
            Start-Sleep -Milliseconds 300
        }
    }
    throw $lastError
}

function Assert-LoopbackOnly([int]$Port) {
    $lines = @(netstat.exe -ano -p tcp | Select-String -Pattern 'LISTENING')
    $hits = @($lines | Where-Object { $_.Line -match ":$Port\s" })
    if ($hits.Count -eq 0) {
        throw "The local database did not listen on port $Port."
    }
    foreach ($hit in $hits) {
        if ($hit.Line -notmatch "127\.0\.0\.1:$Port\s") {
            throw "The local database must listen only on 127.0.0.1. It was stopped."
        }
    }
}

function Invoke-PsqlFile([string]$Database, [string]$SqlFile) {
    $output = ''
    try {
        $env:PGHOST = '127.0.0.1'
        $env:PGPORT = [string]$script:DatabasePort
        $env:PGUSER = $script:Secrets['POSTGRES_SUPERUSER']
        $env:PGPASSWORD = $script:Secrets['POSTGRES_SUPERUSER_PASSWORD']
        $env:PGDATABASE = $Database
        $output = & $script:PsqlExe -X -q -v ON_ERROR_STOP=1 -f $SqlFile 2>&1 | Out-String
        $code = $LASTEXITCODE
    } finally {
        Clear-DatabaseEnvironment
    }
    $safe = Hide-Secrets $output
    if ($code -ne 0) {
        throw "The database setup command failed.`n$safe"
    }
    foreach ($secret in $script:SecretValues) {
        if ($output -and $output.Contains($secret)) {
            throw 'A database command printed a password. The command was stopped.'
        }
    }
}

function Invoke-PsqlValue([string]$Database, [string]$Sql) {
    $output = ''
    try {
        $env:PGHOST = '127.0.0.1'
        $env:PGPORT = [string]$script:DatabasePort
        $env:PGUSER = $script:Secrets['POSTGRES_SUPERUSER']
        $env:PGPASSWORD = $script:Secrets['POSTGRES_SUPERUSER_PASSWORD']
        $env:PGDATABASE = $Database
        $output = & $script:PsqlExe -X -q -t -A -v ON_ERROR_STOP=1 -c $Sql 2>&1 | Out-String
        $code = $LASTEXITCODE
    } finally {
        Clear-DatabaseEnvironment
    }
    $safe = Hide-Secrets $output
    if ($code -ne 0) {
        throw "Could not read the local database.`n$safe"
    }
    $lines = @($safe -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 })
    if ($lines.Count -eq 0) { return '' }
    return $lines[$lines.Count - 1].Trim()
}

function Initialize-Secrets {
    $path = $script:SecretsPath
    $pgVersion = Join-Path $script:PgData 'PG_VERSION'
    $hasData = Test-Path -LiteralPath $pgVersion
    $hasSecrets = Test-Path -LiteralPath $path
    if ($hasData -and -not $hasSecrets) {
        throw "The books are on this computer, but the local password file is missing: $path"
    }
    if (-not $hasSecrets) {
        $super = New-HexSecret
        $app = New-HexSecret
        $migrator = New-HexSecret
        $sessionKey = New-HexSecret
        while (
            $super -eq $app -or $super -eq $migrator -or $app -eq $migrator -or
            $sessionKey -eq $app -or $sessionKey -eq $migrator -or $sessionKey -eq $super -or
            $sessionKey -eq ('0' * 64)
        ) {
            $super = New-HexSecret
            $app = New-HexSecret
            $migrator = New-HexSecret
            $sessionKey = New-HexSecret
        }
        $text = @"
BACKEND_BIND=127.0.0.1:8080
DATABASE_HOST=127.0.0.1
DATABASE_PORT=$($script:DatabasePort)
DATABASE_NAME=zoom_accounting
DATABASE_USER=zoom_app
DATABASE_PASSWORD=$app
DATABASE_MIGRATOR_USER=zoom_migrator
DATABASE_MIGRATOR_PASSWORD=$migrator
SESSION_MAC_KEY=$sessionKey
DATABASE_CONNECT_TIMEOUT_SECS=10
DATABASE_QUERY_TIMEOUT_SECS=10
POSTGRES_SUPERUSER=postgres
POSTGRES_SUPERUSER_PASSWORD=$super
"@
        Write-PrivateText $path ($text.Replace("`r`n", "`n") + "`n")
        Write-Log 'Created a new local password file.'
    }
    $script:Secrets = Read-SecretFile $path
    Remember-Secrets $script:Secrets
    foreach ($name in @(
        'DATABASE_HOST', 'DATABASE_PORT', 'DATABASE_NAME', 'DATABASE_USER', 'DATABASE_PASSWORD',
        'DATABASE_MIGRATOR_USER', 'DATABASE_MIGRATOR_PASSWORD', 'POSTGRES_SUPERUSER',
        'POSTGRES_SUPERUSER_PASSWORD', 'BACKEND_BIND', 'SESSION_MAC_KEY'
    )) {
        if (-not $script:Secrets.ContainsKey($name) -or -not $script:Secrets[$name]) {
            throw "The local password file is missing $name."
        }
    }
    if ($script:Secrets['DATABASE_HOST'] -ne '127.0.0.1' -or $script:Secrets['DATABASE_PORT'] -ne '55432') {
        throw 'This copy of Zoom Accounting only opens its own database on 127.0.0.1 port 55432.'
    }
    if ($script:Secrets['BACKEND_BIND'] -ne '127.0.0.1:8080') {
        throw 'This copy of Zoom Accounting only talks to 127.0.0.1:8080.'
    }
    if ($script:Secrets['DATABASE_USER'] -eq $script:Secrets['DATABASE_MIGRATOR_USER'] -or
        $script:Secrets['DATABASE_USER'] -eq $script:Secrets['POSTGRES_SUPERUSER']) {
        throw 'The application database user must be separate from the setup users.'
    }
    if ($script:Secrets['DATABASE_PASSWORD'] -eq $script:Secrets['DATABASE_MIGRATOR_PASSWORD'] -or
        $script:Secrets['DATABASE_PASSWORD'] -eq $script:Secrets['POSTGRES_SUPERUSER_PASSWORD']) {
        throw 'The application database password must be different from the setup passwords.'
    }
    if ($script:Secrets['SESSION_MAC_KEY'] -notmatch '^[0-9a-fA-F]{64}$' -or
        $script:Secrets['SESSION_MAC_KEY'] -eq ('0' * 64)) {
        throw 'The session key must be 64 hexadecimal characters and must not be all zeroes.'
    }
}

function Initialize-DatabaseFiles {
    $version = Join-Path $script:PgData 'PG_VERSION'
    if (Test-Path -LiteralPath $version) { return }
    New-Item -ItemType Directory -Force -Path $script:PgData | Out-Null
    $passwordFile = Join-Path $script:LogDir 'superuser.pw'
    $script:PasswordFile = $passwordFile
    $common = @(
        '-D', $script:PgData,
        '--username=postgres',
        '--pwfile', $passwordFile,
        '--auth=scram-sha-256',
        '--encoding=UTF8'
    )
    $attempts = @(
        @('--locale-provider=builtin', '--builtin-locale=C.UTF-8'),
        @('--locale=C')
    )
    $lastError = ''
    foreach ($attempt in $attempts) {
        if (Test-Path -LiteralPath $script:PgData) {
            Remove-Item -LiteralPath $script:PgData -Recurse -Force
        }
        New-Item -ItemType Directory -Force -Path $script:PgData | Out-Null
        Write-PrivateText $passwordFile ($script:Secrets['POSTGRES_SUPERUSER_PASSWORD'] + "`n")
        Write-Log 'Creating the local database files.'
        $output = & $script:InitdbExe @($common + $attempt) 2>&1 | Out-String
        $code = $LASTEXITCODE
        Remove-Item -LiteralPath $passwordFile -Force -ErrorAction SilentlyContinue
        $safe = Hide-Secrets $output
        if ($code -eq 0) {
            foreach ($secret in $script:SecretValues) {
                if ($output.Contains($secret)) {
                    Remove-Item -LiteralPath $script:PgData -Recurse -Force -ErrorAction SilentlyContinue
                    throw 'Database setup printed a password. The new database files were removed.'
                }
            }
            return
        }
        $lastError = $safe
        Write-Log "Database file setup did not finish with $($attempt -join ' ')."
    }
    if (Test-Path -LiteralPath $script:PgData) {
        Remove-Item -LiteralPath $script:PgData -Recurse -Force -ErrorAction SilentlyContinue
    }
    throw "Could not create the local database files.`n$lastError"
}

function Set-DatabaseConfiguration {
    $confPath = Join-Path $script:PgData 'postgresql.conf'
    $conf = [System.IO.File]::ReadAllText($confPath)
    if ($conf -notlike '*# Zoom Accounting local database*') {
        $addition = @"

# Zoom Accounting local database
listen_addresses = '127.0.0.1'
port = $($script:DatabasePort)
password_encryption = 'scram-sha-256'
max_connections = 20
"@
        [System.IO.File]::AppendAllText($confPath, $addition.Replace("`r`n", "`n"))
    }
    $hba = @"
# Zoom Accounting accepts database connections only from this computer.
host    all             postgres        127.0.0.1/32            scram-sha-256
host    zoom_accounting zoom_app        127.0.0.1/32            scram-sha-256
host    zoom_accounting zoom_migrator   127.0.0.1/32            scram-sha-256
host    all             all             0.0.0.0/0               reject
host    all             all             ::/0                    reject
"@
    [System.IO.File]::WriteAllText(
        (Join-Path $script:PgData 'pg_hba.conf'),
        $hba.Replace("`r`n", "`n"))
}

function Start-Database {
    & $script:PgCtlExe status -D $script:PgData 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) {
        Write-Log 'The local database is already running.'
        return
    }
    if (Test-TcpOpen '127.0.0.1' $script:DatabasePort) {
        throw "Port $($script:DatabasePort) is already in use. Close the other program using it, then open Zoom Accounting again."
    }
    Set-DatabaseConfiguration
    $quotedData = '"' + $script:PgData + '"'
    $arguments = "-D $quotedData -c listen_addresses=127.0.0.1 -c port=$($script:DatabasePort) -c max_connections=20"
    $started = Start-HiddenLoggedProcess `
        -FilePath $script:PostgresExe `
        -Arguments $arguments `
        -WorkingDirectory $script:PgsqlBin `
        -StdoutLog (Join-Path $script:LogDir 'postgres.out.log') `
        -StderrLog (Join-Path $script:LogDir 'postgres.err.log') `
        -EnvironmentMap $null
    $script:PostgresProcess = $started.Process
    $script:PostgresStdoutTask = $started.StdoutTask
    $script:PostgresStderrTask = $started.StderrTask
    $script:PostgresStdout = $started.Stdout
    $script:PostgresStderr = $started.Stderr
    $deadline = (Get-Date).AddSeconds(90)
    while ((Get-Date) -lt $deadline) {
        if ($script:PostgresProcess.HasExited) {
            throw "The local database stopped while starting.`n$(Get-Tail (Join-Path $script:LogDir 'postgres.err.log'))"
        }
        if (Test-TcpOpen '127.0.0.1' $script:DatabasePort) { return }
        Start-Sleep -Milliseconds 400
    }
    throw "The local database did not start.`n$(Get-Tail (Join-Path $script:LogDir 'postgres.err.log'))"
}

function Stop-Database {
    if (-not $script:PgData -or -not $script:PgCtlExe) { return }
    $version = Join-Path $script:PgData 'PG_VERSION'
    if (Test-Path -LiteralPath $version) {
        & $script:PgCtlExe stop -D $script:PgData -m fast -w -t 20 2>&1 | Out-Null
    }
    if ($script:PostgresProcess -and -not $script:PostgresProcess.HasExited) {
        try { $script:PostgresProcess.Kill() } catch {}
        try { [void]$script:PostgresProcess.WaitForExit(5000) } catch {}
    }
    Close-LoggedProcess @{
        StdoutTask = $script:PostgresStdoutTask
        StderrTask = $script:PostgresStderrTask
        Stdout = $script:PostgresStdout
        Stderr = $script:PostgresStderr
    }
}

function Initialize-DatabaseRoles {
    $sqlPath = Join-Path $script:LogDir 'create-roles.sql'
    $sql = @'
DO $do$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'zoom_app') THEN
        EXECUTE format('ALTER ROLE zoom_app WITH LOGIN PASSWORD %L NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS', $pw$__APP_PASSWORD__$pw$);
    ELSE
        EXECUTE format('CREATE ROLE zoom_app WITH LOGIN PASSWORD %L NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS', $pw$__APP_PASSWORD__$pw$);
    END IF;
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'zoom_migrator') THEN
        EXECUTE format('ALTER ROLE zoom_migrator WITH LOGIN PASSWORD %L NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS', $pw$__MIGRATOR_PASSWORD__$pw$);
    ELSE
        EXECUTE format('CREATE ROLE zoom_migrator WITH LOGIN PASSWORD %L NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS', $pw$__MIGRATOR_PASSWORD__$pw$);
    END IF;
END
$do$;
SELECT 'CREATE DATABASE zoom_accounting OWNER zoom_migrator'
WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'zoom_accounting') \gexec
ALTER DATABASE zoom_accounting OWNER TO zoom_migrator;
REVOKE ALL ON DATABASE zoom_accounting FROM PUBLIC;
GRANT CONNECT ON DATABASE zoom_accounting TO zoom_app;
GRANT CONNECT ON DATABASE zoom_accounting TO zoom_migrator;
'@
    $sql = $sql.Replace('__APP_PASSWORD__', $script:Secrets['DATABASE_PASSWORD'])
    $sql = $sql.Replace('__MIGRATOR_PASSWORD__', $script:Secrets['DATABASE_MIGRATOR_PASSWORD'])
    try {
        Write-PrivateText $sqlPath $sql
        Invoke-PsqlFile 'postgres' $sqlPath
        $grants = @'
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
REVOKE CREATE ON SCHEMA public FROM zoom_app;
GRANT USAGE ON SCHEMA public TO zoom_app;
GRANT USAGE, CREATE ON SCHEMA public TO zoom_migrator;
'@
        $grantPath = Join-Path $script:LogDir 'grant-schema.sql'
        try {
            Write-PrivateText $grantPath $grants
            Invoke-PsqlFile 'zoom_accounting' $grantPath
        } finally {
            Remove-Item -LiteralPath $grantPath -Force -ErrorAction SilentlyContinue
        }
    } finally {
        Remove-Item -LiteralPath $sqlPath -Force -ErrorAction SilentlyContinue
    }
}

function Initialize-PrivateSchema {
    $sql = @'
CREATE SCHEMA IF NOT EXISTS app_private AUTHORIZATION zoom_migrator;
DO $$
DECLARE
    installed text;
BEGIN
    SELECT n.nspname INTO installed
    FROM pg_extension AS e
    JOIN pg_namespace AS n ON n.oid = e.extnamespace
    WHERE e.extname = 'pgcrypto';
    IF installed IS NULL THEN
        CREATE EXTENSION pgcrypto WITH SCHEMA app_private;
    ELSIF installed <> 'app_private' THEN
        ALTER EXTENSION pgcrypto SET SCHEMA app_private;
    END IF;
END $$;
GRANT USAGE ON SCHEMA app_private TO zoom_migrator;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA app_private TO zoom_migrator;
'@
    $path = Join-Path $script:LogDir 'private-schema.sql'
    try {
        Write-PrivateText $path $sql
        Invoke-PsqlFile 'zoom_accounting' $path
    } finally {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    }
}

function Install-SessionKey {
    $sql = "SELECT app_private.install_session_mac_key(decode('__SESSION_MAC_KEY__', 'hex'));"
    $sql = $sql.Replace('__SESSION_MAC_KEY__', $script:Secrets['SESSION_MAC_KEY'])
    $path = Join-Path $script:LogDir 'session-key.sql'
    try {
        Write-PrivateText $path $sql
        Invoke-PsqlFile 'zoom_accounting' $path
    } finally {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    }
}

function Update-DatabaseSchema {
    try {
        Enter-MigratorEnvironment $script:Secrets
        & $script:AdminExe migrate
        $code = $LASTEXITCODE
    } finally {
        Clear-DatabaseEnvironment
    }
    if ($code -ne 0) {
        throw 'Could not update the local books. Start Zoom Accounting again. Existing records were not deleted.'
    }
}

function Start-Backend {
    if (Test-TcpOpen '127.0.0.1' 8080) {
        throw 'Something is already using 127.0.0.1 port 8080. Close the other Zoom Accounting window, or the development server, and try again.'
    }
    $runtime = @{
        BACKEND_BIND = '127.0.0.1:8080'
        DATABASE_HOST = $script:Secrets['DATABASE_HOST']
        DATABASE_PORT = $script:Secrets['DATABASE_PORT']
        DATABASE_NAME = $script:Secrets['DATABASE_NAME']
        DATABASE_USER = $script:Secrets['DATABASE_USER']
        DATABASE_PASSWORD = $script:Secrets['DATABASE_PASSWORD']
        SESSION_MAC_KEY = $script:Secrets['SESSION_MAC_KEY']
        DATABASE_CONNECT_TIMEOUT_SECS = '10'
        DATABASE_QUERY_TIMEOUT_SECS = '10'
    }
    $started = Start-HiddenLoggedProcess `
        -FilePath $script:BackendExe `
        -Arguments '' `
        -WorkingDirectory $script:AppDir `
        -StdoutLog (Join-Path $script:LogDir 'backend.out.log') `
        -StderrLog (Join-Path $script:LogDir 'backend.err.log') `
        -EnvironmentMap $runtime
    $script:BackendProcess = $started.Process
    $script:BackendStdoutTask = $started.StdoutTask
    $script:BackendStderrTask = $started.StderrTask
    $script:BackendStdout = $started.Stdout
    $script:BackendStderr = $started.Stderr
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline) {
        if ($script:BackendProcess.HasExited) {
            throw "The local service stopped while starting.`n$(Get-Tail (Join-Path $script:LogDir 'backend.err.log'))"
        }
        if ((Test-TcpOpen '127.0.0.1' 8080)) {
            try {
                $health = Invoke-WebRequest -Uri 'http://127.0.0.1:8080/health' -UseBasicParsing -TimeoutSec 2
                $database = Invoke-WebRequest -Uri 'http://127.0.0.1:8080/db-health' -UseBasicParsing -TimeoutSec 2
                if ($health.StatusCode -eq 200 -and $database.StatusCode -eq 200) { return }
            } catch {
                Start-Sleep -Milliseconds 300
                continue
            }
        }
        Start-Sleep -Milliseconds 300
    }
    throw "The local service did not become ready.`n$(Get-Tail (Join-Path $script:LogDir 'backend.err.log'))"
}

function Stop-Backend {
    if ($script:BackendProcess -and -not $script:BackendProcess.HasExited) {
        try { $script:BackendProcess.Kill() } catch {}
        try { [void]$script:BackendProcess.WaitForExit(5000) } catch {}
    }
    Close-LoggedProcess @{
        StdoutTask = $script:BackendStdoutTask
        StderrTask = $script:BackendStderrTask
        Stdout = $script:BackendStdout
        Stderr = $script:BackendStderr
    }
}

$script:ExitCode = 1
$mutex = New-Object System.Threading.Mutex($false, 'Local\ZoomAccountingLauncher')
try {
    try {
        $script:MutexOwned = $mutex.WaitOne(0)
    } catch [System.Threading.AbandonedMutexException] {
        $script:MutexOwned = $true
    }
    if (-not $script:MutexOwned) {
        Show-Problem 'Zoom Accounting is already open.'
        $script:ExitCode = 2
    } else {

    $DataRoot = [System.IO.Path]::GetFullPath($DataRoot)
    $script:AppDir = Join-Path $PSScriptRoot 'app'
    $script:PgsqlBin = Join-Path $PSScriptRoot 'pgsql\bin'
    $script:PgData = Join-Path $DataRoot 'data\postgres'
    $script:LogDir = Join-Path $DataRoot 'logs'
    $script:SecretsPath = Join-Path $DataRoot 'secrets.env'
    $script:LauncherLog = Join-Path $script:LogDir 'launcher.log'
    $script:InitdbExe = Join-Path $script:PgsqlBin 'initdb.exe'
    $script:PgCtlExe = Join-Path $script:PgsqlBin 'pg_ctl.exe'
    $script:PostgresExe = Join-Path $script:PgsqlBin 'postgres.exe'
    $script:PsqlExe = Join-Path $script:PgsqlBin 'psql.exe'
    $script:BackendExe = Join-Path $script:AppDir 'zoom-accounting-backend.exe'
    $script:AdminExe = Join-Path $script:AppDir 'zoom-accounting-admin.exe'
    $script:WindowExe = Join-Path $script:AppDir 'zoom_accounting.exe'

    foreach ($required in @(
        $script:InitdbExe, $script:PgCtlExe, $script:PostgresExe, $script:PsqlExe,
        $script:BackendExe, $script:AdminExe, $script:WindowExe
    )) {
        if (-not (Test-Path -LiteralPath $required)) {
            throw "The Zoom Accounting folder is incomplete. Missing $required"
        }
    }
    $appFull = [System.IO.Path]::GetFullPath($script:AppDir)
    if ($DataRoot.StartsWith($appFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw 'The books must be stored outside the program folder.'
    }

    New-Item -ItemType Directory -Force -Path $DataRoot | Out-Null
    Set-PrivateDirectory $DataRoot
    New-Item -ItemType Directory -Force -Path $script:LogDir | Out-Null
    Initialize-ProcessJob

    $starting = 'Starting Zoom Accounting.'
    if (-not (Test-Path -LiteralPath (Join-Path $script:PgData 'PG_VERSION'))) {
        $starting = 'Preparing Zoom Accounting for the first time. This can take a few minutes.'
    }
    Open-StartNotice $starting
    Write-Log 'Starting Zoom Accounting.'
    Update-StartNotice 'Preparing the local database.'
    Initialize-Secrets
    Initialize-DatabaseFiles
    Start-Database
    Wait-LoopbackOnly $script:DatabasePort
    Initialize-DatabaseRoles
    Initialize-PrivateSchema
    Update-StartNotice 'Updating the books.'
    Write-Log 'Updating the books.'
    Update-DatabaseSchema
    Install-SessionKey
    Wait-LoopbackOnly $script:DatabasePort

    if ($InitializeOnly) {
        Write-Log 'The local database is ready.'
    } else {
        Update-StartNotice 'Opening Zoom Accounting.'
        Write-Log 'Opening the window.'
        Start-Backend
        Close-StartNotice
        $window = Start-Process -FilePath $script:WindowExe -WorkingDirectory $script:AppDir -PassThru
        Add-ProcessToJob $window
        [void]$window.WaitForExit()
    }
    $script:ExitCode = 0
    }
} catch {
    $script:ExitCode = 1
    $message = Hide-Secrets $_.Exception.Message
    if ($script:LauncherLog) {
        Add-Content -LiteralPath $script:LauncherLog -Value ((Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ' + $message) -Encoding UTF8 -ErrorAction SilentlyContinue
    }
    $shown = $message
    if ($shown.Length -gt 700) {
        $shown = $shown.Substring(0, 700)
    }
    if ($script:LauncherLog) {
        $shown = "$shown`r`n`r`nDetails were written to $($script:LauncherLog)"
    }
    Show-Problem $shown
} finally {
    Close-StartNotice
    if ($script:PasswordFile) {
        Remove-Item -LiteralPath $script:PasswordFile -Force -ErrorAction SilentlyContinue
    }
    Stop-Backend
    Stop-Database
    if ($script:LogDir) {
        foreach ($logName in @('postgres.err.log', 'postgres.out.log', 'launcher.log')) {
            try {
                $logPath = Join-Path $script:LogDir $logName
                if (Test-Path -LiteralPath $logPath) {
                    $raw = [System.IO.File]::ReadAllText($logPath)
                    $clean = Hide-Secrets $raw
                    if ($clean -ne $raw) {
                        [System.IO.File]::WriteAllText($logPath, $clean)
                    }
                }
            } catch {}
        }
    }
    Clear-DatabaseEnvironment
    if ($script:MutexOwned) {
        try { [void]$mutex.ReleaseMutex() } catch {}
    }
    if ($mutex) { $mutex.Dispose() }
}
exit $script:ExitCode
