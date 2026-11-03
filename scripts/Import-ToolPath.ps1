function Update-ZoomToolPath {
    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:Path = (@($userPath, $machinePath, $env:Path) | Where-Object { $_ }) -join ';'
    $cargoBin = Join-Path $env:USERPROFILE '.cargo\bin'
    $cargoExe = Join-Path $cargoBin 'cargo.exe'
    if (Test-Path -LiteralPath $cargoExe) {
        $env:Path = "$cargoBin;$env:Path"
    }

    if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
        throw "cargo.exe was not found. Expected it at $cargoExe. Rustup is installed for this user; open a new terminal or reinstall rustup if that file is missing."
    }
}
