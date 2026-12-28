import SwiftUI
import Combine

@MainActor final class LibraryJob: ObservableObject {
    @Published var running = false
    @Published var stopping = false
    @Published var status = ""
    @Published var report: LibraryReport?
    @Published var progress = LibraryReport.Progress()
    @Published var source: URL?
    private var task: Task<LibraryReport, Never>?

    func cancel() {
        stopping = true
        task?.cancel()
    }

    func start(_ root: URL, _ folder: URL?, verify: Bool) {
        guard !running else { return }
        running = true
        source = root
        stopping = false
        report = nil
        progress = .init()
        status = (folder == nil ? "Checking " : "Backing up ") + root.lastPathComponent
        let worker = Task.detached(priority: .utility) { [self] in
            LibraryReport.run(root: root, destination: folder, verify: verify) { value in
                DispatchQueue.main.async { self.progress = value }
            }
        }
        task = worker
        Task {
            let result = await worker.value
            report = result
            status = (result.cancelled ? "Cancelled" : "Finished") + " · \(result.checked) checked · \(result.issues.count) issues"
            if folder != nil { status += " · \(result.copied) copied · \(result.skipped) unchanged" }
            running = false
            stopping = false
            task = nil
        }
    }
}

struct JobProgress: View {
    @ObservedObject var job: LibraryJob
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            let p = job.progress
            HStack {
                Text(job.status).lineLimit(1)
                Text(p.total == 0 ? "Scanning · \(p.completed) found" : "\(p.completed) of \(p.total)").monospacedDigit()
                if let seconds = p.seconds {
                    Text(seconds < 60 ? "≈ \(max(1,seconds))s left" : "≈ \((seconds+59)/60) min left")
                }
                Spacer()
                Button(job.stopping ? "Stopping…" : "Cancel") { job.cancel() }.disabled(job.stopping)
            }
            if p.total > 0 { ProgressView(value: Double(p.completed), total: Double(p.total)) }
            else { ProgressView().progressViewStyle(.linear) }
            Text(p.name).font(.caption).lineLimit(1).truncationMode(.middle)
        }
    }
}

struct LibraryCare: View {
    @ObservedObject var library: LibraryModel
    let root: URL
    @Environment(\.dismiss) private var dismiss
    @State private var destination: URL?
    @ObservedObject var job: LibraryJob
    @State private var verify = false
    @State private var errorMessage = ""
    private var key: String { "fStop.backup." + root.standardizedFileURL.path }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(root.lastPathComponent).font(.title2.bold())
            Button("Check Library Health") { job.start(root, nil, verify: false) }.disabled(job.running)
            Text("Checks file access, image headers and sidecars without changing the library.").foregroundStyle(.secondary)
            Divider()
            Text("Library Backup").font(.headline)
            Text(destination.map { LibraryReport.output(root, $0).path } ?? "Choose a parent folder or the existing backup folder named \(root.lastPathComponent).").textSelection(.enabled)
            Text("Copies new files and replaces changed files. Files only in the backup stay there.").foregroundStyle(.secondary)
            if !library.currentPendingIDs.isEmpty { Text("Save pending edits before backing up.").foregroundStyle(.orange) }
            HStack {
                Button("Choose Destination…", action: choose).disabled(job.running)
                Button("Back Up Now") { if let destination { job.start(root, destination, verify: verify) } }
                    .disabled(job.running || destination == nil || !library.currentPendingIDs.isEmpty || library.isScanning)
            }
            Divider()
            Toggle("Verify all file contents (slower)", isOn: $verify).disabled(job.running)
            if !errorMessage.isEmpty { Text(errorMessage).foregroundStyle(.red) }
            if job.running { JobProgress(job: job) }
            else if job.source == root {
                Text(job.status).monospacedDigit()
                ScrollView {
                    Text(job.report?.issues.joined(separator: "\n") ?? "").textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Spacer()
            HStack { Spacer(); Button(job.running ? "Run in Background" : "Done") { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(24).frame(width: 610, height: 515)
        .onAppear {
            guard let data = UserDefaults.standard.data(forKey: key) else { return }
            var stale = false
            do {
                destination = try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale)
                if stale, let destination { try remember(destination) }
            } catch { errorMessage = "Reconnect the backup drive or choose its folder again." }
        }
    }

    private func remember(_ url: URL) throws {
        let data = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(data, forKey: key)
        errorMessage = ""
        destination = url
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            do { try remember(url) } catch { errorMessage = error.localizedDescription }
        }
    }

}
