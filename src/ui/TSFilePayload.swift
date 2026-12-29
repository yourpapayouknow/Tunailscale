// 文件选择器和分享扩展共用的暂存、压缩及容量检查。
import Foundation

extension TSFileTransfer {
    // 对总字节数做饱和加法。
    nonisolated static func sz(_ sizes: [Int64]) -> Int64 {
        sizes.reduce(0) { total, bytes in
            guard bytes >= 0, bytes <= Int64.max - total else { return .max }
            return total + bytes
        }
    }

    // 写入前检查目标卷可用容量，实际写入错误由调用方处理。
    nonisolated static func spc(_ bytes: Int64, at folder: URL) throws {
        let volume = try folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let free = volume.volumeAvailableCapacityForImportantUsage ?? volume.volumeAvailableCapacity.map(Int64.init)
        if bytes == .max || (free.map { $0 < bytes } ?? false) {
            throw TSShareState.failure("可用空间不足")
        }
    }

    // 读取普通文件长度，不跟随符号链接。
    nonisolated static func bts(_ url: URL) throws -> Int64 {
        guard url.isFileURL else { throw TSShareState.failure("请选择本地文件") }
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? NSNumber else { throw TSShareState.failure("文件类型不支持") }
        return size.int64Value
    }

    // 拒绝递归包含目标目录的文件夹、符号链接和特殊文件。
    nonisolated private static func fldsz(_ source: URL, excluding destination: URL) throws -> Int64 {
        let root = source.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard !destination.resolvingSymlinksInPath().standardizedFileURL.pathComponents.starts(with: root) else {
            throw TSShareState.failure("无法发送暂存目录")
        }
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey]
        var failure: Error?
        guard let entries = FileManager.default.enumerator(at: source, includingPropertiesForKeys: keys, errorHandler: { _, error in
            failure = error
            return false
        }) else { throw TSShareState.failure("无法读取文件夹") }
        var total: Int64 = 0
        let fields = Set(keys)
        for case let file as URL in entries {
            try Task.checkCancellation()
            let values = try file.resourceValues(forKeys: fields)
            guard values.isSymbolicLink != true else { throw TSShareState.failure("文件夹含符号链接") }
            if values.isDirectory == true { continue }
            guard values.isRegularFile == true, let size = values.fileSize else { throw TSShareState.failure("文件类型不支持") }
            total = sz([total, Int64(size)])
        }
        if let failure { throw failure }
        return total
    }

    // 计算普通文件或整棵目录所需的字节数。
    nonisolated private static func inf(_ source: URL, into destination: URL) throws -> (folder: Bool, bytes: Int64) {
        guard source.isFileURL else { throw TSShareState.failure("请选择本地文件") }
        if try FileManager.default.attributesOfItem(atPath: source.path)[.type] as? FileAttributeType == .typeDirectory {
            return (true, try fldsz(source, excluding: destination))
        }
        return (false, try bts(source))
    }

    // 在安全作用域内完成读取，单独选中的文件夹直接生成 ZIP。
    nonisolated static func stage(_ source: URL, in folder: URL, zipIn workspace: URL? = nil, name: String? = nil) throws -> URL {
        try Task.checkCancellation()
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        let item = try inf(source, into: workspace ?? folder)
        if item.folder, let workspace { return try zipdir(source, bytes: item.bytes, in: workspace) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try spc(item.bytes, at: folder)
        try Task.checkCancellation()
        return try plc(source, in: folder, move: false, name: name)
    }

    // 保留文件夹名，对超长名称使用短文件名。
    nonisolated private static func zipdir(_ folder: URL, bytes: Int64, in workspace: URL) throws -> URL {
        let name = folder.lastPathComponent + ".zip"
        let archive = name.utf8.count <= 255 ? name : "Taildrop.zip"
        try spc(bytes, at: workspace)
        return try zpfld(folder, to: workspace.appendingPathComponent(archive))
    }

    // 扩展暂存目录必须只包含本次选中的项目。
    nonisolated private static func chkstgd(_ sources: [URL], in folder: URL) throws {
        let fm = FileManager.default
        guard try fm.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType == .typeDirectory,
              sources.allSatisfy({ $0.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path }),
              Set(try fm.contentsOfDirectory(atPath: folder.path)) == Set(sources.map(\.lastPathComponent)) else {
            throw TSShareState.failure("分享文件已改变")
        }
    }

    // 主应用只暂存一次，扩展直接复用已暂存的文件。
    nonisolated static func pck(_ sources: [URL], in workspace: URL, staged: URL? = nil) throws -> URL {
        guard let first = sources.first else { throw TSShareState.failure("请选择文件") }
        try Task.checkCancellation()
        let folder = staged ?? workspace.appendingPathComponent("Taildrop", isDirectory: true)
        if let staged { try chkstgd(sources, in: staged) }
        if sources.count == 1 {
            if staged == nil { return try stage(first, in: folder, zipIn: workspace) }
            let item = try inf(first, into: workspace)
            return try item.folder ? zipdir(first, bytes: item.bytes, in: workspace) : first
        }
        let items = try staged == nil ? sources.map { try stage($0, in: folder) } : sources
        let bytes = try sz(items.map { try inf($0, into: workspace).bytes })
        try spc(bytes, at: workspace)
        let name = "Taildrop-\(Int(Date().timeIntervalSince1970)).zip"
        let zip = try zpfld(folder, to: workspace.appendingPathComponent(name))
        if staged == nil { try FileManager.default.removeItem(at: folder) }
        return zip
    }

    // 在原生协调器回调结束前移走 ZIP 快照，避免再复制整个压缩包。
    nonisolated private static func zpfld(_ folder: URL, to zip: URL) throws -> URL {
        try Task.checkCancellation()
        var error: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &error) { snapshot in
            result = Result {
                try Task.checkCancellation()
                _ = try bts(snapshot)
                try FileManager.default.moveItem(at: snapshot, to: zip)
            }
        }
        if let error { throw error }
        guard let result else { throw TSShareState.failure("无法创建压缩包") }
        try result.get()
        // 只修正系统刚生成的 ZIP，不触碰用户选取的压缩包。
        let handle = try FileHandle(forUpdating: zip)
        defer { try? handle.close() }
        try TSZipNames(handle: handle, length: Int(bts(zip))).mark()
        return zip
    }

    // 分发副本和接收落盘均在重名时递增序号，不覆盖原文件。
    nonisolated static func plc(_ file: URL, in folder: URL, move: Bool, name: String? = nil) throws -> URL {
        let filename = name ?? file.lastPathComponent
        let named = URL(fileURLWithPath: filename)
        var candidate = folder.appendingPathComponent(filename)
        var index = 1
        while true {
            do {
                if move { try FileManager.default.moveItem(at: file, to: candidate) }
                else { try FileManager.default.copyItem(at: file, to: candidate) }
                return candidate
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError {
                let suffix = named.pathExtension.isEmpty ? "" : ".\(named.pathExtension)"
                candidate = folder.appendingPathComponent("\(named.deletingPathExtension().lastPathComponent) (\(index))\(suffix)")
                index += 1
            }
        }
    }
}

// 按 ZIP 中央目录定位文件头，仅更新非 ASCII 名称的 UTF-8 标志位。
private struct TSZipNames {
    let handle: FileHandle
    let length: Int
    private let invalid = TSShareState.failure("压缩包目录无效")

    // 仅读取目录和头部字段，避免加载文件正文。
    private func rd(_ offset: Int, _ count: Int) throws -> Data {
        guard offset >= 0, count >= 0, offset <= length - count else { throw invalid }
        try handle.seek(toOffset: UInt64(offset))
        guard let data = try handle.read(upToCount: count), data.count == count else { throw invalid }
        return data
    }

    // 按小端序读取普通 ZIP 和 ZIP64 的无符号字段。
    private func num(_ data: Data, _ offset: Int, _ width: Int = 2) throws -> Int {
        guard offset >= 0, offset <= data.count - width else { throw invalid }
        let raw = data[offset..<(offset + width)].reversed().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard let value = Int(exactly: raw) else { throw invalid }
        return value
    }

    // 系统生成的无注释 ZIP 在末尾记录中央目录位置。
    private func rng() throws -> Range<Int> {
        let tail = try rd(length - 22, 22)
        guard try num(tail, 0, 4) == 0x06054b50, try num(tail, 20) == 0 else { throw invalid }
        var offset = try num(tail, 16, 4)
        var size = try num(tail, 12, 4)
        if offset == 0xffffffff || size == 0xffffffff {
            let locator = try rd(length - 42, 20)
            guard try num(locator, 0, 4) == 0x07064b50 else { throw invalid }
            let record = try rd(num(locator, 8, 8), 56)
            guard try num(record, 0, 4) == 0x06064b50 else { throw invalid }
            offset = try num(record, 48, 8)
            size = try num(record, 40, 8)
        }
        guard offset <= length - 22 - size else { throw invalid }
        return offset..<(offset + size)
    }

    // ZIP64 扩展字段按原始大小、压缩大小、文件头偏移的顺序排列。
    private func lcl(_ entry: Data, extra: Int, size: Int) throws -> Int {
        let offset = try num(entry, 42, 4)
        if offset != 0xffffffff { return offset }
        let data = try rd(extra, size)
        var index = 0
        while index + 4 <= size {
            let end = try index + 4 + num(data, index + 2)
            guard end <= size else { throw invalid }
            if try num(data, index) == 1 {
                var field = index + 4
                if try num(entry, 24, 4) == 0xffffffff { field += 8 }
                if try num(entry, 20, 4) == 0xffffffff { field += 8 }
                guard field + 8 <= end else { throw invalid }
                return try num(data, field, 8)
            }
            index = end
        }
        throw invalid
    }

    // 保留其他通用标志，只改写位 11 所在的高字节。
    private func flag(_ byte: UInt8, at offset: Int) throws {
        guard byte & 8 == 0 else { return }
        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: Data([byte | 8]))
    }

    // 名称与本地头一致后同步两处编码声明。
    func mark() throws {
        let range = try rng()
        var pos = range.lowerBound
        while pos < range.upperBound {
            try Task.checkCancellation()
            let entry = try rd(pos, 46)
            guard try num(entry, 0, 4) == 0x02014b50 else { throw invalid }
            let count = try num(entry, 28), extra = try num(entry, 30)
            let next = try pos + 46 + count + extra + num(entry, 32)
            guard count > 0, next <= range.upperBound else { throw invalid }
            let name = try rd(pos + 46, count)
            if name.contains(where: { $0 > 127 }) {
                let offset = try lcl(entry, extra: pos + 46 + count, size: extra)
                guard offset <= range.lowerBound - 30 - count, String(data: name, encoding: .utf8) != nil else { throw invalid }
                let local = try rd(offset, 30)
                guard try num(local, 0, 4) == 0x04034b50, try num(local, 26) == count,
                      try rd(offset + 30, count) == name else { throw invalid }
                try flag(local[7], at: offset + 7)
                try flag(entry[9], at: pos + 9)
            }
            pos = next
        }
    }
}
