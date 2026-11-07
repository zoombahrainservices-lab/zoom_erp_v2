# Zoom Accounting

Local Windows application for Zoom Accounting. The Flutter desktop client signs in to a Rust API on this computer. The API uses local PostgreSQL for users, companies, sessions, company membership, and the posted ledger.

This is a development milestone, not a production system, not a certified set of accounts, and not a complete security review. The API listens only on `127.0.0.1`. TLS is required before this API is exposed to any other device. Do not open a firewall port or publish PostgreSQL.

What is in the books now, and what is still missing, is recorded in `docs/ACCOUNTING_STATUS.md` and `docs/IMPLEMENTATION_CHECKLIST.md`. Supplier bills, payments, expenses, party openings, and the management statements are covered by `backend/tests/purchases.rs`. Restart the backend after applying migrations so it loads those routes.

PostgreSQL 18 is the official Docker image used here. Its data volume is mounted at `/var/lib/postgresql`. The image stores the cluster at `/var/lib/postgresql/18/docker` inside that volume.

## One-time local configuration

Open PowerShell. These commands do not change system execution policy.

```powershell
cd C:\Users\DELL\Desktop\zoom_erp_v2
powershell -ExecutionPolicy Bypass -File .\scripts\Initialize-LocalConfig.ps1
```

That creates `.env` in the project root. Passwords are random 32-byte values written as hexadecimal, so they need no extra quoting. The file is gitignored. Running the command again does not replace an existing `.env`.

`.env.example` shows the variable names only. Do not put real passwords in it.

`scripts\Start-Backend.ps1` reloads the saved user and machine PATH for its own process, then runs `cargo` from `%USERPROFILE%\.cargo\bin` when that file exists. A terminal opened before Rust was installed can still use that script. Do not reinstall Rust for this error.

## Start PostgreSQL

Docker Desktop must already be running. This publishes PostgreSQL only on `127.0.0.1`.

```powershell
cd C:\Users\DELL\Desktop\zoom_erp_v2
docker compose up -d
docker inspect --format "{{.State.Health.Status}}" zoom-accounting-postgres
```

Wait until the health status is `healthy`. The first start can take a minute because PostgreSQL initializes the volume and creates the restricted application role.

The administration role is created by the PostgreSQL image. The application role is created by `scripts/init-app-role.sh` on the first initialization of an empty volume. That script does not run again if the volume already contains a database.

## Start the Rust backend

Use a second terminal. This process stays in the foreground.

```powershell
cd C:\Users\DELL\Desktop\zoom_erp_v2
powershell -ExecutionPolicy Bypass -File .\scripts\Start-Backend.ps1
```

The script loads only the application database settings into that process. It does not pass the administration password or the migration password to the API. The API listens on `127.0.0.1:8080` and is started with `cargo run --bin zoom-accounting-backend`.

If something already listens on that port, the script says what it is and does not start a second API. For a running backend it prints that process's build and whether backend files changed after it started, which means it is running older code. The script never stops a process; stop the old one with Ctrl+C in its terminal and run the script again.

The API refuses to start while the database lacks a migration that its source includes, and names the version. Back up and run `scripts\Apply-Migrations.ps1` first. The build that a binary was made from is printed by `zoom-accounting-backend --version` and logged at startup.

Stop it with Ctrl+C. That asks the process to shut down and close its database pool.

## Start the Windows application

Use a third terminal.

```powershell
cd C:\Users\DELL\Desktop\zoom_erp_v2\desktop
flutter run -d windows
```

`flutter run` has no build identifier. To build the release executable with one, close the application and run:

```powershell
cd C:\Users\DELL\Desktop\zoom_erp_v2
powershell -ExecutionPolicy Bypass -File .\scripts\Build-Windows.ps1
```

The executable is `desktop\build\windows\x64\runner\Release\zoom_accounting.exe`. It was last built on 5 November 2026 as `1.0.0+1-604e30e727-modified-cbce32363f04`. Opening that file starts the same application.

The window title is Zoom Accounting. Sign in with a username and password. The sign-in token stays in memory only. Closing the application requires signing in again. **About and connection** calls `http://127.0.0.1:8080/health` and `http://127.0.0.1:8080/db-health`, and shows this application's build. After sign-in it also shows the API build, its start time, the database, and whether the database schema matches the API. The client has no database credentials and does not store the token in a file or in preferences.

Stop it with `q` in that terminal, or close the window.

When `BACKEND_BASE_URL` is unset, this Windows client calls `http://127.0.0.1:8080`. A release browser build does not set that value. It calls the API on the same origin as the page.

## Open the same books in a browser

The browser uses the Windows application's API on `127.0.0.1:8080` and the same database, `zoom_accounting`. A record saved in either program is stored once. The other program shows it the next time that screen loads. Sign in with the same username and password used in the Windows application. There is no demonstration banner on this site.

The folder on this computer is `C:\Users\DELL\Desktop\zoom_erp_v2`. The business API must already be running.

```powershell
cd C:\Users\DELL\Desktop\zoom_erp_v2
powershell -ExecutionPolicy Bypass -File .\scripts\Build-Web.ps1
powershell -ExecutionPolicy Bypass -File .\scripts\Start-WebPreview.ps1
```

Open `http://127.0.0.1:8090`. `Build-Web.ps1` prints the build identifier that About and connection shows. A preview that is already running serves a new build on the next page load. Stop the browser site without stopping the Windows API:

```powershell
cd C:\Users\DELL\Desktop\zoom_erp_v2
powershell -ExecutionPolicy Bypass -File .\scripts\Stop-WebPreview.ps1
```

PostgreSQL remains on loopback. The preview does not serve the attachment directory. API responses, including attachment downloads, are sent with `Cache-Control: private, no-store`.

There is no access from outside this computer. A Cloudflare quick tunnel was stopped because the public address was temporary and authenticator enrollment for the business accounts is still done on this computer. `scripts\Start-WebTunnel.ps1` now refuses to start. The managed server is:

```powershell
cd C:\Users\DELL\Desktop\zoom_erp_v2
powershell -ExecutionPolicy Bypass -File .\scripts\Zoom-Server.ps1 start
powershell -ExecutionPolicy Bypass -File .\scripts\Zoom-Server.ps1 status
```

`start` brings up the existing Docker PostgreSQL, the Rust API on `127.0.0.1:8080`, and the web gateway on `127.0.0.1:8090`. It does not change Windows power settings and it does not open port 5432. `stop` stops those three and keeps the database volume. `restart` does the same stop and start. Do not run `packaging\Start-ZoomAccounting.ps1` at the same time: that launcher is a separate database on port 55432.

`start -External` is the only way to launch the named Cloudflare tunnel, and only after `deploy\cloudflared\config.yml` has a real hostname and `scripts\Confirm-MfaReady.ps1` has recorded a passing check. The hostname is not configured yet. A passing MFA test marker is not proof that a business user has enrolled an authenticator.

`packaging\` is a retired one-computer installer with its own database on port 55432. It is not this shared server, and it is not the Electron client in `client\`. Do not start it beside the company database.

The desktop shell in `client\` is Electron 45.2.3 with electron-builder 26.18.1. `scripts\Build-ElectronClient.ps1` builds the Flutter web client once and packages that same output. It produces an unsigned Windows x64 NSIS installer. `npm run pack:mac` and `npm run pack:linux` in `client\` are configuration for macOS x64/arm64 DMG and Linux x64 AppImage/deb. Those packages are not built or signed on this computer. The previous Electron 33.4.11 installer, when copied aside, stays in `client\previous-release\` and is not the current package. The native Windows application remains `desktop\build\windows\x64\runner\Release\zoom_accounting.exe`.

The named tunnel in `deploy\cloudflared\config.yml` stays stopped until a real hostname replaces `REPLACE_WITH_HOSTNAME` and a business user has enrolled an authenticator. A passing MFA test marker is not that enrollment. Do not publish PostgreSQL.

## Desktop client for other computers

The Windows installer is `client\dist\ZoomAccounting-Client-Setup-1.0.0.exe`. It packages the Flutter web interface. It does not contain PostgreSQL, the business database, or server secrets. On first launch it asks for the server address and does not assume localhost. On this computer the address is `http://127.0.0.1:8080`. A remote computer must use the stable `https://` address once that hostname exists. The choice is saved in `%APPDATA%\ZoomAccountingClient\server.json` and is kept across reinstall and uninstall. macOS and Linux build settings are in `client\package.json` and have not been built.

Sign in on this computer, open Authenticator, and confirm a code before a remote client can sign in. A remote password without that authenticator is rejected.

## Stop services and keep the data

Stop the API with Ctrl+C in its terminal.

Stop PostgreSQL without deleting its data:

```powershell
cd C:\Users\DELL\Desktop\zoom_erp_v2
docker compose stop
```

Start it again later with `docker compose start`.

`docker compose down` removes the container and keeps the named volume. Do not run `docker compose down -v`. The `-v` form deletes the database volume.

## Where local data is stored

- Secrets and local settings: `.env` in `C:\Users\DELL\Desktop\zoom_erp_v2`.
- Database files: Docker named volume `zoom_accounting_postgres`. They are not stored in the project folder. Docker Desktop keeps that volume in its own disk. `docker volume inspect zoom_accounting_postgres` shows Docker's mount point and does not show passwords.

## Apply database migrations

PostgreSQL must be healthy. This adds tables. It does not delete the Docker volume or existing rows.

```powershell
cd C:\Users\DELL\Desktop\zoom_erp_v2
powershell -ExecutionPolicy Bypass -File .\scripts\Apply-Migrations.ps1
```

The script adds `zoom_migrator` to `.env` the first time, creates that role if needed, creates the separate database `zoom_accounting_test` if needed, and applies `backend/migrations` to both `zoom_accounting` and `zoom_accounting_test`. The migration role owns the tables. The running API uses `zoom_app`, which cannot create or alter tables.

Run this again after a new migration file is added. It does not reset data.

## Back up the database and attachment files

This writes a custom-format dump under `backups\` and checks that `pg_restore --list` can read it. When attachment files are stored on disk, it also writes `backups\<dump>.attachments.json` and copies those files to `backups\<dump>.files`. The copy includes the SHA-256 checksum. A database dump by itself does not contain those files. Older attachments stored inside the database are already inside the dump. The folder is gitignored. The script does not print passwords and does not restore over the business database or the live attachment directory.

```powershell
cd C:\Users\DELL\Desktop\zoom_erp_v2
powershell -ExecutionPolicy Bypass -File .\scripts\Backup-Database.ps1
powershell -ExecutionPolicy Bypass -File .\scripts\Verify-Restore.ps1
```

Restore verification loads the dump into `zoom_accounting_restore_verify` and, when a manifest is present, checks the copied files in `backups\restore-verify-files`. A missing file or a checksum mismatch stops the script.

On 4 November 2026 the dump `backups\zoom_accounting-20261104-095505.dump` was restored into `zoom_accounting_restore_verify`. Counts matched, including 14 migrations, and the attachment manifest had 0 filesystem files because no payment proof had been uploaded to the live company yet. The check wrote `attachment_restore_verified=0` and did not change the live attachment directory. The integration test copies files into a temporary directory and checks the same checksum rules there.

Uploaded payment proof is stored under `%LOCALAPPDATA%\ZoomAccounting\attachments` unless `ATTACHMENT_DIR` in `.env` names another absolute directory outside this project. The running API reads that setting only when it is listed in `scripts\Import-BackendEnv.ps1`, which it is. Each file may be a PDF, JPEG, or PNG up to 20 MB. Company administrators and accountants upload and review. Viewers preview and download. Only a company administrator archives or replaces a file. Adding a file does not mark an invoice paid.

## Create the first administrator

There is no default password and no registration page. The password is typed twice into a hidden prompt. It is not a command argument.

```powershell
cd C:\Users\DELL\Desktop\zoom_erp_v2
powershell -ExecutionPolicy Bypass -File .\scripts\Invoke-Admin.ps1 create-admin --username YOUR_NAME
```

A platform administrator is given company administrator access, with every vertical, to every company each time they sign in (migration `0009`). Revoking that membership does not last past their next sign-in. On 5 November 2026 the owner chose to keep this automatic access.

Create a company, a normal user, and a membership with one of these roles: `company_administrator`, `accountant`, or `viewer`.

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\Invoke-Admin.ps1 create-company --name "YOUR COMPANY"
powershell -ExecutionPolicy Bypass -File .\scripts\Invoke-Admin.ps1 create-user --username YOUR_USER
powershell -ExecutionPolicy Bypass -File .\scripts\Invoke-Admin.ps1 grant-membership --username YOUR_USER --company "YOUR COMPANY" --role accountant --all-verticals
```

Each membership needs exactly one of `--all-verticals` or one or more `--vertical CODE`. Running `grant-membership` again replaces the role and verticals. Without a vertical grant, the member cannot open the company's books.

Business groups and verticals:

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\Invoke-Admin.ps1 create-group --name "YOUR GROUP"
powershell -ExecutionPolicy Bypass -File .\scripts\Invoke-Admin.ps1 link-company --company "YOUR COMPANY" --group "YOUR GROUP"
powershell -ExecutionPolicy Bypass -File .\scripts\Invoke-Admin.ps1 create-vertical --company "YOUR COMPANY" --code TRADING --name "Trading"
powershell -ExecutionPolicy Bypass -File .\scripts\Invoke-Admin.ps1 grant-membership --username YOUR_USER --company "YOUR COMPANY" --role accountant --vertical TRADING
```

`link-company` works only for a company that has no group yet. A new vertical is not granted to anyone automatically.

Other local commands:

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\Invoke-Admin.ps1 revoke-membership --username YOUR_USER --company "YOUR COMPANY"
powershell -ExecutionPolicy Bypass -File .\scripts\Invoke-Admin.ps1 disable-user --username YOUR_USER
```

Do not put a password after these commands. `--password` is rejected.

## First sign-in

1. Start PostgreSQL and wait until it is healthy.
2. Apply migrations with the command above.
3. Create the administrator and grant a company membership. Without a membership, sign-in succeeds and the company list is empty.
4. Start the Rust backend with `.\scripts\Start-Backend.ps1`.
5. Start the Windows app with `flutter run -d windows` from the `desktop` folder, or open a previously built `zoom_accounting.exe` after rebuilding it.
6. Enter the username and password. Choose the company. If you have only one company, it opens directly. Its name, your role, and your verticals come from the API.
7. Choose the scope in the top bar. **Whole company** appears only with every vertical granted. A vertical scope is labelled as not complete company books.
8. **Sign out** revokes that session and clears the company, scope, and loaded records. Closing the app also drops the in-memory token. The last company and scope are kept in `%APPDATA%\ZoomAccounting\last-context.json` as a preference and are checked against your access at the next sign-in.

Sessions expire after 30 minutes without a request, and after 12 hours even if they stay active. A disabled user cannot continue with an old token.

## Companies, verticals, and access

- A business group contains legal companies. A company contains business verticals. Customers and suppliers are separate.
- Roles are per company: `company_administrator`, `accountant`, `viewer`.
- Being in a group gives no access to its companies' books. Group administrators get no financial access without an explicit membership. Platform administrators receive one automatically at sign-in, as described above.
- Company administrators manage members only in their own company. Nobody can change their own membership.
- The server checks every list, detail, create, edit, post, allocation, reversal, statement, report, PDF, and search. A hidden record returns 404.
- Quotations, invoices, receipts, opening balances, and manual journals carry a vertical. The journal gets it when posted, and a posted vertical cannot change. A receipt is allocated only to invoices in the same vertical.
- Records from before verticals are **Unassigned**. Only members with every vertical can see them.
- The trial balance, day book, and general ledger for the whole company need every vertical. A vertical report is marked as not complete.
- **Group overview** shows each company separately, in its own currency. It is not consolidated, does not add currencies, and does not eliminate intercompany balances. A company's figures appear only for members with every vertical.
- **Administration** in the app manages members, roles, verticals, users, companies, and groups within your authority.
- **Setup → Audit history** lists recorded activity, newest first, with its CSV export. Only company administrators and accountants with every vertical can open it; the server enforces the same rule for the export. Entries cannot be edited or deleted by the application.

### Upgrading an existing database

Migration `0008` keeps existing memberships but grants no verticals. After migrating, each existing member must be granted again, for example:

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\Invoke-Admin.ps1 grant-membership --username YOUR_USER --company "YOUR COMPANY" --role company_administrator --all-verticals
```

Existing companies are not linked to a group. Link them with `link-company` when the owner is known.

## Run the checks again

Use a terminal whose PATH includes Rust and Flutter.

PostgreSQL must be healthy, and migrations must already be applied. This command loads the test database `zoom_accounting_test` without printing passwords. It runs formatting, Clippy, the default tests, and the PostgreSQL tests.

```powershell
cd C:\Users\DELL\Desktop\zoom_erp_v2
powershell -ExecutionPolicy Bypass -File .\scripts\Invoke-RustTests.ps1
```

The default `cargo test` inside that script does not require PostgreSQL. The ignored tests do, and they refuse to run unless `DATABASE_NAME` is `zoom_accounting_test`. `cargo test` also checks that applied migrations keep their recorded bytes. Change behavior in a new migration file, never in an applied one.

Before a migration reaches the business database, prove it on isolated copies. This installs every migration into `zoom_accounting_fresh`, restores the newest backup into `zoom_accounting_migrate_check` and upgrades it, both with the normal runner, and compares their catalogs with `zoom_accounting`, which is only read:

```powershell
cd C:\Users\DELL\Desktop\zoom_erp_v2
powershell -ExecutionPolicy Bypass -File .\scripts\Backup-Database.ps1
powershell -ExecutionPolicy Bypass -File .\scripts\Test-MigrationPath.ps1
```

`Apply-Migrations.ps1` is the only deployment path. Do not run migration SQL with `psql` or insert rows into `_sqlx_migrations` by hand.

Flutter (`flutter test` builds a native PDF helper, so load the Visual C++ environment first, for example from a Developer PowerShell for Visual Studio):

```powershell
cd C:\Users\DELL\Desktop\zoom_erp_v2\desktop
dart format --output=none --set-exit-if-changed .
flutter analyze
flutter test
powershell -ExecutionPolicy Bypass -File ..\scripts\Build-Windows.ps1
```

Manual API check while the backend is running:

```powershell
curl.exe -s -w "`nHTTP %{http_code}`n" --max-time 10 http://127.0.0.1:8080/health
curl.exe -s -w "`nHTTP %{http_code}`n" --max-time 10 http://127.0.0.1:8080/db-health
```

Database failure check:

```powershell
cd C:\Users\DELL\Desktop\zoom_erp_v2
docker compose stop postgres
curl.exe -s -w "`nHTTP %{http_code}`n" --max-time 10 http://127.0.0.1:8080/health
curl.exe -s -w "`nHTTP %{http_code}`n" --max-time 10 http://127.0.0.1:8080/db-health
docker compose start postgres
```

Wait until `zoom-accounting-postgres` is `healthy`, then call `/db-health` again. It should return HTTP 200 without restarting Rust.

## Connection troubleshooting

- `cargo` is not recognized when you run `scripts\Start-Backend.ps1`: use the current script. It loads Cargo from `%USERPROFILE%\.cargo\bin` for that process.
- `flutter` is not recognized: close the terminal and open a new one so the user PATH is loaded. Flutter is installed under `%USERPROFILE%\Develop\flutter\bin`. Do not reinstall it for a stale PATH.
- `docker` fails immediately: start Docker Desktop and wait until `docker info` works.
- Compose says a variable is missing: run the initialization script so `.env` exists beside `compose.yaml`.
- Postgres stays `starting`: read `docker logs zoom-accounting-postgres`. An initialization script only runs when the data volume is empty. A later change to that script does not alter an existing volume.
- `/health` works and `/db-health` returns HTTP 503: PostgreSQL is stopped, still starting, or the application role cannot connect. Rust's log should name the failure without the password.
- The desktop app says the backend is unavailable: the Rust process is not running, or something else is already bound to `127.0.0.1:8080`. `scripts\Start-Backend.ps1` names the process on that port.
- `backend failed to start: ... is already in use`: another backend is running. Run `scripts\Start-Backend.ps1` to see its build and whether it is older than the files.
- `backend failed to start: the database is at migration N` or `the database schema version could not be read`: back up, then run `scripts\Apply-Migrations.ps1`.
- About and connection says the service is older than the database: restart the API from the current files.
- Port 5432 is already in use: stop the other local listener, or change `POSTGRES_PORT` and `DATABASE_PORT` together in `.env` before the first `docker compose up`. Do not publish the port on `0.0.0.0`.
- Both checks time out after about three seconds: the endpoint did not answer inside `DATABASE_QUERY_TIMEOUT_SECS` or the client's three-second HTTP limit.

## Project layout

- `backend/` — Rust API.
- `desktop/` — Flutter client for Windows and the browser.
- `compose.yaml` — local PostgreSQL.
- `scripts/` — local configuration, migrations, administration commands, and backend startup.
- `backend/migrations/` — versioned database changes.
- `docs/SCOPE.md` — accounting work that is intentionally not built yet.

## Chart of accounts and journals

After you choose a company, the app shows Accounting setup, Chart of accounts, Journal entries, Books, Parties, Records, and Sales. Sign out, company switching, and Connection status stay on the company screen.

Only a Company Administrator can configure BHD, add or close fiscal periods, and create or deactivate accounts. An Accountant can read those records and can draft, post, and reverse journals. A Viewer can read them. The API enforces this; hiding a button is not the control.

BHD amounts are decimal strings. Each line accepts at most `99999999999999999.999`. One fils more is rejected and is not rounded. A journal total is the exact sum of its lines, so it may be larger than that per-line limit. The largest 40-line total is `3999999999999999999.960`. PostgreSQL stores lines and those sums as `numeric`. Rust uses `rust_decimal`. The Windows app keeps amounts as `BigInt` values scaled by 1,000. A signed 64-bit integer cannot hold the maximum line or a total of several large lines. Amounts are not floating-point numbers.

A company has no fiscal dates until an administrator saves them. Posting is rejected until BHD is configured and the accounting date falls in an open period. Periods in one company cannot overlap. After a journal is posted, that period's dates and the BHD currency cannot be changed. Closing a period does not create year-end entries.

Journal numbers are positive integers assigned when a journal is posted, including a reversal. The sequence belongs to one company. Drafts have no number. Allocation uses a counter row updated in the same transaction, so a failed post does not leave a gap from a committed number and two concurrent posts cannot receive the same number.

Post and Reverse send an idempotency key. The same key and the same request return the original result. The same key with a different request is rejected. Posted journal rows and lines cannot be edited or deleted by the application database role. Those checks are triggers and privileges, not a single row check that the debits and credits match. The database owner and a superuser are not blocked by the application role's privileges.

The optional starter chart is a button on an empty chart of accounts. It is not applied to an existing company by itself, and it does not create opening balances.

### Manual acceptance test

Use a disposable company. Do not post this example into `zoomrealestate`.

```powershell
cd C:\Users\DELL\Desktop\zoom_erp_v2
powershell -ExecutionPolicy Bypass -File .\scripts\Invoke-Admin.ps1 create-company --name "Ledger Test"
powershell -ExecutionPolicy Bypass -File .\scripts\Invoke-Admin.ps1 grant-membership --username YOUR_NAME --company "Ledger Test" --role company_administrator --all-verticals
```

Restart is not required if the API is already running. Open the Windows app, sign in, and choose Ledger Test.

1. Open Accounting setup. Choose Configure BHD. Add an open period, for example `2026` from `2026-01-01` to `2026-12-31`.
2. Open Chart of accounts. Create `1000` Cash, type asset. Create `3000` Owner Capital, type equity.
3. Open Journal entries. Choose New journal. Set the accounting date inside the open period. Enter a description.
4. On the first line choose Cash, debit `100.000`, and leave credit blank. On the second line choose Owner Capital, credit `100.000`, and leave debit blank. The debit total, credit total, and difference should read `100.000`, `100.000`, and `0.000`.
5. Choose Save draft, then Post, and confirm. The posted journal keeps its company day-book number. When its vertical is bound and the journal series has been initialized, it also keeps a separate business reference such as `ZGC-EVN-JNL-2026-000001`. The two numbers are not the same series.
6. Choose Reverse. Enter a later open date and a reason. Open both the original and the reversal. Both stay posted, and each keeps its own accounting date.

7. Open Books. Run the day book, general ledger, and trial balance for the posted dates. A draft does not appear. A reversal appears on its own date and does not remove the original from an earlier date.

This does not certify the books. Sales, purchases, expenses, supplier payments, customer and supplier corrections, refunds, and the management statements are in this version. Banking, cheques, payroll, VAT returns, foreign currency, stock quantities, fixed assets, consolidation, and year-end closing journals are not. Document references are described in `docs\NUMBERING.md`. The accounting position is in `docs\ACCOUNTING_STATUS.md`.

### Sales invoice and receipt test

Use another disposable company. Do not post this example into `zoomrealestate`.

1. Configure BHD and an open 2026 period. Create Cash `1000` (asset), Accounts receivable `1200` (asset), and Sales `4000` (income).
2. In Records, map Accounts receivable to `1200`. Create a business vertical whose code is an official code, for example `EVN`. Initialize the `INV` and `RCT` series for that vertical, starting at 1, with a short reason. A displayed next candidate is not reserved.
3. In Parties, add a customer. In Sales, as a company administrator, save an out-of-scope tax code named `NOTAX` at rate `0.000`. Do not leave the tax code blank.
4. Choose New invoice. Select the customer, invoice date, due date, quantity `1`, unit price `100.000`, discount `0`, tax code `NOTAX`, and Sales. Save the draft. The draft has no final number. Issue and confirm. The invoice receives the stored reference, for example `ZGC-EVN-INV-2026-000001`. Receivables and sales should each move by `100.000`.
5. Choose New receipt. Enter `40.000`, Cash, and allocate `40.000` to the invoice. Post it. Cash increases by `40.000`, receivables become `60.000`, and sales stays `100.000`.
6. Post a second receipt for the remaining `60.000` and allocate it. The invoice shows paid and receivables return to zero.
7. Open the statement for dates that cover the invoice and both receipts. The closing balance is zero. Save PDF on the invoice and a receipt and check the stored amounts.

### Correction and refund test

Use a disposable company. Do not post this example into `zoomrealestate`. Restart the backend after pulling these changes so the correction routes are loaded. In Records, initialize the `CRN`, `DBN`, and `CRF` series for the same vertical. Customer and supplier additional charges share the `DBN` counter.

1. Issue an out-of-scope invoice for `100.000` and leave it unpaid. In Sale, open Corrections, choose that invoice, choose Credit, enter quantity `1`, and post. Sales and receivables should return to zero on the correction date. A statement that ends the day before the credit should still show `100.000`.
2. Issue another `100.000` invoice, receive `40.000`, then credit the whole invoice. The unapplied amount should be `40.000`. Refund that `40.000` from Cash. Sales should stay at the post-credit figure, and cash should return to its balance before the receipt.
3. Save the credit-note PDF from Corrections and confirm the document number and total.

A supplier credit uses the same Corrections area under Purchase, against a posted bill. It reduces cost and the payable. A later cash refund does not reduce cost again.
