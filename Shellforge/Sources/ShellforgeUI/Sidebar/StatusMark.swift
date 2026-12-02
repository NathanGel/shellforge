// Ported from AiTerm (app/Sources/AiTerm/Views/StatusMark.swift), GPLv3, Laurens D'Hondt.
import SwiftUI
import ShellforgeDesign
import ShellforgeCore

struct StatusMark: View {
    let status: SessionState
    /// The mark's diameter in points: a row passes its trailing column's glyph,
    /// `scale(Size.trailingGlyph)` (which `Size.statusMark` aliases); the collapsed project header's
    /// count chips pass `scale(Size.statusMarkSmall)`. Every measurement below is a fraction of it,
    /// and at 10 they are the values this view was written with.
    let size: CGFloat
    /// The daemon is guessing the state from the terminal (`TaskStatus.isGuessed`): the tooltip says so.
    var guessed = false
    /// False for a mark that stands for a state rather than a task, such as a filter chip's: a
    /// working one is a still arc, as under Reduce Motion, so a legend never turns.
    var turns = true
    static let guessedHelp = "Status guessed from the terminal"
    /// The mark's tooltip: only a guessed state has one.
    static func help(guessed: Bool) -> String? { guessed ? guessedHelp : nil }
    /// Replaces the `onSelection: Bool` this view used to take: a selected row's surface is
    /// `.accent`, and `isOnAccent` is exactly the condition the mark used to be handed directly.
    @Environment(\.surface) private var surface
    /// The one continuous animation in the app, so the one that has to answer Reduce Motion. The
    /// design canvas has honoured it since the first artboard; the app never did.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// False while the mark is kept but not shown, such as on the Sessions panel behind another.
    @Environment(\.statusMarksTurn) private var marksTurn
    static let spinDuration = 1.1

    /// Derive rotation from a shared clock instead of view lifetime. A row can disappear when its
    /// project collapses, or briefly leave `.working` when an agent reports done before resuming.
    /// Returning at the clock's current phase keeps the arc continuous in both cases.
    static func spinnerRotation(at date: Date) -> Double {
        let elapsed = date.timeIntervalSinceReferenceDate
        return elapsed.truncatingRemainder(dividingBy: spinDuration) / spinDuration * 360
    }

    var body: some View {
        ZStack {
            switch status {
            case .idle: Circle().strokeBorder(Palette.idleRing, lineWidth: size * 0.15)
            case .working:
                Circle().trim(from: 0.15, to: 1).stroke(surface.isOnAccent ? Palette.spinnerTrackOnAccent : Palette.spinnerTrack, style: StrokeStyle(lineWidth: size * 0.15, lineCap: .round))
                // Reduce Motion keeps the shape and drops the rotation: a still three-quarter arc
                // still reads as "not idle, not waiting", which is the whole job of this mark.
                if reduceMotion || !turns || !marksTurn {
                    Circle().trim(from: 0, to: 0.5).stroke(surface.isOnAccent ? Palette.onAccent : Palette.spinner, style: StrokeStyle(lineWidth: size * 0.15, lineCap: .round))
                } else {
                    SpinnerArc(size: size, color: surface.isOnAccent ? Palette.onAccent : Palette.spinner)
                }
            case .needsInput:
                Circle().fill(Palette.amber)
            case .done:
                Circle().fill(Palette.done)
            }
        }.frame(width: size, height: size)
        .modifier(OptionalHelp(text: Self.help(guessed: guessed)))
    }
}

/// A tooltip only when there is something to say: an empty `.help` still registers one.
private struct StatusMarksTurnKey: EnvironmentKey { static let defaultValue = true }

extension EnvironmentValues {
    /// False where working marks are kept but cannot be seen: they draw a still arc, so nothing
    /// turns, and the window server has nothing to draw, behind a panel that hides them.
    var statusMarksTurn: Bool {
        get { self[StatusMarksTurnKey.self] }
        set { self[StatusMarksTurnKey.self] = newValue }
    }
}

private struct OptionalHelp: ViewModifier {
    let text: String?
    func body(content: Content) -> some View {
        if let text { content.help(text) } else { content }
    }
}

/// The turning arc of a working mark, turned by Core Animation rather than by SwiftUI.
///
/// A SwiftUI animation that repeats forever re-renders its hosting view and lays the window out on
/// every display frame, up to 120 times a second, for as long as any agent works; on a laptop that
/// was the sidebar's steady cost to the battery. Here the arc is a `CAShapeLayer` with one additive,
/// endlessly repeating rotation, which the render server interpolates on its own: the app does no
/// work per frame.
///
/// The render server still draws every frame while the arc turns, and keeps the display at its
/// full refresh rate, so the arc turns only while it can be seen: in a window that is on screen
/// and not covered, in no hidden view.
///
/// The turn is seeded from `StatusMark.spinnerRotation(at:)` and lasts one `spinDuration`, so it
/// stays in step with that clock: a row that comes back, or a second row that starts later, shows
/// the phase every other arc shows. The seed is taken when the arc goes on screen, not when SwiftUI
/// updates it (a hover or a selection does), so a surface change never moves it off the clock.
/// A list recycles a row's cell, taking the view out of its window and putting it back; it seeds
/// again on the way back, so a dropped animation never leaves a still arc.
private struct SpinnerArc: NSViewRepresentable {
    let size: CGFloat
    let color: Color

    func makeNSView(context: Context) -> StatusMarkSpinnerView {
        StatusMarkSpinnerView(size: size, color: NSColor(color))
    }

    func updateNSView(_ view: StatusMarkSpinnerView, context: Context) {
        #if DEBUG
        StatusMark.arcEvaluations += 1
        #endif
        view.update(size: size, color: NSColor(color))
    }
}

/// The arc's view: one shape layer, spun by one Core Animation animation while it is in a window.
final class StatusMarkSpinnerView: NSView {
    static let spinKey = "spin"
    private let arc = CAShapeLayer()
    private var size: CGFloat
    private var color: NSColor

    init(size: CGFloat, color: NSColor) {
        self.size = size
        self.color = color
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        arc.fillColor = nil
        arc.lineCap = .round
        layer?.addSublayer(arc)
        shapeArc()
    }

    /// Never decoded: SwiftUI makes it. A decoded one draws a still arc at the default size.
    required init?(coder: NSCoder) {
        size = 10
        color = .secondaryLabelColor
        super.init(coder: coder)
        wantsLayer = true
        arc.fillColor = nil
        arc.lineCap = .round
        layer?.addSublayer(arc)
        shapeArc()
    }

    override var intrinsicContentSize: NSSize { NSSize(width: size, height: size) }

    func update(size: CGFloat, color: NSColor) {
        guard size != self.size || color != self.color else { return }
        self.size = size
        self.color = color
        invalidateIntrinsicContentSize()
        shapeArc()
    }

    override func layout() {
        super.layout()
        shapeArc()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        shapeArc()
    }

    /// The window whose occlusion this view follows.
    private weak var watched: NSWindow?

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if let watched { NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: watched) }
        watched = newWindow
        if let newWindow {
            NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged),
                                                   name: NSWindow.didChangeOcclusionStateNotification, object: newWindow)
        }
    }

    /// Seeds again on the way back into a window: a recycled cell's view keeps no animation.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if isSeen { spin() } else { stop() }
    }

    override func viewDidHide() {
        super.viewDidHide()
        stop()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        resume()
    }

    @objc private func occlusionChanged() {
        resume()
    }

    /// In a window that is on screen and not covered, and in no hidden view.
    var isSeen: Bool {
        guard let window, !isHiddenOrHasHiddenAncestor else { return false }
        return Self.windowIsSeen(window)
    }

    /// Whether any of `window` can be seen. A hidden app's and a minimised window's cannot.
    static var windowIsSeen: (NSWindow) -> Bool = { $0.occlusionState.contains(.visible) }

    /// Turns from the clock's phase when it can be seen and is not turning; stops when it cannot.
    private func resume() {
        if !isSeen { stop() } else if turn == nil { spin() }
    }

    private func stop() {
        arc.removeAnimation(forKey: Self.spinKey)
    }

    /// The arc as SwiftUI drew it: 15 % of a circle as wide as the mark, from three o'clock
    /// clockwise, its stroke 15 % of the mark, centred on the circle.
    private func shapeArc() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Bounds and position, not frame: the layer is rotated, and a rotated layer's frame is
        // not where it is drawn.
        arc.bounds = CGRect(origin: .zero, size: bounds.size)
        arc.position = CGPoint(x: bounds.midX, y: bounds.midY)
        let path = CGMutablePath()
        path.addArc(center: CGPoint(x: bounds.width / 2, y: bounds.height / 2), radius: size / 2,
                    startAngle: 0, endAngle: -0.15 * 2 * .pi, clockwise: true)
        arc.path = path
        arc.lineWidth = size * 0.15
        effectiveAppearance.performAsCurrentDrawingAppearance { arc.strokeColor = color.cgColor }
        CATransaction.commit()
    }

    /// Puts the arc at the clock's phase now, and starts it turning clockwise from there, once
    /// every `spinDuration`. Negative angles turn clockwise: the layer's y axis points up.
    func spin(mediaTime: CFTimeInterval = CACurrentMediaTime()) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        arc.removeAnimation(forKey: Self.spinKey)
        arc.setValue(-StatusMark.spinnerRotation(at: StatusMark.now()) * .pi / 180, forKeyPath: "transform.rotation.z")
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.byValue = -2 * Double.pi
        turn.isAdditive = true
        turn.duration = StatusMark.spinDuration
        turn.repeatCount = .infinity
        turn.beginTime = arc.convertTime(mediaTime, from: nil)
        turn.isRemovedOnCompletion = false
        arc.add(turn, forKey: Self.spinKey)
        CATransaction.commit()
    }

    /// Where the arc is shown at `mediaTime`, in degrees clockwise from where it was drawn: its
    /// seed plus the turn's progress. For tests, which cannot read the render server's frames.
    func shownRotation(atMediaTime mediaTime: CFTimeInterval) -> Double? {
        guard let turn = arc.animation(forKey: Self.spinKey) as? CABasicAnimation else { return nil }
        let seed = -((arc.value(forKeyPath: "transform.rotation.z") as? Double) ?? 0) * 180 / .pi
        let elapsed = arc.convertTime(mediaTime, from: nil) - turn.beginTime
        let progress = (elapsed / turn.duration).truncatingRemainder(dividingBy: 1)
        return (seed + progress * 360).truncatingRemainder(dividingBy: 360)
    }

    /// The running turn, for tests.
    var turn: CABasicAnimation? { arc.animation(forKey: Self.spinKey) as? CABasicAnimation }
}

#if DEBUG
extension StatusMark {
    /// How many times SwiftUI has updated a spinning arc's view, which a test reads to show that the
    /// turn is Core Animation's, not an update per frame. Debug builds only.
    @MainActor static var arcEvaluations = 0

    /// The time an arc seeds its phase from, when a test drives the host's animation clock by hand
    /// rather than with real frames: it sets this to the same time, so the arc's phase can be read
    /// against it. Nil is the wall clock. Debug builds only.
    nonisolated static let testClock = Locked<(@Sendable () -> Date)?>(nil)
}
#endif

extension StatusMark {
    /// What an arc's turn starts from: the wall clock, or in a debug build a test's own.
    nonisolated static func now() -> Date {
        #if DEBUG
        if let clock = testClock.withLock({ $0 }) { return clock() }
        #endif
        return Date()
    }
}
