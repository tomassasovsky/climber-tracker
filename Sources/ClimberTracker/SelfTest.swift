#if DEBUG
import AppKit
import ClimberCore
import SwiftUI

/// Debug builds only: CT_SELFTEST=<folder> CT_VIDEO=<clip> drives the app through its features and writes pictures of the window.
@MainActor
enum SelfTest {
    static func runIfAsked(_ m: AppModel) {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["CT_SELFTEST"], let video = env["CT_VIDEO"] else { return }
        let out = URL(fileURLWithPath: dir), clip = URL(fileURLWithPath: video)
        func log(_ s: String) { print("[zoom \(m.framing.autoZoom)] " + s); fflush(stdout) }
        func wait() async { repeat { try? await Task.sleep(for: .milliseconds(100)) } while m.isBusy || m.queue.isRunning }
        func shot(_ name: String) async {
            try? await Task.sleep(for: .milliseconds(600))
            guard let v = NSApp.windows.first(where: { $0.contentView != nil && $0.frame.width > 500 })?.contentView,
                  let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return log("no window") }
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent(name + ".png"))
        }
        func seen(_ t: Double) -> String {
            m.currentTime = t
            return m.currentBox.map { String(format: "%.0f s x%.2f y%.2f", t, $0.midX, $0.midY) } ?? String(format: "%.0f s -", t)
        }
        log("self-test starts")
        Task {
            NSApp.windows.first?.setContentSize(NSSize(width: 1300, height: 2600))
            await m.open(clip); log("open: \(m.status)")
            if env["CT_LENS"] != nil {
                let keys = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { e in log("INPUT from a person: \(e.type.rawValue)"); return e }
                defer { _ = keys }
                for _ in 0..<8 { try? await Task.sleep(for: .milliseconds(500)); log("player rate \(m.player.rate) at \(m.currentTime)") }
                log("saved work: samples \(m.samples.count) pins \(m.pins.count) slow \(m.slow.count) range \(m.rangeStart)-\(m.rangeEnd) lens \(m.framing.lens)")
                m.currentTime = 500; m.framing.lens = 0.4; m.viewMode = .source; await shot("lens-source"); log("player rate \(m.player.rate) after lens, at \(m.currentTime)")
                m.showGrid = true; m.viewMode = .output; await shot("lens-grid"); log("player rate \(m.player.rate) after view switch, at \(m.currentTime)")
                m.saveNow(); Project.flush()
                let fresh = AppModel(); await fresh.open(clip); log("reopen: lens \(fresh.framing.lens) samples \(fresh.samples.count)")
                exit(0)
            }
            m.seek(to: 479.5); m.setIn(); m.seek(to: 579.5); m.setOut()
            m.seek(to: 479.5)
            m.pickPerson(at: CGPoint(x: 0.63, y: 0.72))
            while m.selection == nil { try? await Task.sleep(for: .milliseconds(100)) }
            m.startTracking(); await wait(); log("track: \(m.status)"); log([490.0, 530, 570].map(seen).joined(separator: " | "))
            m.currentTime = 540; m.viewMode = .source
            m.selection = CGRect(x: 0.7773, y: 0.61, width: 0.1, height: 0.12)
            m.correctHere(); await wait(); log("correct: \(m.status)"); log([490.0, 530, 570].map(seen).joined(separator: " | "))
            await shot("corrected")
            m.removePin(m.pins.last!); await wait(); log("undo: " + [490.0, 530, 570].map(seen).joined(separator: " | "))
            m.findAttempts(); await wait(); log("climbs: \(m.status) " + m.attempts.map { String(format: "%.0f-%.0f", $0.start, $0.end) }.joined(separator: ", "))
            m.currentTime = 500; m.markSlow(); m.currentTime = 503; m.markSlow()
            m.framing.autoZoom = true
            log("slow: \(m.slow.map { [$0.start, $0.end] }) rate \(m.rate.rawValue)")
            m.inPoint = 495; m.outPoint = 507
            for (i, c) in [OutputCodec.hevc, .h264].enumerated() {
                m.codec = c; m.quality = .hd
                if let r = m.request(to: m.queue.freeURL(out.appendingPathComponent("queue\(i).\(c.fileExtension)")), start: m.rangeStart, end: m.rangeEnd, samples: m.samples) { m.queue.add(r) }
            }
            if let r = m.request(to: out.appendingPathComponent("cancelled.mov"), start: 480, end: 570, samples: m.samples) { m.queue.add(r) }
            m.queue.start()
            while m.queue.items.last?.state == .waiting { try? await Task.sleep(for: .milliseconds(100)) }
            try? await Task.sleep(for: .seconds(1))
            await shot("queue")
            let t = ContinuousClock.now
            m.queue.remove(m.queue.items.last!.id); await wait()
            log("queue: \(m.queue.items.map { "\($0.name) \($0.state)" }), cancel took \(ContinuousClock.now - t), leftover file: \(FileManager.default.fileExists(atPath: out.appendingPathComponent("cancelled.mov").path))")
            m.saveNow(); Project.flush()
            let fresh = AppModel()
            await fresh.open(clip)
            log("reopen: \(fresh.status) samples \(fresh.samples.count)/\(m.samples.count) pins \(fresh.pins.count) climbs \(fresh.attempts.count) slow \(fresh.slow.count) zoom \(fresh.framing.autoZoom) range \(fresh.rangeStart)-\(fresh.rangeEnd) correctable \({ fresh.currentTime = 500; return fresh.canCorrect }())")
            exit(0)
        }
    }
}
#endif
