import Darwin
import Foundation
import IOKit.pwr_mgt
import Observation
enum KeepAwakeDuration: Equatable, Hashable, Sendable {
    case minutes(Int), indefinite
    static let presets: [Self] = [.minutes(30), .minutes(60), .minutes(120), .indefinite]
    var label: String { switch self {
        case .minutes(let value): value % 60 == 0 ? "\(value / 60) 小时" : "\(value) 分钟"
        case .indefinite: "一直保持" } }
    var seconds: TimeInterval? {
        if case let .minutes(value) = self { return TimeInterval(max(1, value) * 60) }; return nil }
}
struct KeepAwakeToken: Equatable, Hashable, Sendable { let rawValue: UInt32 }
enum KeepAwakeError: LocalizedError {
    case failed(kern_return_t)
    var errorDescription: String? { "无法开启防休眠，请稍后重试。" }
}
@MainActor protocol KeepAwakeBackend: AnyObject { func activate() throws -> KeepAwakeToken
    func deactivate(_ token: KeepAwakeToken)
}
@MainActor final class NativeKeepAwakeBackend: KeepAwakeBackend {
    func activate() throws -> KeepAwakeToken { var assertionID: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Hasp Keep Awake" as CFString, &assertionID)
        guard status == kIOReturnSuccess else { throw KeepAwakeError.failed(status) }
        return KeepAwakeToken(rawValue: assertionID) }
    func deactivate(_ token: KeepAwakeToken) { IOPMAssertionRelease(token.rawValue) }
}
@MainActor @Observable final class KeepAwakeState {
    var active = false; var duration: KeepAwakeDuration = .indefinite
    var endDate: Date? = nil; var remainingMinutes: Int? = nil
    var message: String? = nil; var summary: String {
        guard active else { return "" }
        guard let remainingMinutes else { return "防休眠中 · 手动关闭" }
        return remainingMinutes == 0 ? "防休眠中 · 不足 1 分钟" : "防休眠中 · 剩余 \(remainingMinutes) 分钟" }
}
@MainActor final class KeepAwakeController { private let backend: any KeepAwakeBackend; let state: KeepAwakeState
    private let now: () -> Date
    private var token: KeepAwakeToken?
    private var expiryTimer: Timer?
    init(backend: (any KeepAwakeBackend)? = nil, state: KeepAwakeState = KeepAwakeState(), now: @escaping () -> Date = { Date() }) {
        self.backend = backend ?? NativeKeepAwakeBackend(); self.state = state
        self.now = now }
    func start(duration: KeepAwakeDuration) { state.message = nil
        do { token = try token ?? backend.activate() }
        catch { (state.active, state.endDate, state.remainingMinutes) = (false, nil, nil)
            state.message = error.localizedDescription
            return }
        expiryTimer?.invalidate(); expiryTimer = nil
        (state.active, state.duration) = (true, duration)
        guard let seconds = duration.seconds else { (state.endDate, state.remainingMinutes) = (nil, nil)
            return }
        state.endDate = now().addingTimeInterval(seconds); refreshRemaining()
        expiryTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() } } }
    func stop() { expiryTimer?.invalidate(); expiryTimer = nil
        if let token { self.token = nil; backend.deactivate(token) }
        (state.active, state.endDate, state.remainingMinutes, state.message) = (false, nil, nil, nil) }
    func toggle(defaultDuration: KeepAwakeDuration = .indefinite) { if state.active { stop() } else { start(duration: defaultDuration) } }
    func refreshRemaining() {
        guard state.active, let endDate = state.endDate else { return }
        let remaining = endDate.timeIntervalSince(now()); guard remaining > 0 else { return stop() }
        let minutes = remaining < 60 ? 0 : Int(ceil(remaining / 60)); if state.remainingMinutes != minutes { state.remainingMinutes = minutes } }
    isolated deinit { expiryTimer?.invalidate(); if let token { backend.deactivate(token) } }
}
enum ScreenLockError: LocalizedError {
    case unavailable
    var errorDescription: String? { "当前系统的锁屏接口不可用，请使用 ⌃⌘Q 锁屏。" }
}
/// Resolve login.framework at runtime and invoke it only for an explicit lock action.
@MainActor final class NativeScreenLock { static let shared = NativeScreenLock()
    private let handle: UnsafeMutableRawPointer?
    private let function: (@convention(c) () -> Void)?
    init() { let library = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/A/login", RTLD_LAZY | RTLD_LOCAL); handle = library
        function = library.flatMap { dlsym($0, "SACLockScreenImmediate") }
            .map { unsafeBitCast($0, to: (@convention(c) () -> Void).self) } }
    isolated deinit { if let handle { dlclose(handle) } }
    var available: Bool { function != nil }
    func lock() throws {
        guard let function else { throw ScreenLockError.unavailable }
        function() }
}
@MainActor @Observable final class ScreenLockState { var pending = false; var message: String? }
