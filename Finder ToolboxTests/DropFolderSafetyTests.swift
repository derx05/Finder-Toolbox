import XCTest
@testable import Finder_Toolbox

/// Regression coverage for the self-drop data loss: in Finder's column
/// view the drop overlay can name the selected folder, and dragging that
/// folder onto it used to move the folder into itself. On a network volume
/// the move fallback then created an empty copy and deleted the original.
final class DropFolderSafetyTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DropFolderSafetyTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - DropPathRelation

    func testFolderDroppedOnItselfIsTarget() {
        let folder = URL(fileURLWithPath: "/Volumes/Share/Wasser/251203 Ablesung")
        XCTAssertEqual(DropPathRelation.of(folder, droppedOn: folder), .isTarget)
    }

    func testTrailingSlashAndCaseDoNotHideSelfDrop() {
        let folder = URL(fileURLWithPath: "/Volumes/Share/Wasser/251203 Ablesung")
        let target = URL(fileURLWithPath: "/Volumes/share/wasser/251203 ablesung/", isDirectory: true)
        XCTAssertEqual(DropPathRelation.of(folder, droppedOn: target), .isTarget)
    }

    func testUnicodeNormalizationDoesNotHideSelfDrop() {
        // "Mängel" precomposed vs. decomposed (as SMB/HFS can report it).
        let precomposed = URL(fileURLWithPath: "/Volumes/Share/M\u{00E4}ngel")
        let decomposed = URL(fileURLWithPath: "/Volumes/Share/Ma\u{0308}ngel")
        XCTAssertEqual(DropPathRelation.of(precomposed, droppedOn: decomposed), .isTarget)
    }

    func testFolderDroppedIntoItsOwnSubfolderContainsTarget() {
        let folder = URL(fileURLWithPath: "/Volumes/Share/Wasser")
        let target = URL(fileURLWithPath: "/Volumes/Share/Wasser/251203 Ablesung")
        XCTAssertEqual(DropPathRelation.of(folder, droppedOn: target), .containsTarget)
    }

    func testIntermediateNameInsideSourceContainsTarget() {
        // The exact shape of the failed move: destination is a not-yet-
        // existing temp name inside the source folder.
        let folder = root.appendingPathComponent("251203 Ablesung")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let intermediate = folder.appendingPathComponent("fttmp-\(UUID().uuidString).tmp")
        XCTAssertEqual(DropPathRelation.of(folder, droppedOn: intermediate), .containsTarget)
    }

    func testSiblingWithSharedPrefixIsUnrelated() {
        let folder = URL(fileURLWithPath: "/Volumes/Share/Wasser")
        let target = URL(fileURLWithPath: "/Volumes/Share/Wasser Abwasser")
        XCTAssertEqual(DropPathRelation.of(folder, droppedOn: target), .unrelated)
    }

    func testFileDroppedIntoParentFolderIsUnrelated() {
        let file = URL(fileURLWithPath: "/Volumes/Share/Wasser/scan.pdf")
        let target = URL(fileURLWithPath: "/Volumes/Share/Wasser")
        XCTAssertEqual(DropPathRelation.of(file, droppedOn: target), .unrelated)
    }

    // MARK: - Folder copy verification

    func testCompleteCopyMatches() throws {
        let source = try makeTree("src")
        let copy = root.appendingPathComponent("copy")
        try FileManager.default.copyItem(at: source, to: copy)
        XCTAssertTrue(FinderBridge.folderContentsMatch(source, copy))
    }

    func testEmptyFolderCopyDoesNotMatch() throws {
        // What `copyfile(COPYFILE_DATA)` produces for a folder.
        let source = try makeTree("src")
        let copy = root.appendingPathComponent("copy")
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: false)
        XCTAssertFalse(FinderBridge.folderContentsMatch(source, copy))
    }

    func testTruncatedFileDoesNotMatch() throws {
        let source = try makeTree("src")
        let copy = root.appendingPathComponent("copy")
        try FileManager.default.copyItem(at: source, to: copy)
        try Data("x".utf8).write(to: copy.appendingPathComponent("sub/b.txt"))
        XCTAssertFalse(FinderBridge.folderContentsMatch(source, copy))
    }

    func testExtraFilesInCopyAreTolerated() throws {
        let source = try makeTree("src")
        let copy = root.appendingPathComponent("copy")
        try FileManager.default.copyItem(at: source, to: copy)
        try Data().write(to: copy.appendingPathComponent(".DS_Store"))
        XCTAssertTrue(FinderBridge.folderContentsMatch(source, copy))
    }

    private func makeTree(_ name: String) throws -> URL {
        let fm = FileManager.default
        let dir = root.appendingPathComponent(name)
        try fm.createDirectory(at: dir.appendingPathComponent("sub/empty"), withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: dir.appendingPathComponent("a.pdf"))
        try Data("hello world".utf8).write(to: dir.appendingPathComponent("sub/b.txt"))
        return dir
    }
}
