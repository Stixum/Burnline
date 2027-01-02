import Foundation
import Testing

/// Where every test in this target puts its files: one folder per run, removed
/// when the run ends. Before it, each run left 66 items behind for good.
enum Scratch {
    static let root: URL = {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("burnline-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        atexit { try? FileManager.default.removeItem(at: Scratch.root) }
        return url
    }()
}

/// A test that made its own temporary folder would leave it behind again.
@Test func everyTestPutsItsFilesInTheScratchFolder() throws {
    let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    var read = 0
    for folder in ["BurnlineCoreTests", "BurnlineTests"] {
        let files = try FileManager.default.contentsOfDirectory(
            at: tests.appendingPathComponent(folder), includingPropertiesForKeys: nil)
        for file in files where file.pathExtension == "swift" && file.lastPathComponent != "Scratch.swift" {
            read += 1
            let code = try String(contentsOf: file, encoding: .utf8)
            #expect(!code.contains("NSTemporaryDirectory") && !code.contains("temporaryDirectory"),
                    "\(file.lastPathComponent)")
        }
    }
    #expect(read > 90)
}
