import Swim
import Testing
@testable import HaspSolar

@Suite
struct SolarLaws {
    @Law
    func endExcluded(_ start: Int, _ end: Int) -> Bool {
        !Solar.isDark(minute: end, start: start, end: end)
    }

    @Law
    func emptyWindow(_ minute: Int, _ endpoint: Int) -> Bool {
        !Solar.isDark(minute: minute, start: endpoint, end: endpoint)
    }

    @Law
    func startIncludedWhenDistinct(_ start: Int, _ end: Int) -> Bool {
        let s = (start % 1440 + 1440) % 1440
        let e = (end % 1440 + 1440) % 1440
        return s == e || Solar.isDark(minute: start, start: start, end: end)
    }

    @Law
    func clockwise(_ minute: Int, _ start: Int, _ end: Int) -> Bool {
        // Measure distances from the start independently of Solar's range checks.
        let m = (minute % 1440 + 1440) % 1440
        let s = (start % 1440 + 1440) % 1440
        let e = (end % 1440 + 1440) % 1440
        let elapsed = m < s ? m + 1440 - s : m - s
        let duration = e < s ? e + 1440 - s : e - s
        return Solar.isDark(minute: minute, start: start, end: end) == (elapsed < duration)
    }

    @Law
    func rotation(_ minute: Int, _ start: Int, _ end: Int, _ offset: Int) -> Bool {
        // Reduce before adding so even an extreme offset cannot overflow.
        let shift = (offset % 1440 + 1440) % 1440
        let m = (minute % 1440 + 1440) % 1440 + shift
        let s = (start % 1440 + 1440) % 1440 + shift
        let e = (end % 1440 + 1440) % 1440 + shift
        let original = Solar.isDark(minute: minute, start: start, end: end)
        let shifted = Solar.isDark(
            minute: m >= 1440 ? m - 1440 : m,
            start: s >= 1440 ? s - 1440 : s,
            end: e >= 1440 ? e - 1440 : e
        )
        return original == shifted
    }
}

@Test
func minuteBoundaries() {
    #expect(Solar.isDark(minute: Int.min, start: Int.min, end: Int.min + 1))
    #expect(!Solar.isDark(minute: Int.max, start: Int.max - 1, end: Int.max))
    #expect(Solar.isDark(minute: -1, start: 1439, end: 1))
    #expect(Solar.isDark(minute: 0, start: 1439, end: 1))
    #expect(!Solar.isDark(minute: 1, start: 1439, end: 1))
    #expect(!Solar.isDark(minute: 0, start: 0, end: 1440))
}
