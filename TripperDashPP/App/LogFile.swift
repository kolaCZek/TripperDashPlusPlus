//
//  LogFile.swift
//  TripperDashPP
//
//  The app's log in a file of its own, for Settings → Export log. The system
//  log can't be relied on for that: `OSLogStore` returned nothing on iOS
//  27.3.1 while the entries were there, and it never has the time before a
//  crash or a restart.
//
//  Debug and TestFlight builds only: an App Store build deletes the file and
//  stops (`TripperDashPPApp`).
//

import Foundation
import os

/// In this app `Logger` is this type, not `os.Logger`: every line goes to the
/// system log as before and to `LogFile`. Text and other dynamic values not
/// marked `.public` are left out of both; numbers and Bools are shown.
nonisolated struct Logger: Sendable {
    private let system: os.Logger
    private let category: String

    init(subsystem: String, category: String) {
        system = os.Logger(subsystem: subsystem, category: category)
        self.category = category
    }

    /// Not in the file: one per map tile.
    func debug(_ message: LogMessage) { system.debug("\(message.text, privacy: .public)") }
    func info(_ message: LogMessage) { write(message, .info) }
    func notice(_ message: LogMessage) { write(message, .default) }
    func warning(_ message: LogMessage) { write(message, .error) }
    func error(_ message: LogMessage) { write(message, .error) }
    func fault(_ message: LogMessage) { write(message, .fault) }

    private func write(_ message: LogMessage, _ level: OSLogType) {
        system.log(level: level, "\(message.text, privacy: .public)")
        LogFile.shared.add("[\(category)] \(message.text)")
    }
}

/// The part of `OSLogMessage`'s interpolation the app uses.
nonisolated struct LogMessage: ExpressibleByStringInterpolation, Sendable {
    let text: String

    init(stringLiteral value: String) { text = value }
    init(stringInterpolation: Interpolation) { text = stringInterpolation.text }

    nonisolated enum Privacy: Sendable { case `public`, `private` }

    nonisolated enum FloatFormat: Sendable { case fixed(precision: Int) }

    nonisolated struct Interpolation: StringInterpolationProtocol {
        fileprivate var text = ""

        init(literalCapacity: Int, interpolationCount: Int) { text.reserveCapacity(literalCapacity * 2) }

        mutating func appendLiteral(_ literal: String) { text += literal }

        mutating func appendInterpolation<T>(_ value: T, privacy: Privacy? = nil) {
            let shown = privacy.map { $0 == .public } ?? (value is any Numeric || value is Bool)
            text += shown ? "\(value)" : "<private>"
        }

        mutating func appendInterpolation(_ value: some BinaryFloatingPoint, format: FloatFormat, privacy: Privacy = .public) {
            guard case .fixed(let precision) = format, privacy == .public else { text += "<private>"; return }
            text += String(format: "%.\(precision)f", Double(value))
        }
    }
}

/// Two files of up to `maxBytes`: the older one goes when the newer is full.
/// That is the last hours of riding, across restarts and crashes, since the
/// last export that was sent.
nonisolated final class LogFile: @unchecked Sendable {
    static let shared = LogFile(folder: .cachesDirectory.appending(path: "Log"))

    private let folder: URL
    private let maxBytes: Int
    private let queue = DispatchQueue(label: "TripperDashPP.LogFile", qos: .utility)
    // Below: on `queue` only.
    private let time = DateFormatter()
    private var handle: FileHandle?
    private var bytes = 0
    /// How much of `current` the last export has; nil = nothing to clear.
    private var exported: Int?
    private var launched: Date?
    private var stopped = false

    private var current: URL { folder.appending(path: "log.txt") }
    private var older: URL { folder.appending(path: "older.txt") }

    /// 5 MB: both together still fit where riders send them.
    init(folder: URL, maxBytes: Int = 5_000_000) {
        self.folder = folder
        self.maxBytes = maxBytes
        time.locale = Locale(identifier: "en_US_POSIX")
        time.dateFormat = "MM-dd HH:mm:ss.SSS"
    }

    func add(_ line: String) {
        let now = Date()
        queue.async { [self] in
            guard !stopped else { return }
            if launched == nil {
                launched = now
                write("\n\(Self.header(now))\n")
            }
            write("\(time.string(from: now)) \(line)\n")
        }
    }

    /// Everything kept, oldest first, as a file to share.
    func export() throws -> URL {
        try queue.sync {
            let stamp = DateFormatter()
            stamp.locale = time.locale
            stamp.dateFormat = "yyyy-MM-dd-HHmmss"
            let url = FileManager.default.temporaryDirectory
                .appending(path: "TripperDashPP-log-\(stamp.string(from: Date())).txt")
            // Unreadable = no export: `clearExported` would delete what isn't in it.
            let kept = try [older, current].filter { FileManager.default.fileExists(atPath: $0.path) }
                .map { ($0, try Data(contentsOf: $0)) }
            guard let last = kept.last else { throw CocoaError(.fileNoSuchFile) }
            try Data(kept.map(\.1).joined()).write(to: url, options: .atomic)
            exported = last.0 == current ? last.1.count : 0
            return url
        }
    }

    /// The last export was sent: deletes what was in it, keeps newer lines.
    func clearExported() {
        queue.async { [self] in
            // nil too when the file was full in the meantime: then the old
            // lines just go out once more.
            guard !stopped, let sent = exported, let all = try? Data(contentsOf: current) else { return }
            exported = nil
            let newer = all.dropFirst(sent)
            try? handle?.close()
            handle = nil
            try? FileManager.default.removeItem(at: older)
            try? FileManager.default.removeItem(at: current)
            // Still says which version; before the first line `add` does that.
            if let launched { write("\(Self.header(launched))\n" + String(decoding: newer, as: UTF8.self)) }
        }
    }

    /// No log in this build: deletes what there is and writes nothing more.
    func stop() {
        queue.async { [self] in
            stopped = true
            try? handle?.close()
            handle = nil
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func write(_ text: String) {
        let data = Data(text.utf8)
        if handle == nil { open() }
        if bytes + data.count > maxBytes {
            try? handle?.close()
            try? FileManager.default.removeItem(at: older)
            try? FileManager.default.moveItem(at: current, to: older)
            exported = nil
            open()
            // The one from the launch is gone after two of these.
            let head = Data("\(Self.header(launched ?? Date()))\n".utf8)
            try? handle?.write(contentsOf: head)
            bytes += head.count
        }
        try? handle?.write(contentsOf: data)
        bytes += data.count
    }

    private func open() {
        let files = FileManager.default
        try? files.createDirectory(at: folder, withIntermediateDirectories: true)
        if !files.fileExists(atPath: current.path) {
            // Has to stay writable while the iPhone is locked.
            files.createFile(atPath: current.path, contents: nil,
                             attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        }
        handle = try? FileHandle(forWritingTo: current)
        bytes = Int((try? handle?.seekToEnd()) ?? 0)
    }

    private static func header(_ now: Date) -> String {
        let info = Bundle.main.infoDictionary
        func value(_ key: String) -> String { info?[key] as? String ?? "?" }
        return "TripperDash++ \(value("CFBundleShortVersionString")) (\(value("CFBundleVersion"))) \(value("GitCommitSHA")), "
            + "iOS \(ProcessInfo.processInfo.operatingSystemVersionString), started \(now.formatted(.iso8601))"
    }
}
