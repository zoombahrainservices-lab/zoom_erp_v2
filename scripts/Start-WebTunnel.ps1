# The quick tunnel is retired. It published the business sign-in at a changing
# address. Remote access waits for a stable hostname and an enrolled authenticator.
$ErrorActionPreference = 'Stop'
throw @'
The Cloudflare quick tunnel is not started.
Configure deploy\cloudflared\config.yml with a stable hostname, enroll an authenticator on this computer, then run:
  powershell -ExecutionPolicy Bypass -File .\scripts\Zoom-Server.ps1 start -External
That command refuses a placeholder hostname and does not publish PostgreSQL.
'@
