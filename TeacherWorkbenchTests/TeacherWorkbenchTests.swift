import Foundation
import XCTest
@testable import TeacherWorkbench

final class TeacherWorkbenchTests: XCTestCase {
    func testDatabaseCreationMigrationAndCipherHeader() throws {
        try withDatabase { database, _ in
            XCTAssertEqual(
                Set(try database.tableNames()),
                Set(["student", "parent_contact", "import_batch", "change_event", "school_class", "student_class_membership", "assessment", "student_score", "exam", "import_batch_assessment"])
            )
            XCTAssertEqual(try database.databaseSchemaVersion(), 5)
            XCTAssertNotNil(try database.cipherVersion())

            let bytes = try Data(contentsOf: database.databaseURL)
            XCTAssertNotEqual(Data(bytes.prefix(16)), Data("SQLite format 3\0".utf8))
        }
    }

    func testPreV3DatabaseMigrationPreservesLegacyGradesAndSnapshotVersion() throws {
        let databaseURL = temporaryDatabaseURL()
        let snapshotURL = temporaryDatabaseURL()
        let key = testKey()
        defer {
            try? FileManager.default.removeItem(at: databaseURL.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: snapshotURL.deletingLastPathComponent())
        }
        let repository = try SQLiteStudentRepository(databaseURL: databaseURL, keyStore: FixedDatabaseKeyStore(key: key))
        let roster = try writeSyntheticCSV("""
        学号,姓名,班级
        MIG-001,迁移学生,初一（8）班
        """)
        defer { try? FileManager.default.removeItem(at: roster) }
        _ = try repository.commitImport(repository.previewImport(roster, strictMatching: false))
        let schoolClass = try XCTUnwrap(repository.listClasses().first)
        let student = try XCTUnwrap(repository.listStudents(search: "MIG-001", className: nil).first)
        let legacyGrades = try writeSyntheticCSV("""
        学号,姓名,成绩,备注
        MIG-001,迁移学生,83,历史评语
        """)
        defer { try? FileManager.default.removeItem(at: legacyGrades) }
        let legacyResult = try repository.commitGradeImport(repository.previewGradeImport(legacyGrades, classID: schoolClass.id, assessmentID: nil, assessmentTitle: "旧版测验", assessmentDate: "2025-06-01", maximumScore: 100, mode: .create, strictMatching: false))
        let legacyAssessment = try XCTUnwrap(repository.listAssessments(classID: schoolClass.id).first(where: { $0.id == legacyResult.assessmentID }))
        let legacyScore = try XCTUnwrap(repository.studentGradeHistory(studentID: student.id).first(where: { $0.assessmentID == legacyAssessment.id }))

        try repository.database.executeSQLForTesting("""
        PRAGMA foreign_keys = OFF;
        DROP INDEX idx_import_batch_assessment_assessment;
        DROP INDEX idx_assessment_exam;
        DROP INDEX idx_exam_class_date;
        DROP TABLE import_batch_assessment;
        DROP TABLE exam;
        ALTER TABLE assessment DROP COLUMN exam_id;
        ALTER TABLE assessment DROP COLUMN kind;
        ALTER TABLE student_score DROP COLUMN source_locations_json;
        ALTER TABLE change_event DROP COLUMN source_locations_json;
        PRAGMA user_version = 2;
        PRAGMA foreign_keys = ON;
        """)
        XCTAssertEqual(try repository.database.databaseSchemaVersion(), 2)

        try repository.database.createEncryptedSnapshot(to: snapshotURL, encryptionKey: key)
        let restored = try SQLiteStudentRepository(databaseURL: snapshotURL, keyStore: FixedDatabaseKeyStore(key: key))
        XCTAssertEqual(try restored.database.databaseSchemaVersion(), 5)
        let restoredAssessment = try XCTUnwrap(restored.listAssessments(classID: schoolClass.id).first(where: { $0.id == legacyAssessment.id }))
        let restoredHistory = try XCTUnwrap(restored.studentGradeHistory(studentID: student.id).first(where: { $0.assessmentID == legacyAssessment.id }))
        XCTAssertEqual(restoredAssessment.title, legacyAssessment.title)
        XCTAssertEqual(restoredAssessment.maximumScore, legacyAssessment.maximumScore)
        XCTAssertNil(restoredAssessment.examID)
        XCTAssertEqual(restoredAssessment.kind, .subjectScore)
        XCTAssertEqual(restoredHistory.scoreValue, legacyScore.scoreValue)
        XCTAssertEqual(restoredHistory.scoreStatus, legacyScore.scoreStatus)
        XCTAssertEqual(restoredHistory.comment, legacyScore.comment)
        XCTAssertEqual(restoredHistory.id, legacyScore.id)

        try repository.database.migrateForTesting()
        XCTAssertEqual(try repository.database.databaseSchemaVersion(), 5)
        let migratedAssessment = try XCTUnwrap(repository.listAssessments(classID: schoolClass.id).first(where: { $0.id == legacyAssessment.id }))
        XCTAssertNil(migratedAssessment.examID)
        XCTAssertEqual(migratedAssessment.kind, .subjectScore)
        let migratedHistory = try XCTUnwrap(repository.studentGradeHistory(studentID: student.id).first(where: { $0.assessmentID == legacyAssessment.id }))
        XCTAssertEqual(migratedHistory.id, legacyScore.id)
        XCTAssertEqual(migratedHistory.scoreValue, legacyScore.scoreValue)
        XCTAssertEqual(migratedHistory.comment, legacyScore.comment)
    }

    func testDatabaseCannotOpenWithWrongKey() throws {
        let url = temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let originalKey = testKey()
        var wrongKey = testKey()
        while wrongKey == originalKey {
            wrongKey = testKey()
        }

        do {
            _ = try EncryptedDatabaseService(
                databaseURL: url,
                keyStore: FixedDatabaseKeyStore(key: originalKey)
            )
        }

        XCTAssertThrowsError(
            try EncryptedDatabaseService(
                databaseURL: url,
                keyStore: FixedDatabaseKeyStore(key: wrongKey)
            )
        )
    }

    func testImportedOpaqueStudentIDCanCreateAStudentWithoutAStudentNumber() throws {
        let csv = """
        student_id,name
        stu_imported_001,Student With Imported ID
        """

        try withRepository { repository, _ in
            let url = try writeSyntheticCSV(csv)
            defer { try? FileManager.default.removeItem(at: url) }

            let preview = try repository.previewImport(url, strictMatching: false)
            XCTAssertTrue(preview.canCommit)
            _ = try repository.commitImport(preview)

            let student = try XCTUnwrap(repository.listStudents(search: "Student With Imported ID", className: nil).first)
            XCTAssertEqual(student.name, "Student With Imported ID")
        }
    }

    func testInitialImportCreatesPhoneOnlyContacts() throws {
        let csv = """
        学号,姓名,性别,身份证,小学班级,联系方式一,联系方式二,家庭地址
        SYN-001,Synthetic Student,男,-,小学一班,138 0000 0000,,-
        """

        try withRepository { repository, _ in
            let url = try writeSyntheticCSV(csv)
            defer { try? FileManager.default.removeItem(at: url) }

            let preview = try repository.previewImport(url, strictMatching: false)
            XCTAssertTrue(preview.canCommit)
            XCTAssertEqual(preview.acceptedRows.count, 1)
            XCTAssertEqual(preview.acceptedRows[0].student.primarySchoolClass, "小学一班")
            XCTAssertEqual(preview.acceptedRows[0].contacts.count, 1)
            XCTAssertNil(preview.acceptedRows[0].contacts[0].name)
            XCTAssertNil(preview.acceptedRows[0].contacts[0].relation)

            let result = try repository.commitImport(preview)
            XCTAssertEqual(result.insertedCount, 1)
            XCTAssertEqual(try repository.listStudents(search: "Synthetic", className: nil).count, 1)

            let student = try XCTUnwrap(repository.listStudents(search: nil, className: nil).first)
            let details = try repository.getStudentDetails(studentID: student.id)
            let contact = try XCTUnwrap(details.contacts.first)
            XCTAssertEqual(contact.phone, "13800000000")
            XCTAssertNil(contact.name)
            XCTAssertNil(contact.relation)
            XCTAssertEqual(contact.sourceColumn, "联系方式一")
        }
    }

    func testManualContactEditAndBlankReimportPreservesFields() throws {
        let initialCSV = """
        学号,姓名,小学班级,联系方式一,联系方式二
        SYN-001,Synthetic Student,小学一班,13800000000,13900000000
        """
        let laterCSV = """
        学号,姓名,小学班级,联系方式一,联系方式二
        SYN-001,Synthetic Student,小学一班,13800000000,
        """

        try withRepository { repository, _ in
            let firstURL = try writeSyntheticCSV(initialCSV)
            defer { try? FileManager.default.removeItem(at: firstURL) }
            let firstResult = try repository.commitImport(repository.previewImport(firstURL, strictMatching: false))
            XCTAssertEqual(firstResult.insertedCount, 1)

            let student = try XCTUnwrap(repository.listStudents(search: "SYN-001", className: nil).first)
            var details = try repository.getStudentDetails(studentID: student.id)
            let importedContact = try XCTUnwrap(details.contacts.first(where: { $0.sourceColumn == "联系方式一" }))
            _ = try repository.updateParentContact(
                contactID: importedContact.id,
                draft: ParentContactDraft(
                    name: "Synthetic Parent",
                    relation: "父亲",
                    phone: importedContact.phone,
                    contactRole: ContactRole.parent.rawValue,
                    isPrimary: true
                )
            )

            let manualContact = try repository.addParentContact(
                studentID: student.id,
                draft: ParentContactDraft(
                    name: "Second Synthetic Contact",
                    relation: "监护人",
                    phone: "13700000000",
                    contactRole: ContactRole.guardian.rawValue,
                    isPrimary: false
                )
            )

            let laterURL = try writeSyntheticCSV(laterCSV)
            defer { try? FileManager.default.removeItem(at: laterURL) }
            let laterResult = try repository.commitImport(repository.previewImport(laterURL, strictMatching: false))
            XCTAssertEqual(laterResult.insertedCount, 0)
            XCTAssertEqual(laterResult.updatedCount, 1)

            details = try repository.getStudentDetails(studentID: student.id)
            let edited = try XCTUnwrap(details.contacts.first(where: { $0.id == importedContact.id }))
            XCTAssertEqual(edited.name, "Synthetic Parent")
            XCTAssertEqual(edited.relation, "父亲")
            XCTAssertEqual(details.contacts.count, 3, "A blank imported cell must not delete an existing contact.")

            try repository.archiveParentContact(contactID: manualContact.id)
            details = try repository.getStudentDetails(studentID: student.id)
            XCTAssertFalse(details.contacts.contains(where: { $0.id == manualContact.id }))
            XCTAssertGreaterThanOrEqual(try repository.database.changeEventCount(), 5)
        }
    }

    func testSearchByNameAndStudentNumber() throws {
        let csv = """
        学号,姓名,班级,小学班级,性别,联系方式一
        SYN-001,Synthetic Student,初一（8）班,小学一班,男,13800000000
        SYN-002,Another Synthetic Student,初一（8）班,小学二班,女,13900000000
        """

        try withRepository { repository, _ in
            let url = try writeSyntheticCSV(csv)
            defer { try? FileManager.default.removeItem(at: url) }
            _ = try repository.commitImport(repository.previewImport(url, strictMatching: false))

            XCTAssertEqual(try repository.listStudents(search: "Another", className: nil).count, 1)
            XCTAssertEqual(try repository.listStudents(search: "SYN-002", className: nil).count, 1)
            XCTAssertEqual(try repository.listStudents(search: nil, className: "初一（8）班").count, 2)
            XCTAssertEqual(try repository.listStudents(search: nil, className: "小学一班").count, 0)
            XCTAssertEqual(try repository.listStudents(search: "SYN-001", className: nil).first?.gender, "男")
        }
    }

    func testTableTitleBecomesCurrentClassAndPrimarySchoolClassRemainsSecondary() {
        let document = ParsedImportDocument(
            sourceFilename: "2026级初一（8）班学生信息表.xlsx",
            sourceHash: "title-class-hash",
            headers: ["学号", "姓名", "小学班级"],
            rows: [["SYN-001", "Synthetic Student", "小学一班"]],
            tableTitle: "2026级初一（8）班学生信息表"
        )

        XCTAssertEqual(document.currentClassName, "初一（8）班")

        let preview = ImportService().buildPreview(from: document, strictMatching: false)
        XCTAssertTrue(preview.canCommit)
        XCTAssertEqual(preview.acceptedRows.first?.student.className, "初一（8）班")
        XCTAssertEqual(preview.acceptedRows.first?.student.primarySchoolClass, "小学一班")
    }

    func testCSVTitleRowIsDetectedBeforeTheHeader() throws {
        let csv = """
        2026级初一（8）班学生信息表,,
        学号,姓名,小学班级
        SYN-001,Synthetic Student,小学一班
        """

        let table = try CSVParser.parse(data: Data(csv.utf8))
        XCTAssertEqual(table.headerRowNumber, 2)
        XCTAssertEqual(table.tableTitle, "2026级初一（8）班学生信息表")

        let document = ParsedImportDocument(
            sourceFilename: "students.csv",
            sourceHash: "csv-title-hash",
            headers: table.headers,
            rows: table.rows,
            headerRowNumber: table.headerRowNumber,
            tableTitle: table.tableTitle
        )
        XCTAssertEqual(document.currentClassName, "初一（8）班")
    }

    func testManualStudentAddAndArchive() throws {
        try withRepository { repository, _ in
            let student = try repository.addStudent(
                draft: StudentDraft(
                    name: "Manual Synthetic Student",
                    className: "初一（8）班",
                    studentNumber: "MANUAL-001",
                    gender: "女"
                )
            )

            XCTAssertEqual(student.className, "初一（8）班")
            XCTAssertEqual(student.gender, "女")
            XCTAssertEqual(try repository.listStudents(search: nil, className: "初一（8）班").count, 1)

            try repository.archiveStudent(studentID: student.id)

            XCTAssertTrue(try repository.listStudents(search: "Manual Synthetic Student", className: nil).isEmpty)
            XCTAssertThrowsError(try repository.getStudentDetails(studentID: student.id))
            XCTAssertGreaterThanOrEqual(try repository.database.changeEventCount(), 2)
        }
    }

    func testGenderAppearanceMapsCommonValues() {
        XCTAssertEqual(StudentGenderAppearance(gender: "男"), .male)
        XCTAssertEqual(StudentGenderAppearance(gender: "female"), .female)
        XCTAssertEqual(StudentGenderAppearance(gender: nil), .other)
    }

    func testGradeImportSupportsZeroAbsentAndBlankPreservation() throws {
        try withRepository { repository, _ in
            let firstURL = try writeSyntheticCSV("""
            学号,姓名,班级
            GRADE-001,Grade Student,初一（8）班
            GRADE-002,Absent Student,初一（8）班
            """)
            defer { try? FileManager.default.removeItem(at: firstURL) }
            _ = try repository.commitImport(repository.previewImport(firstURL, strictMatching: false))

            let classID = try XCTUnwrap(repository.listClasses().first?.id)
            let gradeURL = try writeSyntheticCSV("""
            学号,姓名,成绩,状态,备注
            GRADE-001,Grade Student,0,,实际零分
            GRADE-002,Absent Student,,缺考,
            """)
            defer { try? FileManager.default.removeItem(at: gradeURL) }
            let preview = try repository.previewGradeImport(gradeURL, classID: classID, assessmentID: nil, assessmentTitle: "第一单元测试", assessmentDate: "2026-09-12", maximumScore: 100, mode: .create, strictMatching: false)
            XCTAssertTrue(preview.canCommit)
            let result = try repository.commitGradeImport(preview)

            let listedClass = try XCTUnwrap(repository.listClasses().first(where: { $0.id == classID }))
            XCTAssertEqual(listedClass.name, "初一（8）班")
            let listedAssessment = try XCTUnwrap(repository.listAssessments(classID: classID).first(where: { $0.id == result.assessmentID }))
            XCTAssertEqual(listedAssessment.title, "第一单元测试")

            let firstStudent = try XCTUnwrap(repository.listStudents(search: "GRADE-001", className: nil).first)
            let firstHistory = try XCTUnwrap(repository.studentGradeHistory(studentID: firstStudent.id).first)
            XCTAssertEqual(firstHistory.scoreValue, 0)
            XCTAssertEqual(firstHistory.scoreStatus, .scored)

            let secondStudent = try XCTUnwrap(repository.listStudents(search: "GRADE-002", className: nil).first)
            XCTAssertEqual(try repository.studentGradeHistory(studentID: secondStudent.id).first?.scoreStatus, .absent)

            let blankURL = try writeSyntheticCSV("""
            学号,姓名,成绩
            GRADE-001,Grade Student,
            """)
            defer { try? FileManager.default.removeItem(at: blankURL) }
            let blankPreview = try repository.previewGradeImport(blankURL, classID: classID, assessmentID: result.assessmentID, assessmentTitle: "第一单元测试", assessmentDate: "2026-09-12", maximumScore: 100, mode: .update, strictMatching: false)
            let blankResult = try repository.commitGradeImport(blankPreview)
            XCTAssertEqual(blankResult.skippedCount, 1)
            XCTAssertEqual(try repository.studentGradeHistory(studentID: firstStudent.id).first?.scoreValue, 0)
        }
    }

    func testGradeImportDoesNotCreateUnknownStudentProfiles() throws {
        try withRepository { repository, _ in
            let rosterURL = try writeSyntheticCSV("""
            学号,姓名,班级
            GRADE-003,Known Student,初一（8）班
            """)
            defer { try? FileManager.default.removeItem(at: rosterURL) }
            _ = try repository.commitImport(repository.previewImport(rosterURL, strictMatching: false))
            let classID = try XCTUnwrap(repository.listClasses().first?.id)

            let gradeURL = try writeSyntheticCSV("""
            学号,姓名,成绩
            UNKNOWN-001,Unknown Student,88
            """)
            defer { try? FileManager.default.removeItem(at: gradeURL) }
            let preview = try repository.previewGradeImport(gradeURL, classID: classID, assessmentID: nil, assessmentTitle: "周测", assessmentDate: nil, maximumScore: 100, mode: .create, strictMatching: false)
            XCTAssertFalse(preview.canCommit)
            XCTAssertTrue(preview.issues.contains(where: { $0.code == "unmatched_grade_student" }))
            XCTAssertTrue(try repository.listStudents(search: "Unknown Student", className: nil).isEmpty)
        }
    }

    func testGradeImportDoesNotUseNameAsStudentKey() throws {
        try withRepository { repository, _ in
            let rosterURL = try writeSyntheticCSV("""
            学号,姓名,班级
            GRADE-004,同名学生,初一（8）班
            GRADE-005,同名学生,初一（8）班
            """)
            defer { try? FileManager.default.removeItem(at: rosterURL) }
            _ = try repository.commitImport(repository.previewImport(rosterURL, strictMatching: false))
            let classID = try XCTUnwrap(repository.listClasses().first?.id)

            let gradeURL = try writeSyntheticCSV("""
            姓名,成绩
            同名学生,88
            """)
            defer { try? FileManager.default.removeItem(at: gradeURL) }
            let preview = try repository.previewGradeImport(gradeURL, classID: classID, assessmentID: nil, assessmentTitle: "同名测试", assessmentDate: "2026-09-13", maximumScore: 100, mode: .create, strictMatching: false)

            XCTAssertFalse(preview.canCommit)
            XCTAssertTrue(preview.issues.contains { $0.code == "missing_identity_mapping" })
            XCTAssertTrue(preview.issues.contains { $0.code == "missing_student_identity" })
        }
    }

    func testGradePipelineAcceptsTwoLayoutsAsEquivalentCanonicalRecords() throws {
        let pipeline = GradeImportPipeline()
        let definition = ScoreDefinition(id: "math", label: "数学", maximumScore: 100)
        let metadata = GradeExamMetadata(title: "期中考试", confirmedClassID: "class-1", confirmedClassName: "初一（8）班")

        let firstRows = [
            ["姓名", "学科1", "学科2", "总分"],
            ["张三", "90", "88", "178"]
        ]
        let firstWorkbook = rawWorkbook(firstRows, filename: "subjects.csv")
        let firstSelection = TableSelection(worksheetID: "csv-sheet-1", headerRows: 1...1, dataRows: 2...2)
        let firstColumns = pipeline.columns(for: firstSelection, in: firstWorkbook)
        var firstMapping = GradeImportMappingPlan(selection: firstSelection, scoreDefinitions: [definition], metadata: metadata)
        firstMapping.columnRoles[firstColumns[0].id] = .identity(.name)
        firstMapping.columnRoles[firstColumns[1].id] = .score(scoreDefinitionID: definition.id)
        let first = pipeline.normalize(workbook: firstWorkbook, plan: firstMapping, columns: firstColumns).records

        let secondRows = [
            ["初一（8）班期中考试"],
            ["序号", "姓名", "得分", "班名", "校名"],
            ["1", "张三", "90", "初一（8）班", "实验中学"]
        ]
        let secondWorkbook = rawWorkbook(secondRows, filename: "ranked.csv")
        let secondSelection = TableSelection(worksheetID: "csv-sheet-1", headerRows: 2...2, dataRows: 3...3)
        let secondColumns = pipeline.columns(for: secondSelection, in: secondWorkbook)
        var secondMapping = GradeImportMappingPlan(selection: secondSelection, scoreDefinitions: [definition], metadata: metadata)
        secondMapping.columnRoles[secondColumns[0].id] = .ignored
        secondMapping.columnRoles[secondColumns[1].id] = .identity(.name)
        secondMapping.columnRoles[secondColumns[2].id] = .score(scoreDefinitionID: definition.id)
        secondMapping.columnRoles[secondColumns[3].id] = .identity(.className)
        secondMapping.columnRoles[secondColumns[4].id] = .ignored
        let second = pipeline.normalize(workbook: secondWorkbook, plan: secondMapping, columns: secondColumns).records

        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(first[0].identity.name, second[0].identity.name)
        XCTAssertEqual(first[0].scoreDefinitionID, second[0].scoreDefinitionID)
        XCTAssertEqual(first[0].operation, second[0].operation)
        XCTAssertEqual(second[0].sourceLocations.first?.row, 3)
        let proposal = pipeline.inspect(secondWorkbook)
        XCTAssertFalse(proposal.candidates.isEmpty)
        XCTAssertTrue(proposal.candidates[0].score > 0)
    }

    func testDuplicateAndBlankHeaderLabelsKeepIndependentColumnIdentities() {
        let columns = [
            SourceColumn(worksheetID: "sheet-A", column: 1, headerComponents: ["成绩"]),
            SourceColumn(worksheetID: "sheet-A", column: 2, headerComponents: ["成绩"]),
            SourceColumn(worksheetID: "sheet-A", column: 3, headerComponents: [])
        ]
        XCTAssertEqual(Set(columns.map(\.id)).count, 3)
        XCTAssertEqual(columns[0].displayLabel, columns[1].displayLabel)
        XCTAssertTrue(columns[2].displayLabel.isEmpty)
        XCTAssertNotEqual(columns[0].id, columns[1].id)
    }

    func testWorkbookRemainsManuallyUsableWhenDetectionIsUncertain() throws {
        let data = Data("Key,Learner,Metric\nA-1,Student One,7\n".utf8)
        let workbook = try RawWorkbookDecoder().decode(data: data, filename: "uncertain.csv")
        let pipeline = GradeImportPipeline()
        let proposal = pipeline.inspect(workbook)
        XCTAssertTrue(proposal.candidates.isEmpty)
        XCTAssertEqual(workbook.worksheets.first?.value(row: 2, column: 3), "7")

        let selection = TableSelection(worksheetID: "csv-sheet-1", headerRows: 1...1, dataRows: 2...2)
        let columns = pipeline.columns(for: selection, in: workbook)
        let definition = ScoreDefinition(id: "metric", label: "任意指标", maximumScore: 10)
        var mapping = GradeImportMappingPlan(selection: selection, scoreDefinitions: [definition], metadata: GradeExamMetadata(title: "手动导入", confirmedClassID: "class"))
        mapping.columnRoles[columns[1].id] = .identity(.name)
        mapping.columnRoles[columns[2].id] = .score(scoreDefinitionID: definition.id)
        XCTAssertEqual(pipeline.normalize(workbook: workbook, plan: mapping, columns: columns).records.count, 1)
    }

    func testMergedHeadersAndExcludedRowsRetainOriginalProvenance() {
        let worksheet = RawWorksheet(id: "sheet-4", displayName: "成绩", cells: [
            RawCell(row: 2, column: 1, value: "学号"), RawCell(row: 2, column: 2, value: "姓名"),
            RawCell(row: 2, column: 3, value: "成绩"), RawCell(row: 3, column: 3, value: "数学"), RawCell(row: 3, column: 4, value: "英语"),
            RawCell(row: 4, column: 1, value: "S-1"), RawCell(row: 4, column: 2, value: "张三"), RawCell(row: 4, column: 3, value: "9"), RawCell(row: 4, column: 4, value: "8"),
            RawCell(row: 7, column: 1, value: "S-2"), RawCell(row: 7, column: 2, value: "李四"), RawCell(row: 7, column: 3, value: "10"), RawCell(row: 7, column: 4, value: "7")
        ], mergedRanges: [MergedCellRange(firstRow: 2, firstColumn: 3, lastRow: 2, lastColumn: 4)])
        let workbook = RawWorkbook(sourceFilename: "merged.xlsx", contentHash: "hash", worksheets: [worksheet])
        let selection = TableSelection(worksheetID: worksheet.id, headerRows: 2...3, dataRows: 4...7, excludedRows: [5, 6])
        let pipeline = GradeImportPipeline()
        let columns = pipeline.columns(for: selection, in: workbook)
        XCTAssertEqual(columns[2].headerComponents, ["成绩", "数学"])
        XCTAssertEqual(columns[3].headerComponents, ["成绩", "英语"])
        var mapping = pipeline.proposedMapping(for: selection, in: workbook, metadata: GradeExamMetadata(title: "考试", confirmedClassID: "c"))
        mapping.columnRoles[columns[0].id] = .identity(.studentNumber)
        mapping.columnRoles[columns[1].id] = .identity(.name)
        mapping.columnRoles[columns[2].id] = .score(scoreDefinitionID: mapping.scoreDefinitions[0].id)
        mapping.scoreDefinitions[0].label = "数学"
        mapping.columnRoles[columns[3].id] = .score(scoreDefinitionID: mapping.scoreDefinitions[1].id)
        mapping.scoreDefinitions[1].label = "英语"
        let result = pipeline.normalize(workbook: workbook, plan: mapping, columns: columns)
        XCTAssertEqual(result.records.filter { $0.scoreDefinitionID == mapping.scoreDefinitions[0].id }.compactMap { $0.sourceLocations.first(where: { $0.column == 3 })?.row }, [4, 7])
        XCTAssertTrue(result.records.contains(where: { $0.sourceRowID == "sheet-4:r7" }))
    }

    func testProposedMappingAssociatesMergedStatusAndCommentsWithTheirSubject() throws {
        let workbook = mergedSubjectWorkbook()
        let pipeline = GradeImportPipeline()
        let selection = TableSelection(worksheetID: "merged-grades", headerRows: 2...3, dataRows: 4...5)
        let columns = pipeline.columns(for: selection, in: workbook)
        let mapping = pipeline.proposedMapping(for: selection, in: workbook, metadata: GradeExamMetadata(title: "期中考试", confirmedClassID: "class-1"))
        let definitions = Dictionary(uniqueKeysWithValues: mapping.scoreDefinitions.map { ($0.label, $0.id) })
        let mathID = try XCTUnwrap(definitions["数学"])
        let englishID = try XCTUnwrap(definitions["英语"])
        let roles = Dictionary(uniqueKeysWithValues: columns.compactMap { column -> (Int, GradeColumnRole)? in
            mapping.columnRoles[column.id].map { (column.column, $0) }
        })

        XCTAssertEqual(definitions.count, 2)
        XCTAssertEqual(roles[3], .score(scoreDefinitionID: mathID))
        XCTAssertEqual(roles[4], .status(scoreDefinitionID: mathID))
        XCTAssertEqual(roles[5], .comment(scoreDefinitionID: mathID))
        XCTAssertEqual(roles[6], .score(scoreDefinitionID: englishID))
        XCTAssertEqual(roles[7], .status(scoreDefinitionID: englishID))
        XCTAssertEqual(roles[8], .comment(scoreDefinitionID: englishID))
    }

    func testGenericStatusAndCommentMapOnlyWhenThereIsOneScoreDefinition() throws {
        let pipeline = GradeImportPipeline()
        let single = rawWorkbook([ ["学号", "数学", "状态", "备注"], ["S-1", "90", "正常", "已阅"] ], filename: "single-generic.csv")
        let singleSelection = TableSelection(worksheetID: "csv-sheet-1", headerRows: 1...1, dataRows: 2...2)
        let singleColumns = pipeline.columns(for: singleSelection, in: single)
        let singleMapping = pipeline.proposedMapping(for: singleSelection, in: single, metadata: GradeExamMetadata(title: "测验", confirmedClassID: "class-1"))
        let definitionID = try XCTUnwrap(singleMapping.scoreDefinitions.first?.id)
        XCTAssertEqual(singleMapping.columnRoles[singleColumns[2].id], .status(scoreDefinitionID: definitionID))
        XCTAssertEqual(singleMapping.columnRoles[singleColumns[3].id], .comment(scoreDefinitionID: definitionID))

        let multiple = rawWorkbook([ ["学号", "数学", "英语", "状态", "备注"], ["S-1", "90", "18", "正常", "待确认"] ], filename: "multi-generic.csv")
        let multipleSelection = TableSelection(worksheetID: "csv-sheet-1", headerRows: 1...1, dataRows: 2...2)
        let multipleColumns = pipeline.columns(for: multipleSelection, in: multiple)
        let multipleMapping = pipeline.proposedMapping(for: multipleSelection, in: multiple, metadata: GradeExamMetadata(title: "测验", confirmedClassID: "class-1"))
        XCTAssertEqual(multipleMapping.scoreDefinitions.count, 2)
        XCTAssertEqual(multipleMapping.columnRoles[multipleColumns[3].id], .ignored)
        XCTAssertEqual(multipleMapping.columnRoles[multipleColumns[4].id], .ignored)
    }

    func testExcludedOrIgnoredStatusAndCommentDoNotEnterNormalizationOrProvenance() {
        let workbook = rawWorkbook([["学号", "数学", "状态", "备注"], ["S-1", "90", "缺考", "不可写入"]], filename: "excluded-roles.csv")
        let pipeline = GradeImportPipeline()
        let selection = TableSelection(worksheetID: "csv-sheet-1", headerRows: 1...1, dataRows: 2...2, excludedColumns: [3, 4])
        let columns = pipeline.columns(for: selection, in: workbook)
        let definition = ScoreDefinition(id: "math", label: "数学")
        var mapping = GradeImportMappingPlan(selection: selection, scoreDefinitions: [definition], metadata: GradeExamMetadata(title: "测验", confirmedClassID: "class-1"))
        mapping.columnRoles[columns[0].id] = .identity(.studentNumber)
        mapping.columnRoles[columns[1].id] = .score(scoreDefinitionID: definition.id)
        mapping.columnRoles[columns[2].id] = .status(scoreDefinitionID: definition.id)
        mapping.columnRoles[columns[3].id] = .comment(scoreDefinitionID: definition.id)

        let excludedResult = pipeline.normalize(workbook: workbook, plan: mapping, columns: columns)
        XCTAssertFalse(excludedResult.issues.contains { $0.code == "invalid_score_status" || $0.code == "contradictory_score_status" })
        XCTAssertEqual(excludedResult.records.count, 1)
        XCTAssertNil(excludedResult.records[0].comment)
        XCTAssertEqual(Set(excludedResult.records[0].sourceLocations.map(\.column)), Set([1, 2]))

        mapping.selection.excludedColumns = []
        mapping.columnRoles[columns[2].id] = .ignored
        mapping.columnRoles[columns[3].id] = .ignored
        let ignoredResult = pipeline.normalize(workbook: workbook, plan: mapping, columns: columns)
        XCTAssertFalse(ignoredResult.issues.contains { $0.code == "invalid_score_status" || $0.code == "contradictory_score_status" })
        XCTAssertNil(ignoredResult.records.first?.comment)
        XCTAssertEqual(Set(ignoredResult.records[0].sourceLocations.map(\.column)), Set([1, 2]))
    }

    func testRemovingScoreDefinitionClearsOnlyItsMappingsAndRemainingDefinitionCanCommit() throws {
        try withRepository { repository, _ in
            let roster = try writeSyntheticCSV("""
            学号,姓名,班级
            DEL-001,Removal Student,初一（8）班
            """)
            defer { try? FileManager.default.removeItem(at: roster) }
            _ = try repository.commitImport(repository.previewImport(roster, strictMatching: false))
            let schoolClass = try XCTUnwrap(repository.listClasses().first)

            let workbook = rawWorkbook([["学号", "数学", "数学状态", "英语", "英语状态"], ["DEL-001", "90", "正常", "18", "正常"]], filename: "remove-definition.csv")
            let proposal = GradeImportPipeline().inspect(workbook)
            let selection = TableSelection(worksheetID: "csv-sheet-1", headerRows: 1...1, dataRows: 2...2)
            let columns = GradeImportPipeline().columns(for: selection, in: workbook)
            let math = ScoreDefinition(id: "math", label: "数学")
            let english = ScoreDefinition(id: "english", label: "英语", maximumScore: 20)
            var mapping = GradeImportMappingPlan(selection: selection, scoreDefinitions: [math, english], metadata: GradeExamMetadata(title: "仅英语", confirmedClassID: schoolClass.id, confirmedClassName: schoolClass.name))
            mapping.columnRoles[columns[0].id] = .identity(.studentNumber)
            mapping.columnRoles[columns[1].id] = .score(scoreDefinitionID: math.id)
            mapping.columnRoles[columns[2].id] = .status(scoreDefinitionID: math.id)
            mapping.columnRoles[columns[3].id] = .score(scoreDefinitionID: english.id)
            mapping.columnRoles[columns[4].id] = .status(scoreDefinitionID: english.id)

            mapping.removeScoreDefinition(id: math.id)
            XCTAssertEqual(mapping.scoreDefinitions.map(\.id), [english.id])
            XCTAssertEqual(mapping.columnRoles[columns[1].id], .ignored)
            XCTAssertEqual(mapping.columnRoles[columns[2].id], .ignored)
            XCTAssertEqual(mapping.columnRoles[columns[3].id], .score(scoreDefinitionID: english.id))
            let preview = try repository.previewGradeImport(proposal: proposal, mapping: mapping, manualSelections: [:])
            let plan = try XCTUnwrap(preview.commitPlan)
            XCTAssertEqual(plan.assessments.map(\.scoreDefinitionID), [english.id])
            _ = try repository.commitGradeImport(plan)
            let history = try repository.studentGradeHistory(studentID: try XCTUnwrap(repository.listStudents(search: "DEL-001", className: nil).first?.id))
            XCTAssertEqual(history.count, 1)
            XCTAssertEqual(history.first?.subject, "英语")

            mapping.removeScoreDefinition(id: english.id)
            XCTAssertTrue(GradeImportPipeline().validateMapping(mapping, columns: columns).contains { $0.code == "missing_score_definition" })
        }
    }

    func testMergedMultiSubjectPipelineInspectPreviewAndCommitPreservesStatusesCommentsAndTotal() throws {
        try withRepository { repository, _ in
            let roster = try writeSyntheticCSV("""
            学号,姓名,班级
            PIPE-001,管线学生甲,初一（8）班
            PIPE-002,管线学生乙,初一（8）班
            """)
            defer { try? FileManager.default.removeItem(at: roster) }
            _ = try repository.commitImport(repository.previewImport(roster, strictMatching: false))
            let schoolClass = try XCTUnwrap(repository.listClasses().first)

            let workbook = mergedSubjectWorkbook()
            let proposal = GradeImportPipeline().inspect(workbook)
            let selection = try XCTUnwrap(proposal.candidates.first(where: { $0.selection.headerRows == 2...3 && $0.selection.dataRows.lowerBound == 4 })?.selection)
            var metadata = GradeExamMetadata(title: "合并表头期中考试", assessmentDate: "2026-10-01", confirmedClassID: schoolClass.id, confirmedClassName: schoolClass.name)
            metadata.schoolTerm = "2026 秋"
            var mapping = GradeImportPipeline().proposedMapping(for: selection, in: workbook, metadata: metadata)
            XCTAssertEqual(Set(mapping.scoreDefinitions.map(\.label)), Set(["数学", "英语", "总分"]))
            if let totalIndex = mapping.scoreDefinitions.firstIndex(where: { $0.label == "总分" }) {
                mapping.scoreDefinitions[totalIndex].maximumScore = 200
            }
            let preview = try repository.previewGradeImport(proposal: proposal, mapping: mapping, manualSelections: [:])
            let plan = try XCTUnwrap(preview.commitPlan, "自动提取的合并表头映射应可提交")
            XCTAssertEqual(Set(preview.resolvedRecords.map(\.studentID)), Set(try repository.listStudents(search: "PIPE-", className: nil).map(\.id)))
            XCTAssertTrue(preview.resolvedRecords.allSatisfy { $0.resolutionMethod == "studentNumber" })
            let math = try XCTUnwrap(mapping.scoreDefinitions.first(where: { $0.label == "数学" }))
            let english = try XCTUnwrap(mapping.scoreDefinitions.first(where: { $0.label == "英语" }))
            let total = try XCTUnwrap(mapping.scoreDefinitions.first(where: { $0.label == "总分" }))
            let mathAbsent = try XCTUnwrap(preview.normalizedRecords.first(where: { $0.sourceRowID == "merged-grades:r5" && $0.scoreDefinitionID == math.id }))
            XCTAssertEqual(mathAbsent.operation, .setStatus(.absent))
            XCTAssertEqual(mathAbsent.comment, "需补测")
            let englishSecond = try XCTUnwrap(preview.normalizedRecords.first(where: { $0.sourceRowID == "merged-grades:r5" && $0.scoreDefinitionID == english.id }))
            XCTAssertEqual(englishSecond.operation, .setScore(16))
            XCTAssertEqual(englishSecond.comment, "持续进步")
            XCTAssertEqual(preview.normalizedRecords.first(where: { $0.sourceRowID == "merged-grades:r5" && $0.scoreDefinitionID == total.id })?.operation, .setScore(16))

            _ = try repository.commitGradeImport(plan)
            let assessments = try repository.listAssessments(classID: schoolClass.id)
            XCTAssertEqual(assessments.count, 3)
            let examIDs = Set(assessments.compactMap(\.examID))
            XCTAssertEqual(examIDs.count, 1)
            XCTAssertTrue(assessments.contains { $0.kind == .total && $0.subject == nil && $0.maximumScore == 200 })
            XCTAssertEqual(Set(assessments.filter { $0.kind == .subjectScore }.compactMap(\.subject)), Set(["数学", "英语"]))

            let studentB = try XCTUnwrap(repository.listStudents(search: "PIPE-002", className: nil).first)
            let history = try repository.studentGradeHistory(studentID: studentB.id)
            XCTAssertEqual(history.first(where: { $0.subject == "数学" })?.scoreStatus, .absent)
            XCTAssertEqual(history.first(where: { $0.subject == "数学" })?.comment, "需补测")
            XCTAssertEqual(history.first(where: { $0.subject == "英语" })?.scoreValue, 16)
            XCTAssertEqual(history.first(where: { $0.subject == "英语" })?.comment, "持续进步")
            XCTAssertEqual(history.first(where: { $0.kind == .total })?.scoreValue, 16)
            let studentA = try XCTUnwrap(repository.listStudents(search: "PIPE-001", className: nil).first)
            let historyA = try repository.studentGradeHistory(studentID: studentA.id)
            XCTAssertEqual(historyA.first(where: { $0.subject == "数学" })?.scoreValue, 92)
            XCTAssertEqual(historyA.first(where: { $0.subject == "英语" })?.scoreValue, 18)
            XCTAssertEqual(historyA.first(where: { $0.kind == .total })?.scoreValue, 110)
            XCTAssertTrue(history.allSatisfy { $0.examID == assessments.first?.examID })
        }
    }

    func testTitledSingleScorePipelineInspectPreviewAndCommit() throws {
        try withRepository { repository, _ in
            let roster = try writeSyntheticCSV("""
            学号,姓名,班级
            TITLE-001,标题学生,初一（8）班
            """)
            defer { try? FileManager.default.removeItem(at: roster) }
            _ = try repository.commitImport(repository.previewImport(roster, strictMatching: false))
            let schoolClass = try XCTUnwrap(repository.listClasses().first)
            let workbook = rawWorkbook([["初一（8）班期中考试"], ["学号", "姓名", "语文"], ["TITLE-001", "标题学生", "88"]], filename: "titled-single.csv")
            let proposal = GradeImportPipeline().inspect(workbook)
            let selection = try XCTUnwrap(proposal.candidates.first(where: { $0.selection.headerRows == 2...2 && $0.selection.dataRows.lowerBound == 3 })?.selection)
            let mapping = GradeImportPipeline().proposedMapping(for: selection, in: workbook, metadata: GradeExamMetadata(title: "标题行单科考试", confirmedClassID: schoolClass.id, confirmedClassName: schoolClass.name))
            XCTAssertEqual(mapping.scoreDefinitions.count, 1)
            XCTAssertEqual(mapping.scoreDefinitions.first?.label, "语文")
            let preview = try repository.previewGradeImport(proposal: proposal, mapping: mapping, manualSelections: [:])
            let plan = try XCTUnwrap(preview.commitPlan)
            XCTAssertEqual(preview.resolvedRecords.first?.studentID, try XCTUnwrap(repository.listStudents(search: "TITLE-001", className: nil).first?.id))
            _ = try repository.commitGradeImport(plan)
            let assessment = try XCTUnwrap(repository.listAssessments(classID: schoolClass.id).first)
            XCTAssertEqual(assessment.kind, .subjectScore)
            XCTAssertEqual(assessment.subject, "语文")
            let history = try repository.studentGradeHistory(studentID: try XCTUnwrap(repository.listStudents(search: "TITLE-001", className: nil).first?.id))
            XCTAssertEqual(history.first?.scoreValue, 88)
            XCTAssertEqual(history.first?.examID, assessment.examID)
        }
    }

    func testCreateActionClearsUpdateTargetAndFreshPreviewCreatesWithoutChangingPriorAssessment() throws {
        try withRepository { repository, _ in
            let roster = try writeSyntheticCSV("""
            学号,姓名,班级
            ACTION-001,操作学生,初一（8）班
            """)
            defer { try? FileManager.default.removeItem(at: roster) }
            _ = try repository.commitImport(repository.previewImport(roster, strictMatching: false))
            let schoolClass = try XCTUnwrap(repository.listClasses().first)
            let initial = try writeSyntheticCSV("""
            学号,姓名,成绩,备注
            ACTION-001,操作学生,75,原始备注
            """)
            defer { try? FileManager.default.removeItem(at: initial) }
            let initialResult = try repository.commitGradeImport(repository.previewGradeImport(initial, classID: schoolClass.id, assessmentID: nil, assessmentTitle: "已有测验", assessmentDate: nil, maximumScore: 100, mode: .create, strictMatching: false))
            let previousAssessment = try XCTUnwrap(repository.listAssessments(classID: schoolClass.id).first(where: { $0.id == initialResult.assessmentID }))

            let workbook = rawWorkbook([["学号", "数学"], ["ACTION-001", "88"]], filename: "new-target.csv")
            let proposal = GradeImportPipeline().inspect(workbook)
            let selection = TableSelection(worksheetID: "csv-sheet-1", headerRows: 1...1, dataRows: 2...2)
            let columns = GradeImportPipeline().columns(for: selection, in: workbook)
            var definition = ScoreDefinition(id: "math-new", label: "数学", action: .update, targetAssessmentID: "old-target", expectedTargetUpdatedAt: "old-version")
            definition.setTargetAssessmentID(previousAssessment.id)
            XCTAssertNil(definition.expectedTargetUpdatedAt)
            var updateMapping = GradeImportMappingPlan(selection: selection, scoreDefinitions: [definition], metadata: GradeExamMetadata(title: "新测验", confirmedClassID: schoolClass.id, confirmedClassName: schoolClass.name))
            updateMapping.columnRoles[columns[0].id] = .identity(.studentNumber)
            updateMapping.columnRoles[columns[1].id] = .score(scoreDefinitionID: definition.id)
            let updatePreview = try repository.previewGradeImport(proposal: proposal, mapping: updateMapping, manualSelections: [:])
            XCTAssertEqual(updatePreview.mapping.scoreDefinitions.first?.targetAssessmentID, previousAssessment.id)
            let freshlyPreparedToken = try XCTUnwrap(updatePreview.mapping.scoreDefinitions.first?.expectedTargetUpdatedAt)

            let residualCreate = ScoreDefinition(id: "residual-create", label: "数学", action: .create, targetAssessmentID: previousAssessment.id, expectedTargetUpdatedAt: "stale-version")
            var residualMapping = updateMapping
            residualMapping.scoreDefinitions = [residualCreate]
            residualMapping.columnRoles[columns[1].id] = .score(scoreDefinitionID: residualCreate.id)
            let residualPreview = GradeImportPipeline().preview(
                proposal: proposal,
                mapping: residualMapping,
                students: [GradeStudentCandidate(id: try XCTUnwrap(repository.listStudents(search: "ACTION-001", className: nil).first?.id), studentNumber: "ACTION-001", name: "操作学生")]
            )
            let residualPlan = try XCTUnwrap(residualPreview.commitPlan)
            XCTAssertNil(residualPlan.scoreDefinitions.first?.targetAssessmentID)
            XCTAssertNil(residualPlan.scoreDefinitions.first?.expectedTargetUpdatedAt)
            XCTAssertNil(residualPlan.assessments.first?.assessmentID)
            XCTAssertNil(residualPlan.scoreOperations.first?.assessmentID)

            var createDefinition = try XCTUnwrap(updatePreview.mapping.scoreDefinitions.first)
            createDefinition.setAction(.create)
            XCTAssertNil(createDefinition.targetAssessmentID)
            XCTAssertNil(createDefinition.expectedTargetUpdatedAt)
            var createMapping = updatePreview.mapping
            createMapping.scoreDefinitions[0] = createDefinition
            let createPreview = try repository.previewGradeImport(proposal: proposal, mapping: createMapping, manualSelections: [:])
            let createPlan = try XCTUnwrap(createPreview.commitPlan)
            XCTAssertNil(createPlan.scoreDefinitions.first?.targetAssessmentID)
            XCTAssertNil(createPlan.scoreDefinitions.first?.expectedTargetUpdatedAt)
            XCTAssertNil(createPlan.assessments.first?.assessmentID)
            XCTAssertNil(createPlan.scoreOperations.first?.assessmentID)
            XCTAssertNotEqual(freshlyPreparedToken, createPlan.assessments.first?.expectedUpdatedAt)

            let result = try repository.commitGradeImport(createPlan)
            XCTAssertNotEqual(result.assessmentID, previousAssessment.id)
            let assessments = try repository.listAssessments(classID: schoolClass.id)
            XCTAssertEqual(assessments.count, 2)
            let priorHistory = try repository.studentGradeHistory(studentID: try XCTUnwrap(repository.listStudents(search: "ACTION-001", className: nil).first?.id))
            XCTAssertEqual(priorHistory.first(where: { $0.assessmentID == previousAssessment.id })?.scoreValue, 75)
            XCTAssertEqual(priorHistory.first(where: { $0.assessmentID == result.assessmentID })?.scoreValue, 88)
            XCTAssertEqual(priorHistory.first(where: { $0.assessmentID == previousAssessment.id })?.comment, "原始备注")
        }
    }

    func testExcludedStatusAndCommentPreserveExistingCommentOnAssessmentUpdate() throws {
        try withRepository { repository, _ in
            let roster = try writeSyntheticCSV("""
            学号,姓名,班级
            EXC-001,排除列学生,初一（8）班
            """)
            defer { try? FileManager.default.removeItem(at: roster) }
            _ = try repository.commitImport(repository.previewImport(roster, strictMatching: false))
            let schoolClass = try XCTUnwrap(repository.listClasses().first)
            let initial = try writeSyntheticCSV("""
            学号,姓名,成绩,备注
            EXC-001,排除列学生,75,保留此评语
            """)
            defer { try? FileManager.default.removeItem(at: initial) }
            let initialResult = try repository.commitGradeImport(repository.previewGradeImport(initial, classID: schoolClass.id, assessmentID: nil, assessmentTitle: "原测验", assessmentDate: nil, maximumScore: 100, mode: .create, strictMatching: false))
            let student = try XCTUnwrap(repository.listStudents(search: "EXC-001", className: nil).first)

            let workbook = rawWorkbook([["学号", "数学", "状态", "备注"], ["EXC-001", "89", "缺考", "不得覆盖"]], filename: "excluded-update.csv")
            let proposal = GradeImportPipeline().inspect(workbook)
            let selection = TableSelection(worksheetID: "csv-sheet-1", headerRows: 1...1, dataRows: 2...2, excludedColumns: [3, 4])
            let columns = GradeImportPipeline().columns(for: selection, in: workbook)
            let definition = ScoreDefinition(id: "update-math", label: "数学", action: .update, targetAssessmentID: initialResult.assessmentID)
            var mapping = GradeImportMappingPlan(selection: selection, scoreDefinitions: [definition], metadata: GradeExamMetadata(title: "原测验", confirmedClassID: schoolClass.id, confirmedClassName: schoolClass.name))
            mapping.columnRoles[columns[0].id] = .identity(.studentNumber)
            mapping.columnRoles[columns[1].id] = .score(scoreDefinitionID: definition.id)
            mapping.columnRoles[columns[2].id] = .status(scoreDefinitionID: definition.id)
            mapping.columnRoles[columns[3].id] = .comment(scoreDefinitionID: definition.id)
            let preview = try repository.previewGradeImport(proposal: proposal, mapping: mapping, manualSelections: [:])
            let record = try XCTUnwrap(preview.normalizedRecords.first)
            XCTAssertEqual(record.operation, .setScore(89))
            XCTAssertNil(record.comment)
            XCTAssertEqual(Set(record.sourceLocations.map(\.column)), Set([1, 2]))
            XCTAssertFalse(preview.issues.contains { $0.code == "invalid_score_status" || $0.code == "contradictory_score_status" })

            _ = try repository.commitGradeImport(try XCTUnwrap(preview.commitPlan))
            let updated = try XCTUnwrap(repository.studentGradeHistory(studentID: student.id).first(where: { $0.assessmentID == initialResult.assessmentID }))
            XCTAssertEqual(updated.scoreValue, 89)
            XCTAssertEqual(updated.scoreStatus, .scored)
            XCTAssertEqual(updated.comment, "保留此评语")
        }
    }

    func testGradeNormalizationHandlesZeroBlankStatusesTotalsAndPerDefinitionMaximums() {
        let rows = [
            ["学号", "数学", "英语", "总分", "数学状态"],
            ["S-1", "0", "", "170", ""],
            ["S-2", "缺考", "18", "18", ""],
            ["S-3", "11", "19", "30", ""],
            ["S-4", "", "免考", "0", ""]
        ]
        let workbook = rawWorkbook(rows, filename: "scores.csv")
        let selection = TableSelection(worksheetID: "csv-sheet-1", headerRows: 1...1, dataRows: 2...5)
        let pipeline = GradeImportPipeline()
        let columns = pipeline.columns(for: selection, in: workbook)
        let math = ScoreDefinition(id: "math", label: "数学", maximumScore: 10)
        let english = ScoreDefinition(id: "english", label: "英语", maximumScore: 20)
        let total = ScoreDefinition(id: "total", label: "总分", kind: .total, maximumScore: 200)
        var mapping = GradeImportMappingPlan(selection: selection, scoreDefinitions: [math, english, total], metadata: GradeExamMetadata(title: "月考", confirmedClassID: "c"))
        mapping.columnRoles[columns[0].id] = .identity(.studentNumber)
        mapping.columnRoles[columns[1].id] = .score(scoreDefinitionID: math.id)
        mapping.columnRoles[columns[2].id] = .score(scoreDefinitionID: english.id)
        mapping.columnRoles[columns[3].id] = .score(scoreDefinitionID: total.id)
        mapping.columnRoles[columns[4].id] = .status(scoreDefinitionID: math.id)
        let result = pipeline.normalize(workbook: workbook, plan: mapping, columns: columns)
        XCTAssertTrue(result.records.contains { $0.sourceRowID == "csv-sheet-1:r2" && $0.scoreDefinitionID == math.id && $0.operation == .setScore(0) })
        XCTAssertTrue(result.records.contains { $0.sourceRowID == "csv-sheet-1:r2" && $0.scoreDefinitionID == english.id && $0.operation == .noChange })
        XCTAssertTrue(result.records.contains { $0.sourceRowID == "csv-sheet-1:r3" && $0.scoreDefinitionID == math.id && $0.operation == .setStatus(.absent) })
        XCTAssertTrue(result.records.contains { $0.sourceRowID == "csv-sheet-1:r4" && $0.scoreDefinitionID == total.id && $0.operation == .setScore(30) })
        XCTAssertTrue(result.records.contains { $0.sourceRowID == "csv-sheet-1:r4" && $0.scoreDefinitionID == math.id && $0.operation == .setScore(11) })
        XCTAssertTrue(result.records.contains { $0.sourceRowID == "csv-sheet-1:r5" && $0.scoreDefinitionID == english.id && $0.operation == .setStatus(.exempt) })
        XCTAssertFalse(result.issues.contains { $0.code == "score_out_of_range" })
    }

    func testResolutionRejectsInvalidIdentifiersAndReportsSameNameAmbiguity() {
        let pipeline = GradeImportPipeline()
        let workbook = rawWorkbook([["学生ID", "学号", "姓名", "分数"], ["missing-id", "N-2", "同名", "88"]], filename: "identity.csv")
        let selection = TableSelection(worksheetID: "csv-sheet-1", headerRows: 1...1, dataRows: 2...2)
        var metadata = GradeExamMetadata(title: "测验", confirmedClassID: "c", nameMatchingEnabled: true)
        let columns = pipeline.columns(for: selection, in: workbook)
        let definition = ScoreDefinition(id: "score", label: "语文")
        var mapping = GradeImportMappingPlan(selection: selection, scoreDefinitions: [definition], metadata: metadata)
        mapping.columnRoles[columns[0].id] = .identity(.studentID)
        mapping.columnRoles[columns[1].id] = .identity(.studentNumber)
        mapping.columnRoles[columns[2].id] = .identity(.name)
        mapping.columnRoles[columns[3].id] = .score(scoreDefinitionID: definition.id)
        let normalized = pipeline.normalize(workbook: workbook, plan: mapping, columns: columns).records
        let students = [GradeStudentCandidate(id: "stu-1", studentNumber: "N-2", name: "同名"), GradeStudentCandidate(id: "stu-2", studentNumber: "N-3", name: "同名")]
        let conflict = pipeline.resolve(records: normalized, students: students, metadata: metadata)
        XCTAssertEqual(conflict[normalized[0].sourceRowID], .conflictingIdentity)

        metadata.nameMatchingEnabled = true
        let nameOnly = NormalizedGradeRecord(id: "n1", sourceRowID: "sheet:r3", identity: GradeIdentityInput(studentID: nil, studentNumber: nil, name: "同名", className: nil, sourceLocations: []), scoreDefinitionID: "score", operation: .setScore(88), comment: nil, sourceLocations: [])
        XCTAssertEqual(pipeline.resolve(records: [nameOnly], students: students, metadata: metadata)[nameOnly.sourceRowID], .ambiguous(candidates: students))
        metadata.nameMatchingEnabled = false
        XCTAssertEqual(pipeline.resolve(records: [nameOnly], students: students, metadata: metadata)[nameOnly.sourceRowID], .unmatched)
    }

    func testDuplicatesAreHandledAfterStudentResolution() {
        let pipeline = GradeImportPipeline()
        let workbook = rawWorkbook([["姓名", "语文"], ["小明", "90"], ["小明", "91"]], filename: "duplicates.csv")
        let selection = TableSelection(worksheetID: "csv-sheet-1", headerRows: 1...1, dataRows: 2...3)
        let columns = pipeline.columns(for: selection, in: workbook)
        let definition = ScoreDefinition(id: "chinese", label: "语文")
        var mapping = GradeImportMappingPlan(selection: selection, scoreDefinitions: [definition], metadata: GradeExamMetadata(title: "测试", confirmedClassID: "c"))
        mapping.columnRoles[columns[0].id] = .identity(.name)
        mapping.columnRoles[columns[1].id] = .score(scoreDefinitionID: definition.id)
        let proposal = GradeWorkbookProposal(workbook: workbook, candidates: [])
        let students = [GradeStudentCandidate(id: "stu-1", studentNumber: nil, name: "小明")]
        let preview = pipeline.preview(proposal: proposal, mapping: mapping, students: students)
        XCTAssertTrue(preview.issues.contains { $0.code == "conflicting_duplicate" })
        XCTAssertTrue(preview.resolvedRecords.isEmpty)

        let identicalWorkbook = rawWorkbook([["姓名", "语文"], ["小明", "90"], ["小明", "90"]], filename: "identical.csv")
        let identicalProposal = GradeWorkbookProposal(workbook: identicalWorkbook, candidates: [])
        let identicalPreview = pipeline.preview(proposal: identicalProposal, mapping: mapping, students: students)
        XCTAssertEqual(identicalPreview.resolvedRecords.count, 1)
        XCTAssertTrue(identicalPreview.issues.contains { $0.code == "identical_duplicate_deduplicated" && $0.severity == .warning })
    }

    func testGeneralGradeCommitGroupsAssessmentsAndRollsBackStalePlans() throws {
        try withRepository { repository, _ in
            let roster = try writeSyntheticCSV("""
            学号,姓名,班级
            G-100,测试学生,初一（8）班
            """)
            defer { try? FileManager.default.removeItem(at: roster) }
            _ = try repository.commitImport(repository.previewImport(roster, strictMatching: false))
            let schoolClass = try XCTUnwrap(repository.listClasses().first)
            let workbook = rawWorkbook([["学号", "语文", "英语", "总分"], ["G-100", "90", "18", "108"]], filename: "exam.csv")
            let proposal = GradeImportPipeline().inspect(workbook)
            let selection = TableSelection(worksheetID: "csv-sheet-1", headerRows: 1...1, dataRows: 2...2)
            let columns = GradeImportPipeline().columns(for: selection, in: workbook)
            var mapping = GradeImportMappingPlan(selection: selection, scoreDefinitions: [
                ScoreDefinition(id: "chinese", label: "语文", maximumScore: 100),
                ScoreDefinition(id: "english", label: "英语", maximumScore: 20),
                ScoreDefinition(id: "total", label: "总分", kind: .total, maximumScore: 120)
            ], metadata: GradeExamMetadata(title: "期中考试", confirmedClassID: schoolClass.id, confirmedClassName: schoolClass.name))
            mapping.columnRoles[columns[0].id] = .identity(.studentNumber)
            mapping.columnRoles[columns[1].id] = .score(scoreDefinitionID: "chinese")
            mapping.columnRoles[columns[2].id] = .score(scoreDefinitionID: "english")
            mapping.columnRoles[columns[3].id] = .score(scoreDefinitionID: "total")
            let preview = try repository.previewGradeImport(proposal: proposal, mapping: mapping, manualSelections: [:])
            let plan = try XCTUnwrap(preview.commitPlan)
            let result = try repository.commitGradeImport(plan)
            XCTAssertEqual(result.assessmentIDs.count, 3)
            let assessments = try repository.listAssessments(classID: schoolClass.id)
            XCTAssertEqual(assessments.count, 3)
            XCTAssertEqual(Set(assessments.compactMap(\.examID)).count, 1)
            XCTAssertTrue(assessments.contains { $0.kind == .total && $0.maximumScore == 120 })
            let student = try XCTUnwrap(repository.listStudents(search: "G-100", className: nil).first)
            XCTAssertTrue(try repository.studentGradeHistory(studentID: student.id).contains { $0.scoreValue == 108 && $0.kind == .total })

            let mathTarget = try XCTUnwrap(assessments.first(where: { $0.subject == "语文" }))
            let updateWorkbook = rawWorkbook([["学号", "语文"], ["G-100", "95"]], filename: "update.csv")
            let updateSelection = TableSelection(worksheetID: "csv-sheet-1", headerRows: 1...1, dataRows: 2...2)
            let updateColumns = GradeImportPipeline().columns(for: updateSelection, in: updateWorkbook)
            let updateDefinition = ScoreDefinition(id: "update-chinese", label: "语文", maximumScore: 100, action: .update, targetAssessmentID: mathTarget.id)
            var updateMapping = GradeImportMappingPlan(selection: updateSelection, scoreDefinitions: [updateDefinition], metadata: GradeExamMetadata(examID: mathTarget.examID, title: "期中考试", confirmedClassID: schoolClass.id, confirmedClassName: schoolClass.name))
            updateMapping.columnRoles[updateColumns[0].id] = .identity(.studentNumber)
            updateMapping.columnRoles[updateColumns[1].id] = .score(scoreDefinitionID: updateDefinition.id)
            let updatePreview = try repository.previewGradeImport(proposal: GradeImportPipeline().inspect(updateWorkbook), mapping: updateMapping, manualSelections: [:])
            let updateResult = try repository.commitGradeImport(XCTUnwrap(updatePreview.commitPlan))
            XCTAssertEqual(updateResult.assessmentIDs, [mathTarget.id])
            XCTAssertTrue(try repository.studentGradeHistory(studentID: student.id).contains { $0.assessmentID == mathTarget.id && $0.scoreValue == 95 })

            let priorAssessments = try repository.listAssessments(classID: schoolClass.id)
            let priorExams = try repository.listExams(classID: schoolClass.id)
            let priorHistory = try repository.studentGradeHistory(studentID: student.id)
            try repository.database.executeSQLForTesting("CREATE TRIGGER force_grade_event_failure BEFORE INSERT ON change_event WHEN NEW.entity_type = 'student_score' BEGIN SELECT RAISE(ABORT, 'forced failure'); END")
            let rollbackWorkbook = rawWorkbook([["学号", "生物"], ["G-100", "17"]], filename: "rollback.csv")
            let rollbackSelection = TableSelection(worksheetID: "csv-sheet-1", headerRows: 1...1, dataRows: 2...2)
            let rollbackColumns = GradeImportPipeline().columns(for: rollbackSelection, in: rollbackWorkbook)
            let rollbackDefinition = ScoreDefinition(id: "biology", label: "生物", maximumScore: 20)
            var rollbackMapping = GradeImportMappingPlan(selection: rollbackSelection, scoreDefinitions: [rollbackDefinition], metadata: GradeExamMetadata(title: "必须回滚", confirmedClassID: schoolClass.id, confirmedClassName: schoolClass.name))
            rollbackMapping.columnRoles[rollbackColumns[0].id] = .identity(.studentNumber)
            rollbackMapping.columnRoles[rollbackColumns[1].id] = .score(scoreDefinitionID: rollbackDefinition.id)
            let rollbackPreview = try repository.previewGradeImport(proposal: GradeImportPipeline().inspect(rollbackWorkbook), mapping: rollbackMapping, manualSelections: [:])
            XCTAssertThrowsError(try repository.commitGradeImport(XCTUnwrap(rollbackPreview.commitPlan)))
            try repository.database.executeSQLForTesting("DROP TRIGGER force_grade_event_failure")
            XCTAssertEqual(try repository.listAssessments(classID: schoolClass.id), priorAssessments)
            XCTAssertEqual(try repository.listExams(classID: schoolClass.id), priorExams)
            XCTAssertEqual(try repository.studentGradeHistory(studentID: student.id), priorHistory)

            let badResolved = plan.acceptedRecords.map { ResolvedGradeRecord(record: $0.record, studentID: "missing-student", resolutionMethod: "manual", sourceIdentity: $0.sourceIdentity) }
            let badOperations = plan.scoreOperations.map { PlannedScoreOperation(scoreDefinitionID: $0.scoreDefinitionID, assessmentID: $0.assessmentID, studentID: "missing-student", operation: $0.operation, comment: $0.comment, recordID: $0.recordID, sourceLocations: $0.sourceLocations) }
            let stalePlan = GradeImportCommitPlan(sourceFilename: plan.sourceFilename, sourceHash: plan.sourceHash + "-stale", exam: GradeExamMetadata(title: "应回滚", confirmedClassID: schoolClass.id, confirmedClassName: schoolClass.name), scoreDefinitions: plan.scoreDefinitions, assessments: plan.assessments, classID: schoolClass.id, acceptedRecords: badResolved, scoreOperations: badOperations, excludedRecords: [], rejectedRecords: [], issues: [])
            XCTAssertThrowsError(try repository.commitGradeImport(stalePlan))
            XCTAssertEqual(try repository.listAssessments(classID: schoolClass.id), priorAssessments)
            XCTAssertEqual(try repository.listExams(classID: schoolClass.id), priorExams)
        }
    }

    func testOlderAssessmentExportPayloadDefaultsToLegacySubjectScore() throws {
        let json = """
        {"id":"a1","classID":"c1","title":"旧测验","subject":null,"assessmentDate":null,"schoolTerm":null,"maximumScore":100,"status":"active"}
        """
        let assessment = try JSONDecoder().decode(AssessmentSummary.self, from: Data(json.utf8))
        XCTAssertNil(assessment.examID)
        XCTAssertEqual(assessment.kind, .subjectScore)
    }

    func testDuplicateAndInvalidPhoneRowsAreReportedBeforeCommit() throws {
        let document = ParsedImportDocument(
            sourceFilename: "synthetic.csv",
            sourceHash: "synthetic-hash",
            headers: ["学号", "姓名", "小学班级", "联系方式一"],
            rows: [
                ["SYN-001", "Synthetic Student", "小学一班", "13800000000"],
                ["SYN-001", "Conflicting Synthetic Student", "小学一班", "not-a-phone" ]
            ]
        )
        let preview = ImportService().buildPreview(from: document, strictMatching: false)

        XCTAssertFalse(preview.canCommit)
        XCTAssertEqual(preview.rejectedRowCount, 2)
        XCTAssertTrue(preview.issues.contains(where: { $0.code == "conflicting_duplicate" }))
        XCTAssertTrue(preview.issues.contains(where: { $0.code == "invalid_phone" }))
    }

    func testNameAndClassDuplicatesWithoutAStableIdentifierRequireReview() {
        let document = ParsedImportDocument(
            sourceFilename: "synthetic.csv",
            sourceHash: "ambiguous-hash",
            headers: ["姓名", "小学班级"],
            rows: [
                ["Synthetic Same Name", "小学一班"],
                ["Synthetic Same Name", "小学一班"]
            ]
        )

        let preview = ImportService().buildPreview(from: document, strictMatching: false)

        XCTAssertFalse(preview.canCommit)
        XCTAssertEqual(preview.acceptedRows.count, 0)
        XCTAssertEqual(preview.issues.filter { $0.code == "ambiguous_duplicate" }.count, 2)
    }

    func testExistingParentIDCollisionIsReportedBeforeCommit() throws {
        let firstCSV = """
        学号,姓名,parent_id,家长电话
        SYN-001,First Synthetic Student,par_imported_001,13800000000
        """
        let conflictingCSV = """
        学号,姓名,parent_id,家长电话
        SYN-002,Second Synthetic Student,par_imported_001,13900000000
        """

        try withRepository { repository, _ in
            let firstURL = try writeSyntheticCSV(firstCSV)
            defer { try? FileManager.default.removeItem(at: firstURL) }
            _ = try repository.commitImport(repository.previewImport(firstURL, strictMatching: false))

            let conflictingURL = try writeSyntheticCSV(conflictingCSV)
            defer { try? FileManager.default.removeItem(at: conflictingURL) }
            let preview = try repository.previewImport(conflictingURL, strictMatching: false)

            XCTAssertFalse(preview.canCommit)
            XCTAssertTrue(preview.issues.contains(where: { $0.code == "contact_id_conflict" }))
            XCTAssertEqual(try repository.database.studentCount(), 1)
        }
    }

    func testAliasMappingIncludesCurrentTargetLayout() {
        let mapping = ImportAliasDictionary().proposedMapping(for: [
            "学号", "姓名", "性别", "身份证", "毕业学校名称", "小学班级", "联系方式一", "联系方式二", "家庭地址"
        ])

        XCTAssertEqual(mapping.field(for: "学号"), .studentNumber)
        XCTAssertEqual(mapping.field(for: "姓名"), .name)
        XCTAssertEqual(mapping.field(for: "毕业学校名称"), .primarySchoolName)
        XCTAssertEqual(mapping.field(for: "小学班级"), .primarySchoolClass)
        XCTAssertEqual(mapping.field(for: "联系方式一"), .phone)
        XCTAssertEqual(mapping.field(for: "联系方式二"), .phone)
        XCTAssertEqual(mapping.field(for: "家庭地址"), .familyAddress)
    }

    func testXLSXParserHandlesStandardOfficeOpenXMLWithTitleRowAndSharedStrings() throws {
        let base64 = """
        UEsDBAoAAAAAAEcVJV0AAAAAAAAAAAAAAAADABwAeGwvVVQJAAPFuZtqx7mbanV4CwABBAAAAAAE
        AAAAAFBLAwQUAAAACABHFSVd6sSL2tgAAAAvAQAADwAcAHhsL3dvcmtib29rLnhtbFVUCQADxbmb
        ase5m2p1eAsAAQQAAAAABAAAAACNjz1Ow0AQhXufYjU9WYcCIct2GoSUHg6weMfxKt4Za2YToOQO
        9IiGDnEELsPPNdgkck/3np7mm/fq1UMczR5FA1MDy0UJBqljH2jTwO3N9dklGE2OvBuZsIFHVFi1
        RX3Psr1j3pp8T9rAkNJUWavdgNHpgieknPQs0aVsZWN1EnReB8QUR3telhc2ukBwIlTyHwb3fejw
        irtdREoniODoUm6vQ5gU2sKY+vhED3I2hlzM7b/f336fX74+X3+ePvKuQ7L2eTYYqUIWsvZLsEeG
        nSG1nbe2xR9QSwMECgAAAAAARxUlXQAAAAAAAAAAAAAAAA4AHAB4bC93b3Jrc2hlZXRzL1VUCQAD
        xrmbase5m2p1eAsAAQQAAAAABAAAAABQSwMEFAAAAAgARxUlXe63kSQKAQAAXAIAABgAHAB4bC93
        b3Jrc2hlZXRzL3NoZWV0MS54bWxVVAkAA8a5m2rHuZtqdXgLAAEEAAAAAAQAAAAAbZLNTsQgFIX3
        8xTk7megP04mhjJRJy7djC5ckhanxBYaIB19e29bNVQhIeHcfvdwKPDjR9+RUTmvrakg2zEgytS2
        0eZSwcvz4/YAxAdpGtlZoyr4VB6OYsOv1r37VqlA0MD4CtoQhltKfd2qXvqdHZTBL2/W9TKgdBfq
        B6dkMzf1Hc0Z29NeagNiQwifyycZ5KRQO3slDgOB4PW0uMuAhAo86lEwTkfBaY0TuXVHDnRdKGDR
        WFmcisgp+3FaIfcxkieRhxgpksgpRsoVkshd/o1Zzt3adNqoc3Door3gQZxfn7aMYfCAflPpX/oy
        2vcmnT5G9un05fKDigP7HukTcBpdHae/70JsvgBQSwMEFAAAAAgARxUlXZoCLkwFAQAAdgEAABQA
        HAB4bC9zaGFyZWRTdHJpbmdzLnhtbFVUCQADxbmbase5m2p1eAsAAQQAAAAABAAAAABtjr1OwzAU
        Rvc8heWdOmQoFXLcAYkngAewEtNESuyQ6yDY2q0dUJCI2BB0oUioYmCgQCReJj/d+gp4QTB4udKn
        c8+9Hx1fpgm6EDnESvp4f+BiJGSgwlhOfHx6crw3wgg0lyFPlBQ+vhKAx8yhABoZVYKPI62zQ0Ig
        iETKYaAyIQ05U3nKtYn5hECWCx5CJIROE+K57pCkPJYYBaqQ2scHGBUyPi/E0W9mDkIUYkY181xv
        2H+u2vl9s5nu6vloVy/6ct2un/rqofledrPX7fKZEs0oMcafaDba8t0GVrftzbUFdFPz5sUCtrOq
        f/vq7j7aujQtbDfrx2azsIC++lfBTNDM+QFQSwMECgAAAAAARxUlXQAAAAAAAAAAAAAAAAkAHAB4
        bC9fcmVscy9VVAkAA8W5m2rHuZtqdXgLAAEEAAAAAAQAAAAAUEsDBBQAAAAIAEcVJV1gA4L/uAAA
        AC4BAAAaABwAeGwvX3JlbHMvd29ya2Jvb2sueG1sLnJlbHNVVAkAA8W5m2rHuZtqdXgLAAEEAAAA
        AAQAAAAAjc/NCsIwDAfw+56i5O6yeRCRdbuIsKvMByhd9oFbW5r6sbe3eBAHHjyFJOQX/kX1nCdx
        J8+jNRLyNANBRtt2NL2ES3Pa7EFwUKZVkzUkYSGGqkyKM00qxBseRsciIoYlDCG4AyLrgWbFqXVk
        4qazflYhtr5Hp/RV9YTbLNuh/zagTIRYsaJuJfi6zUE0i6N/eNt1o6aj1beZTPjxBR/WX3kgChFV
        vqcg4TNifJc8jSpgDImrlGXyAlBLAQIeAwoAAAAAAEcVJV0AAAAAAAAAAAAAAAADABgAAAAAAAAA
        EADtQQAAAAB4bC9VVAUAA8W5m2p1eAsAAQQAAAAABAAAAABQSwECHgMUAAAACABHFSVd6sSL2tgA
        AAAvAQAADwAYAAAAAAABAAAApIE9AAAAeGwvd29ya2Jvb2sueG1sVVQFAAPFuZtqdXgLAAEEAAAA
        AAQAAAAAUEsBAh4DCgAAAAAARxUlXQAAAAAAAAAAAAAAAA4AGAAAAAAAAAAQAO1BXgEAAHhsL3dv
        cmtzaGVldHMvVVQFAAPGuZtqdXgLAAEEAAAAAAQAAAAAUEsBAh4DFAAAAAgARxUlXe63kSQKAQAA
        XAIAABgAGAAAAAAAAQAAAKSBpgEAAHhsL3dvcmtzaGVldHMvc2hlZXQxLnhtbFVUBQADxrmbanV4
        CwABBAAAAAAEAAAAAFBLAQIeAxQAAAAIAEcVJV2aAi5MBQEAAHYBAAAUABgAAAAAAAEAAACkgQID
        AAB4bC9zaGFyZWRTdHJpbmdzLnhtbFVUBQADxbmbanV4CwABBAAAAAAEAAAAAFBLAQIeAwoAAAAA
        AEcVJV0AAAAAAAAAAAAAAAAJABgAAAAAAAAAEADtQVUEAAB4bC9fcmVscy9VVAUAA8W5m2p1eAsA
        AQQAAAAABAAAAABQSwECHgMUAAAACABHFSVdYAOC/7gAAAAuAQAAGgAYAAAAAAABAAAApIGYBAAA
        eGwvX3JlbHMvd29ya2Jvb2sueG1sLnJlbHNVVAUAA8W5m2p1eAsAAQQAAAAABAAAAABQSwUGAAAA
        AAcABwBZAgAApAUAAAAA
        """
        let data = try XCTUnwrap(Data(base64Encoded: base64, options: .ignoreUnknownCharacters))

        let table = try XLSXParser.parse(data: data)

        XCTAssertEqual(table.headers, ["学号", "姓名", "性别", "联系方式一"])
        XCTAssertEqual(table.headerRowNumber, 3)
        XCTAssertEqual(table.tableTitle, "2026级初一（8）班学生信息表")
        XCTAssertEqual(table.rows, [["SYN-001", "张三", "男", "13800000000"]])
    }

    func testImportIssueRowNumberPreservesAnOffsetXLSXHeaderRow() {
        let document = ParsedImportDocument(
            sourceFilename: "synthetic.xlsx",
            sourceHash: "synthetic-xlsx-hash",
            headers: ["学号", "姓名"],
            rows: [["SYN-001", ""]],
            headerRowNumber: 4
        )

        let preview = ImportService().buildPreview(from: document, strictMatching: false)

        XCTAssertTrue(preview.issues.contains(where: { issue in
            issue.code == "missing_name" && issue.rowNumber == 5
        }))
    }

    func testPhoneNormalizationAndTelURL() throws {
        XCTAssertEqual(try PhoneNumberNormalizer.normalize("+86 138-0000-0000"), "+8613800000000")
        XCTAssertEqual(try PhoneNumberNormalizer.normalize("138 0000 0000"), "13800000000")
        XCTAssertNil(PhoneNumberNormalizer.validNormalized("123"))
        XCTAssertEqual(PhoneCallService.url(for: "138 0000 0000")?.absoluteString, "tel:13800000000")
    }

    func testCancelingPreviewChangesNothing() throws {
        let csv = """
        学号,姓名,联系方式一
        SYN-001,Synthetic Student,13800000000
        """

        try withRepository { repository, _ in
            let url = try writeSyntheticCSV(csv)
            defer { try? FileManager.default.removeItem(at: url) }
            _ = try repository.previewImport(url, strictMatching: false)
            XCTAssertEqual(try repository.database.studentCount(), 0)
        }
    }

    func testSafeLogOutputContainsNoStudentValues() {
        var messages: [String] = []
        let logger = SafeLogger(sink: { messages.append($0) })
        logger.record(operation: "import_commit", rowCount: 2, importID: "imp_test", sourceHash: "hash_test")
        let output = messages.joined(separator: "\n")
        XCTAssertFalse(output.contains("Synthetic Student"))
        XCTAssertFalse(output.contains("13800000000"))
        XCTAssertTrue(output.contains("operation=import_commit"))
    }

    func testRecoveryBackupHasIndependentPasswordEncryptionAndVersionedManifest() throws {
        try withRepository { repository, _ in
            let csv = """
            学号,姓名,班级,联系方式一
            SYN-001,Synthetic Student,初一（8）班,13800000000
            """
            let importURL = try writeSyntheticCSV(csv)
            defer { try? FileManager.default.removeItem(at: importURL) }
            _ = try repository.commitImport(repository.previewImport(importURL, strictMatching: false))

            let backupURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("ClassVaultBackup-\(UUID().uuidString).classvaultbackup")
            defer { try? FileManager.default.removeItem(at: backupURL) }

            let service = repository.dataPortabilityService.backup
            let backup = try service.createBackup(destination: backupURL, password: "correct horse")
            XCTAssertEqual(backup.metadata.backupFormat, "classvault-backup")
            XCTAssertEqual(backup.metadata.formatVersion, 1)
            XCTAssertEqual(backup.metadata.databaseSchemaVersion, 5)
            XCTAssertEqual(backup.metadata.content.modules, [.students, .contacts, .grades, .exams])

            let bytes = try Data(contentsOf: backupURL)
            XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("Synthetic Student"))
            XCTAssertThrowsError(
                try service.validateBackup(at: backupURL, password: "wrong password")
            ) { error in
                XCTAssertEqual(error as? BackupError, .wrongPassword)
            }

            let validation = try service.validateBackup(at: backupURL, password: "correct horse")
            XCTAssertTrue(validation.isValid)
            XCTAssertEqual(validation.studentCount, 1)
            XCTAssertEqual(validation.contactCount, 1)
        }
    }

    func testRestoreReplacesDataOnlyAfterValidationAndPreservesStableIDs() throws {
        try withRepository { repository, _ in
            let originalCSV = """
            学号,姓名,联系方式一
            SYN-001,Synthetic Student,13800000000
            """
            let originalURL = try writeSyntheticCSV(originalCSV)
            defer { try? FileManager.default.removeItem(at: originalURL) }
            _ = try repository.commitImport(repository.previewImport(originalURL, strictMatching: false))
            let originalStudent = try XCTUnwrap(repository.listStudents(search: "SYN-001", className: nil).first)
            let originalContact = try XCTUnwrap(repository.getStudentDetails(studentID: originalStudent.id).contacts.first)

            let backupURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("ClassVaultRestore-\(UUID().uuidString).classvaultbackup")
            defer { try? FileManager.default.removeItem(at: backupURL) }
            _ = try repository.dataPortabilityService.backup.createBackup(
                destination: backupURL,
                password: "correct horse"
            )

            _ = try repository.addStudent(draft: StudentDraft(name: "Temporary Student", studentNumber: "TEMP-001"))
            let result = try repository.dataPortabilityService.backup.restoreBackup(
                from: backupURL,
                password: "correct horse",
                mode: .replaceCurrentData
            )

            XCTAssertTrue(FileManager.default.fileExists(atPath: result.safetyCopyURL.path))
            XCTAssertEqual(try repository.listStudents(search: "Temporary Student", className: nil).count, 0)
            let restoredStudent = try XCTUnwrap(repository.listStudents(search: "SYN-001", className: nil).first)
            XCTAssertEqual(restoredStudent.id, originalStudent.id)
            let restoredContact = try XCTUnwrap(repository.getStudentDetails(studentID: restoredStudent.id).contacts.first)
            XCTAssertEqual(restoredContact.id, originalContact.id)
        }
    }

    func testDomainExportsDoNotIncludeInternalHistoryOrKeyMaterial() throws {
        try withRepository { repository, _ in
            let csv = """
            学号,姓名,班级,联系方式一
            SYN-001,Synthetic Student,初一（8）班,13800000000
            """
            let importURL = try writeSyntheticCSV(csv)
            defer { try? FileManager.default.removeItem(at: importURL) }
            _ = try repository.commitImport(repository.previewImport(importURL, strictMatching: false))

            let service = repository.dataPortabilityService.export
            for format in ExportFormat.allCases {
                let outputURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ClassVaultExport-\(UUID().uuidString).\(format.fileExtension)")
                defer { try? FileManager.default.removeItem(at: outputURL) }
                let result = try service.exportDataset(
                    request: DatasetExportRequest(
                        modules: [.students, .contacts],
                        format: format
                    ),
                    destination: outputURL
                )
                XCTAssertGreaterThan(result.rowCount, 0)
                let data = try Data(contentsOf: outputURL)
                if format != .xlsx {
                    let text = String(decoding: data, as: UTF8.self)
                    XCTAssertTrue(text.contains("stu_"))
                    XCTAssertTrue(text.contains("Synthetic Student"))
                    XCTAssertFalse(text.contains("change_event"))
                    XCTAssertFalse(text.contains("sqlcipher-database-key"))
                } else {
                    XCTAssertEqual(Array(data.prefix(2)), [0x50, 0x4B])
                }
            }
        }
    }

    private func withDatabase(_ body: (EncryptedDatabaseService, URL) throws -> Void) throws {
        let url = temporaryDatabaseURL()
        do {
            let database = try EncryptedDatabaseService(
                databaseURL: url,
                keyStore: FixedDatabaseKeyStore(key: testKey())
            )
            try body(database, url)
        }
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    private func rawWorkbook(_ rows: [[String]], filename: String) -> RawWorkbook {
        let cells = rows.enumerated().flatMap { rowIndex, row in
            row.enumerated().compactMap { columnIndex, value in
                value.isEmpty ? nil : RawCell(row: rowIndex + 1, column: columnIndex + 1, value: value)
            }
        }
        return RawWorkbook(sourceFilename: filename, contentHash: "hash-\(filename)", worksheets: [RawWorksheet(id: "csv-sheet-1", displayName: filename, cells: cells)])
    }

    private func mergedSubjectWorkbook() -> RawWorkbook {
        let rows: [(Int, [String])] = [
            (2, ["学号", "姓名", "数学", "", "", "英语", "", "", "总分"]),
            (3, ["", "", "得分", "状态", "备注", "得分", "状态", "备注", ""]),
            (4, ["PIPE-001", "管线学生甲", "92", "正常", "发挥稳定", "18", "正常", "表现优秀", "110"]),
            (5, ["PIPE-002", "管线学生乙", "", "缺考", "需补测", "16", "正常", "持续进步", "16"])
        ]
        let cells = rows.flatMap { row, values in
            values.enumerated().compactMap { offset, value in
                value.isEmpty ? nil : RawCell(row: row, column: offset + 1, value: value)
            }
        }
        let worksheet = RawWorksheet(id: "merged-grades", displayName: "成绩单", cells: cells, mergedRanges: [
            MergedCellRange(firstRow: 2, firstColumn: 3, lastRow: 2, lastColumn: 5),
            MergedCellRange(firstRow: 2, firstColumn: 6, lastRow: 2, lastColumn: 8)
        ])
        return RawWorkbook(sourceFilename: "合并成绩.xlsx", contentHash: "merged-subject-hash", worksheets: [worksheet])
    }

    private func withRepository(_ body: (SQLiteStudentRepository, URL) throws -> Void) throws {
        let url = temporaryDatabaseURL()
        do {
            let repository = try SQLiteStudentRepository(
                databaseURL: url,
                keyStore: FixedDatabaseKeyStore(key: testKey())
            )
            try body(repository, url)
        }
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    private func temporaryDatabaseURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("TeacherWorkbenchTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("teacher_workbench.sqlite")
    }

    private func writeSyntheticCSV(_ csv: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("TeacherWorkbenchImport-\(UUID().uuidString).csv")
        try csv.data(using: .utf8)!.write(to: url, options: .atomic)
        return url
    }

    private func testKey() -> Data {
        Data((0..<32).map { _ in UInt8.random(in: UInt8.min...UInt8.max) })
    }
}
