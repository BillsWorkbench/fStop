import UniformTypeIdentifiers
import Foundation
import ImageIO
import CryptoKit

nonisolated struct LibraryReport: Sendable {
    var checked = 0, copied = 0, skipped = 0
    var issues: [String] = []

    var cancelled = false
    var cached = 0
    struct Progress: Sendable {
        var name = ""
        var completed = 0, total = 0
        var seconds: Int?
    }
    private struct Entry: Codable {
        let source: PhotoFingerprint
        let target: PhotoFingerprint
    }

    static func output(_ root: URL, _ destination: URL) -> URL {
        destination.lastPathComponent.caseInsensitiveCompare(root.lastPathComponent) == .orderedSame
            ? destination : destination.appendingPathComponent(root.lastPathComponent, isDirectory: true)
    }

    static func run(root: URL, destination: URL?, verify: Bool = false,
                    progress: @Sendable (Progress) -> Void = { _ in }) -> Self {
        var report = Self()
        let source = root.startAccessingSecurityScopedResource()
        let target = destination?.startAccessingSecurityScopedResource() == true
        defer {
            if source { root.stopAccessingSecurityScopedResource() }
            if target { destination?.stopAccessingSecurityScopedResource() }
        }
        let backup = destination.map { output(root, $0) }
        do {
            if let backup {
                let a = root.resolvingSymlinksInPath().standardizedFileURL.path.lowercased() + "/"
                let b = backup.resolvingSymlinksInPath().standardizedFileURL.path.lowercased() + "/"
                guard !a.hasPrefix(b), !b.hasPrefix(a) else {
                    report.issues.append("Choose a backup outside the library.")
                    return report
                }
                try prepare(backup)
            }
            var jobs: [(URL, URL?)] = []
            try report.walk(root, to: backup, jobs: &jobs, progress: progress)
            try report.process(jobs, root: root, backup: backup, verify: verify, progress: progress)
        } catch is CancellationError { report.cancelled = true }
        catch { report.issues.append(error.localizedDescription) }
        return report
    }

    private static func prepare(_ folder: URL) throws {
        let fm = FileManager.default
        if (try? fm.destinationOfSymbolicLink(atPath: folder.path)) != nil { throw NotesError.unsafeLink }
        if !fm.fileExists(atPath: folder.path) { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
        guard try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { throw CocoaError(.fileWriteFileExists) }
    }

    private mutating func walk(_ dir: URL, to backup: URL?, jobs: inout [(URL, URL?)], progress: @Sendable (Progress) -> Void) throws {
        try Task.checkCancellation()
        progress(Progress(name: dir.lastPathComponent, completed: jobs.count))
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey]
        var items = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
        let presets = PresetStore.url(dir)
        if backup != nil, fm.fileExists(atPath: presets.path) { items.append(presets) }
        for url in items {
            try Task.checkCancellation()
            do {
                let info = try url.resourceValues(forKeys: keys)
                let out = backup?.appendingPathComponent(url.lastPathComponent)
                if info.isSymbolicLink == true { issues.append("Skipped link — " + url.path); continue }
                if info.isDirectory == true {
                    if let out { try Self.prepare(out) }
                    try walk(url, to: out, jobs: &jobs, progress: progress)
                    continue
                }
                guard info.isRegularFile == true else { continue }
                jobs.append((url, out))
            } catch is CancellationError { throw CancellationError() }
            catch { issues.append(url.path + " — " + error.localizedDescription) }
        }
    }

    private mutating func process(_ jobs: [(URL, URL?)], root: URL, backup: URL?, verify: Bool,
                                  progress: @Sendable (Progress) -> Void) throws {
        let fm = FileManager.default
        let cache = backup.flatMap { target -> URL? in
            let key = SHA256.hash(data: Data((root.path + "\n" + target.path).utf8)).map { String(format: "%02x", $0) }.joined()
            let base = ProcessInfo.processInfo.environment["FSTOP_CACHE_DIRECTORY"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? URL.cachesDirectory
            let folder = base.appendingPathComponent("fStop-backups")
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder.appendingPathComponent(key + ".json")
        }
        var manifest = cache.flatMap { try? JSONDecoder().decode([String:Entry].self, from: Data(contentsOf: $0)) } ?? [:]
        defer {
            if let cache {
                do { try JSONEncoder().encode(manifest).write(to: cache, options: .atomic) }
                catch { issues.append("Backup cache could not be saved. " + error.localizedDescription) }
            }
        }
        let start = Date()
        var last = Date.distantPast
        for (url, out) in jobs {
            try Task.checkCancellation()
            if checked == 1 || Date().timeIntervalSince(last) > 0.12 {
                last = Date()
                let eta = checked == 0 ? nil : Int(max(0, last.timeIntervalSince(start) * Double(jobs.count-checked) / Double(checked)))
                progress(Progress(name: url.lastPathComponent, completed: checked, total: jobs.count, seconds: eta))
            }
            try Task.checkCancellation()
            checked += 1
            do {
                if let out {
                    let key = String(url.path.dropFirst(root.path.count))
                    guard let fingerprint = PhotoFingerprint.read(url) else { throw CocoaError(.fileReadUnknown) }
                    if (try? fm.destinationOfSymbolicLink(atPath: out.path)) != nil { throw NotesError.unsafeLink }
                    let old = PhotoFingerprint.read(out)
                    if let old {
                        if !verify, let entry = manifest[key], entry.source == fingerprint, entry.target == old {
                            cached += 1
                            skipped += 1
                            continue
                        }
                        if old.size == fingerprint.size, try Self.equal(url, out) {
                            manifest[key] = Entry(source: fingerprint, target: old)
                            skipped += 1
                            continue
                        }
                    } else if fm.fileExists(atPath: out.path) { throw CocoaError(.fileWriteFileExists) }
                    try Self.copyVerified(url, to: out, fingerprint: fingerprint, prior: old)
                    copied += 1
                    if let saved = PhotoFingerprint.read(out) { manifest[key] = Entry(source: fingerprint, target: saved) }
                } else {
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    if url.pathExtension.lowercased() == "fstop" {
                        let original = url.deletingPathExtension()
                        if !fm.fileExists(atPath: original.path) { issues.append("Orphaned sidecar — " + url.path) }
                        else { _ = try NotesStore.read(original) }
                    } else if PhotoScanner.isPhoto(url, type: PhotoScanner.mediaType(url)) {
                        if let image = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(image) > 0,
                           CGImageSourceCopyPropertiesAtIndex(image, 0, nil) != nil { continue }
                        issues.append("Unreadable image header — " + url.path)
                    } else if try handle.read(upToCount: 1)?.isEmpty != false { issues.append("Empty file — " + url.path) }
                }
            } catch is CancellationError { throw CancellationError() }
            catch { issues.append(url.path + " — " + error.localizedDescription) }
        }
    }

    private static func equal(_ a: URL, _ b: URL) throws -> Bool {
        let left = try FileHandle(forReadingFrom: a)
        defer { try? left.close() }
        let right = try FileHandle(forReadingFrom: b)
        defer { try? right.close() }
        while true {
            try Task.checkCancellation()
            let chunk = try left.read(upToCount: 1024*1024) ?? Data()
            if chunk.isEmpty { return try right.read(upToCount: 1)?.isEmpty != false }
            var offset = 0
            while offset < chunk.count {
                try Task.checkCancellation()
                guard let other = try right.read(upToCount: chunk.count-offset), !other.isEmpty,
                      chunk[offset..<(offset+other.count)].elementsEqual(other) else { return false }
                offset += other.count
            }
        }
    }

    private static func copyVerified(_ url: URL, to out: URL, fingerprint: PhotoFingerprint, prior: PhotoFingerprint?) throws {
        let temp = out.deletingLastPathComponent().appendingPathComponent(".fstop-backup-" + UUID().uuidString)
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close(); try? FileManager.default.removeItem(at: temp) }
        while true {
            try Task.checkCancellation()
            guard let bytes = try input.read(upToCount: 1024*1024), !bytes.isEmpty else { break }
            try output.write(contentsOf: bytes)
        }
        try output.synchronize()
        try output.close()
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: fingerprint.modified)], ofItemAtPath: temp.path)
        guard try equal(url, temp), fingerprint == PhotoFingerprint.read(url), prior == PhotoFingerprint.read(out) else {
            throw PhotoImportError.sourceChanged
        }
        try Task.checkCancellation()
        if prior == nil {
            try installNew(temp, at: out)
        } else if rename(temp.path, out.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func installNew(_ temp: URL, at out: URL) throws {
        if renamex_np(temp.path, out.path, UInt32(RENAME_EXCL)) == 0 { return }
        let code = errno
        guard code == ENOTSUP || code == EOPNOTSUPP || code == ENOSYS else {
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        try installOnShare(temp, at: out)
    }

    // Some SMB shares support ordinary rename but not RENAME_EXCL.
    // Reserve the name without truncating a file created since the scan.
    static func installOnShare(_ temp: URL, at out: URL) throws {
        let fd = open(out.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var reservation = stat()
        let result = fstat(fd, &reservation)
        let code = errno
        close(fd)
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        func stillReserved() -> Bool {
            var current = stat()
            return lstat(out.path, &current) == 0 && current.st_dev == reservation.st_dev
                && current.st_ino == reservation.st_ino && current.st_size == 0
        }
        guard stillReserved() else { throw PhotoImportError.sourceChanged }
        if rename(temp.path, out.path) != 0 {
            let failure = errno
            if stillReserved() { unlink(out.path) }
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
    }
}
