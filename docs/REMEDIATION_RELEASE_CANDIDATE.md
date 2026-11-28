# Remediation release candidate

For approval. The staff API on port 8080, the website on port 8090, the installer in `client\dist`, and Postgres on port 5432 were not switched.

Source remains commit `2baaeb10583acea77669ff3bc2ff0bcb3e6596dc` plus the uncommitted remediation. The `git status --short` fingerprint before this rebuild was `c919826833aee4dbc8f4d742f0814f9fa450d996d9b9ba0a8179d0e3cdf23daa`. Nothing was committed.

## Artifacts

| Piece | Path | Identity |
| --- | --- | --- |
| Release API | `E:\zoom-erp-remediation\target-candidate\release\zoom-accounting-backend.exe` | `0.1.0+2baaeb1058-modified-f73edd4eca03`, built 2026-11-23T10:31:52Z |
| Web client | `E:\zoom-erp-remediation\web-candidate` | `1.0.3+3-2baaeb1058-modified-dbca752a0aeb`, built 2026-11-23T10:31:55Z |
| Installer | not packed | Packing would overwrite `client\dist`, which the staff login page serves |

The previous candidate (`0.1.0+2baaeb1058-modified-3c6b57729ba2` and web `…-88cf039715d1`) is superseded. It was built before the series-numbering and quotation-filing fixes.

## Audit results

| ID | Status | Evidence |
| --- | --- | --- |
| ACC-01 | Fixed and verified | On `zoom_accounting_test` at port 5433, reversing only the first receipt leaves cash Dr 25.900, receivables Dr 15.040, loss Dr 0.420, no gain, and USD 40.00 outstanding. Generic reverse of either journal returns 409 `settlement_journal_owned`. A signed-in call on port 8095 did the same. A manual journal with no document link still reverses. |
| ACC-02 | Fixed and verified | `personal_document_visibility_is_one_decision` passed on `zoom_privacy_test`. A signed-in North accountant received 404 for a South personal document and did not see its title. The South accountant received the title. |
| IMP-01 | Fixed and verified | Library tests and the expense-import widget tests passed, including the notice “8 drafts saved · 2 need review · 1 already imported.” A signed-in blank-payee file was not posted. That particular file was also missing an expense account, so the live result was “nothing saved” rather than the mixed notice. |
| REC-01 | Fixed and verified | Restore into `zoom_restore_drill` on port 5433 matched all 4 file hashes. Membership, personal, salary, and import-file counts matched. An API on port 8094 returned the open file and refused the salary file with 404. QA did not repeat the restore. |
| DEP-01 | Fixed and verified in tests | Startup refuses `api_older` and a checksum mismatch. The unit test passed. The rebuilt release binary was not started. The staff process on 8080 is still the 22 November build. |
| DEP-03 | Detection verified. Installer still open | The proxy test passed. Setup 1.0.2 and the existing setup 1.0.3 are stale against `…-dbca752a0aeb` and would not be sent. No installer was packed from this web build. |

Also verified after a fix, and included in this candidate: receipts, supplier payments, and customer credits start their document series, and a quotation, statement, proforma, or CV is not filed as a supplier bill. `invoice_project_summary_matches_the_job_and_the_ledger` and `import_auto_detect_files` passed on the rerun. `posting_requires_the_login_session_not_a_supplied_user` passed.

## Awaiting a business decision

`settlement_one_sided_reversals` lists earlier receipt or payment reversals that moved only one side. Those rows were not rewritten. Correcting them is a separate decision.

## Not done

- The Flutter screens were not clicked. Coverage is widget tests plus signed-in HTTP.
- The rebuilt release exe was not booted after this compile. The tests ran against the same source in the QA debug build.
- The installer was not produced.
- Staff migration 71 has not been applied. The disposable database is at 71. The staff database was last observed at 70, before this work.

## Rollout, only after approval

1. Back up staff Postgres on port 5432 and the live attachment directory. Keep that backup outside the candidate folders.
2. Stop the staff API and the staff website. Copy the running staff executable aside.
3. Apply migration 71 with the approved migrator, after the backup. This binary refuses to listen if the database is behind, ahead, or checksum-mismatched.
4. Put `zoom-accounting-backend.exe` from the candidate path on the staff run path. Point it at staff Postgres and the live attachment directory. Bind `127.0.0.1:8080` only after the old process is gone.
5. Replace `desktop\build\web` with `E:\zoom-erp-remediation\web-candidate`, including `build-manifest.json`. Restart the website on `127.0.0.1:8090` so it proxies to `127.0.0.1:8080`.
6. Do not publish the current `client\dist` installers for this web build. Pack an installer only into a directory that is not `client\dist`, and stamp it with `1.0.3+3-2baaeb1058-modified-dbca752a0aeb` before the login page offers it.

## Rollback

Leaving ports 8080, 8090, and 5432 as they are is the rollback for this pass, because they were not changed.

If a later approval has already switched them: stop the new processes, restore the saved executable and `desktop\build\web`, and leave `client\dist` on the previous installer if a new pack replaced it. If staff migration 71 was applied, restore the backup from the rollout. Do not restore that backup over `zoom_accounting_test`.

## Verification on 23 November 2026

Testing and packaging only. Nothing was committed. The repo `.env` was not edited. `client\dist`, `desktop\build\web`, and `backend\target` were not overwritten. Staff Postgres on port 5432 was not written. The live attachment root was not written. Ports 8080 and 8090 were not stopped.

Staff rollout is still pending separate approval.

### Artifact hashes before startup

| File | SHA-256 |
| --- | --- |
| `E:\zoom-erp-remediation\target-candidate\release\zoom-accounting-backend.exe` | `1810F954A75A6A768ADA3B3D409A724CDDF339421810C751BAC73671408C4889` |
| `E:\zoom-erp-remediation\web-candidate\main.dart.js` | `D307A6CCB69DE6DE87F74D9A1456A15AB84089EF021154794239B8B0C64BE186` |
| `E:\zoom-erp-remediation\web-candidate\build-manifest.json` | `8C88F6D8B63E08DEB975FD8E760BD112493110576E6FB8580A2401B76489EC47` |

`--version` on that exe: `zoom-accounting-backend 0.1.0+2baaeb1058-modified-f73edd4eca03 (built 2026-11-23T10:31:52Z)`. The web manifest `client_build` is `1.0.3+3-2baaeb1058-modified-dbca752a0aeb`, built `2026-11-23T10:31:55Z`. These identities were not rebuilt.

### Running identities

Before any write, `zoom_accounting_test` on container `zoom-erp-remediation-pg` reported `inet_server_port=5433`, `cluster_name=zoom-erp-remediation`, and `_sqlx_migrations` max version 71. The remediation env session key matched the key already installed there, so that key was not replaced.

Candidate API, pid 2492, command line `"E:\zoom-erp-remediation\target-candidate\release\zoom-accounting-backend.exe"`, attachment directory `C:\Users\DELL\AppData\Local\zoom-erp-remediation\attachments-verify`, bind `127.0.0.1:8094`. Log: `backend listening config.bind=127.0.0.1:8094 database=zoom_accounting_test build="0.1.0+2baaeb1058-modified-f73edd4eca03"`. `GET http://127.0.0.1:8094/health` returned 200 `{"status":"ok"}`. The process had `mfa_required=true` because the env file does not set `MFA_REQUIRED`.

Preview proxy command line: `scripts\preview_proxy.dart E:\zoom-erp-remediation\web-candidate http://127.0.0.1:8094 8096`. `GET http://127.0.0.1:8096/build-manifest.json` returned `client_build=1.0.3+3-2baaeb1058-modified-dbca752a0aeb`. A later SQL check on the same listener's database was `zoom_accounting_test` at migration 71.

### Signed-in results

The first browser pass could not type into the Flutter fields. A later pass signed in by setting the field values and sending the input event, without keyboard entry of the username or password. The same candidate exe and web build were booted again on `127.0.0.1:8094` and `127.0.0.1:8096`. Items 1 to 4 below were clicked. Items 5 and 6 stayed HTTP-only.

1. Foreign receipt journal. Clicked. Expected: the cash journal of posted receipt `ZGC-EVN-RCT-2026-000002` offers the owning receipt, not a generic Delete. Observed on Journal number 4, description `Customer receipt ZGC-EVN-RCT-2026-000002`, posted 20/03/2026: the action button is `Open receipt`, with `Back to list`. There is no Delete button. The earlier HTTP reverse of that journal returned 409 `settlement_journal_owned` and did not add journals.

2. Restricted accountant. Clicked. Expected: North cannot see the other vertical's personal document or its reminder title, and South can see the document. Observed for `qa.north` on QA Signed In, vertical North: Staff records said `No staff records match these filters.`, and Reminders said `No document reminders are due.` The home reminders box said no reminders were saved. Observed for `qa.south`, vertical South: the staff document screen showed the fixture document, and Reminders listed `Document renewal: 38 days remaining` for 2026-12-31. That reminder title is not the document title. The earlier HTTP check matches: North 404, South 200.

3. Expense batch. Clicked on the completed expense file in Import Hub. Expected: one draft saved and one pending review. Observed: the clean row for the known supplier is marked committed, and the blank-payee row is marked Review with `This paid expense has no supplier. It was not saved.` The earlier commit response was `1 draft saved · 1 needs review.` That exact sentence was not on the reopened screen. Journals had stayed at 41 for that import.

4. MIT Event. Clicked. Expected: profit BHD 2,000.000. Observed on the opened job `MIT-001 · MIT Event`: Job profit (posted, ex VAT) shows Revenue `BHD 3000.000`, Cost `BHD 1000.000`, Profit `BHD 2000.000`, Margin `66.67%`. The project list shows the same profit `2000.000`. The API value from the earlier check was margin `2000.000`.

5. Allocation preview. Expected: preview does not write. Observed: `POST` preview of `test_fixtures/project_allocation_import/I_no_match.csv` on `MIT-001` returned 200, `writes=false`, one link `status=no_match`, `label=No match`, `client_row_id=CSV:2`, reference `DOES-NOT-EXIST-991`. Counts before and after: journals 41, sales invoices 10, supplier bills 21, direct expenses 3, job allocations 4.

6. Quotation filing. Expected: `quotation.pdf` from the auto-detect case is `not_a_bill` and is not saved as a supplier bill, using this release listener. Observed: the same page text was uploaded to the release API on Test Sales Currency. The file response included `not_a_bill`. Commit returned 422 `nothing_saved`. Supplier bills numbered `Q-DET` stayed 0. This was not a debug `cargo test` binary.

### Installer

Packed with a staged copy of the client project. `scripts\Build-ElectronClient.ps1` was not run, so it did not rebuild `desktop\build\web` or write `client\dist`. Output: `E:\zoom-erp-remediation\installer-candidate\ZoomAccounting-Client-Setup-1.0.3.exe`, 140,643,507 bytes, SHA-256 `8B22394FBDF86E2A93E12F0BB1D840E00E6D0AC5F6C67F5159F854989B1C3D60`. The packed `web/build-manifest.json` inside the app archive is `1.0.3+3-2baaeb1058-modified-dbca752a0aeb`, built `2026-11-23T10:31:55Z`.

After packing, repo `desktop\build\web\main.dart.js` was still 7,433,308 bytes, last written `2026-11-23T06:50:39.7326923Z`. Repo `client\dist\ZoomAccounting-Client-Setup-1.0.3.exe` was still 140,566,080 bytes, last written `2026-11-16T12:43:08.9842033Z`.

The candidate proxy was restarted with its working directory outside the repo, so it read the new installer and a release manifest stamped with this client build. `GET http://127.0.0.1:8096/downloads.json` returned 200 `{"files":["ZoomAccounting-Client-Setup-1.0.3.exe"],"stale":[]}`. The downloaded bytes hashed to the same SHA-256 as the file. Setup 1.0.2 was not offered. The old unstamped setup 1.0.3 in repo `client\dist` was not the file served.

The NSIS installer was not run over the staff profile. The unpacked app in `E:\zoom-erp-remediation\installer-candidate\win-unpacked` was started after the existing `%APPDATA%\ZoomAccountingClient` folder was moved aside, pointed at `http://127.0.0.1:8094`. Its own gateway on `127.0.0.1:8091` served the same client build, and `POST /login` as the synthetic sales admin returned 200 with a session token. That process was stopped and the previous client profile folder was put back. The Electron window was not clicked.

### Upgrade rehearsal

Staff Postgres, read only: `inet_server_port=5432`, database `zoom_accounting`, `_sqlx_migrations` max version 70. It was still 70 after the dump and after the rehearsal. No restore was performed on port 5432.

`pg_dump --format=custom` of `zoom_accounting` was restored with `pg_restore` into new database `zoom_upgrade_rehearsal` on port 5433 only. It restored at migration 70. The documented restore script refuses every database name except `zoom_restore_drill` and `zoom_accounting_restore_verify`, so it was not pointed at `zoom_upgrade_rehearsal`.

`scripts\Backup-Database.ps1 -Disposable` against `zoom_upgrade_rehearsal` produced `E:\zoom-erp-remediation\rehearsal\script-backup\zoom_upgrade_rehearsal-20261123-150659.dump` (5,272,735 bytes, 154 table-data entries) and copied 10 attachment files plus 24 import files into `C:\Users\DELL\AppData\Local\zoom-erp-remediation\attachments-rehearsal`. Those files were read from the live attachment root and written only under the rehearsal folder. `scripts\Restore-Database.ps1 -Disposable` then restored that dump into `zoom_restore_drill` on port 5433, replacing the previous drill database, with 10 attachment files and 24 import files. It did not restore over `zoom_accounting`, `zoom_accounting_test`, or port 5432.

Migration 71 was applied to `zoom_upgrade_rehearsal` only, with the existing `E:\zoom-erp-remediation\target-qa\debug\zoom-accounting-admin.exe`. `scripts\Apply-Migrations.ps1` was not run. The candidate exe then listened on `127.0.0.1:8097` as `database=zoom_upgrade_rehearsal` and build `0.1.0+2baaeb1058-modified-f73edd4eca03`. `GET /health` returned 200.

| Measure | Before migration 71 | After migration 71 | After the candidate started |
| --- | --- | --- | --- |
| Journals | 495 | 495 | 495 |
| Journal debits | 340360.486 | 340360.486 | 340360.486 |
| Journal credits | 340360.486 | 340360.486 | 340360.486 |
| Sales invoices | 273 | 273 | 273 |
| Supplier bills | 1 | 1 | 1 |
| Direct expenses | 949 | 949 | 949 |
| Customer receipts | 220 | 220 | 220 |
| Asset documents | 2 | 2 | 2 |
| Attachments | 8 | 8 | 8 |
| Users | 2 | 2 | 2 |
| Migration rows | 70, head 70 | 71, head 71, version 71 success, description `fx settlement reversal` | 71 |
| Attachment checksum aggregate | `f14638596a4a863efe442b6524643f7d` | same | same |

`SELECT COUNT(*) FROM settlement_one_sided_reversals(NULL)` on the rehearsal copy returned 0 (0 receipts, 0 payments, 0 expenses). No rows were updated. Correcting any one-sided reversal remains an accounting decision. No personal document titles or names from the staff copy are recorded here.

Rollback if a later staff upgrade fails after migration 71: stop the new API, restore the backup taken before that migration (database and attachments), and start the previous binary. This rehearsal did not perform that restore on port 5432.

### Remaining blockers

- Items 5 and 6, the allocation preview and the quotation filing, were proven by HTTP only. Those screens were not clicked.
- The reopened expense screen shows the committed row and the review row. It does not repeat the commit sentence `1 draft saved · 1 needs review.`
- Staff migration 71 is not applied. Staff rollout is still pending separate approval.
- After the clicked checks, the candidate listeners on 8094 and 8096 were stopped. `127.0.0.1:8080` remained the staff API and `127.0.0.1:8090` remained the staff website.

## Final check on 23 November 2026

The four clicked screens from the earlier pass were not repeated. Allocation preview and quotation filing were not repeated: the verification log ties both to the listener whose startup line is `build="0.1.0+2baaeb1058-modified-f73edd4eca03"` on `zoom_accounting_test`. That is the final candidate. The upgrade rehearsal was not repeated: it already started that same executable against the migration-70 copy after migration 71, and the ledger totals, document counts, and attachment checksum were unchanged.

### Installer, completed this pass

The packed file was still `E:\zoom-erp-remediation\installer-candidate\ZoomAccounting-Client-Setup-1.0.3.exe`, SHA-256 `8B22394FBDF86E2A93E12F0BB1D840E00E6D0AC5F6C67F5159F854989B1C3D60`. It was installed with the silent installer into `E:\zoom-erp-remediation\isolated-profile\app`, using an isolated user-data directory. The staff profile did not contain a `Zoom Accounting` program, and `client\dist` was not replaced (the repo setup 1.0.3 file is still 140,566,080 bytes, last written 2026-11-16).

The installed client was started only after its settings file named `http://127.0.0.1:8094`. `GET /client/settings` confirmed that address. `GET /build-manifest.json` on its gateway returned `1.0.3+3-2baaeb1058-modified-dbca752a0aeb`. Sign-in as synthetic user `install.verify` through that gateway returned HTTP 200 with a session token. The disposable database recorded `login_success`. The user was then disabled. The test API log for that process was `build="0.1.0+2baaeb1058-modified-f73edd4eca03"`, `database=zoom_accounting_test`, `mfa_required=false`.

A candidate download proxy served only `ZoomAccounting-Client-Setup-1.0.3.exe` with an empty stale list. The downloaded bytes hashed to the same SHA-256 as the packed file. The page manifest was the same web build.

A fresh install with no settings file uses the packaged default in `client/default-server.json`, `https://zoomfarzi.tail66623b.ts.net`. One launch did that before the settings file was in the directory Electron actually uses. No password was sent until the settings response was `http://127.0.0.1:8094`.

### Decision

Hold publishing this installer until its default server is the staff API, or until the first-run screen requires that choice. The API and web identities below are otherwise ready for a separate rollout approval. Do not apply staff migration 71 and do not switch ports 8080 or 8090 until that approval.

| Piece | Identity |
| --- | --- |
| API | `0.1.0+2baaeb1058-modified-f73edd4eca03`, SHA-256 `1810F954A75A6A768ADA3B3D409A724CDDF339421810C751BAC73671408C4889` |
| Web | `1.0.3+3-2baaeb1058-modified-dbca752a0aeb`, `main.dart.js` SHA-256 `D307A6CCB69DE6DE87F74D9A1456A15AB84089EF021154794239B8B0C64BE186` |
| Installer | `ZoomAccounting-Client-Setup-1.0.3.exe`, SHA-256 `8B22394FBDF86E2A93E12F0BB1D840E00E6D0AC5F6C67F5159F854989B1C3D60` |

Candidate listeners started for this pass were stopped. Ports 8080 and 8090 were still the staff processes.

## Staff API and web rollout on 23 November 2026

Approved for the API and web only. The installer was not published.

Writes and the in-process reminder loop were paused by stopping the previous API (pid 25012) and website (pid 27056). PostgreSQL stayed up. The baseline on `zoom_accounting`, read after that pause, was migration head 70 with 0 failed migrations, 495 journals, debits 340360.486, credits 340360.486, 273 sales invoices, 1 supplier bill, 949 direct expenses, 220 customer receipts, 2 asset documents, 8 attachments, 2 stamp versions, and 24 import files.

The coordinated backup is `backups\zoom_accounting-20261123-155905.dump` (5,279,656 bytes, 154 table-data entries, `pg_restore --list` readable). The attachment manifest copied 10 filesystem files and 24 import originals. The script completed only after those checksums matched. The previous API was copied to `E:\zoom-erp-remediation\rollback\20261123-staff\zoom-accounting-backend.exe` (SHA-256 `478D046BB26748B48ACF2CAF17E929D4B2DA2A2CB60EABD289873E16920A4A48`). The previous web build `1.0.3+3-2baaeb1058-modified-9b1fc3e3a964` remains in `desktop\build\web` and was also copied under that rollback folder. Its `main.dart.js` SHA-256 is `C448748CAC138D837F0BFAE66D202B380288B89EF9C07F1429EEEA908B558F79`.

Migration 71 was applied to `zoom_accounting` only. Immediately afterwards the head was 71, success true, and the journal count and debit and credit totals were unchanged.

The verified release executable is listening on `127.0.0.1:8080` (pid 17712). Its file hash is `1810F954A75A6A768ADA3B3D409A724CDDF339421810C751BAC73671408C4889`. The log line is `database=zoom_accounting build="0.1.0+2baaeb1058-modified-f73edd4eca03"`. The website on `127.0.0.1:8090` serves `E:\zoom-erp-remediation\web-candidate`, client build `1.0.3+3-2baaeb1058-modified-dbca752a0aeb`. Its working directory has no installer files. `GET /downloads.json` returned `{"files":[],"stale":[]}`. Direct requests for setup 1.0.2 and setup 1.0.3 returned HTTP 409 and did not send a file.

Before treating the system as open, a temporary user signed in through the website, opened an existing job (HTTP 200), and previewed `I_no_match.csv`. The preview returned HTTP 200 with `writes` false. Counts before and after were identical: `495|340360.486|340360.486|273|1|949|220|2|8|2|24|0` for journals, debits, credits, invoices, bills, expenses, receipts, asset documents, attachments, stamps, import files, and job allocations. The temporary user was then disabled. Historical one-sided exchange reversals were not rewritten.

Rollback, if a later start of this API fails: stop the new API and website, restore `backups\zoom_accounting-20261123-155905.dump` and its attachment manifest into the staff database and attachment directory, then start `E:\zoom-erp-remediation\rollback\20261123-staff\zoom-accounting-backend.exe` on port 8080 and serve `desktop\build\web` on port 8090. That restore was not needed. The API and website are the verified candidate. The installer remains held.
