import Foundation

/// A single writer per log. Only the numbered backups owned by this writer rotate.
/// Older timestamped archives are left alone for the user to review.
/// The lock protects the file handle and byte count across append, rotate and flush.
final class RollingLog: @unchecked Sendable {
    private let url: URL
    private let limit: UInt64
    private let backups: Int
    private let lock = NSLock()
    private var handle: FileHandle?
    private var size: UInt64 = 0

    init(path: String, limit: UInt64, backups: Int = 1) {
        precondition(limit > 0 && backups > 0)
        self.url = URL(fileURLWithPath: path)
        self.limit = limit
        self.backups = backups
    }

    func append(_ line: String) {
        let data = Data((line + "\n").utf8)
        guard data.count <= limit else { return }
        lock.lock()
        defer { lock.unlock() }
        do {
            if handle == nil { try openFile() }
            if size + UInt64(data.count) > limit {
                try rotate()
                try openFile()
            }
            try handle?.write(contentsOf: data)
            size += UInt64(data.count)
        } catch {
            // Logging must not interrupt streaming. Retry opening on the next line.
            handle = nil
        }
    }

    func flush() {
        lock.lock()
        defer { lock.unlock() }
        try? handle?.synchronize()
    }

    private func openFile() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url, options: .withoutOverwriting)
        }
        guard try fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeRegular else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let file = try FileHandle(forWritingTo: url)
        size = try file.seekToEnd()
        handle = file
    }

    private func rotate() throws {
        let fm = FileManager.default
        try handle?.close()
        handle = nil
        for index in stride(from: backups, through: 1, by: -1) {
            let from = index == 1 ? url : url.appendingPathExtension(String(index - 1))
            let to = url.appendingPathExtension(String(index))
            guard fm.fileExists(atPath: from.path) else { continue }
            if fm.fileExists(atPath: to.path) {
                guard try fm.attributesOfItem(atPath: to.path)[.type] as? FileAttributeType == .typeRegular else {
                    throw CocoaError(.fileWriteNoPermission)
                }
                try fm.removeItem(at: to)
            }
            try fm.moveItem(at: from, to: to)
        }
    }
}
