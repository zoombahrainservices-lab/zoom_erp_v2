$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$target = Join-Path $root 'Start Zoom Accounting.vbs'
$icon = Join-Path $root 'app\zoom_accounting.exe'
if (-not (Test-Path -LiteralPath $target)) {
    throw "Missing $target"
}

$shell = New-Object -ComObject WScript.Shell
$shortcuts = @(
    (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Zoom Accounting.lnk'),
    (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Zoom Accounting.lnk')
)
foreach ($path in $shortcuts) {
    $shortcut = $shell.CreateShortcut($path)
    $shortcut.TargetPath = Join-Path $env:SystemRoot 'System32\wscript.exe'
    $shortcut.Arguments = "//nologo `"$target`""
    $shortcut.WorkingDirectory = $root
    $shortcut.WindowStyle = 7
    $shortcut.Description = 'Zoom Accounting'
    if (Test-Path -LiteralPath $icon) {
        $shortcut.IconLocation = "$icon,0"
    }
    $shortcut.Save()
    Write-Output "Created $path"
}
