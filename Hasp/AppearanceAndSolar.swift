import AppKit
import Carbon
import CoreFoundation
import Foundation
import Synchronization
enum AppearanceService {
    static let permissionSubtitle = "未能切换，请重试或检查自动化权限"; private static let targetID = "com.apple.systemevents"
    @MainActor static func ensureTargetRunning() async -> Bool {
        if NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == targetID && !$0.isTerminated }) { return true }
        let configuration = NSWorkspace.OpenConfiguration()
        (configuration.activates, configuration.hides, configuration.addsToRecentItems) = (false, true, false)
        let url = URL(fileURLWithPath: "/System/Library/CoreServices/System Events.app")
        return (try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)) != nil }
    static func isDark() -> Bool { (CFPreferencesCopyValue("AppleInterfaceStyle" as CFString,
        kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? String) == "Dark" }
    private static func property(_ code: FourCharCode, container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(NSAppleEventDescriptor(typeCode: typeProperty), forKeyword: AEKeyword(keyAEDesiredClass))
        record.setDescriptor(NSAppleEventDescriptor(enumCode: OSType(formPropertyID)), forKeyword: AEKeyword(keyAEKeyForm))
        record.setDescriptor(NSAppleEventDescriptor(typeCode: code), forKeyword: AEKeyword(keyAEKeyData))
        record.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer)); return record.coerce(toDescriptorType: typeObjectSpecifier)! }
    // Keep mutable descriptors private. Apple Event Manager copies them into each new event.
    private struct Templates {
        let target = NSAppleEventDescriptor(bundleIdentifier: targetID)
        let mode = property(0x74686d65, container: property(0x61707270, container: .null()))
    }
    private static let templates = Mutex(Templates())
    static func event(dark: Bool? = nil) -> NSAppleEventDescriptor {
        let event = templates.withLock { templates in
            let event = NSAppleEventDescriptor(eventClass: kAECoreSuite, eventID: dark == nil ? kAEGetData : kAESetData,
                targetDescriptor: templates.target, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
            event.setParam(templates.mode, forKeyword: keyDirectObject)
            return event
        }
        if let dark { event.setParam(NSAppleEventDescriptor(boolean: dark), forKeyword: keyAEData) }; return event }
    static func canReadWithoutPrompt() -> Bool { permissionStatus() == noErr }
    static func permissionStatus() -> OSStatus { automationPermission(ask: false) }
    static func requestPermission() -> OSStatus { automationPermission(ask: true) }
    private static func automationPermission(ask: Bool) -> OSStatus { let target = NSAppleEventDescriptor(bundleIdentifier: targetID)
        guard let descriptor = target.aeDesc else { return OSStatus(errAECoercionFail) }
        return AEDeterminePermissionToAutomateTarget(descriptor, kAECoreSuite, kAEGetData, ask) }
    static func readDarkWithoutPrompt() -> Bool? {
        guard canReadWithoutPrompt(), let reply = try? send(event(), timeout: 3), didSucceed(reply) else { return nil }
        return reply.paramDescriptor(forKeyword: keyDirectObject)?.booleanValue }
    /// Confirm via local preferences first, then query System Events if they have yet to converge.
    static func confirmDark(_ dark: Bool, localRead: () -> Bool = isDark, nativeRead: () -> Bool? = readDarkWithoutPrompt) -> Bool {
        localRead() == dark || (nativeRead() ?? dark) == dark }
    static func setDark(_ dark: Bool) -> Bool { precondition(!Thread.isMainThread, "Appearance commands must not block the UI")
        let start = DispatchTime.now().uptimeNanoseconds; let reply = try? send(event(dark: dark), timeout: 5)
        SwitchTrace.duration("appearance-set", since: start); guard let reply, didSucceed(reply) else { return false }
        let confirmStart = DispatchTime.now().uptimeNanoseconds; let confirmed = confirmDark(dark)
        SwitchTrace.duration("appearance-confirm", since: confirmStart); return confirmed }
    private static func send(_ event: NSAppleEventDescriptor, timeout: TimeInterval) throws -> NSAppleEventDescriptor {
        try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: timeout) }
    private static func didSucceed(_ reply: NSAppleEventDescriptor) -> Bool {
        (reply.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value ?? 0) == 0 }
}
enum ScheduleMode: String, Sendable { case off, solar, fixed, custom }
enum Solar {
    /// Dark when `minute` falls inside [start, end). A window with start > end crosses midnight.
    static func isDark(minute: Int, start: Int, end: Int) -> Bool {
        let minute = normalizeMinute(minute), start = normalizeMinute(start), end = normalizeMinute(end)
        return start <= end ? (start..<end).contains(minute) : minute >= start || minute < end }
    static func isDark(at date: Date, mode: ScheduleMode, customStart: Int, customEnd: Int,
                       latitude: Double, longitude: Double, timeZone: TimeZone) -> Bool {
        switch mode { case .off: false
        case .fixed: isDark(minute: minuteOfDay(date, timeZone: timeZone), start: 18 * 60, end: 6 * 60)
        case .custom: isDark(minute: minuteOfDay(date, timeZone: timeZone), start: customStart, end: customEnd)
        case .solar: isSolarDark(at: date, latitude: latitude, longitude: longitude, timeZone: timeZone) } }
    static func minuteOfDay(_ date: Date, timeZone: TimeZone) -> Int {
        let parts = gregorian(in: timeZone, at: date).dateComponents([.hour, .minute], from: date); return (parts.hour ?? 0) * 60 + (parts.minute ?? 0) }
    static func isSolarDark(at date: Date, latitude: Double, longitude: Double, timeZone: TimeZone) -> Bool {
        let day = solarDay(date, latitude, longitude, timeZone)
        guard let sunrise = day.sunrise, let sunset = day.sunset else { return day.polarNight }
        let now = date.timeIntervalSinceReferenceDate
        return sunrise <= sunset ? now < sunrise || now >= sunset : now >= sunset && now < sunrise }
    private static func solarNoonCosHour(on date: Date, latitude: Double, longitude: Double, timeZone: TimeZone) -> Double? {
        let calendar = gregorian(in: timeZone, at: date); let day = dayOfYear(date, in: calendar)
        return solarPosition(day + (12 - longitude / 15) / 24, latitude: latitude)?.cosHour }
    private struct Zone: Hashable {
        let id: String, offset: Int
        init(_ zone: TimeZone, _ date: Date) {
            id = zone.identifier
            offset = zone.secondsFromGMT(for: date)
        }
    }
    private static let calendars = Mutex<[Zone: Calendar]>([:])
    private static func gregorian(in timeZone: TimeZone, at date: Date) -> Calendar {
        let key = Zone(timeZone, date)
        return calendars.withLock { cache in
            if let calendar = cache[key] { return calendar }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            if cache.count >= 16 { cache.removeAll(keepingCapacity: true) }
            cache[key] = calendar
            return calendar
        }
    }
    private static func solarPosition(_ approximateDay: Double, latitude: Double) -> (longitude: Double, cosHour: Double)? {
        let anomaly = 0.9856 * approximateDay - 3.289
        let longitude = wrap(anomaly + 1.916 * sin(degrees: anomaly) + 0.020 * sin(degrees: 2 * anomaly) + 282.634, by: 360)
        let sinDeclination = 0.39782 * sin(degrees: longitude); let denominator = cos(asin(sinDeclination)) * cos(degrees: latitude)
        guard denominator != 0 else { return nil }
        return (longitude, (cos(degrees: 90.833) - sinDeclination * sin(degrees: latitude)) / denominator) }
    static func isPolarNight(on date: Date, latitude: Double, longitude: Double, timeZone: TimeZone) -> Bool {
        (solarNoonCosHour(on: date, latitude: latitude, longitude: longitude, timeZone: timeZone) ?? 0) > 1 }
    static func isPolarDay(on date: Date, latitude: Double, longitude: Double, timeZone: TimeZone) -> Bool {
        (solarNoonCosHour(on: date, latitude: latitude, longitude: longitude, timeZone: timeZone) ?? 0) < -1 }
    /// NOAA sunrise/sunset. Returns nil when the sun does not cross the horizon.
    static func sunriseSunset(on date: Date, latitude: Double, longitude: Double, timeZone: TimeZone) -> (sunrise: Date, sunset: Date)? {
        solarDay(date, latitude, longitude, timeZone).events
    }
    private struct DayKey: Hashable {
        let day: Double, latitude: UInt64, longitude: UInt64, zone: Zone
    }
    private struct SolarDay {
        let sunrise: Double?, sunset: Double?, polarNight: Bool
        init(events: (sunrise: Date, sunset: Date)?, polarNight: Bool) {
            sunrise = events?.sunrise.timeIntervalSinceReferenceDate
            sunset = events?.sunset.timeIntervalSinceReferenceDate
            self.polarNight = polarNight
        }
        var events: (sunrise: Date, sunset: Date)? {
            guard let sunrise, let sunset else { return nil }
            return (Date(timeIntervalSinceReferenceDate: sunrise), Date(timeIntervalSinceReferenceDate: sunset))
        }
    }
    private struct DayCache {
        struct Entry {
            let start: Double, end: Double, result: SolarDay
        }
        var days = [DayKey: Entry]()
        var lastLatitude: UInt64 = 0, lastLongitude: UInt64 = 0
        var lastZone = "", start = Double.infinity, end = -Double.infinity
        var lastResult = SolarDay(events: nil, polarNight: false)
        mutating func promote(_ key: DayKey, _ entry: Entry) {
            lastLatitude = key.latitude
            lastLongitude = key.longitude
            lastZone = key.zone.id
            start = entry.start
            end = entry.end
            lastResult = entry.result
        }
    }
    private static let cache = Mutex(DayCache())
    @inline(__always) private static func solarDay(_ date: Date, _ latitude: Double, _ longitude: Double, _ timeZone: TimeZone) -> SolarDay {
        // Cache the local day interval too. Avoid all Calendar work on repeated UI refreshes.
        let timestamp = date.timeIntervalSinceReferenceDate, id = timeZone.identifier
        if let hit = cache.withLock({ state -> SolarDay? in
            guard state.lastLatitude == latitude.bitPattern, state.lastLongitude == longitude.bitPattern,
                  timestamp >= state.start, timestamp < state.end, state.lastZone == id else { return nil }
            return state.lastResult
        }) { return hit }
        return loadDay(date, latitude, longitude, timeZone)
    }
    private static func loadDay(_ date: Date, _ latitude: Double, _ longitude: Double, _ timeZone: TimeZone) -> SolarDay {
        let zone = Zone(timeZone, date)
        let day = floor((date.timeIntervalSinceReferenceDate + Double(zone.offset)) / 86400)
        let key = DayKey(day: day, latitude: latitude.bitPattern, longitude: longitude.bitPattern, zone: zone)
        if let hit = cache.withLock({ state -> SolarDay? in
            guard let entry = state.days[key] else { return nil }
            state.promote(key, entry)
            return entry.result
        }) { return hit }
        let calendar = gregorian(in: timeZone, at: date)
        let midnight = calendar.startOfDay(for: date)
        let events = calculate(midnight, latitude, longitude, timeZone, calendar)
        let result = SolarDay(events: events, polarNight: events == nil &&
            isPolarNight(on: date, latitude: latitude, longitude: longitude, timeZone: timeZone))
        let end = calendar.dateInterval(of: .day, for: date)?.end ?? midnight
        cache.withLock { state in
            if state.days.count >= 32, let victim = state.days.keys.first { state.days.removeValue(forKey: victim) }
            let entry = DayCache.Entry(start: midnight.timeIntervalSinceReferenceDate, end: end.timeIntervalSinceReferenceDate, result: result)
            state.days[key] = entry
            state.promote(key, entry)
        }
        return result
    }
    static func uncachedSunriseSunset(on date: Date, latitude: Double, longitude: Double, timeZone: TimeZone) -> (sunrise: Date, sunset: Date)? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calculate(calendar.startOfDay(for: date), latitude, longitude, timeZone, calendar)
    }
    private static func calculate(_ midnight: Date, _ latitude: Double, _ longitude: Double, _ timeZone: TimeZone,
                                  _ calendar: Calendar) -> (sunrise: Date, sunset: Date)? {
        let day = dayOfYear(midnight, in: calendar), lngHour = longitude / 15
        let offsetHours = Double(timeZone.secondsFromGMT(for: midnight)) / 3600
        func localHours(rising: Bool) -> Double? { let approximate = day + ((rising ? 6 : 18) - lngHour) / 24
            guard let (trueLongitude, cosHour) = solarPosition(approximate, latitude: latitude), (-1...1).contains(cosHour) else { return nil }
            let ascension = wrap(atan(0.91764 * tan(degrees: trueLongitude)).radiansToDegrees, by: 360)
            let quadrant = floor(trueLongitude / 90) - floor(ascension / 90); let rightAscension = (ascension + quadrant * 90) / 15
            let hourAngle = acos(cosHour).radiansToDegrees
            let localMean = (rising ? 360 - hourAngle : hourAngle) / 15 + rightAscension - 0.06571 * approximate - 6.622
            return wrap(wrap(localMean - lngHour, by: 24) + offsetHours, by: 24) }
        guard let rise = localHours(rising: true), let set = localHours(rising: false) else { return nil }
        return (midnight.addingTimeInterval(rise * 3600), midnight.addingTimeInterval(set * 3600)) }
    private static func dayOfYear(_ date: Date, in calendar: Calendar) -> Double {
        Double(calendar.ordinality(of: .day, in: .year, for: date) ?? calendar.component(.day, from: date)) }
    static func formatRange(start: Int, end: Int) -> String { "\(formatMinute(start))–\(formatMinute(end))" }
    static func formatMinute(_ minute: Int) -> String {
        let value = normalizeMinute(minute), hour = value / 60, minutes = value % 60
        return String(unsafeUninitializedCapacity: 5) { bytes in
            bytes[0] = UInt8(48 + hour / 10); bytes[1] = UInt8(48 + hour % 10)
            bytes[2] = 58
            bytes[3] = UInt8(48 + minutes / 10); bytes[4] = UInt8(48 + minutes % 10)
            return 5
        }
    }
    private static func normalizeMinute(_ minute: Int) -> Int { let wrapped = minute % (24 * 60)
        return wrapped >= 0 ? wrapped : wrapped + 24 * 60 }
    private static func wrap(_ value: Double, by period: Double) -> Double { let result = value.truncatingRemainder(dividingBy: period)
        return result < 0 ? result + period : result }
}
private extension Double { var degreesToRadians: Double { self * .pi / 180 } }
private extension FloatingPoint { var radiansToDegrees: Self { self * 180 / .pi } }
private func sin(degrees: Double) -> Double { sin(degrees.degreesToRadians) }
private func cos(degrees: Double) -> Double { cos(degrees.degreesToRadians) }
private func tan(degrees: Double) -> Double { tan(degrees.degreesToRadians) }
struct TimeZoneEstimate {
    static func coordinate(timeZone: TimeZone = .current) -> (latitude: Double, longitude: Double) {
        cities[timeZone.identifier] ?? (35, Double(timeZone.secondsFromGMT()) / 240) }
    private static let cities: [String: (Double, Double)] = [
        "Asia/Shanghai": (31.23, 121.47), "Asia/Chongqing": (29.56, 106.55), "Asia/Harbin": (45.75, 126.65), "Asia/Urumqi": (43.83, 87.62),
        "Asia/Hong_Kong": (22.32, 114.17), "Asia/Taipei": (25.03, 121.57), "Asia/Tokyo": (35.68, 139.69), "Asia/Singapore": (1.35, 103.82),
        "Europe/London": (51.51, -0.13), "America/Los_Angeles": (34.05, -118.24), "America/New_York": (40.71, -74.01)]
}
