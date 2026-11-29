import Foundation
import ImageIO

/// 小红书的原图里带着一段它自己写进去的说明：EXIF 的 ImageDescription、IPTC 的 Caption、XMP 的 dc:description，
/// 内容是「{"capa_image_quality…":"10240","DeviceModel":"iPhone17,3"}」这样的内部数据。
/// 存进相册后它会显示成照片的「说明」，所以保存前去掉。
/// 只改元数据，图片本身不重新压缩（CGImageDestinationCopyImageSource）。
/// 这种格式改不了元数据时原样返回：不为了去掉说明而把原图重新编码
enum ImageNotes {
    enum Outcome {
        /// 本来就没有说明
        case none
        /// 去掉了，这是新文件
        case cleaned(URL)
        /// 有说明但去不掉（这种格式不支持只改元数据）
        case stuck
    }

    /// 说明类的字段。前三个是直接按名字找，后面按「图片属性」找（系统可能把它们归到别的名字下面）
    private static let paths = ["dc:description", "tiff:ImageDescription", "exif:UserComment"]
    private static let properties: [(CFString, CFString)] = [
        (kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFImageDescription),
        (kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCCaptionAbstract),
        (kCGImagePropertyExifDictionary, kCGImagePropertyExifUserComment),
    ]

    static func strip(_ file: URL, in dir: URL) -> Outcome {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let type = CGImageSourceGetType(source),
              let old = CGImageSourceCopyMetadataAtIndex(source, 0, nil),
              let meta = CGImageMetadataCreateMutableCopy(old) else { return .none }
        var targets = paths
        for (dictionary, key) in properties {
            if let tag = CGImageMetadataCopyTagMatchingImageProperty(meta, dictionary, key),
               let prefix = CGImageMetadataTagCopyPrefix(tag), let name = CGImageMetadataTagCopyName(tag) {
                let path = (prefix as String) + ":" + (name as String)
                if !targets.contains(path) { targets.append(path) }
            }
        }
        var removed = false
        for path in targets where CGImageMetadataCopyTagWithPath(meta, nil, path as CFString) != nil {
            if CGImageMetadataRemoveTagWithPath(meta, nil, path as CFString) { removed = true }
        }
        guard removed else { return .none }

        let out = dir.appendingPathComponent("clean-" + file.lastPathComponent)
        try? FileManager.default.removeItem(at: out)
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, type, 1, nil) else { return .stuck }
        let options: [CFString: Any] = [kCGImageDestinationMetadata: meta, kCGImageDestinationMergeMetadata: false]
        guard CGImageDestinationCopyImageSource(dest, source, options as CFDictionary, nil),
              let size = try? out.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
            try? FileManager.default.removeItem(at: out)
            return .stuck
        }
        return .cleaned(out)
    }
}
