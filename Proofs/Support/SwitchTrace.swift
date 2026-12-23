// AppearanceService shares a file with Solar. Its app-only tracing dependency
// is unreachable from the minute-window functions under verification.
enum SwitchTrace {
    static func duration(_ operation: String, since start: UInt64) {
        fatalError("Appearance switching is outside the HaspSolar verification target")
    }
}
