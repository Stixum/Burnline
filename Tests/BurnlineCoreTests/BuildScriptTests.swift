import Testing
import Foundation

// `build.sh`'s freshness gate, driven on a scratch tree: `require_fresh_product`
// sourced through `BURNLINE_BUILD_LIB=1`, the way `release.sh` loads it.

private let buildScript = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("build.sh").path

/// A tree with the app's, the helper's and Core's sources, and both products,
/// every file stamped `base`; `newer` files are stamped a minute later.
private func gate(product: String, inputs: [String], newer: [String] = [],
                  missing: [String] = []) throws -> (status: Int32, message: String) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("burnline-gate-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let files = ["Sources/Burnline/App.swift", "Sources/BurnlineStatusline/main.swift",
                 "Sources/BurnlineCore/Core.swift", "Package.swift", "Package.resolved",
                 "products/Burnline", "products/BurnlineStatusline"]
    for file in files where !missing.contains(file) {
        let url = root.appendingPathComponent(file)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data().write(to: url)
        let stamp = Date(timeIntervalSince1970: newer.contains(file) ? 1_800_000_060 : 1_800_000_000)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: url.path)
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/bash")
    process.currentDirectoryURL = root
    let quoted = ([product] + inputs).map { "'\($0)'" }.joined(separator: " ")
    // `$0` is "gate" so the script's `cd "$(dirname "$0")"` stays in the tree.
    process.arguments = ["-c", "BURNLINE_BUILD_LIB=1 source '\(buildScript)'; require_fresh_product \(quoted)",
                         "gate"]
    let errors = Pipe()
    process.standardError = errors
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    return (process.terminationStatus, message)
}

private let appInputs = ["Sources/Burnline", "Sources/BurnlineCore", "Package.swift", "Package.resolved"]
private let helperInputs = ["Sources/BurnlineStatusline", "Sources/BurnlineCore"]

/// 🔴 The 1.10 stop: an app-only change leaves the helper unlinked and older
/// than the app's sources, and that is no reason to refuse it.
@Test func aHelperIsNotRefusedForAChangeToTheAppAlone() throws {
    let result = try gate(product: "products/BurnlineStatusline", inputs: helperInputs,
                          newer: ["Sources/Burnline/App.swift", "products/Burnline"])
    #expect(result.status == 0, "\(result.message)")
}

/// The control, the 1.6.8 class: a product older than its own sources is refused.
@Test func anAppOlderThanItsOwnSourcesIsRefused() throws {
    let result = try gate(product: "products/Burnline", inputs: appInputs,
                          newer: ["Sources/Burnline/App.swift"])
    #expect(result.status == 1)
    #expect(result.message.contains("is older than Sources/Burnline/App.swift"))
}

@Test func aHelperOlderThanCoreIsRefused() throws {
    let result = try gate(product: "products/BurnlineStatusline", inputs: helperInputs,
                          newer: ["Sources/BurnlineCore/Core.swift"])
    #expect(result.status == 1)
    #expect(result.message.contains("is older than Sources/BurnlineCore/Core.swift"))
}

@Test func theGateRefusesAMissingProductOrInput() throws {
    let product = try gate(product: "products/Burnline", inputs: appInputs, missing: ["products/Burnline"])
    #expect(product.status == 1)
    #expect(product.message.contains("was not built"))

    let input = try gate(product: "products/Burnline", inputs: appInputs + ["Sources/Renamed"])
    #expect(input.status == 1)
    #expect(input.message.contains("Sources/Renamed, an input of"))

    let none = try gate(product: "products/Burnline", inputs: [])
    #expect(none.status == 1)
    #expect(none.message.contains("No inputs named"))
}

/// What `assemble_bundle` passes: the app with Core and the package files,
/// the helper with Core alone.
@Test func theBuildScriptGivesEachProductItsOwnInputs() throws {
    let script = try String(contentsOfFile: buildScript, encoding: .utf8)
        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    #expect(script.contains(#"require_fresh_product "${PRODUCTS}/${APP_NAME}" \ "Sources/${APP_NAME}" Sources/BurnlineCore Package.swift Package.resolved"#))
    #expect(script.contains(#"require_fresh_product "${PRODUCTS}/BurnlineStatusline" \ Sources/BurnlineStatusline Sources/BurnlineCore"#))
}
