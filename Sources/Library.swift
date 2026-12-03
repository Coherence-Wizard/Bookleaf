import SwiftUI
import AppKit
import UniformTypeIdentifiers

@MainActor
final class Library: ObservableObject {
    @Published var shots: [Shot] = []
    @Published var selected: URL?
    @Published var title = "Book Photos"
    @Published var busy: String?
    @Published var detail = ""
    @Published var fraction: Double = 0
    @Published var error: String?
    @Published var saved: URL?
    private var job: Task<Void, Never>?
    var index: Int? { shots.firstIndex { $0.id == selected } }
    var count: Int { shots.reduce(0) { $0+$1.corners.count } }

    func choose() {
        let panel = NSOpenPanel()
        panel.title = "Choose Book Photos"
        panel.message = "Choose a folder or select the photos for one book. The oldest photo becomes the cover."
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image]
        panel.prompt = "Import"
        guard panel.runModal() == .OK else { return }
        load(panel.urls)
    }

    func load(_ urls: [URL]) {
        guard !urls.isEmpty, busy == nil else { return }
        busy = "Finding Book Photos"
        detail = "Reading capture times…"
        fraction = 0
        let folder = urls.count == 1 && (try? urls[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            ? urls[0] : urls[0].deletingLastPathComponent()
        job = Task {
            let worker = Task.detached(priority: .userInitiated) { [self] in
                let infos = try Photos.inputs(urls)
                var items: [Shot] = []
                for (i, info) in infos.enumerated() {
                    try Task.checkCancellation()
                    await self.reportImport(i, infos.count, info.url.lastPathComponent)
                    items.append(try autoreleasepool {
                        try Shot.analyze(info, cover: i == 0, previous: i > 1 ? items.last?.turn : nil)
                    })
                }
                return items
            }
            do {
                let items = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                try Task.checkCancellation()
                shots = items
                selected = items.first?.id
                title = folder.lastPathComponent.isEmpty ? "Book Photos" : folder.lastPathComponent
                saved = nil
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
            busy = nil
            job = nil
        }
    }

    private func reportImport(_ i: Int, _ total: Int, _ name: String) {
        busy = "Orienting Photos and Finding Pages"
        detail = "Photo \(i+1) of \(total) · \(name)"
        fraction = Double(i)/Double(total)
    }
    func cancel() { job?.cancel() }
    func select(_ delta: Int) {
        guard let i = index, shots.indices.contains(i+delta) else { return }
        selected = shots[i+delta].id
    }

    func applySharpeningToSpreads(_ enabled: Bool) {
        guard busy == nil, shots.count > 1 else { return }
        var updated = shots
        for i in updated.indices.dropFirst() { updated[i].sharpen = enabled }
        shots = updated
    }

    func applyRoundedEdgesToBook(_ enabled: Bool) {
        guard busy == nil else { return }
        var updated = shots
        for i in updated.indices { updated[i].setRoundedEdges(enabled) }
        shots = updated
    }

    func rotate(by steps: Int) {
        guard busy == nil, let i = index else { return }
        let original = shots[i], cover = i == 0
        busy = "Rotating Photo"
        detail = "Finding page corners again…"
        fraction = 0
        job = Task {
            let worker = Task.detached(priority: .userInitiated) {
                try Shot.analyze(original.info, cover: cover, manualTurn: original.turn.adding(steps))
            }
            do {
                var rotated = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                try Task.checkCancellation()
                rotated.setRoundedEdges(original.includesRoundedEdges)
                rotated.finish = original.finish
                rotated.sharpen = original.sharpen
                shots[i] = rotated
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
            busy = nil
            job = nil
        }
    }

    func export() {
        guard busy == nil, !shots.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = title + ".pdf"
        panel.title = "Export Book as PDF"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let snapshot = shots
        busy = "Exporting PDF"
        detail = "Preparing the cover…"
        fraction = 0
        job = Task {
            let worker = Task.detached(priority: .userInitiated) { [self] in
                try Processor.export(snapshot, to: url) { done,total in
                    Task { @MainActor in
                        guard self.busy == "Exporting PDF" else { return }
                        self.detail = "Page \(done) of \(total)"
                        self.fraction = Double(done)/Double(total)
                    }
                }
            }
            do {
                try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                saved = url
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
            busy = nil
            job = nil
        }
    }
}
