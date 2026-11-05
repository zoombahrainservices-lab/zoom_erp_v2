$ErrorActionPreference = 'Stop'

function Read-ZoomDotEnv {
    param([Parameter(Mandatory = $true)][string]$Path)
    $map = @{}
    foreach ($line in Get-Content -LiteralPath $Path) {
        $trimmed = $line.Trim()
        if ($trimmed.Length -eq 0 -or $trimmed.StartsWith('#')) {
            continue
        }
        $separator = $trimmed.IndexOf('=')
        if ($separator -lt 1) {
            continue
        }
        $map[$trimmed.Substring(0, $separator).Trim()] = $trimmed.Substring($separator + 1).Trim()
    }
    $map
}

function Assert-ZoomDemoConfiguration {
    param([Parameter(Mandatory = $true)][string]$EnvFile)

    if (-not (Test-Path -LiteralPath $EnvFile)) {
        throw "Missing $EnvFile. From the project root, run .\scripts\Initialize-DemoConfig.ps1"
    }

    $map = Read-ZoomDotEnv $EnvFile
    $name = $map['DATABASE_NAME']
    if ($name -ne 'zoom_accounting_demo') {
        throw "Refusing to continue. DATABASE_NAME must be zoom_accounting_demo."
    }

    if ($map['BACKEND_BIND'] -ne '127.0.0.1:8082') {
        throw "Refusing to continue. The demonstration API must bind to 127.0.0.1:8082."
    }
    if ($map['DEMO_ENVIRONMENT'] -ne 'demonstration') {
        throw "Refusing to continue. DEMO_ENVIRONMENT must be demonstration."
    }
    if ($map['DATABASE_HOST'] -notin @('127.0.0.1', 'localhost', '::1')) {
        throw "Refusing to continue. The demonstration database host must be local."
    }

    $directory = $map['ATTACHMENT_DIR']
    if ([string]::IsNullOrWhiteSpace($directory)) {
        throw "Refusing to continue. The demonstration requires its own ATTACHMENT_DIR."
    }
    if (-not [System.IO.Path]::IsPathRooted($directory)) {
        throw "Refusing to continue. ATTACHMENT_DIR must be an absolute path."
    }

    $root = [System.IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
    $full = [System.IO.Path]::GetFullPath($directory)
    if ($full.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to continue. ATTACHMENT_DIR must be outside this project."
    }

    $live = [System.IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA 'ZoomAccounting\attachments'))
    if ($full.TrimEnd('\') -eq $live.TrimEnd('\')) {
        throw "Refusing to continue. ATTACHMENT_DIR is the business attachment directory."
    }

    $businessFile = Join-Path $root '.env'
    if (Test-Path -LiteralPath $businessFile) {
        $business = Read-ZoomDotEnv $businessFile
        if ($business['DATABASE_NAME'] -eq 'zoom_accounting_demo') {
            throw "Refusing to continue. The business .env names the demonstration database."
        }
        if ($business['SESSION_MAC_KEY'] -and $business['SESSION_MAC_KEY'] -eq $map['SESSION_MAC_KEY']) {
            throw "Refusing to continue. The demonstration session key matches the business session key."
        }
    }

    if ($map['SESSION_MAC_KEY'] -notmatch '^[0-9a-fA-F]{64}$' -or $map['SESSION_MAC_KEY'] -eq ('0' * 64)) {
        throw "Refusing to continue. The demonstration session key is missing or invalid."
    }

    $map
}
