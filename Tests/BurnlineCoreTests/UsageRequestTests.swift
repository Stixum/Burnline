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

@Test func theRequestRunsAPrintModeSessionWithNoMCPServersAndNothingSaved() {
    let arguments = UsageRequest.arguments
    #expect(arguments.first == "-p")
    for flag in ["--strict-mcp-config", "--no-session-persistence", "--verbose"] {
        #expect(arguments.contains(flag))
    }
    #expect(zip(arguments, arguments.dropFirst()).contains { $0 == "--input-format" && $1 == "stream-json" })
    #expect(zip(arguments, arguments.dropFirst()).contains { $0 == "--output-format" && $1 == "stream-json" })
    // No `--mcp-config` beside `--strict-mcp-config`: that would start servers.
    #expect(!arguments.contains("--mcp-config"))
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
