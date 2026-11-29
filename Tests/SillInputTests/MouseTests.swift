import AppKit
import SillInput
import Testing

@Suite("mouse")
struct MouseTests {
    @Test("modifiers in nvim's order")
    func modifiers() {
        #expect(Mouse.modifiers([]) == "")
        #expect(Mouse.modifiers([.command, .shift, .control]) == "CSD")
        #expect(Mouse.modifiers(.option) == "A")
    }

    @Test("a mouse wheel scrolls a line per notch")
    func wheel() {
        var scroll = ScrollAccumulator(lineHeight: 20, columnWidth: 9)
        #expect(scroll.steps(deltaX: 0, deltaY: 3, precise: false) == ["up", "up", "up"])
        #expect(scroll.steps(deltaX: 0, deltaY: -1, precise: false) == ["down"])
    }

    @Test("trackpad pixels add up into lines, the rest carried over")
    func trackpad() {
        var scroll = ScrollAccumulator(lineHeight: 20, columnWidth: 9)
        #expect(scroll.steps(deltaX: 0, deltaY: 12, precise: true).isEmpty)
        #expect(scroll.steps(deltaX: 0, deltaY: 12, precise: true) == ["up"])
        #expect(scroll.steps(deltaX: 0, deltaY: 36, precise: true) == ["up", "up"])
        #expect(scroll.steps(deltaX: 0, deltaY: -20, precise: true) == ["down"])
        #expect(scroll.steps(deltaX: -19, deltaY: 0, precise: true) == ["right", "right"])
    }

    @Test("reset forgets a partial line")
    func reset() {
        var scroll = ScrollAccumulator(lineHeight: 20, columnWidth: 9)
        _ = scroll.steps(deltaX: 0, deltaY: 15, precise: true)
        scroll.reset()
        #expect(scroll.steps(deltaX: 0, deltaY: 10, precise: true).isEmpty)
    }

    @Test("a swipe up and down does not scroll sideways with the drift of the finger")
    func verticalSwipeIgnoresDrift() {
        var scroll = ScrollAccumulator(lineHeight: 20, columnWidth: 9)
        var steps: [String] = []
        // 40 events, each 6 points down and 3 across (a long way sideways in all: 120 points, 13 columns).
        for _ in 0 ..< 40 {
            let (dx, dy) = scroll.locked(deltaX: 3, deltaY: 6)
            steps += scroll.steps(deltaX: dx, deltaY: dy, precise: true)
        }
        #expect(scroll.axis == .vertical)
        #expect(
            !steps.contains("left") && !steps.contains("right"),
            "sideways: \(steps.filter { $0 == "left" || $0 == "right" })"
        )
        #expect(steps.count(where: { $0 == "up" }) == 12, "240 points is 12 lines")
    }

    @Test("a swipe sideways scrolls sideways and ignores the drift up and down")
    func horizontalSwipe() {
        var scroll = ScrollAccumulator(lineHeight: 20, columnWidth: 9)
        var steps: [String] = []
        for _ in 0 ..< 20 {
            let (dx, dy) = scroll.locked(deltaX: -9, deltaY: 2)
            steps += scroll.steps(deltaX: dx, deltaY: dy, precise: true)
        }
        #expect(scroll.axis == .horizontal)
        #expect(!steps.contains("up") && !steps.contains("down"))
        #expect(
            steps.count(where: { $0 == "right" }) >= 17,
            "the part before the axis was decided is lost: \(steps.count)"
        )
    }

    @Test("the axis is decided by the first points, held to the end of the gesture, and forgotten after it")
    func axisLifetime() {
        var scroll = ScrollAccumulator(lineHeight: 20, columnWidth: 9)
        #expect(scroll.axis == nil)
        _ = scroll.locked(deltaX: 1, deltaY: 2)
        #expect(scroll.axis == nil, "too little to tell")
        _ = scroll.locked(deltaX: 0, deltaY: 10)
        #expect(scroll.axis == .vertical)
        let late = scroll.locked(deltaX: 500, deltaY: 0)
        #expect(late.deltaX == 0, "a later sideways move is the drift of a vertical gesture")
        scroll.reset()
        #expect(scroll.axis == nil)
        _ = scroll.locked(deltaX: 12, deltaY: 1)
        #expect(scroll.axis == .horizontal)
    }
}
