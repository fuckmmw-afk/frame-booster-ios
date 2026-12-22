import Foundation
import os
import QuartzCore
import SwiftUI

struct AppError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Рабочие файлы: исходник, сегменты и результат. Лежат в Application Support, откуда iOS сама ничего не удаляет.
enum WorkFiles {
    static let folder: URL = {
        var url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Work", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return url
    }()

    static func new(name: String) throws -> URL {
        let dir = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(name)
    }

    /// Забирает чужой файл в новую личную папку: переносит, а если нельзя, копирует.
    static func take(_ url: URL) throws -> URL {
        let copy = try new(name: url.lastPathComponent)
        do { try FileManager.default.moveItem(at: url, to: copy) } catch {
            do { try FileManager.default.copyItem(at: url, to: copy) } catch { remove(copy); throw error }
        }
        return copy
    }

    /// Удаляет файл вместе с его личной папкой.
    static func remove(_ url: URL?) {
        guard let url, url.path.hasPrefix(folder.path) else { return }
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    static var freeSpace: Int {
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return Int(values?.volumeAvailableCapacityForImportantUsage ?? 0)
    }
}

enum Memory {
    /// Сколько приложение ещё может занять, прежде чем iOS его закроет.
    static var available: Int {
        #if os(macOS)
        4_000_000_000   // только для PipelineTest
        #else
        Int(os_proc_available_memory())
        #endif
    }

    static var footprint: Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }
}

extension Int {
    var megabytes: String {
        self >= 1_000_000_000 ? String(format: "%.1f ГБ", Double(self) / 1e9) : "\(self / 1_000_000) МБ"
    }
}

extension Double {
    /// 754.2 → «12:34», 3754 → «1:02:34»
    var clock: String {
        guard isFinite, self >= 0 else { return "—" }
        let s = Int(self)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}

extension ProcessInfo.ThermalState {
    var title: String {
        switch self {
        case .nominal: "нормальный"
        case .fair: "тёплый"
        case .serious: "горячий"
        case .critical: "перегрев"
        @unknown default: "неизвестно"
        }
    }
    var color: Color {
        switch self {
        case .nominal: .green
        case .fair: .yellow
        case .serious: .orange
        default: .red
        }
    }
}

/// Журнал обработки. Смотрится и копируется прямо в приложении.
final class RunLog: @unchecked Sendable {
    static let shared = RunLog()
    private let lock = NSLock()
    private var lines: [String]
    private let key = "runLog"

    private init() { lines = UserDefaults.standard.stringArray(forKey: key) ?? [] }

    func add(_ text: String) {
        let time = Date().formatted(.dateTime.hour().minute().second())
        lock.lock(); defer { lock.unlock() }
        lines.append("\(time)  \(text)")
        if lines.count > 1500 { lines.removeFirst(lines.count - 1500) }
        UserDefaults.standard.set(lines, forKey: key)
    }
    var text: String { lock.lock(); defer { lock.unlock() }; return lines.joined(separator: "\n") }
    func clear() {
        lock.lock(); defer { lock.unlock() }
        lines = []
        UserDefaults.standard.removeObject(forKey: key)
    }
}
