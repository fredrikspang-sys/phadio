import XCTest
@testable import BeatmatchEngine

final class WaveZoomTests: XCTestCase {
    func testFitShowsTheWholeSpanAndZoomKeepsTheCursorTime() {
        let fitted = WaveZoom.visibleSpan(content: 80, zoom: 1, minimumSpan: 2)
        XCTAssertEqual(fitted, 80, accuracy: 0.0001)
        let zoomed = WaveZoom.zoomAnchored(
            zoom: 1, origin: 0, contentStart: 0, contentEnd: 80,
            minimumSpan: 2, factor: 4, anchorFraction: 0.25
        )
        XCTAssertEqual(zoomed.zoom, 4, accuracy: 0.0001)
        let span = 80 / zoomed.zoom
        XCTAssertEqual(zoomed.origin + 0.25 * span, 20, accuracy: 0.0001)
        let back = WaveZoom.zoomAnchored(
            zoom: zoomed.zoom, origin: zoomed.origin, contentStart: 0, contentEnd: 80,
            minimumSpan: 2, factor: 0.01, anchorFraction: 0.25
        )
        XCTAssertEqual(back.zoom, 1, accuracy: 0.0001)
        XCTAssertEqual(back.origin, 0, accuracy: 0.0001)
    }

    func testZoomInAtTheRightEdgeKeepsTheEndUnderTheCursor() {
        let zoomed = WaveZoom.zoomAnchored(
            zoom: 1, origin: 0, contentStart: 0, contentEnd: 100,
            minimumSpan: 1, factor: 2, anchorFraction: 1
        )
        XCTAssertEqual(zoomed.zoom, 2, accuracy: 0.0001)
        XCTAssertEqual(zoomed.origin, 50, accuracy: 0.0001)
        XCTAssertEqual(zoomed.origin + 1 * (100 / zoomed.zoom), 100, accuracy: 0.0001)
    }

    func testZoomStopsAtOneBar() {
        let zoomed = WaveZoom.zoomAnchored(
            zoom: 1, origin: 0, contentStart: 0, contentEnd: 40,
            minimumSpan: 2, factor: 100, anchorFraction: 0
        )
        XCTAssertEqual(zoomed.zoom, 20, accuracy: 0.0001)
        XCTAssertEqual(zoomed.origin, 0, accuracy: 0.0001)
        XCTAssertEqual(WaveZoom.visibleSpan(content: 40, zoom: zoomed.zoom, minimumSpan: 2), 2, accuracy: 0.0001)
    }

    func testPanStaysInsideTheContent() {
        XCTAssertEqual(WaveZoom.pan(origin: 0, delta: -4, contentStart: 5, contentEnd: 25, span: 10), 5)
        XCTAssertEqual(WaveZoom.pan(origin: 8, delta: 20, contentStart: 5, contentEnd: 25, span: 10), 15)
        XCTAssertEqual(WaveZoom.pan(origin: 6, delta: 2, contentStart: 5, contentEnd: 25, span: 10), 8)
    }

    func testMinimumSpanFollowsTheBar() {
        XCTAssertEqual(WaveZoom.minimumSpan(content: 100, barSeconds: 2), 2)
        XCTAssertEqual(WaveZoom.minimumSpan(content: 100, barSeconds: 12), 4)
        XCTAssertEqual(WaveZoom.minimumSpan(content: 100, barSeconds: nil), 0.4)
        XCTAssertEqual(WaveZoom.minimumSpan(content: 0.2, barSeconds: 2), 0.2)
    }

    func testPlainSpecPlaysTheFileWithoutARender() {
        let plain = AuditionSpec(
            sampleRate: 48_000, start: 0, end: 10,
            loopStart: nil, loopLength: nil, bEntry: nil, bFileAtEntry: nil
        )
        XCTAssertTrue(plain.playsSourceDirectly)
        let looped = AuditionSpec(
            sampleRate: 48_000, start: 0, end: 10,
            loopStart: 1, loopLength: 2, bEntry: nil, bFileAtEntry: nil
        )
        XCTAssertFalse(looped.playsSourceDirectly)
        let handed = AuditionSpec(
            sampleRate: 48_000, start: 0, end: 10,
            loopStart: 1, loopLength: 2, bEntry: 4, bFileAtEntry: 8
        )
        XCTAssertFalse(handed.playsSourceDirectly)
    }

    func testPlainPlaybackKeepsEverySourceSample() {
        let samples: [Int16] = [1, 2, 3, 4, 5]
        let spec = AuditionSpec(
            sampleRate: 48_000, start: 0, end: 5 / 48_000,
            loopStart: nil, loopLength: nil, bEntry: nil, bFileAtEntry: nil
        )
        let out = AuditionBuilder.render(aLeft: samples, aRight: samples, bLeft: [], bRight: [], spec: spec)
        XCTAssertEqual(out.left, samples)
        XCTAssertEqual(out.right, samples)
        XCTAssertEqual(out.startSeconds, 0)
    }

    func testLoopTilesThenHandsOffToB() {
        let rate = 8.0
        let a = (0..<24).map { Int16($0) }
        let b = (0..<24).map { Int16(100 + $0) }
        let spec = AuditionSpec(
            sampleRate: rate, start: 0.5, end: 2,
            loopStart: 1, loopLength: 0.5, bEntry: 1.75, bFileAtEntry: 0.25
        )
        let out = AuditionBuilder.render(aLeft: a, aRight: a, bLeft: b, bRight: b, spec: spec)
        XCTAssertEqual(out.left.count, 12)
        XCTAssertEqual(out.startSeconds, 0.5)
        XCTAssertEqual(out.left[0], 4)
        XCTAssertEqual(out.left[4], 8)
        XCTAssertEqual(out.left[8], 8)
        XCTAssertEqual(out.left[10], 102)
        XCTAssertEqual(out.left[11], 103)
        XCTAssertEqual(out.right[10], 102)
    }

    func testLoopWrapFadesAndLeavesTheRestUntouched() {
        let rate = 1_000.0
        var a = [Int16](repeating: 0, count: 4_000)
        for index in 1_100..<1_300 { a[index] = 20_000 }
        a[0] = 16_000
        a[500] = 8_000
        let spec = AuditionSpec(
            sampleRate: rate, start: 0, end: 2.5,
            loopStart: 1, loopLength: 0.2, bEntry: nil, bFileAtEntry: nil
        )
        let out = AuditionBuilder.render(aLeft: a, aRight: a, bLeft: [], bRight: [], spec: spec)
        XCTAssertEqual(out.left[500], 8_000)
        XCTAssertLessThan(abs(Int(out.left[0])), 4_000)
        let seam = 1_200
        let half = 4
        XCTAssertEqual(out.left[seam - half - 1], 20_000)
        XCTAssertEqual(out.left[seam + half], 0)
        var previous = Int(out.left[seam - half])
        var largestStep = 0
        for index in (seam - half + 1)..<(seam + half) {
            largestStep = max(largestStep, abs(Int(out.left[index]) - previous))
            previous = Int(out.left[index])
        }
        XCTAssertLessThan(largestStep, 8_000)
        XCTAssertGreaterThan(Int(out.left[seam - half]), 15_000)
        XCTAssertLessThan(Int(out.left[seam + half - 1]), 5_000)
    }
}
