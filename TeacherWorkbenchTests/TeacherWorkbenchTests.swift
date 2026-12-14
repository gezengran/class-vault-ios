import Foundation
import XCTest
@testable import TeacherWorkbench

final class TeacherWorkbenchTests: XCTestCase {
    func testDatabaseCreationMigrationAndCipherHeader() throws {
        try withDatabase { database, _ in
            XCTAssertEqual(
                Set(try database.tableNames()),
                Set(["student", "parent_contact", "import_batch", "change_event", "school_class", "student_class_membership", "assessment", "student_score", "exam", "import_batch_assessment", "subject", "subject_alias", "exam_participation", "import_issue"])
            )
            XCTAssertEqual(try database.databaseSchemaVersion(), 7)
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

        // Rebuild a genuine pre-v3 schema instead of dropping individual columns.
        // Columns can be dropped, but migrations re-add them with plain ALTER
        // TABLE, so a half-downgraded schema made the rebuild fail on duplicates
        // and hid the real v2 -> latest path.
        let database = repository.database
        try database.executeSQLForTesting("""
        PRAGMA foreign_keys = OFF;
        CREATE TEMP TABLE keep_student AS SELECT * FROM student;
        CREATE TEMP TABLE keep_class AS SELECT * FROM school_class;
        CREATE TEMP TABLE keep_membership AS SELECT * FROM student_class_membership;
        CREATE TEMP TABLE keep_assessment AS SELECT assessment_id, class_id, title, subject, assessment_date, school_term, maximum_score, status, created_at, updated_at FROM assessment;
        CREATE TEMP TABLE keep_score AS SELECT score_id, assessment_id, student_id, score_value, score_status, comment, source_row_number, created_at, updated_at FROM student_score;
        """)
        for table in try database.tableNames() {
            try database.executeSQLForTesting("DROP TABLE IF EXISTS \(table)")
        }
        for statement in database.migrationStatementsForTesting(upTo: 2) { try database.executeSQLForTesting(statement) }
        try database.executeSQLForTesting("""
        INSERT INTO student SELECT * FROM keep_student;
        INSERT INTO school_class SELECT * FROM keep_class;
        INSERT INTO student_class_membership SELECT * FROM keep_membership;
        INSERT INTO assessment (assessment_id, class_id, title, subject, assessment_date, school_term, maximum_score, status, created_at, updated_at) SELECT * FROM keep_assessment;
        INSERT INTO student_score (score_id, assessment_id, student_id, score_value, score_status, comment, source_row_number, created_at, updated_at) SELECT * FROM keep_score;
        PRAGMA foreign_keys = ON;
        PRAGMA user_version = 2;
        """)
        XCTAssertEqual(try repository.database.databaseSchemaVersion(), 2)

        try repository.database.createEncryptedSnapshot(to: snapshotURL, encryptionKey: key)
        let restored = try SQLiteStudentRepository(databaseURL: snapshotURL, keyStore: FixedDatabaseKeyStore(key: key))
        XCTAssertEqual(try restored.database.databaseSchemaVersion(), 7)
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
        XCTAssertEqual(try repository.database.databaseSchemaVersion(), 7)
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

    func testCSVDecoderHandlesCRLFLineEndings() throws {
        let text = "学号,姓名\r\n260801,卞祎辰\r\n260802,赵子轩\r\n"
        let workbook = try RawWorkbookDecoder().decode(data: Data(text.utf8), filename: "crlf.csv")
        XCTAssertEqual(workbook.worksheets.first?.rowBounds, 1...3)
        XCTAssertEqual(workbook.worksheets.first?.columnBounds, 1...2)
    }

    func testPinyinSortKeyOrdersChineseNames() {
        let names = ["刘文轩", "华奕婷", "卞祎辰", "吴坤锐"]
        let sorted = names.sorted {
            ValueNormalizer.pinyinSortKey($0) < ValueNormalizer.pinyinSortKey($1)
        }
        XCTAssertEqual(sorted, ["卞祎辰", "华奕婷", "刘文轩", "吴坤锐"])
        XCTAssertLessThan(ValueNormalizer.pinyinSortKey("刘"), ValueNormalizer.pinyinSortKey("吴"))
        XCTAssertLessThan(ValueNormalizer.pinyinSortKey("卞"), ValueNormalizer.pinyinSortKey("华"))
    }

    func testPinyinComparatorUsesStudentNumberAsTieBreaker() {
        XCTAssertTrue(ValueNormalizer.isOrderedBeforeByPinyin(
            nameA: "张伟", numberA: "01", nameB: "张伟", numberB: "02"
        ))
        XCTAssertFalse(ValueNormalizer.isOrderedBeforeByPinyin(
            nameA: "张伟", numberA: "02", nameB: "张伟", numberB: "01"
        ))
        XCTAssertTrue(ValueNormalizer.isOrderedBeforeByPinyin(
            nameA: "张伟", numberA: "01", nameB: "张伟", numberB: nil
        ))
        XCTAssertFalse(ValueNormalizer.isOrderedBeforeByPinyin(
            nameA: "张伟", numberA: nil, nameB: "张伟", numberB: "01"
        ))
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

        XCTAssertEqual(definitions.count, 3)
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

    /// v8: a grade write resolves the participation row for (exam, student),
    /// freezes the class at exam time, and derives attendance from the subjects.
    func testV8ParticipationLifecycleAcrossSubjects() throws {
        try withRepository { repository, _ in
            let roster = try writeSyntheticCSV("""
            学号,姓名,班级
            PAR-001,参与学生甲,初一（8）班
            PAR-002,参与学生乙,初一（8）班
            """)
            defer { try? FileManager.default.removeItem(at: roster) }
            _ = try repository.commitImport(repository.previewImport(roster, strictMatching: false))
            let schoolClass = try XCTUnwrap(repository.listClasses().first)
            let studentA = try XCTUnwrap(repository.listStudents(search: "PAR-001", className: nil).first)
            let studentB = try XCTUnwrap(repository.listStudents(search: "PAR-002", className: nil).first)

            let now = "2026-10-01T08:00:00Z"
            try repository.database.executeSQLForTesting("""
                INSERT INTO exam (exam_id, class_id, title, exam_date, school_term, status, created_at, updated_at)
                VALUES ('exam-v8', '\(schoolClass.id)', '期末考试', '2026-10-01', '2026 秋', 'active', '\(now)', '\(now)')
                """)
            try repository.database.executeSQLForTesting("""
                INSERT INTO assessment (assessment_id, class_id, title, subject, assessment_date, school_term, maximum_score, status, created_at, updated_at, exam_id, kind)
                VALUES ('asm-math', '\(schoolClass.id)', '数学', '数学', '2026-10-01', '2026 秋', 120, 'active', '\(now)', '\(now)', 'exam-v8', 'subject_score')
                """)
            try repository.database.executeSQLForTesting("""
                INSERT INTO assessment (assessment_id, class_id, title, subject, assessment_date, school_term, maximum_score, status, created_at, updated_at, exam_id, kind)
                VALUES ('asm-chinese', '\(schoolClass.id)', '语文', '语文', '2026-10-01', '2026 秋', 120, 'active', '\(now)', '\(now)', 'exam-v8', 'subject_score')
                """)
            XCTAssertEqual(try repository.listAssessments(classID: schoolClass.id).count, 2)

            try repository.saveGradeScore(GradeScoreEdit(assessmentID: "asm-math", studentID: studentA.id, scoreValue: 95, scoreStatus: .scored, classRank: 1, schoolRank: 3, expectedUpdatedAt: nil))
            try repository.saveGradeScore(GradeScoreEdit(assessmentID: "asm-chinese", studentID: studentA.id, scoreValue: 88, scoreStatus: .scored, classRank: 2, schoolRank: 9, expectedUpdatedAt: nil))
            try repository.saveGradeScore(GradeScoreEdit(assessmentID: "asm-math", studentID: studentB.id, scoreValue: nil, scoreStatus: .absent, classRank: nil, schoolRank: nil, expectedUpdatedAt: nil))
            try repository.saveGradeScore(GradeScoreEdit(assessmentID: "asm-chinese", studentID: studentB.id, scoreValue: 90, scoreStatus: .scored, classRank: 1, schoolRank: 7, expectedUpdatedAt: nil))

            XCTAssertEqual(try repository.database.rowCountForTesting("SELECT COUNT(*) FROM exam_participation WHERE exam_id = 'exam-v8'"), 2)
            XCTAssertEqual(try repository.database.scalarTextForTesting("SELECT class_id_at_exam FROM exam_participation WHERE exam_id = 'exam-v8' AND student_id = ?", arguments: [studentA.id]), schoolClass.id)
            XCTAssertEqual(try repository.database.rowCountForTesting("SELECT COUNT(*) FROM student_score WHERE participation_id IS NULL"), 0)
            XCTAssertEqual(try repository.database.rowCountForTesting("SELECT COUNT(*) FROM student_score WHERE rank_origin = 'imported'"), 4)

            XCTAssertEqual(try repository.database.scalarTextForTesting("SELECT attendance FROM exam_participation WHERE exam_id = 'exam-v8' AND student_id = ?", arguments: [studentA.id]), "full")
            XCTAssertEqual(try repository.database.scalarTextForTesting("SELECT attendance FROM exam_participation WHERE exam_id = 'exam-v8' AND student_id = ?", arguments: [studentB.id]), "partial")

            // Re-saving the same score must update the row, not create a second one.
            let gradebook = try repository.classGradebook(classID: schoolClass.id)
            let existingCell = gradebook.students.first { $0.student.id == studentA.id }?.scores.first { $0.assessmentID == "asm-math" }
            try repository.saveGradeScore(GradeScoreEdit(assessmentID: "asm-math", studentID: studentA.id, scoreValue: 97, scoreStatus: .scored, classRank: 1, schoolRank: 2, expectedUpdatedAt: existingCell?.updatedAt))
            XCTAssertEqual(try repository.database.rowCountForTesting("SELECT COUNT(*) FROM student_score WHERE assessment_id = 'asm-math' AND student_id = ?", arguments: [studentA.id]), 1)
            XCTAssertEqual(try repository.studentGradeHistory(studentID: studentA.id).first { $0.assessmentID == "asm-math" }?.scoreValue, 97)

            // v8 identity: one participation per (exam, student).
            XCTAssertThrowsError(try repository.database.executeSQLForTesting("""
                INSERT INTO exam_participation (participation_id, exam_id, student_id, attendance, created_at, updated_at)
                VALUES ('par_duplicate', 'exam-v8', '\(studentA.id)', 'full', '\(now)', '\(now)')
                """))
        }
    }

    /// Step 5: orphan exams with no assessments can be removed from the grade home.
    func testDeleteEmptyExamRemovesOrphanExam() throws {
        try withRepository { repository, _ in
            let roster = try writeSyntheticCSV("""
            学号,姓名,班级
            EMPTY-001,空考试学生,初一（8）班
            """)
            defer { try? FileManager.default.removeItem(at: roster) }
            _ = try repository.commitImport(repository.previewImport(roster, strictMatching: false))
            let schoolClass = try XCTUnwrap(repository.listClasses().first)
            let student = try XCTUnwrap(repository.listStudents(search: "EMPTY-001", className: nil).first)

            let now = "2026-10-01T08:00:00Z"
            try repository.database.executeSQLForTesting("""
                INSERT INTO exam (exam_id, class_id, title, exam_date, school_term, status, created_at, updated_at)
                VALUES ('exam-empty', '\(schoolClass.id)', '空考试', '2026-10-01', '2026 秋', 'active', '\(now)', '\(now)')
                """)
            try repository.database.executeSQLForTesting("""
                INSERT INTO exam_participation (participation_id, exam_id, student_id, class_id_at_exam, attendance, created_at, updated_at)
                VALUES ('par-empty', 'exam-empty', '\(student.id)', '\(schoolClass.id)', 'full', '\(now)', '\(now)')
                """)
            XCTAssertTrue(try repository.listExams(classID: schoolClass.id).contains { $0.id == "exam-empty" })

            try repository.deleteExamIfEmpty(examID: "exam-empty")

            XCTAssertFalse(try repository.listExams(classID: schoolClass.id).contains { $0.id == "exam-empty" })
            XCTAssertEqual(try repository.database.rowCountForTesting("SELECT COUNT(*) FROM exam WHERE exam_id = 'exam-empty'"), 0)
            XCTAssertEqual(try repository.database.rowCountForTesting("SELECT COUNT(*) FROM exam_participation WHERE exam_id = 'exam-empty'"), 0)
            XCTAssertThrowsError(try repository.deleteExamIfEmpty(examID: "exam-empty")) { error in
                XCTAssertEqual(error as? DatabaseError, .recordNotFound)
            }
        }
    }

    /// Step 5: an exam that still owns assessments must never be deleted.
    func testDeleteExamWithAssessmentsIsRejected() throws {
        try withRepository { repository, _ in
            let roster = try writeSyntheticCSV("""
            学号,姓名,班级
            NONEMPTY-001,有学科学生,初一（8）班
            """)
            defer { try? FileManager.default.removeItem(at: roster) }
            _ = try repository.commitImport(repository.previewImport(roster, strictMatching: false))
            let schoolClass = try XCTUnwrap(repository.listClasses().first)

            let now = "2026-10-01T08:00:00Z"
            try repository.database.executeSQLForTesting("""
                INSERT INTO exam (exam_id, class_id, title, exam_date, school_term, status, created_at, updated_at)
                VALUES ('exam-with-subject', '\(schoolClass.id)', '有学科考试', '2026-10-01', '2026 秋', 'active', '\(now)', '\(now)')
                """)
            try repository.database.executeSQLForTesting("""
                INSERT INTO assessment (assessment_id, class_id, title, subject, assessment_date, school_term, maximum_score, status, created_at, updated_at, exam_id, kind)
                VALUES ('asm-existing', '\(schoolClass.id)', '数学', '数学', '2026-10-01', '2026 秋', 120, 'active', '\(now)', '\(now)', 'exam-with-subject', 'subject_score')
                """)

            XCTAssertThrowsError(try repository.deleteExamIfEmpty(examID: "exam-with-subject")) { error in
                XCTAssertEqual(error as? DatabaseError, .invalidGradeEdit)
            }
            XCTAssertEqual(try repository.database.rowCountForTesting("SELECT COUNT(*) FROM exam WHERE exam_id = 'exam-with-subject'"), 1)
            XCTAssertEqual(try repository.database.rowCountForTesting("SELECT COUNT(*) FROM assessment WHERE exam_id = 'exam-with-subject'"), 1)
        }
    }

    /// Stage 1: A 型文件里的「未扫，不计排名」与「108，剔除」要全链路可用。
    func testStage1UnscannedAndExcludedStatusesCommit() throws {
        try withRepository { repository, _ in
            let roster = try writeSyntheticCSV("""
            学号,姓名,班级
            ST1-001,正常学生,初一（8）班
            ST1-002,未扫学生,初一（8）班
            ST1-003,剔除学生,初一（8）班
            """)
            defer { try? FileManager.default.removeItem(at: roster) }
            _ = try repository.commitImport(repository.previewImport(roster, strictMatching: false))
            let schoolClass = try XCTUnwrap(repository.listClasses().first)

            let workbook = rawWorkbook([
                ["学号", "姓名", "数学"],
                ["ST1-001", "正常学生", "95"],
                ["ST1-002", "未扫学生", "未扫，不计排名"],
                ["ST1-003", "剔除学生", "108，剔除"]
            ], filename: "stage1-math.csv")
            let selection = TableSelection(worksheetID: "csv-sheet-1", headerRows: 1...1, dataRows: 2...4)
            let metadata = GradeExamMetadata(title: "阶段练习", assessmentDate: "2026-10-03", confirmedClassID: schoolClass.id, confirmedClassName: schoolClass.name)
            let mapping = GradeImportPipeline().proposedMapping(for: selection, in: workbook, metadata: metadata)
            let preview = try repository.previewGradeImport(proposal: GradeImportPipeline().inspect(workbook), mapping: mapping, manualSelections: [:])
            let plan = try XCTUnwrap(preview.commitPlan, "未扫/剔除不应阻塞提交：\(preview.issues.map { $0.code })")
            _ = try repository.commitGradeImport(plan)

            let normal = try XCTUnwrap(repository.listStudents(search: "ST1-001", className: nil).first)
            let unscanned = try XCTUnwrap(repository.listStudents(search: "ST1-002", className: nil).first)
            let excluded = try XCTUnwrap(repository.listStudents(search: "ST1-003", className: nil).first)
            XCTAssertEqual(try repository.studentGradeHistory(studentID: normal.id).first?.scoreValue, 95)
            XCTAssertEqual(try repository.studentGradeHistory(studentID: unscanned.id).first?.scoreStatus, .unscanned)
            XCTAssertNil(try repository.studentGradeHistory(studentID: unscanned.id).first?.scoreValue)
            XCTAssertEqual(try repository.studentGradeHistory(studentID: excluded.id).first?.scoreStatus, .excluded)
            XCTAssertNil(try repository.studentGradeHistory(studentID: excluded.id).first?.scoreValue)
            XCTAssertEqual(try repository.database.rowCountForTesting("SELECT COUNT(*) FROM student_score WHERE score_status = 'unscanned'"), 1)
            XCTAssertEqual(try repository.database.rowCountForTesting("SELECT COUNT(*) FROM student_score WHERE score_status = 'excluded'"), 1)
        }
    }

    /// v8: status and value can never disagree once the CHECK is in place.
    func testV8ScoreStatusCheckRejectsValueAndStatusMismatch() throws {
        try withRepository { repository, _ in
            let roster = try writeSyntheticCSV("""
            学号,姓名,班级
            CHK-001,校验学生,初一（8）班
            """)
            defer { try? FileManager.default.removeItem(at: roster) }
            _ = try repository.commitImport(repository.previewImport(roster, strictMatching: false))
            let schoolClass = try XCTUnwrap(repository.listClasses().first)
            let student = try XCTUnwrap(repository.listStudents(search: "CHK-001", className: nil).first)
            let grades = try writeSyntheticCSV("""
            学号,姓名,成绩
            CHK-001,校验学生,90
            """)
            defer { try? FileManager.default.removeItem(at: grades) }
            _ = try repository.commitGradeImport(repository.previewGradeImport(grades, classID: schoolClass.id, assessmentID: nil, assessmentTitle: "校验测验", assessmentDate: "2026-10-02", maximumScore: 100, mode: .create, strictMatching: false))

            XCTAssertEqual(try repository.studentGradeHistory(studentID: student.id).count, 1)
            XCTAssertThrowsError(try repository.database.executeSQLForTesting("UPDATE student_score SET score_value = NULL"))
            XCTAssertThrowsError(try repository.database.executeSQLForTesting("UPDATE student_score SET score_status = 'absent'"))
            XCTAssertEqual(try repository.studentGradeHistory(studentID: student.id).first?.scoreStatus, .scored)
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
            XCTAssertEqual(backup.metadata.databaseSchemaVersion, 7)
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

    func testGradeScoreCommentPersistsAndClears() throws {
        try withRepository { repository, _ in
            let roster = try writeSyntheticCSV("""
            学号,姓名,班级
            CMT-001,评语学生,初一（8）班
            """)
            defer { try? FileManager.default.removeItem(at: roster) }
            _ = try repository.commitImport(repository.previewImport(roster, strictMatching: false))
            let schoolClass = try XCTUnwrap(repository.listClasses().first)
            let student = try XCTUnwrap(repository.listStudents(search: "CMT-001", className: nil).first)
            let now = "2026-10-05T08:00:00Z"
            try repository.database.executeSQLForTesting("""
                INSERT INTO assessment (assessment_id, class_id, title, subject, assessment_date, school_term, maximum_score, status, created_at, updated_at, kind)
                VALUES ('asm-comment', '\(schoolClass.id)', '评语测验', '数学', '2026-10-05', '2026 秋', 100, 'active', '\(now)', '\(now)', 'subject_score')
                """)

            func currentCell() throws -> GradebookCell {
                let gradebook = try repository.classGradebook(classID: schoolClass.id)
                return try XCTUnwrap(gradebook.students.first { $0.student.id == student.id }?.scores.first { $0.assessmentID == "asm-comment" })
            }

            try repository.saveGradeScore(GradeScoreEdit(
                assessmentID: "asm-comment", studentID: student.id, scoreValue: 90, scoreStatus: .scored,
                comment: "计算题失分", classRank: nil, schoolRank: nil, expectedUpdatedAt: nil
            ))
            var cell = try currentCell()
            XCTAssertEqual(cell.comment, "计算题失分")

            try repository.saveGradeScore(GradeScoreEdit(
                assessmentID: "asm-comment", studentID: student.id, scoreValue: 90, scoreStatus: .scored,
                comment: "", classRank: nil, schoolRank: nil, expectedUpdatedAt: cell.updatedAt
            ))
            cell = try currentCell()
            XCTAssertNil(cell.comment)

            try repository.saveGradeScore(GradeScoreEdit(
                assessmentID: "asm-comment", studentID: student.id, scoreValue: 91, scoreStatus: .scored,
                classRank: nil, schoolRank: nil, expectedUpdatedAt: cell.updatedAt
            ))
            cell = try currentCell()
            XCTAssertNil(cell.comment)
        }
    }

    func testGradeStatsBandsRatesAndBase() throws {
        let stats = GradeStatsService.stats(scores: [98, 96, 60, 59, 30, 0], maximumScore: 100, passLine: 60, excellentLine: 85)
        XCTAssertEqual(stats.base, 6)
        XCTAssertEqual(try XCTUnwrap(stats.average), 343.0 / 6.0, accuracy: 0.001)
        XCTAssertEqual(stats.highest, 98)
        XCTAssertEqual(stats.lowest, 0)
        XCTAssertEqual(try XCTUnwrap(stats.passRate), 3.0 / 6.0, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(stats.excellentRate), 2.0 / 6.0, accuracy: 0.0001)
        XCTAssertEqual(stats.bands.count, 4)
        XCTAssertEqual(stats.bands.reduce(0) { $0 + $1.count }, 6)
        XCTAssertEqual(stats.bands.first { $0.id == "<60%" }?.count, 3)
        XCTAssertEqual(stats.bands.first { $0.id == "60%–70%" }?.count, 1)
        XCTAssertEqual(stats.bands.first { $0.id == "70%–85%" }?.count, 0)
        XCTAssertEqual(stats.bands.first { $0.id == "≥85%" }?.count, 2)
    }

    func testGradeStatsEmptyAndMaximumScoreScaling() throws {
        let empty = GradeStatsService.stats(scores: [], maximumScore: 100, passLine: 60, excellentLine: 85)
        XCTAssertEqual(empty.base, 0)
        XCTAssertNil(empty.average)
        XCTAssertNil(empty.highest)
        XCTAssertNil(empty.lowest)
        XCTAssertNil(empty.passRate)
        XCTAssertNil(empty.excellentRate)
        XCTAssertEqual(empty.bands.count, 4)
        XCTAssertTrue(empty.bands.allSatisfy { $0.count == 0 })

        let assessment = AssessmentSummary(id: "asm-scale", classID: "class-1", title: "满分 150", maximumScore: 150)
        let students = [
            ClassGradebookStudent(
                student: StudentSummary(id: "stu-a", name: "学生甲", className: "初一（8）班", studentNumber: "A-001"),
                scores: [GradebookCell(assessmentID: "asm-scale", scoreValue: 90, scoreStatus: .scored)]
            ),
            ClassGradebookStudent(
                student: StudentSummary(id: "stu-b", name: "学生乙", className: "初一（8）班", studentNumber: "A-002"),
                scores: [GradebookCell(assessmentID: "asm-scale", scoreValue: nil, scoreStatus: .absent)]
            )
        ]
        let scaled = GradeStatsService.stats(for: assessment, students: students)
        XCTAssertEqual(scaled.base, 1)
        XCTAssertEqual(try XCTUnwrap(scaled.passRate), 1.0, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(scaled.excellentRate), 0.0, accuracy: 0.0001)
        XCTAssertEqual(scaled.bands.first { $0.id == "60%–70%" }?.count, 1)
        XCTAssertEqual(scaled.bands.reduce(0) { $0 + $1.count }, 1)
    }

    func testAssessmentsFilteredByExamID() throws {
        let gradebook = ClassGradebook(
            schoolClass: SchoolClassSummary(id: "class-1", name: "初一（8）班"),
            assessments: [
                AssessmentSummary(id: "exam-1-语文", classID: "class-1", title: "语文", subject: "语文", examID: "exam-1"),
                AssessmentSummary(id: "exam-1-数学", classID: "class-1", title: "数学", subject: "数学", examID: "exam-1"),
                AssessmentSummary(id: "exam-2-语文", classID: "class-1", title: "语文", subject: "语文", examID: "exam-2"),
                AssessmentSummary(id: "exam-2-数学", classID: "class-1", title: "数学", subject: "数学", examID: "exam-2")
            ],
            students: []
        )

        let filtered = GradeViewModel.assessments(in: gradebook, examID: "exam-1")
        XCTAssertEqual(filtered.map(\.id), ["exam-1-语文", "exam-1-数学"])
        XCTAssertTrue(GradeViewModel.assessments(in: gradebook, examID: "exam-missing").isEmpty)
    }

    func testTotalAssessmentLookup() throws {
        let gradebook = ClassGradebook(
            schoolClass: SchoolClassSummary(id: "class-1", name: "初一（8）班"),
            assessments: [
                AssessmentSummary(id: "subject-语文", classID: "class-1", title: "语文", subject: "语文", examID: "exam-1"),
                AssessmentSummary(id: "total-1", classID: "class-1", title: "总分", examID: "exam-1", kind: .total),
                AssessmentSummary(id: "subject-数学", classID: "class-1", title: "数学", subject: "数学", examID: "exam-1")
            ],
            students: []
        )

        XCTAssertEqual(GradeViewModel.totalAssessment(in: gradebook, examID: "exam-1")?.id, "total-1")
        XCTAssertNil(GradeViewModel.totalAssessment(in: gradebook, examID: "exam-2"))
    }

    // MARK: - 总表排序

    func testGradebookSortingDescendingPutsScoredFirstAndAbsentLast() {
        let students = [
            gradebookStudent(id: "sort-a1", name: "学生甲", score: 200),
            gradebookStudent(id: "sort-b1", name: "学生乙", score: 180),
            gradebookStudent(id: "sort-c1", name: "学生丙", score: nil, status: .absent)
        ]

        let sorted = GradeViewModel.sortedStudents(students, by: "asm-total", ascending: false)

        XCTAssertEqual(sorted.map(\.student.id), ["sort-a1", "sort-b1", "sort-c1"])
    }

    func testGradebookSortingAscendingReversesScoredOrderButKeepsAbsentLast() {
        let students = [
            gradebookStudent(id: "sort-a2", name: "学生甲", score: 200),
            gradebookStudent(id: "sort-b2", name: "学生乙", score: 180),
            gradebookStudent(id: "sort-c2", name: "学生丙", score: nil, status: .absent)
        ]

        let sorted = GradeViewModel.sortedStudents(students, by: "asm-total", ascending: true)

        XCTAssertEqual(sorted.map(\.student.id), ["sort-b2", "sort-a2", "sort-c2"])
    }

    func testGradebookSortingKeepsTieOrderStable() {
        let students = [
            gradebookStudent(id: "sort-a3", name: "学生甲", score: 180),
            gradebookStudent(id: "sort-b3", name: "学生乙", score: 200),
            gradebookStudent(id: "sort-c3", name: "学生丙", score: 180)
        ]

        let descending = GradeViewModel.sortedStudents(students, by: "asm-total", ascending: false)
        XCTAssertEqual(descending.map(\.student.id), ["sort-b3", "sort-a3", "sort-c3"])

        let ascending = GradeViewModel.sortedStudents(students, by: "asm-total", ascending: true)
        XCTAssertEqual(ascending.map(\.student.id), ["sort-a3", "sort-c3", "sort-b3"])
    }

    // MARK: - 考试趋势

    func testGradeTrendPointsSortByExamDateAndSkipExamsWithoutScores() {
        let firstMath = AssessmentSummary(
            id: "trend-math-1", classID: "class-1", title: "数学", subject: "数学",
            assessmentDate: "2026-09-01", maximumScore: 100,
            examID: "exam-1", examTitle: "第一次月考"
        )
        let secondMath = AssessmentSummary(
            id: "trend-math-2", classID: "class-1", title: "数学", subject: "数学",
            assessmentDate: "2026-10-01", maximumScore: 100,
            examID: "exam-2", examTitle: "期中考试"
        )
        let emptyMath = AssessmentSummary(
            id: "trend-math-3", classID: "class-1", title: "数学", subject: "数学",
            assessmentDate: "2026-11-01", maximumScore: 100,
            examID: "exam-3", examTitle: "第二次月考"
        )
        let english = AssessmentSummary(
            id: "trend-english-1", classID: "class-1", title: "英语", subject: "英语",
            assessmentDate: "2026-09-15", maximumScore: 100,
            examID: "exam-4", examTitle: "英语测验"
        )
        // 总分项与数学共享 subject，用于验证趋势会排除 total。
        let total = AssessmentSummary(
            id: "trend-total-1", classID: "class-1", title: "总分", subject: "数学",
            assessmentDate: "2026-09-20", maximumScore: 200,
            examID: "exam-5", examTitle: "总分统计", kind: .total
        )
        let students = [
            trendGradebookStudent(id: "trend-a", name: "学生甲", scores: [
                ("trend-math-1", 90, nil), ("trend-math-2", 92, nil),
                ("trend-english-1", 88, nil), ("trend-total-1", 180, nil)
            ]),
            trendGradebookStudent(id: "trend-b", name: "学生乙", scores: [
                ("trend-math-1", 80, nil), ("trend-math-2", 88, nil),
                ("trend-total-1", 170, nil)
            ])
        ]
        let gradebook = ClassGradebook(
            schoolClass: SchoolClassSummary(id: "class-1", name: "初一（8）班"),
            assessments: [secondMath, emptyMath, total, english, firstMath],
            students: students
        )

        let points = GradeTrendService.points(gradebook: gradebook, subject: "数学")

        XCTAssertEqual(points.map(\.id), ["trend-math-1", "trend-math-2"])
        XCTAssertEqual(points.map(\.examTitle), ["第一次月考", "期中考试"])
        XCTAssertEqual(points[0].average, 85, accuracy: 0.001)
        XCTAssertEqual(points[1].average, 90, accuracy: 0.001)
        XCTAssertFalse(points.contains { $0.id == "trend-total-1" || $0.id == "trend-english-1" || $0.id == "trend-math-3" })
    }

    func testGradeTrendDeltasUseClassRankAndSkipStudentsWithoutRanks() {
        let baseline = AssessmentSummary(
            id: "delta-baseline", classID: "class-1", title: "数学", subject: "数学",
            assessmentDate: "2026-09-01", maximumScore: 100,
            examID: "exam-1", examTitle: "第一次月考"
        )
        let current = AssessmentSummary(
            id: "delta-current", classID: "class-1", title: "数学", subject: "数学",
            assessmentDate: "2026-10-01", maximumScore: 100,
            examID: "exam-2", examTitle: "期中考试"
        )
        let students = [
            trendGradebookStudent(id: "delta-a", name: "学生甲", scores: [
                ("delta-baseline", 80, 3), ("delta-current", 95, 1)
            ]),
            trendGradebookStudent(id: "delta-b", name: "学生乙", scores: [
                ("delta-baseline", 95, 1), ("delta-current", 80, 3)
            ]),
            // 基准缺名次
            trendGradebookStudent(id: "delta-c", name: "学生丙", scores: [
                ("delta-baseline", 90, nil), ("delta-current", 90, 2)
            ]),
            // 当前缺名次
            trendGradebookStudent(id: "delta-d", name: "学生丁", scores: [
                ("delta-baseline", 90, 2), ("delta-current", 90, nil)
            ])
        ]
        let gradebook = ClassGradebook(
            schoolClass: SchoolClassSummary(id: "class-1", name: "初一（8）班"),
            assessments: [baseline, current],
            students: students
        )

        let deltas = GradeTrendService.deltas(gradebook: gradebook, current: current, baseline: baseline)

        XCTAssertEqual(deltas.map(\.id), ["delta-a", "delta-b"])
        XCTAssertEqual(deltas.first { $0.id == "delta-a" }?.delta, 2)
        XCTAssertEqual(deltas.first { $0.id == "delta-a" }?.currentRank, 1)
        XCTAssertEqual(deltas.first { $0.id == "delta-b" }?.delta, -2)
        XCTAssertEqual(deltas.first { $0.id == "delta-b" }?.currentRank, 3)
        XCTAssertNil(deltas.first { $0.id == "delta-c" })
        XCTAssertNil(deltas.first { $0.id == "delta-d" })
    }

    private func trendGradebookStudent(
        id: String,
        name: String,
        scores: [(assessmentID: String, score: Double?, classRank: Int?)]
    ) -> ClassGradebookStudent {
        ClassGradebookStudent(
            student: StudentSummary(id: id, name: name, className: "初一（8）班", studentNumber: id),
            scores: scores.map { entry in
                GradebookCell(
                    assessmentID: entry.assessmentID,
                    scoreValue: entry.score,
                    scoreStatus: entry.score == nil ? .unscored : .scored,
                    classRank: entry.classRank
                )
            }
        )
    }

    private func gradebookStudent(
        id: String,
        name: String,
        score: Double?,
        status: ScoreStatus = .scored
    ) -> ClassGradebookStudent {
        ClassGradebookStudent(
            student: StudentSummary(id: id, name: name, className: "初一（8）班", studentNumber: id),
            scores: [GradebookCell(assessmentID: "asm-total", scoreValue: score, scoreStatus: status)]
        )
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

    private func rawWorkbook(_ rows: [[String]], filename: String, merges: [MergedCellRange] = []) -> RawWorkbook {
        let cells = rows.enumerated().flatMap { rowIndex, row in
            row.enumerated().compactMap { columnIndex, value in
                value.isEmpty ? nil : RawCell(row: rowIndex + 1, column: columnIndex + 1, value: value)
            }
        }
        return RawWorkbook(sourceFilename: filename, contentHash: "hash-\(filename)", worksheets: [RawWorksheet(id: "csv-sheet-1", displayName: filename, cells: cells, mergedRanges: merges)])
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

    /// 班级名只差全角/半角括号或空格时，不能把整份成绩判成身份冲突。
    func testGradeClassNamesTolerateWidthAndSpacingDifferences() throws {
        try withRepository { repository, _ in
            let roster = try writeSyntheticCSV("""
            学号,姓名,班级
            CLS-001,班级学生,初一（8）班
            """)
            defer { try? FileManager.default.removeItem(at: roster) }
            _ = try repository.commitImport(repository.previewImport(roster, strictMatching: false))
            let schoolClass = try XCTUnwrap(repository.listClasses().first)

            let workbook = rawWorkbook([
                ["学号", "姓名", "班级", "数学"],
                ["CLS-001", "班级学生", "初一8班", "88"]
            ], filename: "class-width.csv")
            let selection = TableSelection(worksheetID: "csv-sheet-1", headerRows: 1...1, dataRows: 2...2)
            let mapping = GradeImportPipeline().proposedMapping(for: selection, in: workbook, metadata: GradeExamMetadata(title: "班级名容错", confirmedClassID: schoolClass.id, confirmedClassName: schoolClass.name))
            let preview = try repository.previewGradeImport(proposal: GradeImportPipeline().inspect(workbook), mapping: mapping, manualSelections: [:])
            XCTAssertNil(preview.issues.first { $0.code == "class_mismatch" })
            XCTAssertEqual(preview.resolvedRecords.count, 1)
            _ = try repository.commitGradeImport(try XCTUnwrap(preview.commitPlan))
        }
    }

    /// 名单里没有学号时，成绩表带学号也必须退回姓名匹配，而不是整行冲突。
    func testGradeImportFallsBackToNameWhenRosterHasNoStudentNumbers() {
        let workbook = rawWorkbook([
            ["学号", "姓名", "数学"],
            ["260801", "卞祎辰", "81"]
        ], filename: "no-number-roster.csv")
        let proposal = GradeImportPipeline().inspect(workbook)
        let selection = TableSelection(worksheetID: "csv-sheet-1", headerRows: 1...1, dataRows: 2...2)
        let metadata = GradeExamMetadata(title: "无学号名单", confirmedClassID: "c", confirmedClassName: "初一（8）班")
        let mapping = GradeImportPipeline().proposedMapping(for: selection, in: workbook, metadata: metadata)
        let students = [GradeStudentCandidate(id: "stu-1", studentNumber: nil, name: "卞祎辰")]
        let preview = GradeImportPipeline().preview(proposal: proposal, mapping: mapping, students: students)
        XCTAssertEqual(preview.resolvedRecords.map(\.studentID), ["stu-1"])
        XCTAssertEqual(preview.resolvedRecords.first?.resolutionMethod, "exactName")
        XCTAssertNotNil(preview.commitPlan)
        XCTAssertFalse(preview.issues.contains { $0.code == "conflicting_identity" })
    }

    /// 真正的班级不一致只报一条全局提示，不再刷 49 条「身份信息不一致」。
    func testGradeImportReportsOneClassMismatchInsteadOfPerRowConflicts() throws {
        try withRepository { repository, _ in
            let roster = try writeSyntheticCSV("""
            学号,姓名,班级
            CLS-101,八班学生,初一（8）班
            """)
            defer { try? FileManager.default.removeItem(at: roster) }
            _ = try repository.commitImport(repository.previewImport(roster, strictMatching: false))
            let schoolClass = try XCTUnwrap(repository.listClasses().first)

            let workbook = rawWorkbook([
                ["学号", "姓名", "班级", "数学"],
                ["CLS-101", "八班学生", "初一（9）班", "90"]
            ], filename: "wrong-class.csv")
            let selection = TableSelection(worksheetID: "csv-sheet-1", headerRows: 1...1, dataRows: 2...2)
            let mapping = GradeImportPipeline().proposedMapping(for: selection, in: workbook, metadata: GradeExamMetadata(title: "错班", confirmedClassID: schoolClass.id, confirmedClassName: schoolClass.name))
            let preview = try repository.previewGradeImport(proposal: GradeImportPipeline().inspect(workbook), mapping: mapping, manualSelections: [:])
            let mismatches = preview.issues.filter { $0.code == "class_mismatch" }
            XCTAssertEqual(mismatches.count, 1)
            XCTAssertTrue(mismatches[0].message.contains("初一（9）班"))
            XCTAssertTrue(mismatches[0].message.contains("初一（8）班"))
            XCTAssertTrue(preview.issues.filter { $0.code == "conflicting_identity" }.isEmpty)
            XCTAssertNil(preview.commitPlan)
            XCTAssertEqual(preview.excludedRecords.count, 1)
        }
    }

    /// 真实导出常见格式：合并标题行 + 两级表头（科目 / 得分·校次·班次）。
    /// 标题行不能被当成表头，第二级表头也不能被当成数据行。
    func testMergedTitleAndTwoRowHeaderWithRankSubRow() throws {
        let rows = [
            ["七1班-全学科成绩汇总-2026-2027学年第一学期期中考试初一"],
            ["序号", "准考证号", "班级", "姓名", "语文", "校次", "班次", "数学", "校次", "班次", "总分", "校次", "班次"],
            ["", "", "", "", "得分", "校次", "班次", "得分", "校次", "班次", "得分", "校次", "班次"],
            ["1", "13464852", "七1班", "郑思远", "101", "3", "1", "117", "12", "4", "433", "1", "1"],
            ["2", "13464869", "七1班", "倪晨曦", "98", "26", "9", "120", "1", "1", "427", "2", "2"]
        ]
        let workbook = rawWorkbook(rows, filename: "文博-全科成绩汇总.xlsx", merges: [
            MergedCellRange(firstRow: 1, firstColumn: 1, lastRow: 1, lastColumn: 13)
        ])
        let pipeline = GradeImportPipeline()
        let proposal = pipeline.inspect(workbook)
        let candidate = try XCTUnwrap(proposal.candidates.first)
        XCTAssertEqual(candidate.selection.headerRows, 2...3)
        XCTAssertEqual(candidate.selection.dataRows.lowerBound, 4)

        let metadata = GradeExamMetadata(title: "期中", confirmedClassID: "c", confirmedClassName: "七1班")
        let plan = pipeline.proposedMapping(for: candidate.selection, in: workbook, metadata: metadata)
        XCTAssertEqual(Set(plan.scoreDefinitions.map(\.label)), Set(["语文", "数学", "总分"]))
        XCTAssertEqual(plan.scoreDefinitions.first { $0.label == "总分" }?.kind, .total)

        let columns = pipeline.columns(for: candidate.selection, in: workbook)
        XCTAssertEqual(plan.columnRoles[columns[5].id], .subjectSchoolRank(subject: "语文"))
        XCTAssertEqual(plan.columnRoles[columns[6].id], .subjectClassRank(subject: "语文"))
        XCTAssertEqual(plan.columnRoles[columns[11].id], .schoolRank)
        XCTAssertEqual(plan.columnRoles[columns[12].id], .classRank)

        let students = [
            GradeStudentCandidate(id: "s1", studentNumber: nil, name: "郑思远"),
            GradeStudentCandidate(id: "s2", studentNumber: nil, name: "倪晨曦")
        ]
        let preview = pipeline.preview(proposal: proposal, mapping: plan, students: students)
        XCTAssertEqual(preview.excludedRecords.count, 0, preview.issues.map(\.message).joined(separator: " / "))
        XCTAssertEqual(preview.resolvedRecords.count, 6)
        XCTAssertNotNil(preview.commitPlan)
    }

    /// 另一个真实格式：标题被导出软件复制到每一格，表头只有一行，
    /// 名次列按「科目 | 校次 | 班次」横向排列，准考证号不是学号。
    func testRepeatedTitleRowAndSingleHeaderWithRankColumns() throws {
        let title = "全部学生成绩汇总--[行政班]2026-2027学年第一学期期中考试初一"
        let rows = [
            Array(repeating: title, count: 9),
            ["准考证号", "班级", "姓名", "总分", "校次", "班次", "语文", "校次", "班次"],
            ["13028653", "七年级18班", "王恬若", "456.5", "1", "1", "103.5", "10", "3"],
            ["13033590", "七年级18班", "唐晨瑜", "452", "2", "1", "104", "5", "1"]
        ]
        let workbook = rawWorkbook(rows, filename: "新吴-成绩排名.xlsx")
        let pipeline = GradeImportPipeline()
        let proposal = pipeline.inspect(workbook)
        let candidate = try XCTUnwrap(proposal.candidates.first)
        XCTAssertEqual(candidate.selection.headerRows, 2...2)
        XCTAssertEqual(candidate.selection.dataRows.lowerBound, 3)

        let metadata = GradeExamMetadata(title: "期中", confirmedClassID: "c", confirmedClassName: "七年级18班")
        let plan = pipeline.proposedMapping(for: candidate.selection, in: workbook, metadata: metadata)
        XCTAssertEqual(Set(plan.scoreDefinitions.map(\.label)), Set(["总分", "语文"]))
        let columns = pipeline.columns(for: candidate.selection, in: workbook)
        XCTAssertEqual(plan.columnRoles[columns[0].id], .ignored)
        XCTAssertEqual(plan.columnRoles[columns[4].id], .schoolRank)
        XCTAssertEqual(plan.columnRoles[columns[5].id], .classRank)
        XCTAssertEqual(plan.columnRoles[columns[7].id], .subjectSchoolRank(subject: "语文"))
        XCTAssertEqual(plan.columnRoles[columns[8].id], .subjectClassRank(subject: "语文"))
    }

    /// 校表里包含全年级多个班时，只导入所选班级，其他班跳过但不阻断提交。
    func testSchoolWideFileImportsOnlySelectedClass() throws {
        try withRepository { repository, _ in
            let roster = try writeSyntheticCSV("""
            学号,姓名,班级
            SW-001,本班学生甲,七年级18班
            SW-002,本班学生乙,七年级18班
            SW-101,外班学生,七年级19班
            """)
            defer { try? FileManager.default.removeItem(at: roster) }
            _ = try repository.commitImport(repository.previewImport(roster, strictMatching: false))
            let schoolClass = try XCTUnwrap(repository.listClasses().first { $0.name == "七年级18班" })

            let workbook = rawWorkbook([
                ["准考证号", "班级", "姓名", "总分", "校次", "班次", "语文", "校次", "班次"],
                ["1301", "七年级18班", "本班学生甲", "456.5", "1", "1", "103.5", "10", "3"],
                ["1302", "七年级18班", "本班学生乙", "452", "2", "1", "104", "5", "1"],
                ["1303", "七年级19班", "外班学生", "450", "3", "1", "102", "22", "5"]
            ], filename: "school-wide.csv")
            let proposal = GradeImportPipeline().inspect(workbook)
            let selection = try XCTUnwrap(proposal.candidates.first?.selection)
            let mapping = GradeImportPipeline().proposedMapping(for: selection, in: workbook, metadata: GradeExamMetadata(
                title: "校期中", confirmedClassID: schoolClass.id, confirmedClassName: schoolClass.name
            ))
            let preview = try repository.previewGradeImport(proposal: proposal, mapping: mapping, manualSelections: [:])
            let plan = try XCTUnwrap(preview.commitPlan, "混合班级不应阻断导入：\(preview.issues.map(\.message))")
            XCTAssertEqual(Set(plan.scoreOperations.map(\.studentID)).count, 2)
            XCTAssertEqual(preview.excludedRecords.filter { $0.reasonCode == "class_mismatch" }.count, 1)
            XCTAssertEqual(preview.issues.first { $0.code == "class_mismatch" }?.severity, .warning)
        }
    }

    /// 500 行以上的大表，末尾的说明行也要排除，不能当成一名缺少姓名的学生。
    func testTrailingNoteRowBeyondSummaryScanWindowIsExcluded() throws {
        var rows: [[String]] = [["学号", "姓名", "班级", "数学"]]
        for index in 1...505 {
            rows.append(["S-\(index)", "学生\(index)", "初一（8）班", "90"])
        }
        rows.append(["注：本次考试数据仅供参考", "", "", ""])
        let workbook = rawWorkbook(rows, filename: "long-table.csv")
        let proposal = GradeImportPipeline().inspect(workbook)
        let candidate = try XCTUnwrap(proposal.candidates.first)
        XCTAssertTrue(candidate.selection.excludedRows.contains(507), "末尾说明行应被排除：\(candidate.selection.excludedRows)")
    }

    /// 导出表常用「七8班 / 七年级8班」，名单里常写「初一（8）班」，两者必须能对上。
    func testGradeClassNamesTolerateGradeLabelVariants() throws {
        try withRepository { repository, _ in
            let roster = try writeSyntheticCSV("""
            学号,姓名,班级
            GRD-001,年级学生,初一（8）班
            """)
            defer { try? FileManager.default.removeItem(at: roster) }
            _ = try repository.commitImport(repository.previewImport(roster, strictMatching: false))
            let schoolClass = try XCTUnwrap(repository.listClasses().first)

            for className in ["七8班", "七年级8班", "初一8班"] {
                let workbook = rawWorkbook([
                    ["姓名", "班级", "数学"],
                    ["年级学生", className, "90"]
                ], filename: "grade-label.csv")
                let proposal = GradeImportPipeline().inspect(workbook)
                let selection = try XCTUnwrap(proposal.candidates.first?.selection)
                let mapping = GradeImportPipeline().proposedMapping(for: selection, in: workbook, metadata: GradeExamMetadata(title: "年级名", confirmedClassID: schoolClass.id, confirmedClassName: schoolClass.name))
                let preview = try repository.previewGradeImport(proposal: proposal, mapping: mapping, manualSelections: [:])
                XCTAssertNil(preview.issues.first { $0.code == "class_mismatch" }, "\(className) 应视为同一班：\(preview.issues.map(\.message))")
                XCTAssertNotNil(preview.commitPlan)
            }
        }
    }

    /// 用户确认过的布局能存下来并在同一表头下复用。
    func testGradeImportLayoutProfileRoundTrip() throws {
        let suite = "layout-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let workbook = rawWorkbook([
            ["姓名", "班级", "语文", "校次", "班次", "数学", "校次", "班次"],
            ["郑思远", "七1班", "101", "3", "1", "117", "12", "4"]
        ], filename: "layout.csv")
        let pipeline = GradeImportPipeline()
        let selection = try XCTUnwrap(pipeline.inspect(workbook).candidates.first?.selection)
        let columns = pipeline.columns(for: selection, in: workbook)
        let metadata = GradeExamMetadata(title: "期中", confirmedClassID: "c", confirmedClassName: "七1班")
        let plan = pipeline.proposedMapping(for: selection, in: workbook, metadata: metadata)

        let store = GradeImportLayoutStore(defaults: defaults)
        let profile = try XCTUnwrap(store.makeProfile(plan: plan, sheetName: "成绩", columns: columns))
        store.save(profile)

        let loaded = try XCTUnwrap(store.profile(for: profile.signature))
        XCTAssertEqual(loaded.headerLabels, columns.map(\.displayLabel))
        let applied = store.applying(loaded, to: plan)
        XCTAssertEqual(applied.columnRoles, plan.columnRoles)
        XCTAssertEqual(applied.scoreDefinitions.map(\.label).sorted(), ["数学", "语文"])
        XCTAssertTrue(applied.columnConfidence?.values.allSatisfy { $0 == 1.0 } ?? false)

        let changed = rawWorkbook([["姓名", "班级", "英语"], ["甲", "七1班", "90"]], filename: "layout.csv")
        let changedColumns = pipeline.columns(for: try XCTUnwrap(pipeline.inspect(changed).candidates.first?.selection), in: changed)
        XCTAssertNotEqual(GradeImportLayoutStore.signature(sheetName: "成绩", columns: changedColumns), profile.signature)
    }

    /// 只靠关键字组合推断出来的名次列，要在预览里明确提示核对。
    func testLowConfidenceRankColumnIsFlaggedForReview() throws {
        let workbook = rawWorkbook([
            ["姓名", "班级", "班级中名次", "数学"],
            ["郑思远", "七1班", "3", "101"]
        ], filename: "low-confidence.csv")
        let pipeline = GradeImportPipeline()
        let proposal = pipeline.inspect(workbook)
        let selection = try XCTUnwrap(proposal.candidates.first?.selection)
        let columns = pipeline.columns(for: selection, in: workbook)
        let metadata = GradeExamMetadata(title: "月考", confirmedClassID: "c", confirmedClassName: "七1班")
        let plan = pipeline.proposedMapping(for: selection, in: workbook, metadata: metadata)
        XCTAssertEqual(plan.columnConfidence?[columns[2].id], 0.7)
        let preview = pipeline.preview(proposal: proposal, mapping: plan, students: [GradeStudentCandidate(id: "s1", studentNumber: nil, name: "郑思远")])
        let warning = try XCTUnwrap(preview.issues.first { $0.code == "low_confidence_mapping" })
        XCTAssertEqual(warning.severity, .warning)
        XCTAssertTrue(warning.message.contains("班级中名次"))
    }

    /// 没有班级列的“简表”也要能导入：只按姓名匹配，名次列归到前一个科目。
    func testWorksheetWithoutClassColumnStillMapsAndPreviews() throws {
        let workbook = rawWorkbook([
            ["七1班-全学科成绩简表"],
            ["序号", "准考证号", "姓名", "语文", "校次", "班次", "数学", "校次", "班次"],
            ["", "", "", "得分", "校次", "班次", "得分", "校次", "班次"],
            ["1", "13464852", "郑思远", "101", "3", "1", "117", "12", "4"],
            ["2", "13464869", "倪晨曦", "98", "26", "9", "120", "1", "1"]
        ], filename: "简表.xlsx", merges: [MergedCellRange(firstRow: 1, firstColumn: 1, lastRow: 1, lastColumn: 9)])
        let pipeline = GradeImportPipeline()
        let proposal = pipeline.inspect(workbook)
        let selection = try XCTUnwrap(proposal.candidates.first?.selection)
        XCTAssertEqual(selection.headerRows, 2...3)
        let metadata = GradeExamMetadata(title: "期中", confirmedClassID: "c", confirmedClassName: "初一（1）班")
        let plan = pipeline.proposedMapping(for: selection, in: workbook, metadata: metadata)
        XCTAssertNil(plan.columnRoles.values.first { if case .identity(.className) = $0 { return true } else { return false } })
        let columns = pipeline.columns(for: selection, in: workbook)
        XCTAssertEqual(plan.columnRoles[columns[4].id], .subjectSchoolRank(subject: "语文"))
        XCTAssertEqual(plan.columnRoles[columns[5].id], .subjectClassRank(subject: "语文"))
        let students = [
            GradeStudentCandidate(id: "s1", studentNumber: nil, name: "郑思远"),
            GradeStudentCandidate(id: "s2", studentNumber: nil, name: "倪晨曦")
        ]
        let preview = pipeline.preview(proposal: proposal, mapping: plan, students: students)
        XCTAssertEqual(preview.resolvedRecords.count, 4)
        XCTAssertNotNil(preview.commitPlan)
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
