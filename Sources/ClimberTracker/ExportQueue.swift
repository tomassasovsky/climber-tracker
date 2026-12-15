import AppKit
import ClimberCore
import SwiftUI

/// Exports run one after another in the background, so the app stays usable and several clips can be lined up.
@MainActor
final class ExportQueue: ObservableObject {
    enum State: Equatable { case waiting, running(Double), done, failed(String) }

    struct Item: Identifiable {
        let id = UUID()
        let request: ExportRequest
        var state: State = .waiting
        var name: String { request.output.lastPathComponent }
    }

    @Published private(set) var items: [Item] = []
    @Published private(set) var isRunning = false
    private var task: Task<Void, Never>?
    private var current: UUID?

    var waiting: Int { items.filter { $0.state == .waiting }.count }
    var hasFinished: Bool { items.contains { if case .waiting = $0.state { return false }; if case .running = $0.state { return false }; return true } }

    func add(_ request: ExportRequest) { items.append(Item(request: request)) }

    /// A file name that is neither on disk nor already queued.
    func freeURL(_ url: URL) -> URL {
        let base = url.deletingPathExtension(), ext = url.pathExtension
        var candidate = url, n = 2
        while FileManager.default.fileExists(atPath: candidate.path) || items.contains(where: { $0.request.output == candidate }) {
            candidate = URL(fileURLWithPath: "\(base.path)-\(n)").appendingPathExtension(ext)
            n += 1
        }
        return candidate
    }

    func remove(_ id: UUID) {
        if current == id { task?.cancel() } // the running one: stops, then leaves the list
        else { items.removeAll { $0.id == id } }
    }

    func clearFinished() {
        items.removeAll { item in
            switch item.state { case .done, .failed: return true; default: return false }
        }
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        Task {
            var last: URL?
            while let item = items.first(where: { $0.state == .waiting }) {
                let id = item.id, request = item.request
                current = id
                set(id, .running(0))
                let work = Task.detached(priority: .userInitiated) {
                    try await Renderer.export(request) { p in
                        Task { @MainActor [weak self] in self?.report(id, p) }
                    }
                }
                task = Task { await withTaskCancellationHandler { _ = await work.result } onCancel: { work.cancel() } }
                let result = await work.result
                let cancelled = task?.isCancelled ?? false
                current = nil
                switch result {
                case .success:
                    set(id, .done)
                    last = request.output
                case .failure(let error):
                    try? FileManager.default.removeItem(at: request.output)
                    if cancelled { items.removeAll { $0.id == id } } else { set(id, .failed(error.localizedDescription)) }
                }
            }
            isRunning = false
            task = nil
            if let last { NSWorkspace.shared.activateFileViewerSelecting([last]) }
        }
    }

    private func report(_ id: UUID, _ p: Double) {
        if case .running = items.first(where: { $0.id == id })?.state { set(id, .running(p)) }
    }
    private func set(_ id: UUID, _ state: State) {
        if let i = items.firstIndex(where: { $0.id == id }) { items[i].state = state }
    }
}
