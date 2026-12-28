import Foundation

enum WorkflowChecks {
    @MainActor static func run(base: URL, sample: URL) async throws {
        let fm = FileManager.default
        let source = base.appendingPathComponent("Workflow")
        let destination = base.appendingPathComponent("Backup")
        for folder in [source, destination] { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
        let staged = destination.appendingPathComponent(".staged")
        let target = destination.appendingPathComponent("new.DNG.fstop")
        try Data("firstCopy".utf8).write(to: staged)
        try LibraryReport.installOnShare(staged, at: target)
        let firstCopy = try Data(contentsOf: target)
        precondition(firstCopy == Data("firstCopy".utf8) && !fm.fileExists(atPath: staged.path))
        try Data("second".utf8).write(to: staged)
        precondition((try? LibraryReport.installOnShare(staged, at: target)) == nil)
        let preserved = try Data(contentsOf: target)
        precondition(preserved == firstCopy)
        try fm.removeItem(at: staged)
        try fm.removeItem(at: target)
        precondition((try? LibraryReport.installOnShare(staged, at: target)) == nil)
        precondition(!fm.fileExists(atPath: target.path))
        print("Share installation, collision protection and failed rename cleanup passed")
        let photo = source.appendingPathComponent("sample.png")
        try fm.copyItem(at: sample, to: photo)
        let orphan = source.appendingPathComponent("missing.jpg.fstop")
        try Data("one".utf8).write(to: orphan)
        let health = LibraryReport.run(root: source, destination: nil)
        precondition(health.issues.count == 1 && health.issues.first!.contains("Orphaned"), String(describing: health))
        precondition(!LibraryReport.run(root: source, destination: source).issues.isEmpty)
        func backup() -> LibraryReport { LibraryReport.run(root: source, destination: destination) }
        precondition(backup().copied == 2)
        let repeated = backup()
        precondition(repeated.skipped == 2 && repeated.cached == 2, String(describing: repeated))
        let direct = destination.appendingPathComponent("Workflow", isDirectory: true)
        let verified = LibraryReport.run(root: source, destination: direct, verify: true)
        precondition(verified.cached == 0 && verified.skipped == 2 && verified.issues.isEmpty)
        precondition(!fm.fileExists(atPath: direct.appendingPathComponent("Workflow").path))
        let cancelled = await Task.detached {
            LibraryReport.run(root: source, destination: direct) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }.value
        precondition(cancelled.cancelled && cancelled.copied == 0)
        print("Backup cache, verification, folder reuse and cancellation passed")
        try Data("two".utf8).write(to: orphan)
        let updated = backup()
        precondition(updated.skipped == 1 && updated.copied == 1)
        let saved = destination.appendingPathComponent("Workflow/missing.jpg.fstop")
        let savedData = try Data(contentsOf: saved)
        precondition(savedData == Data("two".utf8))
        try fm.removeItem(at: orphan)
        precondition(backup().skipped == 1 && fm.fileExists(atPath: saved.path))
        let copy = destination.appendingPathComponent("Workflow/sample.png")
        try PhotoImporter.verify(photo, copy: copy, sourceFolder: source, root: destination)
        try Data("wrong".utf8).write(to: copy)
        precondition((try? PhotoImporter.verify(photo, copy: copy, sourceFolder: source, root: destination)) == nil)
        try fm.removeItem(at: copy)
        try fm.createSymbolicLink(at: copy, withDestinationURL: photo)
        precondition(backup().issues.count == 1 && fm.contentsEqual(atPath: sample.path, andPath: photo.path))
        for (mode, expected) in [(StarFilter.Mode.all, [0,1,2,3,4,5]), (.exact,[3]), (.minimum,[3,4,5]), (.maximum,[1,2,3]), (.none,[0])] {
            precondition((0...5).filter(StarFilter(mode: mode, stars: 3).matches) == expected)
        }
        precondition(NikonFocus.parse(Data([0,1]), orientation: 1) == nil)
        if let path = ProcessInfo.processInfo.environment["FSTOP_D700_SAMPLE"] {
            let focus = NikonFocus.read(URL(fileURLWithPath: path))
            precondition(focus?.name == "E1")
            var values = PhotoAdjustments()
            let p = focus!.projected(values)!
            precondition(abs(p.x-0.298) < 0.001 && abs(p.y-0.627) < 0.001)
            values.clockwiseTurns = 1
            precondition(abs(focus!.projected(values)!.x - (1-p.y)) < 0.001)
            values.crop.width = 0.2
            precondition(focus!.projected(values) == nil)
            print("D700 E1, rotation and crop passed")
        }
        let library = base.appendingPathComponent("ImportTest", isDirectory: true)
        try fm.createDirectory(at: library, withIntermediateDirectories: false)
        let trash = base.appendingPathComponent("SimulatedTrash.png")
        let importer = PhotoImporter { url in try FileManager.default.moveItem(at: url, to: trash) }
        func runImport(_ day: String, _ cleanup: Bool, using worker: PhotoImporter) async -> ImportReport {
            await worker.copy([ImportPhoto(url: photo, captureDay: day)], into: library, access: library,
                              useCaptureDates: true, manualDay: nil, event: "", existing: [:],
                              sourceFolder: source, deleteAfterImport: cleanup)
        }
        let first = await runImport("2026-12-01", false, using: importer)
        precondition(first.copied == 1 && fm.fileExists(atPath: photo.path), String(describing: first))
        let skipped = await runImport("2026-12-01", true, using: importer)
        precondition(skipped.duplicates == 1 && skipped.trashed == 0 && fm.fileExists(atPath: photo.path))
        let denied = await runImport("2026-12-02", true, using: PhotoImporter { _ in throw CocoaError(.fileWriteNoPermission) })
        precondition(denied.copied == 1 && denied.failures.count == 1 && fm.fileExists(atPath: photo.path))
        let success = await runImport("2026-12-03", true, using: importer)
        precondition(success.trashed == 1 && !fm.fileExists(atPath: photo.path) && fm.contentsEqual(atPath: sample.path, andPath: trash.path))
        let suite = "fStop.workflow." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = LibraryModel(defaults: defaults)
        model.open(library)
        for _ in 0..<300 where model.isScanning { try await Task.sleep(for: .milliseconds(20)) }
        precondition(model.photos.count == 3)
        let photos = model.photos
        for (i, photo) in photos.enumerated() { model.updateDraft(PhotoNotes(rating: i+1), for: photo.id) }
        model.selection.restore(Set(photos.prefix(2).map(\.id)), primary: photos[0].id, in: photos)
        let original = model.selection.ids
        for (i, value) in [4,1,2].enumerated() { model.updateDraft(PhotoNotes(rating: value), for: photos[i].id) }
        model.publishFilter = StarFilter().selecting(1)
        model.developFilter = model.publishFilter
        precondition(model.filmstrip(true) == photos && model.exportSelection == photos && model.filmstrip(false) == photos)
        model.publishFilter = model.publishFilter.selecting(2)
        precondition(model.filmstrip(true) == [photos[0],photos[2]])
        model.publishFilter = StarFilter(mode: .exact).selecting(1)
        precondition(model.filmstrip(true) == [photos[1]])
        for (i, photo) in photos.enumerated() { model.updateDraft(PhotoNotes(rating: i+1), for: photo.id) }
        model.filterSelectionOnly = true
        model.publishFilter = StarFilter(mode: .minimum, stars: 2)
        precondition(model.filmstrip(true) == [photos[1]] && model.exportSelection == [photos[1]])
        model.filterSelectionOnly = false
        precondition(model.filmstrip(true) == Array(photos.suffix(2)) && model.exportSelection == model.filmstrip(true))
        model.developFilter = StarFilter(mode: .exact, stars: 3)
        precondition(model.filmstrip(false) == [photos[2]] && model.currentFrame(false) == photos[2])
        for mode in [StarFilter.Mode.none, .minimum, .exact, .maximum] {
            for stars in 1...5 {
                model.publishFilter = StarFilter(mode: mode, stars: stars)
                for selectedOnly in [true, false] {
                    model.filterSelectionOnly = selectedOnly
                    let matches = (selectedOnly ? Array(photos.prefix(2)) : photos).filter {
                        model.publishFilter.matches(model.draft(for: $0.id).rating)
                    }
                    precondition(model.filmstrip(true) == matches && model.exportSelection == matches)
                    precondition(model.currentFrame(true) == matches.first)
                }
            }
        }
        model.publishFilter = StarFilter()
        precondition(model.filmstrip(true) == photos && model.selection.ids == original && model.exportSelection.count == 2)
        var notes = PhotoNotes()
        var originalEye = PhotoAdjustments()
        originalEye.redEyeSpots = [RedEyeSpot(x: 0.3, y: 0.4, radius: 0.015)]
        notes.recordAdjustments(originalEye, action: "Remove Red-eye")
        var changedEye = originalEye
        changedEye.redEyeSpots[0].x = 0.4
        changedEye.redEyeSpots[0].darkening = 0.8
        precondition(notes.historyGroups.first?.section == .redEye)
        try notes.editHistoryGroup(endingAt: notes.editHistory.last!.id, section: .redEye, original: originalEye, updated: changedEye, individualStep: true)
        precondition(notes.adjustments == changedEye && notes.editHistory.count == 1)
        try notes.editHistoryGroup(endingAt: notes.editHistory.last!.id, section: .redEye, original: changedEye, updated: PhotoAdjustments())
        precondition(notes.adjustments.redEyeSpots.isEmpty)
        var pair = PhotoNotes()
        pair.recordAdjustments(originalEye, action: "Remove Red-eye")
        var both = originalEye
        both.redEyeSpots.append(RedEyeSpot(x: 0.7, y: 0.5, radius: 0.025))
        pair.recordAdjustments(both, action: "Remove Red-eye")
        try pair.editHistoryGroup(endingAt: pair.editHistory.first!.id, section: .redEye, original: originalEye, updated: changedEye, individualStep: true)
        precondition(pair.adjustments.redEyeSpots == [changedEye.redEyeSpots[0], both.redEyeSpots[1]])
        print("Workflow checks passed")
    }
}
