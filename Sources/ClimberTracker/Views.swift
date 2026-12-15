import AVFoundation
import ClimberCore
import SwiftUI

// MARK: - App

@main
struct ClimberTrackerApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("Climber Tracker") {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.queue)
                .onAppear {
                    delegate.model = model
                    #if DEBUG
                    SelfTest.runIfAsked(model)
                    #endif
                }
                .frame(minWidth: 1000, minHeight: 640)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Video…") { model.showOpenPanel() }
                    .keyboardShortcut("o")
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            model?.saveNow()
            Project.flush()
            guard model?.queue.isRunning == true else { return .terminateNow }
            let alert = NSAlert()
            alert.messageText = "An export is still running"
            alert.informativeText = "Quitting now stops it, and the unfinished file is lost."
            alert.addButton(withTitle: "Keep Exporting")
            alert.addButton(withTitle: "Quit")
            return alert.runModal() == .alertFirstButtonReturn ? .terminateCancel : .terminateNow
        }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

// MARK: - Main window

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ZStack {
                    Color.black
                    if model.info != nil {
                        PlayerLayerView(player: model.player)
                        if model.viewMode == .source {
                            OverlayView()
                        } else if model.showGrid {
                            GridView()
                        }
                    } else {
                        VStack(spacing: 12) {
                            Image(systemName: "figure.climbing").font(.system(size: 56))
                            Text("Drop a video here, or press ⌘O").font(.title3)
                        }
                        .foregroundStyle(.secondary)
                    }
                }
                .dropDestination(for: URL.self) { urls, _ in
                    guard let url = urls.first else { return false }
                    Task { await model.open(url) }
                    return true
                }
                TransportBar()
            }
            Divider()
            Sidebar().frame(width: 300)
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button { model.showOpenPanel() } label: { Label("Open", systemImage: "folder") }
            }
            ToolbarItem(placement: .principal) {
                Picker("View", selection: $model.viewMode) {
                    ForEach(ViewMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 200)
                .disabled(model.info == nil)
            }
        }
        .navigationTitle(model.url?.lastPathComponent ?? "Climber Tracker")
    }
}

// MARK: - Player

struct PlayerLayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        view.layer = layer
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Straight reference lines over the cropped preview.
struct GridView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Canvas { ctx, size in
            let video = AVMakeRect(aspectRatio: CGSize(width: model.framing.aspect.ratio, height: 1), insideRect: CGRect(origin: .zero, size: size))
            let lines = Path { p in
                for i in 1..<12 {
                    let x = video.minX + video.width * CGFloat(i) / 12, y = video.minY + video.height * CGFloat(i) / 12
                    p.move(to: CGPoint(x: x, y: video.minY)); p.addLine(to: CGPoint(x: x, y: video.maxY))
                    p.move(to: CGPoint(x: video.minX, y: y)); p.addLine(to: CGPoint(x: video.maxX, y: y))
                }
            }
            ctx.stroke(lines, with: .color(.black.opacity(0.4)), lineWidth: 2)
            ctx.stroke(lines, with: .color(.white.opacity(0.7)), lineWidth: 0.75)
        }
        .allowsHitTesting(false)
    }
}

/// Drawn over the source video: the crop window, the tracked box, and the selection.
struct OverlayView: View {
    @EnvironmentObject var model: AppModel
    @State private var dragRect: CGRect?

    var body: some View {
        GeometryReader { geo in
            let video = AVMakeRect(aspectRatio: model.info?.displaySize ?? geo.size,
                                   insideRect: CGRect(origin: .zero, size: geo.size))
            Canvas { ctx, size in
                guard let info = model.info else { return }
                // Crop window: dim everything outside it.
                if let crop = model.path?.crop(at: model.currentTime) {
                    // With lens correction the straight crop is a curved area of the picture as filmed.
                    let corners = [CGPoint(x: crop.minX, y: crop.minY), CGPoint(x: crop.maxX, y: crop.minY),
                                   CGPoint(x: crop.maxX, y: crop.maxY), CGPoint(x: crop.minX, y: crop.maxY)]
                    let r = Path { p in
                        p.addLines((model.path?.lens?.filmedOutline(crop) ?? corners).map {
                            CGPoint(x: video.minX + $0.x / info.displaySize.width * video.width,
                                    y: video.minY + (1 - $0.y / info.displaySize.height) * video.height)
                        })
                        p.closeSubpath()
                    }
                    var outside = Path(video)
                    outside.addPath(r)
                    ctx.fill(outside, with: .color(.black.opacity(0.55)), style: FillStyle(eoFill: true))
                    ctx.stroke(r, with: .color(.white.opacity(0.9)), lineWidth: 1.5)
                }
                if let box = model.currentBox {
                    ctx.stroke(Path(roundedRect: toView(box, video), cornerRadius: 3), with: .color(.green), lineWidth: 2)
                }
                if let sel = model.selection {
                    ctx.stroke(Path(roundedRect: toView(sel, video), cornerRadius: 3), with: .color(.yellow),
                               style: StrokeStyle(lineWidth: 2.5, dash: [8, 4]))
                }
                if let d = dragRect {
                    ctx.stroke(Path(d), with: .color(.yellow), style: StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        guard !model.isBusy else { return }
                        if hypot(g.translation.width, g.translation.height) > 4 {
                            dragRect = CGRect(x: min(g.startLocation.x, g.location.x), y: min(g.startLocation.y, g.location.y),
                                              width: abs(g.translation.width), height: abs(g.translation.height))
                                .intersection(video)
                        }
                    }
                    .onEnded { g in
                        guard !model.isBusy else { return }
                        if let d = dragRect, d.width > 8, d.height > 8 {
                            model.player.pause()
                            model.selection = toNormalized(d, video)
                        } else if video.contains(g.location) {
                            let p = toNormalized(CGRect(origin: g.location, size: .zero), video).origin
                            model.pickPerson(at: p)
                        }
                        dragRect = nil
                    }
            )
        }
    }

    /// Normalized bottom-left rect → view rect (top-left origin).
    private func toView(_ n: CGRect, _ video: CGRect) -> CGRect {
        CGRect(x: video.minX + n.minX * video.width,
               y: video.minY + (1 - n.maxY) * video.height,
               width: n.width * video.width,
               height: n.height * video.height)
    }

    private func toNormalized(_ r: CGRect, _ video: CGRect) -> CGRect {
        CGRect(x: (r.minX - video.minX) / video.width,
               y: 1 - (r.maxY - video.minY) / video.height,
               width: r.width / video.width,
               height: r.height / video.height)
    }
}

/// Under the scrubber: the trimmed range, where the climber was seen, guessed or lost, corrections and slow parts.
/// Click it to go there.
struct TrackStrip: View {
    @EnvironmentObject var model: AppModel

    static func colour(_ k: AppModel.Coverage.Kind) -> Color {
        switch k {
        case .seen: return .green
        case .guessed: return .yellow
        case .lost: return .red
        case .absent: return .gray.opacity(0.5)
        }
    }

    var body: some View {
        GeometryReader { geo in
            let inset: CGFloat = 10 // roughly the slider's thumb radius
            let w = max(geo.size.width - 2 * inset, 1), d = max(model.duration, 0.01)
            Canvas { ctx, size in
                func x(_ t: Double) -> CGFloat { inset + w * t / d }
                func bar(_ a: Double, _ b: Double, _ y: CGFloat, _ h: CGFloat) -> Path {
                    Path(CGRect(x: x(a), y: y, width: max(x(b) - x(a), 1), height: h))
                }
                ctx.fill(bar(0, d, 0, 3), with: .color(.gray.opacity(0.25)))
                let trimmed = model.inPoint != nil || model.outPoint != nil
                ctx.fill(bar(model.rangeStart, model.rangeEnd, 0, 3), with: .color(.accentColor.opacity(trimmed ? 1 : 0.35)))
                ctx.fill(bar(0, d, 5, 8), with: .color(.gray.opacity(0.15)))
                for c in model.coverage where c.kind == .seen || c.kind == .absent { ctx.fill(bar(c.start, c.end, 5, 8), with: .color(Self.colour(c.kind))) }
                // Short gaps last, so they stay visible on a long clip.
                for c in model.coverage where c.kind == .guessed || c.kind == .lost { ctx.fill(bar(c.start, c.end, 5, 8), with: .color(Self.colour(c.kind))) }
                for s in model.slow { ctx.fill(bar(s.start, s.end, 14, 3), with: .color(.purple)) }
                for p in model.pins {
                    let r = CGRect(x: x(p.time) - 3, y: 6, width: 6, height: 6)
                    ctx.fill(Path(ellipseIn: r), with: .color(.white))
                    ctx.stroke(Path(ellipseIn: r), with: .color(.black), lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { p in model.seek(to: min(max((p.x - inset) / w, 0), 1) * d) }
        }
        .frame(height: 18)
        .help("Green: climber seen. Yellow: short gap, bridged. Red: lost. Grey: not in the picture. Dots: your selections. Purple: slow motion.")
        .accessibilityLabel("Track timeline")
    }
}

struct TransportBar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            Button { model.step(-1) } label: { Image(systemName: "backward.frame.fill") }
                .keyboardShortcut(.leftArrow, modifiers: [])
            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").frame(width: 16)
            }
            .keyboardShortcut(.space, modifiers: [])
            Button { model.step(1) } label: { Image(systemName: "forward.frame.fill") }
                .keyboardShortcut(.rightArrow, modifiers: [])

            VStack(spacing: 2) {
                Slider(value: Binding(get: { model.currentTime }, set: { model.seek(to: $0) }),
                       in: 0...max(model.duration, 0.01)) { editing in
                    model.isScrubbing = editing
                    if editing { model.player.pause() }
                }
                TrackStrip()
            }
            Button { model.nextProblem() } label: { Image(systemName: "exclamationmark.triangle") }
                .keyboardShortcut("n", modifiers: [])
                .help("Go to the next place where the climber was lost (N)")
                .accessibilityLabel("Next lost place")
                .disabled(!model.hasProblems)
            Button("In") { model.setIn() }
                .keyboardShortcut("i", modifiers: [])
                .help("Set the in point at the playhead (I)")
            Button("Out") { model.setOut() }
                .keyboardShortcut("o", modifiers: [])
                .help("Set the out point at the playhead (O)")
            Text(timeString(model.currentTime) + " / " + timeString(model.duration))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .padding(10)
        .disabled(model.info == nil || model.isBusy)
    }
}

// MARK: - Sidebar

struct Sidebar: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var queue: ExportQueue

    var body: some View {
        Form {
            Section("1 · Range") {
                HStack {
                    Text("In").foregroundStyle(.secondary)
                    Text(timeString(model.rangeStart)).monospacedDigit()
                    Spacer()
                    Text("Out").foregroundStyle(.secondary)
                    Text(timeString(model.rangeEnd)).monospacedDigit()
                }
                Text(model.inPoint == nil && model.outPoint == nil
                     ? "Whole clip. Press I and O under the video to set in and out points."
                     : "Tracking stops at the out point. Export covers only this range (\(timeString(model.rangeEnd - model.rangeStart))).")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Go to In") { model.seek(to: model.rangeStart) }
                    Button("Clear range") { model.clearRange() }
                        .disabled(model.inPoint == nil && model.outPoint == nil)
                }
            }
            .disabled(model.info == nil || model.isBusy)

            Section("2 · Select the climber") {
                Text("Pause on a frame, then click the climber. If they aren't picked up, drag a box around them.")
                    .font(.callout).foregroundStyle(.secondary)
                Picker("Analysis", selection: $model.speed) {
                    ForEach(ClimberTracker.Speed.allCases) { Text($0.rawValue).tag($0) }
                }
                .disabled(model.isBusy)
                Picker("Follow", selection: $model.followNextClimber) {
                    Text("Only this person").tag(false)
                    Text("Then the next climber").tag(true)
                }
                .disabled(model.isBusy)
                if let p = model.trackingProgress {
                    ProgressView(value: p) { Text("Tracking \(Int(p * 100))%") }
                    Button("Stop", role: .cancel) { model.stopTracking() }
                } else {
                    if model.working {
                        ProgressView().controlSize(.small)
                    } else if model.canCorrect {
                        Button("Follow this person from here") { model.correctHere() }
                            .keyboardShortcut("t")
                            .buttonStyle(.borderedProminent)
                            .disabled(model.selection == nil)
                        Text("Corrects the track without analysing the video again.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    HStack {
                        if model.canCorrect {
                            Button("Analyse again from here") { model.startTracking() }
                                .disabled(model.selection == nil || model.isBusy)
                        } else {
                            Button("Track from here") { model.startTracking() }
                                .keyboardShortcut("t")
                                .buttonStyle(.borderedProminent)
                                .disabled(model.selection == nil || model.isBusy)
                        }
                        Button("Clear") { model.clearTrack() }
                            .disabled(model.samples.isEmpty || model.isBusy)
                    }
                    if model.pins.count > 1 {
                        ForEach(model.pins, id: \.time) { pin in
                            HStack {
                                Button(timeString(pin.time)) { model.viewMode = .source; model.seek(to: pin.time) }
                                    .buttonStyle(.link).monospacedDigit()
                                Spacer()
                                Button { model.removePin(pin) } label: { Image(systemName: "xmark.circle") }
                                    .buttonStyle(.borderless)
                                    .help("Remove this selection")
                                    .accessibilityLabel("Remove selection at \(timeString(pin.time))")
                            }
                        }
                        .disabled(model.isBusy)
                    }
                }
            }

            Section("Climbs") {
                Button("Find climbs in the range") { model.findAttempts() }
                if model.attempts.isEmpty {
                    Text("Lists every climb by anyone, so you can export each as its own file.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(model.attempts) { a in
                        HStack {
                            Text("\(timeString(a.start)) – \(timeString(a.end))").monospacedDigit()
                            Spacer()
                            Button("Show") { model.show(a) }
                                .help("Trim to this climb and follow this climber. Replaces the current selection.")
                        }
                    }
                    Button(model.attempts.count == 1 ? "Export this climb…" : "Export all \(model.attempts.count) climbs…") { model.exportAttempts() }
                }
            }
            .disabled(model.info == nil || model.isBusy)

            Section("3 · Framing") {
                Picker("Output", selection: $model.framing.aspect) {
                    ForEach(OutputAspect.allCases) { Text($0.rawValue).tag($0) }
                }
                Toggle("Automatic zoom", isOn: $model.framing.autoZoom)
                if model.framing.autoZoom {
                    LabeledSlider(title: "Climber size", value: $model.framing.climberSize, range: 0.15...0.8, format: "%.0f%%", scale: 100)
                    Text("Share of the picture height. Stops zooming in before the picture drops below 1080p detail.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    LabeledSlider(title: "Zoom", value: $model.framing.zoom, range: 1...3, format: "%.2f×")
                }
                LabeledSlider(title: "Smoothing", value: $model.framing.smoothing, range: 0...2, format: "%.2f s")
                LabeledSlider(title: "Headroom", value: $model.framing.headroom, range: -0.3...0.4, format: "%+.2f")
                Text("Smoothing is how slowly the virtual camera reacts. Headroom moves the climber down in the frame to leave space above.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(model.info == nil || model.isBusy)

            Section("Lens correction") {
                LabeledSlider(title: "Amount", value: $model.framing.lens, range: LensCorrection.range, format: "%+.0f", scale: 100)
                Toggle("Show grid in Cropped view", isOn: $model.showGrid)
                Button("Reset") { model.framing.lens = 0 }.disabled(model.framing.lens == 0)
                Text(LensCorrection.isAvailable
                     ? "In Cropped view, turn this up until edges that should be straight are straight. Leave it at 0 for clips the camera already corrected."
                     : "Lens correction does not work on this Mac.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(model.info == nil || model.isBusy || !LensCorrection.isAvailable)

            Section("Slow motion") {
                HStack {
                    Button(model.slowStart == nil ? "Start slow part here" : "End slow part here") { model.markSlow() }
                    if model.slowStart != nil { Button("Cancel") { model.cancelSlow() } }
                }
                if let s = model.slowStart {
                    Text("Starts at \(timeString(s)). Move to where it should end.").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(model.slow) { s in
                    HStack {
                        Button("\(timeString(s.start)) – \(timeString(s.end))") { model.seek(to: s.start) }.buttonStyle(.link).monospacedDigit()
                        Spacer()
                        Button { model.removeSlow(s) } label: { Image(systemName: "xmark.circle") }
                            .buttonStyle(.borderless).accessibilityLabel("Remove slow part")
                    }
                }
                if !model.slow.isEmpty {
                    Picker("Speed", selection: $model.slowdown) {
                        Text("2× slower").tag(2.0); Text("2.5× slower").tag(2.5); Text("4× slower").tag(4.0)
                    }
                    if let fps = model.info?.fps, let out = [OutputRate.fps24: 24.0, .fps30: 30.0][model.rate] ?? Optional(fps), fps / model.slowdown < out * 0.98 {
                        Text("The clip has too few frames for this at the chosen frame rate, so some will repeat. 2.5× at 24 fps is smooth for a 60 fps clip.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
            }
            .disabled(model.info == nil || model.isBusy)

            Section("Look") {
                Toggle("Draw skeleton", isOn: $model.skeleton).disabled(!model.skeletonUsable)
                if !model.skeletonUsable {
                    Text("The skeleton needs a track made with Precise analysis.").font(.caption).foregroundStyle(.secondary)
                }
                if let lut = model.lut {
                    HStack {
                        Image(systemName: "camera.filters")
                        Text(lut.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text("\(lut.dimension)³").foregroundStyle(.secondary).monospacedDigit()
                    }
                    LabeledSlider(title: "Intensity", value: $model.lutIntensity, range: 0...1, format: "%.0f%%", scale: 100)
                    HStack {
                        Button("Change…") { model.showLUTPanel() }
                        Button("Remove") { model.removeLUT() }
                    }
                } else {
                    Button("Load LUT…") { model.showLUTPanel() }
                    Text("A 3D .cube LUT, e.g. DJI's D-Log M to Rec.709. Applied in preview and export.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .disabled(model.isBusy)

            Section("4 · Export") {
                Picker("Size", selection: $model.quality) {
                    ForEach(OutputQuality.allCases) { Text($0.rawValue).tag($0) }
                }
                Text("Native crop keeps every pixel of the clip and exports faster than 4K, which only enlarges it.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Format", selection: $model.codec) {
                    ForEach(OutputCodec.allCases) { Text($0 == .h264 ? "H.264 (plays anywhere)" : $0.rawValue).tag($0) }
                }
                Picker("Frame rate", selection: $model.rate) {
                    ForEach(OutputRate.allCases) { Text($0.rawValue).tag($0) }
                }
                if let info = model.info {
                    let s = CropPath.outputSize(display: info.displaySize, aspect: model.framing.aspect, quality: model.quality)
                    Text(String(format: "%.0f × %.0f, %@ .%@, audio kept", s.width, s.height, model.codec.rawValue, model.codec.fileExtension))
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Export…") { model.showExportPanel(startNow: true) }
                        .keyboardShortcut("e")
                    Button("Add to queue…") { model.showExportPanel(startNow: false) }
                }
                .disabled(model.info == nil || model.isBusy)
            }

            if !queue.items.isEmpty {
                Section("Export queue") {
                    ForEach(queue.items) { item in QueueRow(item: item) }
                    HStack {
                        Button("Start") { queue.start() }.disabled(queue.isRunning || queue.waiting == 0)
                        Button("Clear finished") { queue.clearFinished() }.disabled(!queue.hasFinished)
                    }
                }
            }

            Section {
                Text(model.status).font(.callout).textSelection(.enabled)
            }
        }
        .formStyle(.grouped)
    }
}

struct QueueRow: View {
    @EnvironmentObject var queue: ExportQueue
    let item: ExportQueue.Item

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).lineLimit(1).truncationMode(.middle)
                switch item.state {
                case .waiting: Text("Waiting").font(.caption).foregroundStyle(.secondary)
                case .running(let p): ProgressView(value: p) { Text("Exporting \(Int(p * 100))%").font(.caption) }
                case .done: Text("Done").font(.caption).foregroundStyle(.green)
                case .failed(let why): Text("Failed: \(why)").font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
            }
            Spacer()
            if item.state == .done {
                Button { NSWorkspace.shared.activateFileViewerSelecting([item.request.output]) } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.borderless).help("Show in Finder").accessibilityLabel("Show in Finder")
            } else {
                Button { queue.remove(item.id) } label: { Image(systemName: "xmark.circle") }
                    .buttonStyle(.borderless).help("Remove from the queue").accessibilityLabel("Remove from the queue")
            }
        }
    }
}

struct LabeledSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let format: String
    var scale: Double = 1

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: format, value * scale)).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: $value, in: range)
        }
    }
}


func timeString(_ t: Double) -> String {
    String(format: "%d:%05.2f", Int(t) / 60, t.truncatingRemainder(dividingBy: 60))
}
