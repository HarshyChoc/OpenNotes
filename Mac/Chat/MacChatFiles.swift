import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The chat gateway accepts up to four JPEG/PNG images as evidence. Render each
/// document page locally, so attachments are inspectable and never become notes.
enum MacChatFiles {
    static let supported: [UTType] = [.image, .pdf, .plainText, .commaSeparatedText, .json,
                                      UTType(filenameExtension: "md") ?? .plainText]
    static let capacity = 4
    static let limitMessage = "Luna accepts up to four images or document pages per message. Choose a shorter file or remove an attachment."

    static func load(_ urls: [URL], available: Int) throws -> [Data] {
        var images = [Data]()
        for url in urls {
            try Task.checkCancellation()
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            let remaining = available - images.count
            guard remaining > 0 else { throw NotebookError.message(limitMessage) }
            let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey])
            guard properties.isRegularFile == true, let size = properties.fileSize, size <= 32_000_000 else {
                throw NotebookError.message("Select a local file under 32 MB.")
            }
            if properties.contentType?.conforms(to: .image) == true {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let page = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 2000
                      ] as CFDictionary) else { throw NotebookError.message("Couldn’t read \(url.lastPathComponent).") }
                images.append(try encode(page))
            } else if properties.contentType?.conforms(to: .pdf) == true {
                guard let pdf = CGPDFDocument(url as CFURL), pdf.isUnlocked, pdf.numberOfPages > 0 else {
                    throw NotebookError.message("Choose a PDF that opens without a password.")
                }
                guard pdf.numberOfPages <= remaining else { throw NotebookError.message(limitMessage) }
                for i in 1...pdf.numberOfPages {
                    guard let page = pdf.page(at: i) else { throw NotebookError.message("Couldn’t read page \(i).") }
                    var size = page.getBoxRect(.cropBox).size
                    if page.rotationAngle % 180 != 0 { size = CGSize(width: size.height, height: size.width) }
                    let scale = 2000 / max(1, size.width, size.height)
                    let rect = CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale).integral
                    let canvas = try background(rect)
                    canvas.concatenate(page.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
                    canvas.drawPDFPage(page)
                    images.append(try encode(canvas.makeImage()))
                }
            } else {
                guard size <= 256_000,
                      let text = try? String(contentsOf: url, encoding: .utf8),
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !text.contains("\0") else {
                    throw NotebookError.message("Choose a nonempty UTF-8 text file, PDF or image.")
                }
                let font = CTFontCreateWithName("Menlo" as CFString, 25, nil)
                let content = NSAttributedString(string: text, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font
                ])
                let framesetter = CTFramesetterCreateWithAttributedString(content)
                let rect = CGRect(x: 0, y: 0, width: 1536, height: 2000)
                let path = CGPath(rect: rect.insetBy(dx: 72, dy: 72), transform: nil)
                var offset = 0
                while offset < content.length {
                    guard images.count < available else { throw NotebookError.message(limitMessage) }
                    let frame = CTFramesetterCreateFrame(framesetter, CFRangeMake(offset, 0), path, nil)
                    let range = CTFrameGetVisibleStringRange(frame)
                    guard range.length > 0 else { throw NotebookError.message("Couldn’t lay out \(url.lastPathComponent).") }
                    let canvas = try background(rect)
                    CTFrameDraw(frame, canvas)
                    images.append(try encode(canvas.makeImage()))
                    offset += range.length
                }
            }
        }
        return images
    }

    private static func background(_ rect: CGRect) throws -> CGContext {
        guard rect.width > 0, rect.height > 0, rect.width <= 2001, rect.height <= 2001,
              let canvas = CGContext(data: nil, width: Int(rect.width), height: Int(rect.height),
                                     bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw NotebookError.message("Couldn’t render this page.")
        }
        canvas.setFillColor(gray: 1, alpha: 1)
        canvas.fill(rect)
        canvas.setFillColor(gray: 0, alpha: 1)
        return canvas
    }

    private static func encode(_ image: CGImage?) throws -> Data {
        if let image {
            for quality in [0.88, 0.68, 0.48] {
                let data = NSMutableData()
                guard let target = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { break }
                CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
                if CGImageDestinationFinalize(target), data.length <= 3_000_000 { return data as Data }
            }
        }
        throw NotebookError.message("Couldn’t fit this page into Luna’s 3 MB image limit.")
    }
}
