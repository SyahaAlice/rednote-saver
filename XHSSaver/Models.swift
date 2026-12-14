import Foundation

/// 出错时给用户看的中文说明。kind 是给程序看的分类：流程按它决定下一步，不用去猜说明文字
struct XHSError: LocalizedError {
    enum Kind {
        /// 普通失败
        case other
        /// 用户取消：不再提问、不算失败
        case cancelled
        /// 需要登录：SaveService 会提示「登录后重试」
        case needsLogin
    }

    let message: String
    let kind: Kind
    init(_ message: String, kind: Kind = .other) {
        self.message = message
        self.kind = kind
    }
    var errorDescription: String? { message }

    static let cancelled = XHSError("已取消", kind: .cancelled)
}

/// yt-dlp、gallery-dl 的报错是英文的，而且「要登录」「被风控拦了」「地区限制」常常都带着
/// 「Use --cookies…」这类提示或 401 这样的数字，不能看到就当成要登录。这里按说明文字分一下类
enum ErrorText {
    enum Category {
        /// 网站暂时拦下了请求（风控、请求太频繁），等一会儿再试就行，和登录无关
        case blocked
        /// 地区限制，或者作品已经删了
        case geo
        /// 要会员 / 购买才能看
        case premium
        /// 网站明确说要登录
        case login
        /// 解析成功了，下载文件时视频服务器拒绝（HTTP 403）。和账号无关，多半是所在地区 / 网络连不上那台服务器
        case forbidden
        case other
    }

    static func category(_ text: String) -> Category {
        let s = text.lowercased()
        func any(_ keys: [String]) -> Bool { keys.contains { s.contains($0) } }
        // 顺序有讲究：风控的报错里也可能有 401，会员的报错里也有「--cookies」提示
        if any(["please wait and try later", "blocked by server", "rejected by server", "http error 412",
                "precondition failed", "(352)", "too many requests", "http error 429", "rate limit", "风控"]) {
            return .blocked
        }
        if any(["geo-restrict", "geo restrict", "not available from your location", "not available in your country",
                "所在地区", "may be deleted"]) {
            return .geo
        }
        if any(["premium member", "premium members", "purchase", "大会员"]) { return .premium }
        if any(["only available for registered users", "login required", "log in", "sign in", "logged in",
                "--cookies", "http error 401", "需要登录", "请先登录"]) {
            return .login
        }
        if any(["unable to download video data", "http error 403"]) { return .forbidden }
        return .other
    }

    /// 不是登录问题的几类，换成一句中文说明；其它的原样返回 nil
    static func explain(_ text: String, site: String) -> String? {
        switch category(text) {
        case .blocked: return "\(site)暂时拦下了这次请求（风控或请求太频繁），不是登录问题。等一两分钟再点「重试」。"
        case .geo: return "\(site)说这个作品在你现在所在的地区看不了，或者已经删了。"
        case .premium: return "这个作品要会员或购买才能看完整版，账号没有权限时下载不了。"
        case .forbidden:
            return "\(site)的视频服务器拒绝了下载（HTTP 403），网站给的备用地址也都试过了。和登录无关，多半是现在所在地区或网络连不上这些服务器：稍后点「重试」，或换个网络再试。"
        case .login, .other: return nil
        }
    }
}

/// 预览页里视频清晰度的一档。height 是交回来的代号：0 = 首选（最高 / 原片），其它是画面高度
struct VideoQuality: Hashable {
    var height: Int
    var label: String
}

/// 作品里的一个媒体项
struct NoteMedia {
    enum Kind { case image, live, video }
    var kind: Kind
    /// 首选地址（原图 / 原片 / 最高清晰度）
    var original: [URL]
    /// 首选失败时的替代地址，使用前要先征得用户同意
    var fallback: [URL]
    /// 较低清晰度的地址（画面高度 → 地址）：用户在预览页选了那一档才用。只有解析时就拿到多档地址的视频有（小红书）
    var byHeight: [Int: [URL]] = [:]
    /// 实况图的动态视频地址（只有 kind == .live 时有）
    var liveVideoURLs: [URL] = []
    /// 已经下载好的本地文件（yt-dlp 下载的内容走这里，不再联网）
    var localFile: URL?
    /// 预览用的小图 / 视频封面地址（没有就用原图；视频没有就只显示图标）
    var preview: URL?
    /// 这一项在解析 / 下载阶段就已经失败（yt-dlp 多项帖子里的某一项）：保存时直接算作失败并显示这句说明
    var error: String?

    /// 用户选了某一档清晰度之后的样子：有那一档的地址就只用它（不再有替代版本），没有就不变
    func at(height: Int) -> NoteMedia {
        guard height > 0, let urls = byHeight[height], !urls.isEmpty else { return self }
        var item = self
        item.original = urls
        item.fallback = []
        return item
    }

    /// 这一项的下载直链（首选地址；实况图再加上它的动态视频）。还没解析出地址的项（yt-dlp 的占位）为空
    var directLinks: [URL] {
        var out = Array(original.prefix(1))
        if kind == .live { out += liveVideoURLs.prefix(1) }
        return out
    }
}

/// 下载页的两个入口
enum SaveMode {
    /// 快速保存：不预览、不选相册，链接里的内容全部保存，视频取最高清晰度
    case quick
    /// 解析：先预览（勾选、选清晰度），再选相册，然后保存
    case organize
    /// 只解析：不保存，只拿下载直链（快捷指令「获取下载直链」用）
    case links
}

/// 作者信息：昵称可能重复，ID 通常唯一。ids 里放这个平台上所有能用来识别作者的 ID
struct Author {
    var name: String
    /// 起相册名时用的 ID（用户在平台上看得到的那个）
    var primaryID: String
    /// 匹配已有相册时用的所有 ID
    var ids: [String]
    /// 起相册名时 ID 的叫法，例如「小红书号」「抖音号」
    var idLabel: String = "作者 ID"
}

/// 任何网站解析出来的统一结果
struct ParsedNote {
    var platform: String          // 显示用的平台名，例如「小红书」「抖音」
    var id: String
    var title: String
    var items: [NoteMedia]
    var author: Author?
    var published: Date?
    /// 下载时带的 Referer
    var referer: String = "https://www.xiaohongshu.com/"
    /// 解析器看到的、方便查问题的情况（只进「过程」）
    var diagnosis: String = ""
    /// 解析器自己建的临时目录（yt-dlp 下载的文件在这里），保存完删除
    var workDir: URL?
    /// 还没下载的作品（yt-dlp）：解析时只拿到标题、作者等信息，
    /// 预览、查重和选相册之后才调用它真正下载，返回的媒体项替换 items。
    /// 参数：用户在预览页选中的项（items 的下标；nil = 没有经过预览，按全部处理），
    /// 和选的视频清晰度（画面高度，0 = 最高）
    var fetch: (@MainActor (Set<Int>?, Int) async throws -> [NoteMedia])?
    /// 作者信息还要再补一步（抖音：抖音号要从作者主页读）。解析时已经开始在后台读，
    /// 放相册之前等它的结果；返回 nil = 没读到，作者信息不变
    var refineAuthor: (@MainActor () async -> Author?)?
    /// 视频可选的清晰度（画面高度，从高到低）。只有 yt-dlp 的作品有；少于两档就不用选
    var heights: [Int] = []
    /// yt-dlp 的作品：每种清晰度下每一项的下载直链（0 = 最高清晰度）
    var linksByHeight: [Int: [[URL]]] = [:]
    /// 解析时就拿到多档地址的作品（小红书）：预览页里列的清晰度，第一项是首选。空 = 按 heights 列
    var qualities: [VideoQuality] = []
    /// 预览页里默认不勾的项（items 的下标）
    var unselected: Set<Int> = []

    /// 预览页里可选的视频清晰度；少于两档就不用选
    var qualityOptions: [VideoQuality] {
        if !qualities.isEmpty { return qualities }
        guard heights.count > 1 else { return [] }
        return [VideoQuality(height: 0, label: "最高（\(heights[0])p）")]
            + heights.dropFirst().map { VideoQuality(height: $0, label: "\($0)p") }
    }

    /// 下载直链：selection 是选中的项（nil = 全部），height 是选的清晰度
    func links(selection: Set<Int>?, height: Int) -> [String] {
        let table = linksByHeight[height] ?? linksByHeight[0] ?? []
        var out: [String] = []
        for (i, item) in items.enumerated() where selection?.contains(i) ?? true {
            let own = item.at(height: height).directLinks
            let urls = own.isEmpty && i < table.count ? table[i] : own
            out += urls.map { $0.absoluteString }
        }
        return out
    }

    var historyKey: String { "\(platform):\(id)" }
}

/// 用户设置（UserDefaults）
enum Prefs {
    enum ImageFormat: String, CaseIterable, Identifiable {
        case heic, jpeg, png
        var id: String { rawValue }
        var title: String {
            switch self {
            case .heic: return "HEIC 原图（体积最小）"
            case .jpeg: return "JPEG（全尺寸）"
            case .png: return "PNG（无损，体积大）"
            }
        }
    }

    static let imageFormatKey = "imageFormat"
    /// 下载页「自动粘贴」开关：打开 App、切回来时把剪贴板里的新文字填进输入框
    static let autoPasteKey = "autoPaste"
    /// 下载页顶部的动画开不开（默认开）
    static let animationOnKey = "animationOn"
    static let usePublishDateKey = "usePublishDate"
    static let albumPrefixesKey = "albumPrefixes"

    /// 相册名里 ID 前面的写法（按用户习惯：小红书 xhs_、X x_@、Instagram ins_@、B 站 UID:）
    static let defaultPrefixes: [String: String] = [
        "小红书": "xhs_", "抖音": "dy_", "微博": "wb_", "快手": "ks_",
        "X": "x_@", "Instagram": "ins_@", "哔哩哔哩": "UID:",
    ]
    /// 设置页里列出来可以改前缀的平台（另外加上用户自己添加过的）
    static let builtinPlatforms = ["小红书", "抖音", "快手", "微博", "哔哩哔哩", "X", "Instagram"]
    static var prefixPlatforms: [String] {
        builtinPlatforms + albumPrefixes.keys.filter { !builtinPlatforms.contains($0) }.sorted()
    }

    // 相册命名模板：{用户名} {前缀} {ID}
    static let templateNormalKey = "albumTemplateNormal"
    static let templateDeletedKey = "albumTemplateDeleted"
    static let multiSeparatorKey = "albumMultiSeparator"
    static let defaultTemplateNormal = "{用户名}（{前缀}{ID}）"
    static let defaultTemplateDeleted = "{用户名}【{前缀}{ID}】"
    static let defaultMultiSeparator = "/"
    static var templateNormal: String { nonEmpty(templateNormalKey) ?? defaultTemplateNormal }
    static var templateDeleted: String { nonEmpty(templateDeletedKey) ?? defaultTemplateDeleted }
    static var multiSeparator: String { nonEmpty(multiSeparatorKey) ?? defaultMultiSeparator }
    private static func nonEmpty(_ key: String) -> String? {
        guard let s = UserDefaults.standard.string(forKey: key), !s.isEmpty else { return nil }
        return s
    }

    /// 没设置过的平台：中文名取小写拼音首字母（西瓜视频 → xgsp_），英文名取小写全名
    static func autoPrefix(for platform: String) -> String {
        if platform.unicodeScalars.allSatisfy({ $0.isASCII }) {
            return platform.lowercased().replacingOccurrences(of: " ", with: "") + "_"
        }
        let m = NSMutableString(string: platform) as CFMutableString
        CFStringTransform(m, nil, kCFStringTransformToLatin, false)
        CFStringTransform(m, nil, kCFStringTransformStripDiacritics, false)
        let initials = (m as String).split(separator: " ").compactMap { $0.first.map { String($0).lowercased() } }
        return initials.joined() + "_"
    }

    static var albumPrefixes: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: albumPrefixesKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: albumPrefixesKey) }
    }

    /// 没设置过的平台用「平台名_」
    static func idPrefix(for platform: String) -> String {
        albumPrefixes[platform] ?? defaultPrefixes[platform] ?? autoPrefix(for: platform)
    }

    static var imageFormat: ImageFormat {
        ImageFormat(rawValue: UserDefaults.standard.string(forKey: imageFormatKey) ?? "") ?? .heic
    }
    static var usePublishDate: Bool { UserDefaults.standard.bool(forKey: usePublishDateKey) }

    /// B 站视频的封面怎么处理
    enum BiliCover: String, CaseIterable, Identifiable {
        case withVideo, only, off
        var id: String { rawValue }
        var title: String {
            switch self {
            case .withVideo: return "和视频一起保存"
            case .only: return "只保存封面"
            case .off: return "解析但默认不保存"
            }
        }
    }
    static let biliCoverKey = "biliCover"
    /// 默认和视频一起保存
    static var biliCover: BiliCover {
        BiliCover(rawValue: UserDefaults.standard.string(forKey: biliCoverKey) ?? "") ?? .withVideo
    }

}

/// 下载记录：只记「平台:作品ID → 保存时间」，一万条也不到 1 MB；放在 App 内部数据里，不出现在「文件」App
