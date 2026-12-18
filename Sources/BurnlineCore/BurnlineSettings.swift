import Foundation

public struct BurnlineSettings: Equatable, Sendable, Codable {
    public var resetSchedule: ResetSchedule
    public var weights: Weights
    public var calibrationAnchors: [CalibrationAnchor]
    public var launchAtLogin: Bool
    public var targetMode: TargetMode
    public var dayBoundary: DayBoundary
    public var menuBarMode: MenuBarMode
    /// Spawn a short-lived Claude Code session to refresh usage when the anchor
    /// goes stale (`get_usage`, else `/usage`; see `UsageRequest`). **Off by
    /// default**: reading files is one kind of app, and spawning processes on
    /// someone's machine is another. `get_usage` makes no model request; the
    /// `/usage` fallback makes one Haiku `quota_check` call. Either creates a
    /// real session. See `PollDecision`.
    public var refreshesUsageAutomatically: Bool
    /// Ceiling on how often the anchor is refreshed. Pressure on any limit
    /// tightens below this; nothing loosens past it.
    public var usageRefreshInterval: RefreshInterval
    /// Whether the first-run onboarding has been offered. Set once at launch
    /// whatever the user then does with the window — declining to wire the
    /// statusline is an answer, and re-asking every launch would be nagging.
    public var hasSeenOnboarding: Bool
    /// Whether the user has said yes or no to automatic refresh: the popover's
    /// offer, the Settings switch, or its confirmation. Absent in every file
    /// written before the offer existed, so an install with the refresh off
    /// decodes as never asked and may be offered it once; one with it on was
    /// confirmed when it was enabled and is never asked. Read it through
    /// `refreshChoice`, write it through `chooseAutomaticRefresh`.
    public var hasAnsweredRefreshOffer: Bool
    public var notifications: NotificationSettings

    public init(resetSchedule: ResetSchedule, weights: Weights,
                calibrationAnchors: [CalibrationAnchor], launchAtLogin: Bool,
                targetMode: TargetMode = .realTime,
                dayBoundary: DayBoundary = .windowDay,
                menuBarMode: MenuBarMode = .usedOverTarget,
                refreshesUsageAutomatically: Bool = false,
                usageRefreshInterval: RefreshInterval = .fortyFive,
                hasSeenOnboarding: Bool = false,
                hasAnsweredRefreshOffer: Bool = false,
                notifications: NotificationSettings = .default) {
        self.resetSchedule = resetSchedule
        self.weights = weights
        self.calibrationAnchors = calibrationAnchors
        self.launchAtLogin = launchAtLogin
        self.targetMode = targetMode
        self.dayBoundary = dayBoundary
        self.menuBarMode = menuBarMode
        self.refreshesUsageAutomatically = refreshesUsageAutomatically
        self.usageRefreshInterval = usageRefreshInterval
        self.hasSeenOnboarding = hasSeenOnboarding
        self.hasAnsweredRefreshOffer = hasAnsweredRefreshOffer
        self.notifications = notifications
    }

    /// Thursday 09:00 local is a placeholder — replaced by the real reset as
    /// soon as a live capture lands, and settable by hand until then.
    public static let `default` = BurnlineSettings(
        resetSchedule: ResetSchedule(weekday: 5, hour: 9),
        weights: .default,
        calibrationAnchors: [],
        launchAtLogin: false,
        targetMode: .realTime,
        dayBoundary: .windowDay
    )

    // Hand-written so that settings files predating a field still decode.
    // A missing key must fall back rather than throw and reset everything —
    // and so must a value this version does not know (`decodeIfPresent` throws
    // on an unknown raw value): `SettingsStore.load` turns a throw into
    // `.default`, and the next save writes the defaults over the file.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func lenient<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? container.decodeIfPresent(T.self, forKey: key)) ?? fallback
        }
        resetSchedule = try container.decode(ResetSchedule.self, forKey: .resetSchedule)
        weights = try container.decode(Weights.self, forKey: .weights).migrated()
        calibrationAnchors = try container.decode([CalibrationAnchor].self, forKey: .calibrationAnchors)
        launchAtLogin = try container.decode(Bool.self, forKey: .launchAtLogin)
        targetMode = lenient(.targetMode, TargetMode.realTime)
        dayBoundary = lenient(.dayBoundary, DayBoundary.windowDay)
        menuBarMode = lenient(.menuBarMode, MenuBarMode.usedOverTarget)
        refreshesUsageAutomatically = lenient(.refreshesUsageAutomatically, false)
        usageRefreshInterval = lenient(.usageRefreshInterval, RefreshInterval.fortyFive)
        // Absent in every settings file written before onboarding existed, so
        // existing installs are treated as not having seen it. They get the
        // window once, and only if there is actually something to fix.
        hasSeenOnboarding = lenient(.hasSeenOnboarding, false)
        hasAnsweredRefreshOffer = lenient(.hasAnsweredRefreshOffer, false)
        notifications = lenient(.notifications, NotificationSettings.default)
    }
}
