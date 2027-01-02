import BurnlineCore
import Foundation
import Testing
@testable import Burnline

// "Where it went" for the week in progress, from files to bars: a made-up
// archive, read by the loader the window uses.

@Test func whereItWentShowsTheWeekInProgress() async throws {
    let directory = Scratch.root.appendingPathComponent("this-week")
    let store = HistoryStore(directory: directory)
    let step = Int(Bucket.seconds), week: TimeInterval = 7 * 86_400
    let reset = 1_798_761_600
    let start = Date(timeIntervalSince1970: Double(reset))
    func cell(_ bucket: Int, _ project: String, _ output: Int) -> HistoryRow {
        HistoryRow(bucket: bucket, project: project, model: "claude-sonnet-5", counts: TokenCounts(output: output))
    }
    try store.append(rows: [cell(reset - step, "last-week", 700), cell(reset, "bus-times", 200),
                            cell(reset + step, "recipes", 100)])
    try store.appendCoverage(CoverageRecord(from: reset - 672 * step, through: reset + step, filledBy: "scan"))
    try store.appendWindows([WindowRow(start: start - week, end: start, counts: TokenCounts(output: 700),
                                       finalPercent: nil, finalPercentAt: nil, finalPercentSource: nil,
                                       boundsSource: .observed, observedResetsAt: start)])

    let loader = HistoryLoader(directory: directory)
    func bars(_ range: HistoryRange) async -> [String: Double] {
        let model = await loader.viewModel(
            dimension: .project, range: range,
            currentWindow: Window(start: start, end: start + week, now: start + 7_200),
            weights: .default, revision: 1)
        return Dictionary(uniqueKeysWithValues: model.breakdown.map { ($0.label, $0.units) })
    }
    #expect(await bars(.initial) == ["bus-times": 1_000, "recipes": 500])
    #expect(await bars(.window(start: start - week)) == ["last-week": 3_500])
    #expect(await bars(.allCoverage) == ["last-week": 3_500, "bus-times": 1_000, "recipes": 500])
}
