import Testing
import Foundation

// `build.sh`'s product gate, driven on a scratch tree with a fake `swift` first
// on PATH: `build_products` and `require_fresh_product` sourced through
// `BURNLINE_BUILD_LIB=1`, the way `release.sh` loads them.

private let buildScript = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("build.sh").path

/// A stand-in for SwiftPM. `--show-bin-path` prints `$FAKE_BIN`. A build of a
/// product writes it into `$FAKE_OUT` (default `$FAKE_BIN`) only when it is
/// missing, the way SwiftPM skips an up-to-date product; `FAKE_MODE=nothing`
/// writes nothing at all, and `FAKE_SKIP` names one product it never writes.
private let fakeSwift = """
#!/bin/bash
for a in "$@"; do [ "$a" = "--show-bin-path" ] && { echo "$FAKE_BIN"; exit 0; }; done
[ "${FAKE_MODE:-}" = nothing ] && exit 0
out="${FAKE_OUT:-$FAKE_BIN}"; prev=""
for a in "$@"; do
  if [ "$prev" = "--product" ] && [ "$a" != "${FAKE_SKIP:-}" ]; then
    mkdir -p "$out"; [ -f "$out/$a" ] || echo built > "$out/$a"
  fi
  prev="$a"
done
exit 0
"""

private struct Run { let status: Int32; let message: String; let root: URL }

/// Runs `command` after sourcing build.sh in a fresh tree. `stale` products
/// are written first into `staleDirectory` (relative to the tree), dated a
/// day ago: the previous build's output.
private func run(_ command: String, environment: [String: String] = [:],
                 staleDirectory: String? = nil) throws -> Run {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("burnline-gate-\(UUID().uuidString)")
    let tools = root.appendingPathComponent("tools")
    try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
    let swift = tools.appendingPathComponent("swift")
    try fakeSwift.write(to: swift, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: swift.path)
    if let staleDirectory {
        let directory = root.appendingPathComponent(staleDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for product in ["Burnline", "BurnlineStatusline"] {
            let url = directory.appendingPathComponent(product)
            try Data("old".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-86_400)],
                                                  ofItemAtPath: url.path)
        }
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/bash")
    process.currentDirectoryURL = root
    var env = ["PATH": "\(tools.path):/usr/bin:/bin", "TMPDIR": root.path + "/"]
    for (key, value) in environment { env[key] = value.replacingOccurrences(of: "$ROOT", with: root.path) }
    process.environment = env
    // `$0` is "gate" so the script's `cd "$(dirname "$0")"` stays in the tree.
    process.arguments = ["-c", "BURNLINE_BUILD_LIB=1 source '\(buildScript)'; \(command)", "gate"]
    let errors = Pipe()
    process.standardError = errors
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    return Run(status: process.terminationStatus, message: message, root: root)
}

private let remedy = "remove .build and run the build again"

/// 🔴 The 1.10 stop, and the comment-only edit, `touch`, or checkout back to
/// built content: SwiftPM skips a product it thinks is current, so it keeps
/// the previous build's date. Deleted first, it is rebuilt and accepted.
@Test func aProductSwiftPMWouldNotRelinkIsRebuiltAndAccepted() throws {
    let result = try run("build_products",
                         environment: ["FAKE_BIN": "$ROOT/.build/out/Products/Release"],
                         staleDirectory: ".build/out/Products/Release")
    defer { try? FileManager.default.removeItem(at: result.root) }
    #expect(result.status == 0, "\(result.message)")
    for product in ["Burnline", "BurnlineStatusline"] {
        let path = result.root.appendingPathComponent(".build/out/Products/Release/\(product)").path
        #expect((try? String(contentsOfFile: path, encoding: .utf8)) == "built\n", "\(product)")
    }
}

/// The 1.6.8 class: the bin path names an old directory holding the previous
/// release while the build writes elsewhere. Nothing this build wrote is
/// there, so it is refused, with the remedy.
@Test func aProductFromAnOldBinPathIsRefused() throws {
    let result = try run("build_products",
                         environment: ["FAKE_BIN": "$ROOT/.build/apple/Products/Release",
                                       "FAKE_OUT": "$ROOT/.build/out/Products/Release"],
                         staleDirectory: ".build/apple/Products/Release")
    defer { try? FileManager.default.removeItem(at: result.root) }
    #expect(result.status == 1)
    #expect(result.message.contains("Burnline was not built"))
    #expect(result.message.contains(remedy))
}

@Test func aBuildThatWroteNothingIsRefused() throws {
    let result = try run("build_products",
                         environment: ["FAKE_BIN": "$ROOT/.build/out/Products/Release", "FAKE_MODE": "nothing"],
                         staleDirectory: ".build/out/Products/Release")
    defer { try? FileManager.default.removeItem(at: result.root) }
    #expect(result.status == 1)
    #expect(result.message.contains("was not built"))
    #expect(result.message.contains(remedy))
}

/// The helper is gated on its own, not only behind the app: a build that
/// wrote the app but left the old helper is refused.
@Test func aBuildThatSkippedTheHelperIsRefused() throws {
    let result = try run("build_products",
                         environment: ["FAKE_BIN": "$ROOT/.build/out/Products/Release",
                                       "FAKE_SKIP": "BurnlineStatusline"],
                         staleDirectory: ".build/out/Products/Release")
    defer { try? FileManager.default.removeItem(at: result.root) }
    #expect(result.status == 1)
    #expect(result.message.contains("BurnlineStatusline was not built"))
    #expect(!result.message.contains("Release/Burnline was not built"))
}

/// An empty bin path is refused before anything is deleted or built.
@Test func anEmptyBinPathIsRefused() throws {
    let result = try run("build_products", environment: ["FAKE_BIN": ""])
    defer { try? FileManager.default.removeItem(at: result.root) }
    #expect(result.status == 1)
    #expect(result.message.contains("SwiftPM gave no bin path"))
    #expect(result.message.contains(remedy))
}

/// The marker lives under `.build` with one fixed name, so a refusal leaves
/// nothing in the temporary directory.
@Test func aRefusalLeavesNoMarkerOutsideTheBuildDirectory() throws {
    let result = try run("build_products",
                         environment: ["FAKE_BIN": "$ROOT/.build/out/Products/Release", "FAKE_MODE": "nothing"])
    defer { try? FileManager.default.removeItem(at: result.root) }
    #expect(result.status == 1)
    let left = try FileManager.default.contentsOfDirectory(atPath: result.root.path)
    #expect(!left.contains { $0.hasPrefix("burnline-build") }, "\(left)")
    #expect(FileManager.default.fileExists(atPath: result.root.appendingPathComponent(".build/burnline-build-marker").path))
}

/// The gate itself: a product no newer than the marker, or no marker at all.
@Test func theGateRefusesAProductOlderThanTheBuildOrWithoutAMarker() throws {
    let older = try run("""
        touch -t 202601010000 product; touch -t 202601010001 marker; require_fresh_product product marker
        """)
    defer { try? FileManager.default.removeItem(at: older.root) }
    #expect(older.status == 1)
    #expect(older.message.contains("product is older than this build"))
    #expect(older.message.contains(remedy))

    let unmarked = try run("touch product; require_fresh_product product")
    defer { try? FileManager.default.removeItem(at: unmarked.root) }
    #expect(unmarked.status == 1)
    #expect(unmarked.message.contains("No build marker"))

    let newer = try run("""
        touch -t 202601010000 marker; touch -t 202601010001 product; require_fresh_product product marker
        """)
    defer { try? FileManager.default.removeItem(at: newer.root) }
    #expect(newer.status == 0, "\(newer.message)")
}

/// `assemble_bundle` builds through `build_products`, never on its own.
@Test func theBundleIsAssembledFromBuildProducts() throws {
    let script = try String(contentsOfFile: buildScript, encoding: .utf8)
        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    #expect(script.contains("assemble_bundle() { build_products echo \"==> Generating icon\""))
}
