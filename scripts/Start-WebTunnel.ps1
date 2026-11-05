$ErrorActionPreference = 'Stop'
$health = Invoke-RestMethod -Uri 'http://127.0.0.1:8090/health' -TimeoutSec 10
if ($health.status -ne 'ok' -or $health.environment -eq 'demonstration') {
    throw 'Refusing to publish. http://127.0.0.1:8090 is not the company site.'
}
$cloudflared = Join-Path $env:LOCALAPPDATA 'cloudflared\cloudflared.exe'
if (-not (Test-Path -LiteralPath $cloudflared)) {
    throw 'cloudflared is not installed in %LOCALAPPDATA%\cloudflared.'
}
Write-Output 'Publishing http://127.0.0.1:8090 through Cloudflare. PostgreSQL is not included.'
Write-Output 'The printed https://*.trycloudflare.com address is the current link. It changes when this window closes.'
& $cloudflared tunnel --url http://127.0.0.1:8090 --no-autoupdate
