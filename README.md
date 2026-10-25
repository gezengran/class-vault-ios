# 班匣（ClassVault）— iPhone Student Contact MVP

班匣（ClassVault）is a personal, offline-first SwiftUI application for a teacher who needs a private local student/contact directory.

The intended private GitHub repository uses the slug `class-vault-ios`. The app's on-device display name is `班匣`; the existing Xcode project and target identifiers remain `TeacherWorkbench` in v0.1.x to preserve package, test-host, and signing continuity.

## Build requirements

- macOS with Xcode 16 or newer
- iOS 17 or newer
- A development team configured for the app target
- Network access the first time Xcode resolves Swift packages

Open `TeacherWorkbench.xcodeproj`, select the `TeacherWorkbench` scheme, choose an iPhone Simulator or a physical iPhone, and run. Set your own development team in the Signing & Capabilities section. The example bundle identifier is `com.example.TeacherWorkbench` and should be changed before distribution.

The project uses:

- Swift 6 language mode
- SwiftUI
- SQLCipher 4.18.0 binary artifact through the local Swift package wrapper in `Packages/SQLCipher`
- ZIPFoundation pinned to the resolved upstream revision for in-memory XLSX archive reading
- CryptoKit for password-derived recovery-backup keys and domain export JSON
- Keychain Services and LocalAuthentication

The app target includes `SQLITE_HAS_CODEC=1` in Debug and Release. `EncryptedDatabaseService` verifies `PRAGMA cipher_version` and fails closed if the active SQLite connection is not SQLCipher.

## Test commands

Run the unit and UI tests from Xcode, or use a destination available on the machine:

```bash
xcodebuild \
  -project TeacherWorkbench.xcodeproj \
  -scheme TeacherWorkbench \
  -destination 'platform=iOS Simulator,name=iPhone 16' \
  test
```

The test suite uses synthetic values only. The UI target has two Debug-only launch arguments:

- `--ui-testing-lock` verifies that student names and phone numbers are not shown before unlock.
- `--ui-testing-demo-data --ui-testing-unlocked` seeds a synthetic record so the call-confirmation UI can be exercised.

Do not use these launch arguments in a Release build.

## Local database and key handling

After the first successful unlock, the app creates an encrypted database in the app's Application Support directory:

```text
TeacherWorkbench/teacher_workbench.sqlite
```

The database key is generated with `SecRandomCopyBytes` and stored only as a Keychain generic-password item with `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`. The database is initialized lazily after the app unlocks, and the repository is released when the app locks. The key is not in source code, UserDefaults, logs, or the database file name.

The database uses the schema from the task specification:

- `student`
- `parent_contact`
- `import_batch`
- `change_event`
- `school_class`
- `student_class_membership`
- `assessment`
- `student_score` (one row per student per assessment)
- `exam` (optional class-owned group of related assessments)
- `import_batch_assessment` (one batch may populate several assessments)

The database file and its directory use complete iOS file protection. No plaintext database backup is created by the app. The SQLCipher database is only opened and accessed by `EncryptedDatabaseService`; views and the repository never execute SQL directly.

## Backup and export portability

ClassVault keeps three formats separate:

- The live database is an internal SQLCipher SQLite format and uses its own `PRAGMA user_version` schema version.
- A `.classvaultbackup` is a versioned ZIP recovery package. Its `manifest.json` contains `backupFormat`, `formatVersion`, `databaseSchemaVersion`, component descriptors, and the PBKDF2-SHA256 salt/iteration metadata. `data/core.sqlite` is exported into a new SQLCipher database using a password-derived key, so it does not depend on the original device Keychain key.
- CSV, XLSX, and JSON are domain-level human-readable exports. They include stable opaque student/contact IDs when relevant, but never include SQLCipher metadata, migration tables, change-event history, Keychain material, or absolute file paths.

Create and restore are available from `Data & Privacy`. Recovery restore reads and validates the manifest and encrypted database in a temporary location first, re-keys the validated database with the current device key, and creates a pre-restore safety copy before replacing the live database. Future/unknown backup components are reported and left untouched in the original backup file.

Plaintext export is always an explicit user action and is preceded by a privacy warning. Temporary backup and export files used to prepare the Files share sheet are deleted after the share/save flow finishes; the user-selected file remains under the user's control. Cloud synchronization is off and the live database directory is excluded from automatic backup.

## Import workflow

1. Tap `Import` and select a `.csv` or `.xlsx` file from Files.
2. The app reads the source file into memory, computes a SHA-256 source hash, proposes aliases, and shows sample rows.
3. Review or adjust the canonical field mapping.
4. Review validation issues and rejected row numbers.
5. Tap `Import`, then confirm the write.

The current target layout is supported directly, and the mapping menu can be used for additional columns:

```text
学号 | 姓名 | 性别 | 身份证 | 毕业学校名称 | 小学班级 | 联系方式一 | 联系方式二 | 家庭地址
```

`小学班级` is stored as `primary_school_class`. `联系方式一` and `联系方式二` become separate `parent_contact` rows with `contact_role = 'unknown'`; the app never infers father/mother from column order.

Blank values and placeholders such as `-`, `无`, and `未填写` become database `NULL`. Phone values are stored as text after validation and normalization. Missing optional fields do not reject a row. Missing names, invalid phones, conflicting duplicate rows, ambiguous mappings, and rows without deterministic matching fields are reported before commit.

Imports match by student number first, then imported opaque student ID, then unambiguous name plus current/primary-school class. Matching updates preserve blank-sensitive manual contact data. A later file cannot delete records merely by omitting them; explicit contact archiving is a separate action.

## Gradebook workflow

Grade imports use a staged model: workbook bytes become coordinate-addressed worksheets; table candidates carry scores and reasons; an editable `GradeImportMappingPlan` maps stable worksheet/column identities to student fields and any number of score definitions; normalized records are long-form; student resolution produces explicit outcomes; and confirmation freezes one immutable transaction plan. The roster import continues to use its existing adapter and behavior.

Table detection is deterministic and bounded: it examines the first 20 nonempty rows, header spans of one to three rows, up to 80 columns and up to 20 following data rows. It scores known identity and score labels, numeric/status consistency and text identity evidence. Merged labels propagate only through recorded merge ranges. Footer/summary exclusions are proposals that appear in the preview and remain editable. A file is still available for manual worksheet and range selection when detection finds no candidate.

Each source column is identified by worksheet ID and original column position, so repeated or blank labels stay separate. The grade row contains a student name, score, subject, class rank and school rank. Admission-ticket numbers and other unmapped columns are ignored. The importer suggests column mappings from each workbook; the exam name is entered by the user, while a title detected above the table is shown only as a suggestion. Tables with one subject column are split into one subject assessment per distinct subject value; wide tables can continue to use a separate score column per subject.

Student matching uses active students in the confirmed class. Exact, normalized names may be matched automatically when the user enables name matching; duplicate or unmatched names can be assigned manually from the target class. Names are NFC-normalized, trimmed, internal whitespace is collapsed and text is lowercased; punctuation is retained and no fuzzy matching is used. Grade import never creates or changes roster profiles.

Scores and ranks are stored on the student result for an assessment; the assessment supplies the subject and the related exam supplies the user-entered exam name. Class and school ranks each record whether they apply to the overall exam or to that subject. Long tables with a subject column infer subject rank scope; headers such as **数学班名次** can identify a rank for a particular subject. Blank scores do not overwrite existing scores, but mapped rank values can still be saved on a row without a score. Ranks must be positive integers. Legacy absent/exempt score values remain readable.

Partial validation is explicit: an identity or student-resolution problem excludes the full source row; a score-cell error excludes only that student/definition record; an identical duplicate after resolution is deduplicated with a warning; conflicting duplicates exclude every record in that duplicate group. Other valid records remain previewable. Confirmation shows accepted writes and exclusions. Commit rechecks class membership and explicit update targets, then writes the exam, assessments, scores, batch links and change events in one transaction. A stale plan or SQL failure rolls everything back. Blank operations never replace existing scores.

Schema v3 adds class-owned exams and links assessments and import batches to them. Schema v4 adds class and school rank columns to student scores and supports rank-only results; v5 adds reversible score deletion; v6 adds independent rank-scope fields. Earlier databases migrate sequentially, and older ranks default to overall ranking. Recovery backups retain their versioned encrypted database-snapshot format and run schema migrations on restore. Grade JSON exports are version 3; CSV/XLSX exports include 考试名称,姓名,成绩,学科,班名次,班名次范围,校名次,校名次范围.

Absent and exempt legacy values export as `缺考` and `免考`.

The source URL is not copied into the app sandbox. Its bytes are read only while preparing the preview, and the in-memory parsed representation is released after the preview is dismissed or committed.

## Contact and call behavior

From a student detail screen, `Add Parent Contact` creates a local contact. Existing phone-only contacts can be edited later to add a name, relation, role, and primary flag. A contact may remain without a phone number, but the Call button is unavailable until the number is valid.

Tapping Call only opens a confirmation dialog. The app creates a `tel:` URL and invokes `OpenURLAction` only after the user taps `Call` in that dialog. It does not place calls automatically and does not send SMS, email, WeChat, or remote requests.

## Privacy boundary

Version 0.1 deliberately contains no Agent, cloud sync, iCloud synchronization, remote API, arbitrary SQL interface, Python runtime, analytics, automatic call, automatic message, document generation, or other teacher-workbench feature.

Names, student numbers, parent names, phone numbers, ID numbers, and addresses are never written to application logs. Import history records counts, an opaque import ID, and a source hash; change history is stored inside the encrypted database.

Use synthetic data until the full import, edit, re-import, lock, and call flow passes on a physical iPhone. A simulator cannot provide a meaningful final test of the iPhone phone interface.

## Version 0.1.2 fixes

- The app's visible copy and generated display name are Simplified Chinese by default; the on-device app name is `班匣`.
- The app target has generated launch-screen metadata and portrait-only orientation settings so a current iPhone uses the full screen instead of a legacy letterboxed layout.
- XLSX import now resolves standard workbook relationships, handles common namespace/path variations, searches the first 20 worksheet rows for the real header, and prefers a student-like worksheet when a workbook contains a cover sheet. It supports shared strings, inline strings, booleans, and cached cell values.

## Known implementation boundaries

- XLSX parsing uses stored cell values; it does not evaluate formulas. Grade import reads all sheets and merge ranges but does not join multiple sheets into one table. Roster import keeps its older first-recognizable-sheet adapter.
- The project requires Xcode to resolve the SQLCipher binary package and build for Apple platforms.
- The database key is device-bound. Deleting the app or losing the Keychain item makes the encrypted database unrecoverable by design.
- Recovery backups use independent passwords and are not tied to the original device Keychain key. Losing a recovery-backup password makes that backup unrecoverable by design.
- Backup format version 1 currently packages the core database and contact/student/grade modules. Attachment metadata and future module-provider boundaries are defined, but binary attachments are not yet implemented.
- Roster import retains its existing configurable match behavior. Grade import uses exact-name matching within the confirmed class or manual row assignment.
