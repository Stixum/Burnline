import Testing
import Foundation
@testable import BurnlineCore

// `get_usage` over Claude Code's stream-json control protocol: the refresh
// `UsagePoller` tries before the pty `/usage` poll. The reply shapes below are
// the ones measured on 2026-12-18 (Claude Code 2.1.287 and 2.1.335), with the
// figures and identifiers replaced.

private func line(_ json: String) -> Data { Data(json.utf8) }

private let answered = """
{"type":"control_response","response":{"subtype":"success","request_id":"burnline-usage",
 "response":{"subscription_type":"max","rate_limits_available":true,
  "rate_limits":{"seven_day":{"utilization":12,"utilization_precise":11.3,
   "resets_at":"2026-12-25T07:00:00+00:00"}},"session":{"total_cost_usd":0},"behaviors":null}}}
"""

@Test func theRequestAsksForUsageWithoutTheTranscriptScan() throws {
    let data = UsageRequest.requestLine
    #expect(data.last == 0x0A)
    let object = try #require(try JSONSerialization.jsonObject(with: data.dropLast()) as? [String: Any])
    #expect(object["type"] as? String == "control_request")
    let request = try #require(object["request"] as? [String: Any])
    #expect(request["subtype"] as? String == "get_usage")
    // 🔴 Without it the answer took 30 s, slower than the pty it replaces.
    #expect(request["skip_behaviors"] as? Bool == true)
}

/// The whole array, in order: a prompt argument would make it a model call,
/// and a dropped `--model haiku` would make any future one dearer.
@Test func theRequestRunsAPrintModeSessionWithNoMCPServersAndNothingSaved() {
    #expect(UsageRequest.arguments == [
        "-p",
        "--input-format", "stream-json",
        "--output-format", "stream-json",
        "--verbose",
        "--strict-mcp-config",
        "--no-session-persistence",
        "--model", "haiku",
    ])
}

@Test func anAnswerWithRateLimitsIsLimits() {
    #expect(UsageRequest.reply(fromLine: line(answered)) == .limits)
}

@Test func linesThatAreNotOurAnswerAreSkipped() {
    // A plugin's SessionStart hook writes these first.
    #expect(UsageRequest.reply(fromLine: line(#"{"type":"system","subtype":"hook_started"}"#)) == nil)
    // An answer to somebody else's request.
    let other = answered.replacingOccurrences(of: "burnline-usage", with: "init-1")
    #expect(UsageRequest.reply(fromLine: line(other)) == nil)
    #expect(UsageRequest.reply(fromLine: line("not json")) == nil)
    #expect(UsageRequest.reply(fromLine: line("")) == nil)
}

@Test func signedOutAnswersThatRateLimitsAreUnavailable() {
    let signedOut = """
    {"type":"control_response","response":{"subtype":"success","request_id":"burnline-usage",
     "response":{"subscription_type":null,"rate_limits_available":false,"rate_limits":null}}}
    """
    #expect(UsageRequest.reply(fromLine: line(signedOut)) == .unavailable)
}

@Test func aBuildWithoutGetUsageIsUnsupported() {
    // The error a build answers for a subtype it does not know (measured with
    // `get_usage_nope`).
    let unsupported = """
    {"type":"control_response","response":{"subtype":"error","request_id":"burnline-usage",
     "error":"Unsupported control request subtype: get_usage"}}
    """
    #expect(UsageRequest.reply(fromLine: line(unsupported)) == .unsupported)
}

@Test func anyOtherErrorIsAFailureNotAMissingFeature() {
    let failed = """
    {"type":"control_response","response":{"subtype":"error","request_id":"burnline-usage",
     "error":"Request failed with status 429"}}
    """
    #expect(UsageRequest.reply(fromLine: line(failed)) == .failed)
}

@Test func anAnswerInAShapeThisBuildCannotReadIsMalformed() {
    let noFlag = """
    {"type":"control_response","response":{"subtype":"success","request_id":"burnline-usage",
     "response":{"limits":{}}}}
    """
    let flagButNoLimits = """
    {"type":"control_response","response":{"subtype":"success","request_id":"burnline-usage",
     "response":{"rate_limits_available":true,"rate_limits":[]}}}
    """
    #expect(UsageRequest.reply(fromLine: line(noFlag)) == .malformed)
    #expect(UsageRequest.reply(fromLine: line(flagButNoLimits)) == .malformed)
}

// MARK: - Framing the stream

private func bytes(_ text: String) -> Data { Data(text.utf8) }
private let oneLine = answered.replacingOccurrences(of: "\n", with: "")

@Test func anAnswerSplitAcrossReadsIsHeldUntilItsNewline() {
    var scanner = UsageRequest.Scanner()
    let whole = bytes(oneLine + "\n")
    let cut = whole.count / 2
    #expect(scanner.feed(whole.prefix(cut)) == nil)
    #expect(scanner.feed(whole.dropFirst(cut)) == .limits)
}

/// A pipe can hand over a line in any number of pieces: every piece before
/// the newline is kept, not only the last one.
@Test func anAnswerFedOneByteAtATimeIsReadOnItsLastByte() {
    var scanner = UsageRequest.Scanner()
    let whole = bytes(oneLine + "\n")
    for index in whole.indices.dropLast() {
        #expect(scanner.feed(whole[index...index]) == nil)
    }
    #expect(scanner.feed(whole.suffix(1)) == .limits)
}

@Test func hookLinesBeforeTheAnswerAreSkippedAndTheFirstAnswerWins() {
    var scanner = UsageRequest.Scanner()
    let hooks = #"{"type":"system","subtype":"hook_started"}"# + "\n"
        + #"{"type":"system","subtype":"hook_response","output":"x"}"# + "\n"
    let failed = #"{"type":"control_response","response":{"subtype":"error","request_id":"burnline-usage","error":"boom"}}"#
    #expect(scanner.feed(bytes(hooks + oneLine + "\n" + failed + "\n")) == .limits)
    // Answered: later bytes are neither read nor held.
    #expect(scanner.feed(bytes(failed + "\n")) == nil)
    #expect(scanner.reply == .limits)
    #expect(scanner.pending.isEmpty)
}

/// A line past the limit is dropped through its newline, its tail is never
/// read as a line of its own, and the answer after it is still found.
@Test func anOversizeLineIsDroppedWithoutLosingTheAnswerAfterIt() {
    var scanner = UsageRequest.Scanner()
    let chunk = Data(repeating: UInt8(ascii: "x"), count: 1_000_000)
    for _ in 0..<5 { #expect(scanner.feed(chunk) == nil) }
    #expect(scanner.pending.count <= UsageRequest.Scanner.lineLimit)
    // The oversize line's tail happens to be our answer: still not a line.
    #expect(scanner.feed(bytes(oneLine + "\n")) == nil)
    #expect(scanner.feed(bytes(oneLine + "\n")) == .limits)
}
