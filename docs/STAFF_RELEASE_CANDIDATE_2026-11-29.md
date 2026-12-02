# Staff release candidate, 29 November 2026

This checkout was rehearsed against a copy of the staff database. The staff database `zoom_accounting` was not migrated, and the processes on ports 8080 and 8090 were not restarted. The live website directory `desktop\build\web` was not replaced.

## Backup and restore

Cutoff, local time, immediately before `scripts\Backup-Database.ps1`: **2026-11-29 10:34:07 +03**.

| Item | Result |
| --- | --- |
| Dump | `backups\zoom_accounting-20261129-103407.dump` (5,298,145 bytes, 154 tables, readable with `pg_restore --list`) |
| Attachment manifest | `backups\zoom_accounting-20261129-103407.attachments.json` |
| Files in the backup | 10 attachments and 24 import files. Database-mode attachments: 0 |
| Restore database | `zoom_restore_drill` on container `zoom-accounting-postgres` |
| Restored files | `tmp\staff-rc-20261129-attachments` |
| File check | 34 files hashed against the manifest. Mismatches: 0 |

`scripts\Restore-Database.ps1` refuses any name other than `zoom_restore_drill` and `zoom_accounting_restore_verify`. A trial name `zoom_staff_rc_20261129` was refused before any database write. `zoom_restore_drill` did not exist, so that allowed name was created. `zoom_accounting` and `zoom_accounting_test` were not restore targets.

The restored copy matched the staff database at cutoff: migration 72, no `jobs.kind`, and the stage check `pending`, `planned`, `in_progress`, `done`, `cancelled`. All five projects created after 23 November 2026 16:00 +03 were present, with the same stages and created times. `ZGC-LOG-OPS-2026-000006` had seven active `invoice_line` allocations at 100 percent. Issued line nets were 25, 90, 60 and 15 on `ZGC-REA-INV-2026-000032`, and 25, 90 and 80 on `ZGC-REA-INV-2026-000033`. Allocated issued net was **385.000**. Both invoices were issued. After migrations 73, 74 and 75 on the copy only, that project is `kind = standard` and still has both invoices, seven allocations, and net 385.000.

Staff `zoom_accounting` was read after the backup, after the tests, and after the rehearsal. It is still migration **72**, with no `jobs.kind` column.

A second restore of the same dump, `zoom_accounting_restore_verify`, was used only to talk to the migration-72 API. It is still at migration 72.

## Why the project cost was wrong

Posted journals for the two invoices credit income **190.000** and **195.000**, which is **385.000**. That equals the allocated issued net. There is no customer correction on either invoice. The project has no posted cost document. Its budget cost is **301.000** and its budget revenue is **385.000**.

The list, the project page, and All Projects Summary were using the budget as the cost whenever no cost document existed. Income was already the posted figure. The wrong cost made the profit **84.000** instead of **385.000**.

Signed in on the migration-72 API, All statuses, lifetime on the project page and full history on the summary:

| Screen | Before | After |
| --- | --- | --- |
| Projects list | Income 385.000, cost 301.000, profit 84.000, budget cost 301 | Income 385.000, posted cost 0.000, profit 385.000, budget cost 301.000 |
| Project page, lifetime | Revenue 385.000, cost 301.000, profit 84.000 | Revenue 385.000, posted cost 0.000, profit 385.000, budget cost 301.000, budget revenue 385.000 |
| All Projects Summary, full history to 2026-11-29, all statuses | Income 385.000, expenses 301.000, profit 84.000 | Income 385.000, posted cost 0.000, profit 385.000, budget 301.000, margin 100.00 |

The browser on the staged site showed the same after figures: the list row reads `385.000` then `0.000` then `301.000`, and the project page shows posted cost **BHD 0.000**, revenue **BHD 385.000**, and budget cost **BHD 301.000**. Revenue has seven lines and two related documents. A viewer on the candidate API still has `costs_visible` false, null profit, null budget, and **403** on All Projects Summary.

A project with budget 1,000.000 and no posted cost returns posted cost `0.000` and budget `1000.000` on the list, the project page, and the summary. That is locked by `posted_cost_stays_separate_from_budget_and_a_repeat_shipment_starts_empty`.

## Website and API

The migration-72 API health body is `{"status":"ok"}`. Its company features name only `invoice_list_pilot`. The staged client hides Logistics shipment and Recurring project unless the company response sets `logistics_shipment` and `recurring_project` to true. It also hides origin, destination, and tracking reference until logistics is advertised.

On port 8093, that client talking to the migration-72 API opened New project with **Project number: Assigned on save** and no project-type choice, no origin, and no destination. Creating through that API with a blank code, no quotation, and the Logistics vertical returned **`ZGC-LOG-OPS-2026-000010`**.

The candidate API health body advertises both features. On port 8092 the same staged client offers Project, Logistics shipment, and Recurring project, plus origin, destination, and tracking reference. An existing shipment shows **Repeat Shipment Project**.

## Logistics and recurring

Migration `0075_project_route.sql` adds nullable `origin`, `destination`, and `tracking_reference` on `jobs`. Repeat Shipment Project copies the customer, origin, and destination into a new logistics project with a new OPS number. Tracking reference, invoices, supplier bills, payments, and budget start empty. The same idempotency key returns the same project. A new key creates another project. A standard project, including historical rows whose kind becomes `standard` in migration 73, can still hold more than one customer invoice. A logistics shipment cannot.

The integration test creates two shipments for one customer and one route, rejects a second customer invoice on each, posts two courier bills (40.000 and 25.000) on the first, and checks posted cost **65.000** rather than the 1,000.000 budget. The repeated shipment has one invoice and no courier bill.

Recurring billing is unchanged in behaviour: an agreement can start before the first ERP billing date, and months before that date are not drafted. The two recurring integration tests passed when run one at a time. They share one reset of every `Test Rent %` company, so the test file now takes a lock and they no longer overlap.

## Rehearsal

Migrations 73, 74, and 75 were applied with `zoom-accounting-admin migrate` and `DATABASE_NAME=zoom_restore_drill` only. The restored tables were owned by `zoom_admin` because restore uses `--no-owner`. Ownership of `public` and `app_private` objects in `zoom_restore_drill` was given to `zoom_migrator` so the migrator could alter them. Staff ownership was not changed.

`zoom_accounting_test` was migrated to 75 by the same runner because the integration tests call the migrator and override `DATABASE_NAME` to `zoom_accounting_test`. It was not restored over.

Tests, all against `zoom_accounting_test`, build directory `tmp\staff-rc-target`:

| Check | Result |
| --- | --- |
| `cargo test --lib recurring_projects::` | 5 passed |
| `cargo test --test recurring_projects -- --ignored --test-threads=1` | 2 passed |
| `cargo test --test jobs posted_cost_stays_separate -- --ignored` | 1 passed |
| `cargo test --test jobs project_customer_and_ops_numbers -- --ignored` | 1 passed |
| `cargo test --test jobs project_reports_match -- --ignored` | 1 passed |
| `flutter test test/project_reports_test.dart` | 16 passed |

## Builds used for the rehearsal

These identities are from the working tree before the commit, so the version string says `modified`. The rebuild from the commit is in the next section.

| Piece | Identity |
| --- | --- |
| API | `zoom-accounting-backend 0.1.0+2c214df05b-modified-4c538e9bb364` (built `2026-11-29T07:51:48Z`) |
| API path | `tmp\staff-rc-target\debug\zoom-accounting-backend.exe`, written 2026-11-29 10:53:20 |
| Website | `1.0.3+3-2c214df05b-modified-68f1c73fdcf3`, built `2026-11-29T07:59:04Z` |
| Website path | `C:\Users\DELL\AppData\Local\zoom-erp-staff-rc-20261129\web`, `main.dart.js` written 2026-11-29 11:00:08 |
| Live website | `desktop\build\web\main.dart.js` still dated 2026-11-28 17:19:00 |
| Candidate preview | `http://127.0.0.1:8092` proxying to `127.0.0.1:8083` |
| Migration-72 preview | `http://127.0.0.1:8093` proxying to the existing debug API on `127.0.0.1:8082` |

## Rollout

Take a fresh backup with `scripts\Backup-Database.ps1` immediately before the cutover. Stop the API on 8080 only after that backup. Run `scripts\Apply-Migrations.ps1` so staff moves from 72 to 75, then replace `backend\target\debug\zoom-accounting-backend.exe` and `desktop\build\web` with the candidate build from this commit. Do not restore the 23 November dump. After the cutover, `GET /health` should name this build and include `logistics_shipment` and `recurring_project`, and `POST /companies/{id}/recurring-project-preview` without a session should return 401, not 404.

This document does not perform that rollout.

## Not verified here

- The Windows installers in `client\dist` were not rebuilt or launched.
- The full Rust suite was not run.
- No server other than this machine was checked.
- Flutter text fields in the new-project dialog did not pass typed or dispatched text into the controllers. Save kept asking for the project name while the field showed the typed name. The shipment and recurring records were therefore saved from the signed-in page and then opened on that same page. Courier bills were saved and linked, and posting them was refused because 29 November 2026 is in a closed period, so they stay drafts.

## Commit website in the browser

Checked on 29 November 2026 against the commit build only. The API was `tmp\staff-rc-target\debug\zoom-accounting-backend.exe`, `0.1.0+959945116a-4c538e9bb364`, bound to `127.0.0.1:8084`, database `zoom_restore_drill`, attachments `C:\Users\DELL\AppData\Local\zoom-erp-staff-rc-20261129\attachments-browser`. The site was `C:\Users\DELL\AppData\Local\zoom-erp-staff-rc-20261129\web-commit` through `scripts\preview_proxy.dart` on `127.0.0.1:8094`. Signed in as `rc.figures`, a company administrator that exists only on `zoom_restore_drill`. Ports 8080 and 8090 were not stopped. Both temporary processes were stopped after the check.

Project `ZGC-LOG-OPS-2026-000006`, All statuses, Lifetime on the project and All history through 2026-11-29 on All Projects Summary:

| Screen | Before, migration-72 API | After, this commit site |
| --- | --- | --- |
| Projects list | Income 385.000, cost 301.000, profit 84.000 | Income 385.000, posted cost 0.000, profit 385.000, budget 301.000 |
| Project page | Revenue 385.000, cost 301.000, profit 84.000 | Revenue 385.000, posted cost 0.000, profit 385.000, budget cost 301.000 |
| All Projects Summary | Income 385.000, expenses 301.000, profit 84.000 | Income 385.000, posted cost 0.000, budget 301.000, profit 385.000, margin 100.00 |

The revenue tab still lists both issued invoices. `ZGC-REA-INV-2026-000032` has 25.000, 90.000, 60.000 and 15.000. `ZGC-REA-INV-2026-000033` has 25.000, 90.000 and 80.000. The total is 385.000. That was still true after the new shipments below.

Two logistics shipments for Al Fateh Gas WLL, origin Sitra, destination Jebel Ali:

| Project | What the page showed |
| --- | --- |
| `ZGC-LOG-OPS-2026-000010` | New OPS number. Tracking reference empty. Budget empty. One draft customer invoice and two draft courier bills. A second customer invoice was refused. Posted cost 0.000 because the bills are drafts. |
| `ZGC-LOG-OPS-2026-000011` | Repeat Shipment Project. Same customer, origin and destination. Tracking reference empty. Its own draft customer invoice and two draft courier bills. A second customer invoice was refused. |

Recurring project `ZGC-LOG-OPS-2026-000012`, agreement start 2026-01-15, ERP billing from 2026-11-15, contract end 2026-12-31. The page shows one row, November 2026, draft BHD 500.000. January through October are not listed. The next billing date is 2026-12-15.

## Commit rebuild

Local commit on `master`, not pushed: `959945116ad780422637c89fc2ea932094e90527`.

Separate posted project cost from budget and release logistics shipments with recurring billing.

Rebuilt from that commit into separate directories. The live API and `desktop\build\web` were not replaced. Checked again after the rebuild: staff `zoom_accounting` is still migration 72 and has no `jobs.kind` column; `zoom_restore_drill` and `zoom_accounting_test` are migration 75; port 8080 answers `{"status":"ok"}` and port 8090 answers 200.

| Piece | Identity |
| --- | --- |
| API | `zoom-accounting-backend 0.1.0+959945116a-4c538e9bb364` |
| API path | `tmp\staff-rc-target\debug\zoom-accounting-backend.exe`, written 2026-11-29 11:17:30 |
| Website | `1.0.3+3-959945116a-68f1c73fdcf3`, built `2026-11-29T08:17:13Z` |
| Website path | `C:\Users\DELL\AppData\Local\zoom-erp-staff-rc-20261129\web-commit`, `main.dart.js` written 2026-11-29 11:18:11 |
| Live website | `desktop\build\web\main.dart.js` still dated 2026-11-28 17:19:00 |

This addition is uncommitted so the hash above stays the candidate hash.

## Release acceptance on the disposable copy

Checked on 29 November 2026 against commit `959945116ad780422637c89fc2ea932094e90527`. The API was `tmp\staff-rc-target\debug\zoom-accounting-backend.exe`, `0.1.0+959945116a-4c538e9bb364`, bound to `127.0.0.1:8085`, database `zoom_restore_drill`. It was stopped after the check. Port 8080 was still the existing process. Staff `zoom_accounting` was read again and is still migration 72, with no `jobs.kind` column.

The drafts were dated 2026-11-29. The only open November period on the copy is 2026-11-02 through 2026-11-20. Each draft was saved again with 2026-11-15, inside that period, and then issued or posted through the same routes the staff screens use: `POST /invoices/{id}/issue` and `POST /bills/{id}/post`. Tax on every one of these documents is 0.000, so the document total is the posted net.

| Project | Documents | Projects list | Project page, lifetime | All Projects Summary through 2026-11-29 |
| --- | --- | --- | --- | --- |
| `ZGC-LOG-OPS-2026-000010` | Invoice `ZGC-LOG-INV-2026-000001` issued 10.000. Bills `ZGC-LOG-BIL-2026-000001` posted 40.000 and `ZGC-LOG-BIL-2026-000002` posted 25.000. | Income 10.000, posted cost 65.000, profit -55.000 | Revenue 10.000, posted cost 65.000, profit -55.000 | Income 10.000, expenses 65.000, profit -55.000, margin -550.00 |
| `ZGC-LOG-OPS-2026-000011` | Invoice `ZGC-LOG-INV-2026-000002` issued 10.000. Bills `ZGC-LOG-BIL-2026-000003` posted 15.000 and `ZGC-LOG-BIL-2026-000004` posted 12.000. | Income 10.000, posted cost 27.000, profit -17.000 | Revenue 10.000, posted cost 27.000, profit -17.000 | Income 10.000, expenses 27.000, profit -17.000, margin -170.00 |

Each project page lists only its own invoice and its own two bills. `000010` does not include the 15.000 or 12.000 bills. `000011` does not include the 40.000 or 25.000 bills. `ZGC-LOG-OPS-2026-000006` is unchanged: both real-estate invoices are still issued, and its summary is still income 385.000, posted cost 0.000, profit 385.000, budget 301.000.

The restored files were hashed again against `backups\zoom_accounting-20261129-103407.attachments.json`. All 10 attachments and 24 import files matched. Missing: 0. Mismatches: 0.

**Decision: go.** Deploy the candidate API, the commit website, and migrations 73, 74, and 75 together, after a fresh backup. Do not deploy one of those three without the other two. The Windows installers and the full Rust suite are outside this decision. This document does not perform the deployment.
