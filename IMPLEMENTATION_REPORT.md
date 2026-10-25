# Implementation report — 班匣（ClassVault）MVP 0.1

## Completed

- Created a Swift 6 / SwiftUI iPhone Xcode project with app, unit-test, and UI-test targets.
- Added the SQLCipher.swift 4.18.0 binary package and ZIPFoundation package dependencies.
- Implemented `EncryptedDatabaseService` as the only owner of the database path, SQLCipher keying, migrations, raw SQL, transactions, and schema access.
- Added Keychain database-key generation and retrieval with `WhenUnlockedThisDeviceOnly`.
- Implemented the four required tables and indexes: `student`, `parent_contact`, `import_batch`, and `change_event`.
- Implemented CSV parsing and in-memory XLSX parsing with relationship/path tolerance, header-row detection, and student-worksheet selection.
- Implemented configurable Chinese/English header aliases and editable field mapping.
- Implemented import preview, sample rows, validation, duplicate detection, invalid-phone detection, strict matching mode, database-dependent conflict preflight, and explicit commit confirmation.
- Implemented student-number matching, opaque-ID matching, unambiguous name/class matching, safe updates, and no implicit deletion.
- Implemented preservation of manually entered parent name, relation, and role when a later import has blank or missing values.
- Implemented searchable student cards, class filtering, student detail screens, phone-only contact display, contact add/edit/archive, and incomplete-contact state.
- Implemented Face ID/device-passcode lock behavior with a five-minute background timeout; the encrypted repository is initialized after unlock and released when locked.
- Implemented explicit call confirmation before opening a normalized `tel:` URL.
- Added unit tests for schema initialization, incorrect-key failure, opaque-ID insertion, CSV/XLSX import mapping, title-row/header-row detection, phone normalization, duplicate/invalid input, search, manual contact editing, safe re-import, archiving, change events, database-dependent contact-ID conflicts, cancel-before-commit behavior, and log privacy.
- Added UI tests for locked launch and the call confirmation dialog.
- Updated the visible app copy to Simplified Chinese, added a generated launch screen, portrait-only target metadata, and a responsive card-based SwiftUI layout for iPhone screens.
- Set the on-device app display name to `班匣` and reserved the private repository slug `class-vault-ios`; the internal Xcode target remains `TeacherWorkbench` for v0.1.x build and signing continuity.
- Fixed the Swift 6/Xcode compile errors in `XLSXParser` by using an explicit optional downcast for the last import error and explicitly discarding ZIPFoundation's extraction result.
- Wrapped the SQLCipher 4.18.0 binary artifact in a local Swift package with supported Apple platform declarations, and pinned ZIPFoundation to a compatible upstream revision.
- Added README build, test, privacy, and physical-device testing instructions.
- Added a dedicated data portability layer: versioned `.classvaultbackup` packages with independent password-derived SQLCipher encryption, manifest inspection, temporary validation, safe restore with a pre-restore copy, and explicit unknown-component reporting.
- Added domain-level CSV, XLSX, and JSON export for students, contacts, and the current complete dataset. Plaintext export is isolated from SQL/table details and the UI warns before writing readable private data.
- Added the Data & Privacy screen with backup/restore, export format selection, backup reminder state, cloud-sync-off disclosure, and privacy/accessibility copy.
- Added attachment metadata and `BackupComponentProvider` boundaries so future modules can participate without coupling portability to live SQLite tables.
- Added schema v2 for stable school classes, historical class memberships, assessments, and normalized student scores, with a v1 backfill that preserves the legacy `student.class_name` field.
- Added schema v3 with class-owned exams, nullable `assessment.exam_id`, subject/total kind, score/change-event source locations, and batch-to-many-assessment links. v1/v2 databases migrate sequentially; legacy assessments retain null exam IDs and subject-score defaults.
- Added the staged grade pipeline: raw coordinate-addressed workbooks, bounded table candidates with reasons, editable table selection and mapping, long-form normalization, per-cell parsing, explicit student-resolution outcomes and immutable commit plans.
- Added the grade import wizard for multiple subject/total columns, individual maximums, create/update actions with explicit assessment IDs, matching policy choice, manual student selection and a write/exclusion preview.
- Added transactional multi-assessment persistence, duplicate resolution after student matching, stale-plan revalidation, provenance on score and change records, grouped exam metadata, backward-compatible roster import APIs and enriched version-2 grade exports.
- Added schema v4 rank storage, v5 reversible score deletion and v6 class/school rank scope. Existing rank records migrate as overall rankings; import headers can suggest subject rankings, and users can edit each rank scope.
- Admission-ticket columns are ignored during grade import. Class pickers exclude classes with no active students, disambiguate school years and repair duplicate active class memberships during legacy backfill.

## Verification status

The generic iOS Simulator app build passed after the grade-import review fixes. The unit-test target also compiles with the new regression cases. Both targeted and full-unit `xcodebuild test` attempts stop before any case starts: Xcode reports `Could not find test host for TeacherWorkbenchTests` and points to a `Debug/TeacherWorkbench.app/TeacherWorkbench` path, despite the app compiling successfully for `Debug-iphonesimulator`. A direct test-target build succeeds. The full unit suite, UI tests, and post-fix runtime verification of backup/restore and legacy migration remain unverified in this environment.

Before the snapshot fix, a test run executed 37 cases: 32 passed and the two backup/restore cases failed. The snapshot code now explicitly preserves `PRAGMA user_version`, and validation maps key rejection to the wrong-password error. The regression suite now includes backup, restore, old-schema migration, multi-subject import, and create/update target cases, but Xcode has not run those cases because of the test-host discovery error above.

## Known limitations

1. XLSX import uses cached cell values and does not evaluate formulas or join multiple worksheets into one table. Table search is bounded to the first 20 nonempty rows, three header rows, 80 columns and a 20-row evidence sample; the user can manually choose ranges outside detected candidates. XLSX export intentionally emits a simple single-sheet domain workbook.
2. The current project uses the example bundle identifier `com.example.TeacherWorkbench`; signing team and production bundle identity must be configured by the app owner.
3. The database key is intentionally device-bound and not recoverable after the Keychain item is lost.
4. Grade name matching is an explicit user setting and uses exact class-scoped names only; punctuation is retained and fuzzy matching is not used. The roster importer keeps its own existing match policy.
5. UI testing uses synthetic Debug-only data and launch arguments. Final call behavior must be checked on a physical iPhone.
6. Recovery backup format v1 packages the encrypted database snapshot. Restoring older schema snapshots runs the normal sequential migrations through schema v6. Attachment binary packaging and other future module providers are reserved.

## Decisions requiring confirmation

- Confirm the iOS 17 minimum deployment target and Swift 6/Xcode 16 baseline.
- Confirm the production bundle identifier and Apple development team.
- Confirm that selecting the first recognizable student worksheet (or the best non-empty fallback) is sufficient for the expected files.
- Confirm the SQLCipher.swift Community Edition dependency and its licensing/attribution requirements before App Store distribution.

## Explicit exclusions preserved

Agent integration, cloud sync, iCloud sync, remote APIs, automatic calls, automatic messages, arbitrary SQL, Python execution, analytics, document generation, seating charts, duty rosters, and performance-analysis features are not implemented.
