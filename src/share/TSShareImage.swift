// 分享图像按实际编码确定类型，避免把截图编辑器的私有归档当作图片发送。
import Foundation
import UniformTypeIdentifiers
import ImageIO

enum TSShareImage {
    static let encodedTypes = Set(CGImageSourceCopyTypeIdentifiers() as? [String] ?? [])

    static func candidates(_ identifiers: [String]) -> [String] {
        let concrete = identifiers.filter { encodedTypes.contains($0) && UTType($0)?.conforms(to: .image) == true }
        return concrete + (identifiers.contains(UTType.image.identifier) ? [UTType.image.identifier] : [])
    }

    static func isRasterName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension
        guard let type = UTType(filenameExtension: ext) else { return false }
        return encodedTypes.contains(type.identifier) && type.conforms(to: .image)
    }

    static func isArchive(_ url: URL) throws -> Bool {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try file.read(upToCount: 8) == Data("bplist00".utf8)
    }

    // ImageIO 也能识别封装图像的 UIImage 二进制归档，不能据此把归档作为 PNG 发送。
    static func verifyHeader(_ url: URL, type: UTType) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let head = try file.read(upToCount: 16) ?? Data()
        let png = Data([137, 80, 78, 71, 13, 10, 26, 10])
        guard !head.starts(with: Data("bplist00".utf8)), !head.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        let valid: Bool
        switch type.identifier {
        case UTType.png.identifier:
            let end = try file.seekToEnd()
            guard end >= 20 else { throw CocoaError(.fileReadCorruptFile) }
            try file.seek(toOffset: end - 12)
            let tail = try file.read(upToCount: 12) ?? Data()
            valid = head.starts(with: png) && tail == Data([0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130])
        case UTType.jpeg.identifier:
            valid = head.starts(with: Data([255, 216, 255]))
        case UTType.gif.identifier:
            valid = head.starts(with: Data("GIF87a".utf8)) || head.starts(with: Data("GIF89a".utf8))
        case UTType.tiff.identifier:
            valid = head.starts(with: Data([73, 73, 42, 0])) || head.starts(with: Data([77, 77, 0, 42]))
        case UTType.bmp.identifier:
            valid = head.starts(with: Data("BM".utf8))
        case "org.webmproject.webp":
            valid = head.count >= 12 && head.prefix(4) == Data("RIFF".utf8) && head.dropFirst(8).prefix(4) == Data("WEBP".utf8)
        case UTType.heic.identifier, UTType.heif.identifier, "public.avif", "public.heics", "public.heifs":
            valid = head.count >= 12 && head.dropFirst(4).prefix(4) == Data("ftyp".utf8)
        default:
            // 其他 ImageIO 支持的普通图像格式仍须完成下方识别与尺寸校验。
            valid = true
        }
        guard valid else { throw CocoaError(.fileReadCorruptFile) }
    }

    // 仅从文件解析编码及尺寸；不解压整张图片，也不修改原始图像字节。
    static func filename(_ url: URL) throws -> String {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let id = CGImageSourceGetType(source) as String?, let type = UTType(id),
              type.conforms(to: .image), let ext = type.preferredFilenameExtension,
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber, width.intValue > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber, height.intValue > 0,
              CGImageSourceGetStatus(source) == .statusComplete else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try verifyHeader(url, type: type)
        if UTType(filenameExtension: url.pathExtension)?.identifier == id {
            return url.lastPathComponent
        }
        return name(url.lastPathComponent, extension: ext)
    }

    // 建议文件名只作名称使用，不允许携带任何目录信息。
    static func name(_ suggested: String?, extension ext: String) -> String {
        let basename = ((suggested ?? "") as NSString).lastPathComponent
        let stem = (basename as NSString).deletingPathExtension
        if stem.isEmpty || stem == "." || stem == ".." || stem.utf8.contains(0) || stem.utf8.count > 240 {
            return "Image.\(ext)"
        }
        return "\(stem).\(ext)"
    }
}
