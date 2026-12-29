import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

@main struct ShareImageTests {
    static func main() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let color = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data:nil,width:8,height:8,bitsPerComponent:8,bytesPerRow:32,space:color,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0, green: 1, blue: 0.2, alpha: 1))
        ctx.fill(CGRect(x:0,y:0,width:8,height:8))
        let image = ctx.makeImage()!
        func write(_ name: String, type: UTType) -> URL {
            let url = dir.appendingPathComponent(name)
            let dst = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(dst,image,nil)
            precondition(CGImageDestinationFinalize(dst))
            return url
        }
        let png = write("image.png", type: .png)
        let jpg = write("image2.png", type: .jpeg)
        let plist = dir.appendingPathComponent("screenshot.png")
        try PropertyListSerialization.data(fromPropertyList: ["$archiver": "NSKeyedArchiver", "UIImage": try Data(contentsOf: png)], format: .binary, options: 0).write(to: plist)
        let archive = try TSShareImage.isArchive(plist); precondition(archive)
        do { try TSShareImage.verifyHeader(plist, type: .png); fatalError("accepted wrapped PNG archive header") } catch {}
        let before = try Data(contentsOf: png)
        let pngName = try TSShareImage.filename(png); precondition(pngName == "image.png")
        let jpgName = try TSShareImage.filename(jpg); precondition(jpgName == "image2.jpeg" || jpgName == "image2.jpg")
        let after = try Data(contentsOf: png); precondition(after == before)
        do { _ = try TSShareImage.filename(plist); fatalError("accepted bplist as image") } catch {}
        let candidates = TSShareImage.candidates(["com.apple.private-screenshot-metadata", "public.data", UTType.png.identifier, UTType.jpeg.identifier, UTType.image.identifier])
        precondition(candidates == [UTType.png.identifier, UTType.jpeg.identifier, UTType.image.identifier])
        precondition(TSShareImage.isRasterName("screenshot.png"))
        precondition(!TSShareImage.isRasterName("document.txt"))
        precondition(TSShareImage.name("folder/测试.png", extension:"png") == "测试.png")
        print("PASS: private bplist rejection, actual PNG/JPEG format, original bytes, provider type filtering, safe names")
    }
}
