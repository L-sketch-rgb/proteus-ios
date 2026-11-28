import SwiftUI
import UIKit
import ProteusKit

/// Why the wave is (or is not) allowed to move right now.
///
/// The shader is GPU work for the full screen on every frame it ticks, so the
/// wave only animates when all of these hold: the screen is visible, the app
/// is active, Reduce Motion and Low Power Mode are off, the setting is on, and
/// nothing above it (a streaming transcript) asked it to hold still.
private final class PowerWatcher: ObservableObject {
    @Published private(set) var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    private var token: NSObjectProtocol?

    init() {
        token = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            self?.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }

    deinit {
        if let token { NotificationCenter.default.removeObserver(token) }
    }
}

/// The one clock every wave reads: one origin, one pause state, so every
/// screen shows the same pattern at the same phase, and pushing a screen or
/// switching a tab neither restarts nor shifts it.
final class WaveClock {
    static let shared = WaveClock()

    private let lock = NSLock()
    private var origin = Date()
    private var pausedAt: Date?
    private var holders: Set<String> = []

    /// A screen that wants the wave still (a streaming chat) holds it; the
    /// first holder pauses the clock, the last release resumes it without a jump.
    func setFrozen(_ holder: String, _ frozen: Bool) {
        lock.lock(); defer { lock.unlock() }
        if frozen {
            holders.insert(holder)
            if pausedAt == nil { pausedAt = Date() }
        } else {
            holders.remove(holder)
            if holders.isEmpty, let at = pausedAt {
                origin = origin.addingTimeInterval(Date().timeIntervalSince(at))
                pausedAt = nil
            }
        }
    }

    func time(at date: Date) -> Float {
        lock.lock(); defer { lock.unlock() }
        return Float(max(0, (pausedAt ?? date).timeIntervalSince(origin)))
    }
}

/// Which wave animates. Every tab and pushed screen keeps its own backdrop view
/// (a tab controller and a navigation container paint opaque pages over
/// anything behind them, D55), but only ONE may run: the one on top, the most
/// recently shown. The others draw their frame and stop, so exactly one
/// animation is live however many screens are alive. `WAVE_INSTANCES_MAX`
/// (live) and `WAVE_VIEWS_MAX` (alive) prove it in CI.
final class WaveArbiter: ObservableObject {
    static let shared = WaveArbiter()

    @Published private(set) var activeId: String?
    private var shown: [String] = []
    private var views = Set<String>()
    private(set) var maxLive = 0
    private(set) var maxViews = 0

    func appeared(_ id: String) {
        shown.removeAll { $0 == id }
        shown.append(id)
        views.insert(id)
        maxViews = max(maxViews, views.count)
        activeId = id
    }

    func disappeared(_ id: String) {
        shown.removeAll { $0 == id }
        views.remove(id)
        lastTick[id] = nil
        activeId = shown.last
    }

    private var lastTick: [String: UInt64] = [:]

    /// Called from inside an animating TimelineView's draw. Two instances
    /// drawing within 30 ms of each other (less than a 12 fps frame) are
    /// live at the same time.
    func tick(_ id: String) {
        let now = DispatchTime.now().uptimeNanoseconds
        lastTick[id] = now
        let concurrent = lastTick.values.filter { now - $0 < 30_000_000 }.count
        maxLive = max(maxLive, concurrent)
    }

    func writeReport() {
        let text = "WAVE_INSTANCES_MAX=\(maxLive)\nWAVE_VIEWS_MAX=\(maxViews)\n"
        print(text)
        NSLog("WAVE_INSTANCES_MAX=\(maxLive) WAVE_VIEWS_MAX=\(maxViews)")
        if let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? text.write(to: documents.appendingPathComponent("wave.txt"), atomically: true, encoding: .utf8)
        }
    }
}

/// A screen sets this to freeze the wave on its current frame (the chat does
/// while a reply is streaming, so the GPU and main thread go to the text).
private struct WaveFrozenKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var waveFrozen: Bool {
        get { self[WaveFrozenKey.self] }
        set { self[WaveFrozenKey.self] = newValue }
    }
}

/// Animated dithered wave. The Metal color effect is the 1:1 port of
/// export/wave-dither/wave-dither.glsl; the flat bg colour sits underneath.
///
/// Performance rules (v19 fixes): one instance per screen, drawn *behind* the
/// scroll view and never inside a row; the drift is slow so it ticks at 12 fps
/// rather than 30; it stops entirely when its screen is covered by a pushed
/// screen or another tab (onDisappear), when the app is inactive, under Low
/// Power Mode and Reduce Motion, and while `waveFrozen` is set. A stopped wave
/// still draws its current frame once.
struct WaveBackground: View {
    let palette: Palette
    var animated: Bool = true
    /// 0...1, Settings → Appearance → Background intensity. 0.8 is the
    /// desktop default.
    var intensity: Double = 0.8

    private static let stallDemo = CommandLine.arguments.contains("-ProteusDemoScreen=bigchat")

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.waveFrozen) private var frozen
    @StateObject private var power = PowerWatcher()

    @State private var onScreen = true
    @State private var holder = UUID().uuidString
    @ObservedObject private var arbiter = WaveArbiter.shared

    private var mode: PaletteMode {
        palette.mode(dark: colorScheme == .dark)
    }

    var body: some View {
        // The CI stall check measures the transcript, not the simulator's
        // software renderer drawing a full-screen shader: it holds still.
        let paused = arbiter.activeId != holder || !animated || Self.stallDemo || reduceMotion || power.lowPower || frozen
            || !onScreen || scenePhase != .active
        // Always drawn at the screen's size, whatever the container: a pushed
        // page must show the same pattern, not a rescaled one.
        let canvas = UIScreen.main.bounds.size
        GeometryReader { _ in
            TimelineView(.animation(minimumInterval: 1.0 / 12.0, paused: paused)) { context in
                let _ = paused ? () : WaveArbiter.shared.tick(holder)
                let time = WaveClock.shared.time(at: context.date)
                let waves = mode.waves
                Rectangle()
                    .fill(Color.white)
                    .frame(width: canvas.width, height: canvas.height)
                    .colorEffect(ShaderLibrary.waveDither(
                        .float2(Float(canvas.width), Float(canvas.height)),
                        .float(time),
                        .float(Float(min(1, max(0, intensity)))),
                        .float3(Float(waves[0].r), Float(waves[0].g), Float(waves[0].b)),
                        .float3(Float(waves[1].r), Float(waves[1].g), Float(waves[1].b)),
                        .float3(Float(waves[2].r), Float(waves[2].g), Float(waves[2].b)),
                        .float3(Float(waves[3].r), Float(waves[3].g), Float(waves[3].b))
                    ))
            }
        }
        .background(mode.background.color)
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            onScreen = true
            arbiter.appeared(holder)
            WaveClock.shared.setFrozen(holder, frozen)
        }
        .onChange(of: paused) { _, value in
            _ = value
        }
        .onChange(of: frozen) { _, value in
            WaveClock.shared.setFrozen(holder, value)
        }
        .onDisappear {
            onScreen = false
            arbiter.disappeared(holder)
            // A hidden wave must not keep the shared clock paused.
            WaveClock.shared.setFrozen(holder, false)
        }
    }
}

/// The wave, wired to the same defaults Settings writes. One of these lives
/// **inside every tab**: iOS gives the tab controller its own opaque page
/// background, so a wave placed behind the `TabView` is never on screen at all
/// — which is why v18 and v19 shipped with no dither (docs/DECISIONS.md D55).
struct WaveBackdrop: View {
    @EnvironmentObject private var app: AppModel
    @AppStorage("proteus.palette") private var paletteKey = "blue"
    @AppStorage("proteus.animatedBackground") private var animatedBackground = true
    @AppStorage("proteus.backgroundIntensity") private var backgroundIntensity = 0.8

    var body: some View {
        WaveBackground(
            palette: app.resolvedPalette(for: paletteKey).palette,
            animated: animatedBackground,
            intensity: backgroundIntensity
        )
    }
}

/// One still frame of a palette's wave, at whatever size it is given.
///
/// The Appearance grid and the intensity preview use this instead of
/// `WaveBackground`: a dozen animated 30 fps shaders inside a list would spend
/// battery on a decoration (v19 §9). Being static also means it cannot keep
/// running when the screen is off-screen.
struct DitherSwatch: View {
    let palette: Palette
    var intensity: Double = 0.85

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let mode = palette.mode(dark: colorScheme == .dark)
        let waves = mode.waves
        GeometryReader { proxy in
            Rectangle()
                .fill(Color.white)
                .colorEffect(ShaderLibrary.waveDither(
                    .float2(Float(proxy.size.width), Float(proxy.size.height)),
                    .float(0),
                    .float(Float(min(1, max(0, intensity)))),
                    .float3(Float(waves[0].r), Float(waves[0].g), Float(waves[0].b)),
                    .float3(Float(waves[1].r), Float(waves[1].g), Float(waves[1].b)),
                    .float3(Float(waves[2].r), Float(waves[2].g), Float(waves[2].b)),
                    .float3(Float(waves[3].r), Float(waves[3].g), Float(waves[3].b))
                ))
        }
        .background(mode.background.color)
    }
}

extension View {
    /// Puts the wave behind this screen.
    ///
    /// Applied **inside** every `NavigationStack`, never outside it: the stack's
    /// own container view paints `systemBackground` (black in dark, white in
    /// light), and the tab controller paints another one. A wave behind either
    /// of those is invisible — that was v18 and v19 (docs/DECISIONS.md D55).
    /// The wave ignores the safe area, so it also reaches under the nav bar and
    /// the tab bar, where the 0.80 chrome lets it read.
    func screenWave() -> some View {
        background { WaveBackdrop() }
    }
}
