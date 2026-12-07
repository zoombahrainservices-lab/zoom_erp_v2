# Zoom Accounting (Zoom ERP)

Multi-company accounting/ERP in BHD. Rust API + Flutter client + PostgreSQL.
It holds real business records. Correctness comes before speed.

## Safety rules
- Never read or print `.env*` (except the `*.example` files), credentials, or `backups/`.
- Never connect to or change the business database `zoom_accounting` without explicit approval.
- Never deploy, commit, push, revert or discard changes unless asked. Preserve uncommitted work.
- The live system may run from this folder: API from `backend\target\debug`, website from
  `desktop\build\web`, Windows app from `desktop\build\windows\x64\runner\Release`.
- Ask before running any script in `scripts\` or `packaging\` (the two helpers dot-sourced
  under "Safe checks" are the exception). In particular:
  - `Apply-Migrations.ps1` migrates `zoom_accounting` AND `zoom_accounting_test`.
  - `Build-Web.ps1`, `Build-ElectronClient.ps1`, `Build-Windows.ps1` overwrite live builds.
  - `Start-Backend.ps1`, `Invoke-Admin.ps1`, `Invoke-RustTests.ps1`, `Confirm-MfaReady.ps1`,
    `Test-MigrationPath.ps1` build into `backend\target\debug`.
- Without approval, never run:
  - `cargo build`, `run`, `test` or `clippy` without `--target-dir target-check`
  - `flutter build` without a separate `--output` (a Windows build has none, so ask)
  - `cargo clean` or `flutter clean` (they delete the live binary and web build)
  - `docker compose` changes. Never `docker compose down -v`.
- Commands in `README.md` and `docs/` can write to live paths. Use the ones below.
- PostgreSQL and the API stay on loopback. Do not open ports or start tunnels.

## Layout
- `backend/` Rust API (Axum, sqlx runtime queries). Routes mounted in `src/api.rs`.
  Often `x.rs` holds logic and `x_http.rs` holds handlers.
- `backend/migrations/` SQL migrations. `backend/tests/` integration tests.
- `desktop/` Flutter app (Windows and web). `lib/*_api.dart` clients, `lib/shell/`
  navigation, `lib/ui/` shared widgets.
- `client/` Electron wrapper of the web build. `packaging/` is retired.
- `scripts/` PowerShell setup, build, migration, backup. `deploy/` proxy and tunnel config.

## Accounting rules (do not break)
- Money: exact decimals only. `rust_decimal`, SQL `numeric`, Dart `BigInt` fils
  (`lib/money.dart`). Never floating point. JSON amounts are strings. BHD has 3 decimals.
- Server and database calculate amounts; the Flutter figures are previews.
- Pricing and VAT: `docs/PRICING.md`. Change `docs/pricing_golden_cases.json` and the
  Rust, Dart and SQL implementations together. A rule change is a new calculation version.
- VAT: standard 10%, zero-rated, exempt, out of scope. A missing tax code is an error.
- The ledger is BHD. Foreign documents keep the locked rate used at posting.
- Posted records are immutable. Correct with reversals, credit notes or refunds.
- Posting needs a configured currency and an open fiscal period.
- Posting and creation use idempotency keys. Keep retries safe.
- Document numbers are allocated inside the posting or creating transaction
  (`docs/NUMBERING.md`). Never use `MAX()+1`.
- Reports come from posted data. Do not show budget as actual cost.
- Do not invent accounting or tax policy. Ask.

## Access and security
- Every endpoint enforces company, permission and vertical on the server
  (`access.rs`, `password.rs`). Hiding a button is not a control.
- A record outside the user's scope returns 404; a missing permission returns 403.
- A vertical-limited report must be labelled incomplete.
- The runtime role `zoom_app` must not gain schema (DDL) rights.
- The API marks a request remote from gateway/proxy headers (`diagnostics.rs`).
  External traffic must pass through a gateway that sets them.
- Never log or return passwords, tokens or keys.

## Migrations
- Never edit an existing migration, including line endings. Add the next number (LF).
- The checksum test pins only 1-26. Passing it does not prove later files are unchanged.
- `Apply-Migrations.ps1` is the only deployment path. No manual `psql`.
- Before the business database: backup, then `scripts\Test-MigrationPath.ps1`, then approval.
- The API refuses to start on a schema mismatch. Release API, web and migrations together.

## Implementation standards
- Investigate the existing implementation before proposing changes. Search first and read
  only what the task needs.
- Identify the root cause before fixing an issue.
- Never invent files, functions, endpoints, database columns or completed functionality.
- Ask when a material business or accounting requirement is unclear.
- Reuse existing architecture, widgets and conventions. Do not build parallel implementations.
- Do not introduce unnecessary complexity, abstraction or dependencies. Ask before adding
  a dependency.
- Change only what the task requires. No unrelated refactors or cleanup.

## UI and UX
- Preserve existing design standards, shared widgets and navigation patterns.
- Stay consistent across ERP modules. Keep workflows simple and practical for staff.
- Keep money formatting, thousand separators and BHD precision consistent
  (`lib/money.dart`: `displayBhd` groups thousands, `formatBhd` does not).
- Avoid unnecessary fields, buttons, settings and duplicate functionality.

## Performance
- Avoid unnecessary API requests and duplicate database queries.
- Load only what the current view needs. Keep list views lightweight.
- Preserve existing performance improvements.
- Never compromise accounting accuracy or security for performance.

## Safe checks
Run the smallest relevant check first.

Rust without a database (in `backend/`):
```powershell
cargo fmt --check
cargo clippy --locked --target-dir target-check --all-targets -- -D warnings
cargo test --locked --target-dir target-check --lib --bins
cargo test --locked --target-dir target-check --test migration_checksums
```

Rust database tests: `zoom_accounting_test` only, one test file at a time. It is on the same
PostgreSQL server as the business database, so set the name every time. Run as one block
from the repository root:
```powershell
. .\scripts\Import-ToolPath.ps1; Update-ZoomToolPath
. .\scripts\Import-BackendEnv.ps1
Import-ZoomBackendEnv -EnvFile "$PWD\.env"
Import-ZoomMigratorEnv -EnvFile "$PWD\.env"
$env:DATABASE_NAME = 'zoom_accounting_test'   # must come after both imports
cargo test --locked --manifest-path backend\Cargo.toml --target-dir backend\target-check --test <file> -- --ignored --test-threads=1
```
- These scripts load `.env` into the process. Do not print the variables.
- Most database tests are `#[ignore]`d. `project_allocation_import` is not: run it without
  `--ignored`. A bare `cargo test` therefore needs the database settings.
- `document_privacy` needs a separate `zoom_privacy_test` database on port 5433. Ask first.
- Never run all ignored tests without the database name set: `live_database` uses
  whatever the environment names.

Flutter (in `desktop/`; tests need the Visual C++ environment, e.g. Developer PowerShell):
```powershell
dart format --output=none --set-exit-if-changed .
flutter analyze --no-pub
flutter test --no-pub test/<file>_test.dart
flutter build web --release --no-pub --output "$PWD\..\tmp\web-check"   # compile check only
```

## Completion standards
- Check frontend, backend, database and reporting implications where applicable.
- Run relevant tests using the isolated build paths and test database above.
- Never claim a feature works without sufficient verification.
- Report modified files, tests performed, remaining issues and limitations. State what was
  verified, what was assumed and what was not run.
- Do not claim a change is deployed unless deployment has been verified.

## Documentation
- `README.md` setup and operations. `docs/` accounting and release records.
- Docs are dated snapshots and some are stale. Code and migrations are the truth.
- Do not assume what is deployed. Ask, or check with approval.
