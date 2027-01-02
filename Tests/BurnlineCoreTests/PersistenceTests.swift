import Testing
import Foundation
@testable import BurnlineCore

private func tempDirectory() -> URL {
    let url = Scratch.root
        .appendingPathComponent("burnline-persist-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Test func settingsRoundTrip() throws {
    let store = SettingsStore(directory: tempDirectory())
    var settings = BurnlineSettings.default
    settings.resetSchedule = ResetSchedule(weekday: 3, hour: 14, minute: 30)
    settings.calibrationAnchors = [CalibrationAnchor(timestamp: Date(timeIntervalSince1970: 1),
                                                     observedPercent: 42, unitsInWindow: 4200)]
    try store.save(settings)
    #expect(store.load() == settings)
}

@Test func missingSettingsFileYieldsDefaults() {
    let store = SettingsStore(directory: tempDirectory())
    #expect(store.load() == BurnlineSettings.default)
}

@Test func corruptSettingsFileYieldsDefaults() throws {
    let directory = tempDirectory()
    try Data("{ not json".utf8).write(to: directory.appendingPathComponent("settings.json"))
    #expect(SettingsStore(directory: directory).load() == BurnlineSettings.default)
}

@Test func cacheRoundTrip() throws {
    let store = CacheStore(directory: tempDirectory())
    var cache = ScanCache()
    cache.files["a.jsonl"] = FileState(
        modifiedAt: Date(timeIntervalSince1970: 5), size: 10, offset: 10,
        cells: ["42": ["claude-sonnet-5": TokenCounts(input: 7, output: 3,
                                                      cacheWrite: 1, cacheRead: 900)]])
    try store.save(cache)
    #expect(store.load() == cache)
}

@Test func cacheFromAnOlderVersionIsDiscarded() throws {
    let directory = tempDirectory()
    // Decodable as a v2 body, so the version gate is what discards it rather
    // than a decode failure that would mask a missing gate.
    try Data(#"{"version":1,"files":{"a":{"modifiedAt":0,"size":1,"offset":1,"cells":{}}}}"#.utf8)
        .write(to: directory.appendingPathComponent("scan-cache.json"))
    #expect(CacheStore(directory: directory).load().files.isEmpty)
}

@Test func missingCacheFileYieldsEmptyCache() {
    #expect(CacheStore(directory: tempDirectory()).load().files.isEmpty)
}

/// Off by default, and a settings file written before the flag existed must
/// decode to off rather than silently start spawning Claude Code sessions.
@Test func settingsWithoutTheRefreshFlagDecodeToItBeingOff() throws {
    let json = """
    {"resetSchedule":{"weekday":5,"hour":9,"minute":0,"timeZoneIdentifier":"America/Chicago"},
     "weights":\(String(data: try JSONEncoder().encode(Weights.default), encoding: .utf8)!),
     "calibrationAnchors":[],"launchAtLogin":false}
    """
    let decoded = try JSONDecoder().decode(BurnlineSettings.self, from: Data(json.utf8))
    #expect(decoded.refreshesUsageAutomatically == false)
    #expect(BurnlineSettings.default.refreshesUsageAutomatically == false)
}

// Onboarding was added after settings.json had been in use for a while. Every
// existing file lacks the key, and a decode that threw on it would silently
// reset the user's whole configuration — SettingsStore.load falls back to
// defaults on any failure, so the loss would be invisible.
@Test func settingsPredatingOnboardingStillDecode() throws {
    let dir = tempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    // Copied from the shape a real pre-onboarding settings.json has on disk:
    // no hasSeenOnboarding, no usageRefreshInterval, no refreshesUsageAutomatically.
    let legacy = """
    {"resetSchedule":{"weekday":6,"hour":2,"minute":0,"timeZoneIdentifier":"America/Chicago"},
     "weights":{"input":1,"cacheWrite":1.25,"cacheRead":0.1,"output":5,
                "defaultMultiplier":1,
                "modelMultipliers":[{"match":"opus","multiplier":5}]},
     "calibrationAnchors":[],
     "launchAtLogin":true,
     "menuBarMode":"delta"}
    """
    try legacy.write(to: dir.appendingPathComponent("settings.json"),
                     atomically: true, encoding: .utf8)

    let loaded = SettingsStore(directory: dir).load()
    #expect(loaded.hasSeenOnboarding == false)
    // The positive control: proves we actually decoded the file rather than
    // falling back to .default, which would also report hasSeenOnboarding false.
    #expect(loaded.launchAtLogin == true)
    #expect(loaded.menuBarMode == .delta)
}

@Test func hasSeenOnboardingSurvivesASaveLoadRoundTrip() throws {
    let dir = tempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = SettingsStore(directory: dir)

    var settings = BurnlineSettings.default
    settings.hasSeenOnboarding = true
    try store.save(settings)

    #expect(store.load().hasSeenOnboarding == true)
}

// Model multipliers are not editable in Settings, so a stored list identical
// to an old default is the old default, not a choice. Without this, a price
// update to `Weights.default` never reaches an existing install — every
// settings.json written before it carries the old list forward forever.
private func settingsJSON(multipliers: String) -> String {
    """
    {"resetSchedule":{"weekday":6,"hour":2,"minute":0,"timeZoneIdentifier":"America/Chicago"},
     "weights":{"input":1,"cacheWrite":1.25,"cacheRead":0.1,"output":5,"defaultMultiplier":1,
                "modelMultipliers":\(multipliers)},
     "calibrationAnchors":[],"launchAtLogin":true}
    """
}

@Test func legacyDefaultModelMultipliersMigrateToCurrentDefaults() throws {
    let dir = tempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    // Byte-for-byte the list every install before 2026-09-22 saved.
    let legacy = #"[{"match":"opus","multiplier":5},{"match":"sonnet","multiplier":1},{"match":"haiku","multiplier":0.27}]"#
    try settingsJSON(multipliers: legacy).write(to: dir.appendingPathComponent("settings.json"),
                                                atomically: true, encoding: .utf8)

    let loaded = SettingsStore(directory: dir).load()
    #expect(loaded.weights.modelMultipliers == Weights.default.modelMultipliers)
    // Positive control: the file decoded, rather than falling back to .default.
    #expect(loaded.launchAtLogin == true)
    #expect(loaded.resetSchedule.weekday == 6)
}

@Test func handEditedModelMultipliersAreKept() throws {
    let dir = tempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let custom = #"[{"match":"opus","multiplier":3},{"match":"sonnet","multiplier":1}]"#
    try settingsJSON(multipliers: custom).write(to: dir.appendingPathComponent("settings.json"),
                                                atomically: true, encoding: .utf8)

    let loaded = SettingsStore(directory: dir).load()
    #expect(loaded.weights.modelMultipliers == [ModelMultiplier(match: "opus", multiplier: 3),
                                                ModelMultiplier(match: "sonnet", multiplier: 1)])
}

// A missing key already fell back, but a key with a value this version does not
// know threw — `decodeIfPresent` throws on an unknown raw value — and
// `SettingsStore.load` then returned `.default`: every setting gone, and the
// next save wrote the defaults over the file. A refresh interval of 10, a menu
// bar mode a later version added, or a downgrade all did it.
@Test func anUnknownValueFallsBackForItsFieldAloneAndKeepsTheRest() throws {
    let dir = tempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let json = """
    {"resetSchedule":{"weekday":6,"hour":2,"minute":0,"timeZoneIdentifier":"America/Chicago"},
     "weights":{"input":1,"cacheWrite":1.25,"cacheRead":0.1,"output":7,"defaultMultiplier":1,
                "modelMultipliers":[{"match":"opus","multiplier":3}]},
     "calibrationAnchors":[{"id":"6F1C2C1E-0000-4000-8000-000000000001","timestamp":0,
                            "observedPercent":40,"unitsInWindow":4000}],
     "launchAtLogin":true,
     "usageRefreshInterval":10, "menuBarMode":"sparkline", "targetMode":"tomorrow",
     "dayBoundary":"lunar", "notifications":"loud",
     "refreshesUsageAutomatically":"yes", "hasSeenOnboarding":true}
    """
    try json.write(to: dir.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)

    let loaded = SettingsStore(directory: dir).load()
    // Kept: everything the file says that this version understands.
    #expect(loaded.weights.output == 7)
    #expect(loaded.calibrationAnchors.map(\.observedPercent) == [40])
    #expect(loaded.resetSchedule.weekday == 6)
    #expect(loaded.launchAtLogin == true)
    #expect(loaded.hasSeenOnboarding == true)
    // Fallen back, one field at a time.
    #expect(loaded.usageRefreshInterval == .fortyFive)
    #expect(loaded.menuBarMode == .usedOverTarget)
    #expect(loaded.targetMode == .realTime)
    #expect(loaded.dayBoundary == .windowDay)
    #expect(loaded.notifications == .default)
    #expect(loaded.refreshesUsageAutomatically == false)
}

/// Settings has no fields for the weights, so the file is the one place to
/// change them. A weight left out or mistyped there cost every setting.
@Test func aWeightMissingFromTheFileGetsItsOwnDefaultAndKeepsTheRest() throws {
    let whole: [String: Any] = ["input": 3.0, "cacheWrite": 4.0, "cacheRead": 0.3, "output": 7.0, "defaultMultiplier": 2.0,
                                "modelMultipliers": [["match": "opus", "multiplier": 3.0]]]
    func load(_ weights: Any?) throws -> BurnlineSettings {
        let dir = tempDirectory()
        var file: [String: Any] = [
            "resetSchedule": ["weekday": 6, "hour": 2, "minute": 0, "timeZoneIdentifier": "America/Chicago"],
            "calibrationAnchors": [Any](), "launchAtLogin": true, "hasSeenOnboarding": true]
        file["weights"] = weights
        try JSONSerialization.data(withJSONObject: file).write(to: dir.appendingPathComponent("settings.json"))
        let loaded = SettingsStore(directory: dir).load()
        #expect(loaded.resetSchedule.weekday == 6 && loaded.launchAtLogin && loaded.hasSeenOnboarding, "\(weights ?? "none")")
        return loaded
    }
    let edited = Weights(input: 3, cacheWrite: 4, cacheRead: 0.3, output: 7,
                         modelMultipliers: [ModelMultiplier(match: "opus", multiplier: 3)], defaultMultiplier: 2)
    #expect(try load(whole).weights == edited)

    let usual = Weights.default
    let resets: [(String, (inout Weights) -> Void)] = [
        ("input", { $0.input = usual.input }), ("cacheWrite", { $0.cacheWrite = usual.cacheWrite }),
        ("cacheRead", { $0.cacheRead = usual.cacheRead }), ("output", { $0.output = usual.output }),
        ("defaultMultiplier", { $0.defaultMultiplier = usual.defaultMultiplier }),
        ("modelMultipliers", { $0.modelMultipliers = usual.modelMultipliers })]
    for (key, reset) in resets {
        var expected = edited
        reset(&expected)
        for typo in [nil, "a word"] as [String?] {
            var weights = whole
            weights[key] = typo
            #expect(try load(weights).weights == expected, "\(key): \(typo ?? "missing")")
        }
    }
    #expect(try load(nil).weights == usual)
    #expect(try load("a word").weights == usual)
}

/// What a scan read has to be on disk, or the next launch reads every
/// transcript again. A scan that found nothing new writes nothing.
@Test func aScanIsSavedWhenSomethingMovedAndOnlyThen() throws {
    let transcripts = tempDirectory(), data = tempDirectory()
    let store = CacheStore(directory: data), scanner = TranscriptScanner(rootURL: transcripts)
    let file = data.appendingPathComponent("scan-cache.json")
    let now = Date()
    let line = #"{"type":"assistant","timestamp":"\#(now.addingTimeInterval(-3_600).ISO8601Format())","message":{"model":"claude-sonnet-5","usage":{"input_tokens":1,"output_tokens":7}}}"#
    try Data((line + "\n").utf8).write(to: transcripts.appendingPathComponent("a.jsonl"))

    let first = store.scan(from: ScanCache(), with: scanner, now: now)
    #expect(first.files.count == 1)
    #expect(store.load() == first)

    try FileManager.default.removeItem(at: file)
    #expect(store.scan(from: first, with: scanner, now: now) == first)
    #expect(!FileManager.default.fileExists(atPath: file.path))
}
