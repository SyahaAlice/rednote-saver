import Foundation

/// 解析逻辑与 phone/dl.py、diag.py 以及 tools/parse_proto.py 一一对应
enum NoteParser {
    /// 跟随短链时用的手机 UA（与 dl.py 相同）
    static let mobileUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    /// 请求笔记页时的请求头，与 yt-dlp 默认请求头一致（dl.py 在手机上就是这样拿到笔记数据的）
    static let pageHeaders: [String: String] = [
        "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
            + "(KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36",
        "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
        "Accept-Language": "en-us,en;q=0.5",
        "Sec-Fetch-Mode": "navigate",
    ]

    /// 原图 / 原片的服务器。几个服务器给的是同一个文件（大小一模一样，2026-12 核对过），只是 CDN 不同：
    /// bd 是小红书自己的，其余走 Akamai。有的地区连不上某一个，就按顺序换下一个，清晰度不变
    static let origImageHosts = ["sns-img-bd.xhscdn.com", "sns-img-hw.xhscdn.com", "sns-img-al.xhscdn.com", "sns-img-qc.xhscdn.com"]
    static let origVideoHosts = ["sns-video-bd.xhscdn.com", "sns-video-hw.xhscdn.com", "sns-video-al.xhscdn.com", "sns-video-qc.xhscdn.com"]
    static func originals(_ hosts: [String], _ path: String) -> [URL] {
        path.isEmpty ? [] : hosts.compactMap { URL(string: "https://\($0)/" + path) }
    }
    /// 小红书图片服务器的格式转换（原图转 JPEG / PNG，分辨率不变；借鉴自 XHS-Downloader）
    static let convertBase = "https://ci.xiaohongshu.com/"

    // MARK: - 链接处理

    /// 从分享文案里抠出第一个网址
    static func extractURL(_ text: String) -> URL? {
        guard let r = text.range(of: #"https?://[^\s，。！]+"#, options: .regularExpression) else { return nil }
        return URL(string: String(text[r]))
    }

    /// 从链接（含 rednote 登录页的 redirectPath）里取出笔记 ID 和 xsec_token
    static func noteRef(_ url: URL) -> (id: String, token: String)? {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        if let redirect = comps.queryItems?.first(where: { $0.name == "redirectPath" })?.value,
           let inner = URLComponents(string: redirect) {
            comps = inner
        }
        let path = comps.path
        guard let r = path.range(of: #"/(explore|discovery/item)/[0-9a-f]+"#, options: .regularExpression) else {
            return nil
        }
        let id = String(path[r].split(separator: "/").last ?? "")
        let token = comps.queryItems?.first(where: { $0.name == "xsec_token" })?.value ?? ""
        return id.isEmpty ? nil : (id, token)
    }

    /// 手动一跳一跳地跟短链跳转，在被带去 rednote 登录页之前把笔记 ID 截下来
    static func resolve(_ start: URL) async throws -> (id: String, token: String) {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let stopper = NoRedirect()
        var url = start
        for _ in 0..<8 {
            if let ref = noteRef(url) { return ref }
            var req = URLRequest(url: url, timeoutInterval: 15)
            req.setValue(mobileUA, forHTTPHeaderField: "User-Agent")
            let (_, resp) = try await session.data(for: req, delegate: stopper)
            guard let http = resp as? HTTPURLResponse, (300..<400).contains(http.statusCode),
                  let loc = http.value(forHTTPHeaderField: "Location"),
                  let next = URL(string: loc, relativeTo: url)?.absoluteURL else { break }
            url = next
        }
        throw XHSError("链接里找不到笔记 ID：\(url.absoluteString)")
    }

    static func pageURL(id: String, token: String) -> URL {
        var c = URLComponents(string: "https://www.xiaohongshu.com/discovery/item/\(id)")!
        if !token.isEmpty {
            c.queryItems = [URLQueryItem(name: "xsec_token", value: token),
                            URLQueryItem(name: "xsec_source", value: "app_share")]
        }
        return c.url!
    }

    // MARK: - 解析网页

    static func isXHS(_ url: URL) -> Bool {
        CookiePool.site(of: url.host ?? "") == "xiaohongshu.com"
    }

    /// cookieFile 为 nil 表示游客。landed：填上笔记页最后落在哪个网址（跟完跳转后；解析失败也会填），
    /// 用来判断这里是国内站还是 rednote
    static func parse(url: URL, cookieFile: URL?, landed: Box<URL>? = nil) async throws -> ParsedNote {
        let ref = try await resolve(url)
        let config = URLSessionConfiguration.ephemeral
        if let cookieFile, let jar = config.httpCookieStorage {
            for c in CookiePool.httpCookies(from: cookieFile) { jar.setCookie(c) }
        }
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        var req = URLRequest(url: pageURL(id: ref.id, token: ref.token), timeoutInterval: 20)
        for (k, v) in pageHeaders { req.setValue(v, forHTTPHeaderField: k) }
        let (data, resp) = try await session.data(for: req)
        landed?.value = resp.url
        let html = String(decoding: data, as: UTF8.self)
        var note = try parse(html: html, noteID: ref.id)
        // 原片的大小网页数据里没有：问一下服务器（只要文件头，不下载），写进预览页的「原片」那一项
        if let first = note.qualities.first, first.height == 0, first.label == "原片",
           let url = note.items.first?.original.first {
            var head = URLRequest(url: url, timeoutInterval: 8)
            head.httpMethod = "HEAD"
            head.setValue("https://www.xiaohongshu.com/", forHTTPHeaderField: "Referer")
            if let (_, resp) = try? await session.data(for: head), resp.expectedContentLength > 0 {
                let size = ByteCountFormatter.string(fromByteCount: resp.expectedContentLength, countStyle: .file)
                note.qualities[0] = VideoQuality(height: 0, label: "原片（" + size + "）")
            }
        }
        // 小红书号（redId）不在笔记数据里，要去作者主页取；取不到就让用户在选相册时手动填
        if var author = note.author, let uid = author.ids.last {
            let token = userToken(html: html, noteID: ref.id)
            if let red = try? await fetchRedId(userID: uid, token: token, session: session), !red.isEmpty {
                author.primaryID = red
                author.ids.insert(red, at: 0)
                note.author = author
            }
        }
        return note
    }

    /// 笔记数据里作者的 xsecToken（打开作者主页时带上）
    static func userToken(html: String, noteID: String) -> String? {
        guard let state = try? initialState(html),
              let map = (state["note"] as? [String: Any])?["noteDetailMap"] as? [String: Any],
              let note = (map[noteID] as? [String: Any])?["note"] as? [String: Any],
              let user = note["user"] as? [String: Any] else { return nil }
        return user["xsecToken"] as? String
    }

    /// 作者主页里的小红书号（游客也能看到）
    static func fetchRedId(userID: String, token: String?, session: URLSession) async throws -> String? {
        var c = URLComponents(string: "https://www.xiaohongshu.com/user/profile/\(userID)")!
        if let token, !token.isEmpty {
            c.queryItems = [URLQueryItem(name: "xsec_token", value: token),
                            URLQueryItem(name: "xsec_source", value: "pc_note")]
        }
        var req = URLRequest(url: c.url!, timeoutInterval: 15)
        for (k, v) in pageHeaders { req.setValue(v, forHTTPHeaderField: k) }
        let (data, _) = try await session.data(for: req)
        let html = String(decoding: data, as: UTF8.self)
        if let state = try? initialState(html),
           let page = (state["user"] as? [String: Any])?["userPageData"] as? [String: Any],
           let red = (page["basicInfo"] as? [String: Any])?["redId"] as? String {
            return red
        }
        // 兜底：直接在网页里找
        if let r = html.range(of: #""redId":"([^"]+)""#, options: .regularExpression) {
            return String(html[r].dropFirst("\"redId\":\"".count).dropLast())
        }
        return nil
    }

    /// 读出 window.__INITIAL_STATE__ 并转成 JSON（替换 undefined、new Set/Map）
    static func initialState(_ html: String) throws -> [String: Any] {
        guard let start = html.range(of: #"window\.__INITIAL_STATE__\s*=\s*"#, options: .regularExpression),
              let end = html.range(of: "</script>", range: start.upperBound..<html.endIndex) else {
            throw XHSError("页面里没有笔记数据（可能被跳到了登录页或验证页）")
        }
        var s = String(html[start.upperBound..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasSuffix(";") { s.removeLast() }
        s = s.replacingOccurrences(of: #"\bundefined\b"#, with: "null", options: .regularExpression)
        s = s.replacingOccurrences(of: #"new (Set|Map)\(\)"#, with: "[]", options: .regularExpression)
        s = s.replacingOccurrences(of: #"new (?:Set|Map)\((\[.*?\])\)"#, with: "$1", options: .regularExpression)
        guard let obj = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] else {
            throw XHSError("笔记数据解析失败")
        }
        return obj
    }

    static func https(_ s: String?) -> URL? {
        guard var s, !s.isEmpty else { return nil }
        if s.hasPrefix("http://") { s = "https://" + String(s.dropFirst("http://".count)) }
        return URL(string: s)
    }

    /// 照片合成的幻灯片视频。不能只看原片地址：地址的写法各地存储不一样（slides_simulate_post/…、
    /// oss-sg/slides_simulate_post/…，还会有别的），已经因为这个漏认过两回。几个标记有一个对上就算：
    /// - 视频的业务类型是 407（普通视频是 110 之类），封面帧的路径也是 frame/407/… 或 frame/51/407/…
    /// - 原片地址里有 slides_simulate
    /// - imageList 里有两张以上照片（普通视频笔记只有一张封面）
    static func isSlideshow(_ video: [String: Any], photoCount: Int) -> Bool {
        guard photoCount > 0 else { return false }
        if photoCount >= 2 { return true }
        let key = (video["consumer"] as? [String: Any])?["originVideoKey"] as? String ?? ""
        if key.contains("slides_simulate") { return true }
        let biz = ((video["media"] as? [String: Any])?["video"] as? [String: Any])?["bizName"]
        if (biz as? NSNumber)?.intValue == 407 || (biz as? String) == "407" { return true }
        let image = video["image"] as? [String: Any] ?? [:]
        return ["thumbnailFileid", "firstFrameFileid"].contains {
            (image[$0] as? String ?? "").range(of: #"^frame/(\d+/)?407/"#, options: .regularExpression) != nil
        }
    }

    /// 照片在图片服务器上的标识。一般在 fileId 里；有的地区 fileId 是空的，就从网页图地址里取：
    /// http://域名/时间/校验串/notes_pre_post/1040g…!nd_dft_… → notes_pre_post/1040g…
    static func fileID(_ img: [String: Any]) -> String? {
        if let fid = img["fileId"] as? String, !fid.isEmpty { return fid }
        for key in ["urlDefault", "urlPre", "url"] {
            guard let s = img[key] as? String, let u = URL(string: s) else { continue }
            let parts = u.path.split(separator: "/").map(String.init)
            guard parts.count >= 3, parts[0].allSatisfy(\.isNumber) else { continue }
            let id = parts.dropFirst(2).joined(separator: "/").components(separatedBy: "!")[0]
            if !id.isEmpty { return id }
        }
        return nil
    }

    static func parse(html: String, noteID: String) throws -> ParsedNote {
        let state = try initialState(html)
        let map = (state["note"] as? [String: Any])?["noteDetailMap"] as? [String: Any]
        guard let note = (map?[noteID] as? [String: Any])?["note"] as? [String: Any], !note.isEmpty else {
            throw XHSError("页面里没有这篇笔记的数据（笔记可能已删除、设了权限，或者需要登录）")
        }
        let type = note["type"] as? String ?? ""
        var items: [NoteMedia] = []
        var qualities: [VideoQuality] = []

        // 有一种笔记登记的类型是「视频」，其实是照片：小红书把几张照片自动合成了一段幻灯片视频，
        // 照片本身还在 imageList 里。这种按照片存，不存那段合成的视频
        let videoInfo = note["video"] as? [String: Any] ?? [:]
        let photos = (note["imageList"] as? [[String: Any]] ?? []).filter { fileID($0) != nil }
        let slideshow = type == "video" && isSlideshow(videoInfo, photoCount: photos.count)

        if type == "video" && !slideshow {
            let video = videoInfo
            // 原片（游客能拿到的 H.264 原视频），几个服务器按顺序试
            let original = originals(origVideoHosts, (video["consumer"] as? [String: Any])?["originVideoKey"] as? String ?? "")
            let streams = ((video["media"] as? [String: Any])?["stream"] as? [String: Any]) ?? [:]
            let all = streams.values.compactMap { $0 as? [[String: Any]] }.flatMap { $0 }
            let h264 = all.filter { ($0["videoCodec"] as? String ?? "").hasPrefix("h264") }
            var fallback: [URL] = []
            for s in (h264.isEmpty ? all : h264) {
                if let u = https(s["masterUrl"] as? String) { fallback.append(u) }
                for b in s["backupUrls"] as? [String] ?? [] { if let u = https(b) { fallback.append(u) } }
            }
            if original.isEmpty && fallback.isEmpty { throw XHSError("没找到视频地址") }
            var item = NoteMedia(kind: .video, original: original, fallback: fallback)
            // 转码出来的各档，预览页里可以选（默认还是原片）。按画面短边分档；
            // 同一档里 H.264 在前、码率高的在前。AV1 相册放不了，只有没别的编码时才列
            var tiers: [Int: [(rank: Int, bitrate: Int, size: Int64, urls: [URL])]] = [:]
            for s in all {
                let w = (s["width"] as? NSNumber)?.intValue ?? 0, h = (s["height"] as? NSNumber)?.intValue ?? 0
                guard w > 0, h > 0 else { continue }
                var urls: [URL] = []
                if let u = https(s["masterUrl"] as? String) { urls.append(u) }
                for b in s["backupUrls"] as? [String] ?? [] { if let u = https(b) { urls.append(u) } }
                guard !urls.isEmpty else { continue }
                let codec = s["videoCodec"] as? String ?? ""
                let rank = codec.hasPrefix("h264") ? 0 : (codec.hasPrefix("hevc") || codec.hasPrefix("h265")) ? 1 : 2
                tiers[min(w, h), default: []].append((rank, (s["videoBitrate"] as? NSNumber)?.intValue ?? 0,
                                                      (s["size"] as? NSNumber)?.int64Value ?? 0, urls))
            }
            if tiers.values.contains(where: { $0.contains { $0.rank < 2 } }) {
                tiers = tiers.mapValues { $0.filter { $0.rank < 2 } }.filter { !$0.value.isEmpty }
            }
            var options: [VideoQuality] = []
            for height in tiers.keys.sorted(by: >) {
                let list = (tiers[height] ?? []).sorted { ($0.rank, -$0.bitrate) < ($1.rank, -$1.bitrate) }
                item.byHeight[height] = list.flatMap { $0.urls }
                let size = list.first?.size ?? 0
                let sizeText = size > 0 ? "（" + ByteCountFormatter.string(fromByteCount: size, countStyle: .file) + "）" : ""
                options.append(VideoQuality(height: height, label: "\(height)p" + sizeText))
            }
            if original.isEmpty {
                // 没有原片：首选就是 fallback 里的那些，不单独列最高的一档
                if let top = options.first {
                    options[0] = VideoQuality(height: 0, label: "最高（\(top.height)p）")
                }
            } else {
                options.insert(VideoQuality(height: 0, label: "原片"), at: 0)
            }
            if options.count > 1 { qualities = options }
            // 预览用视频封面（笔记的第一张图）
            item.preview = https((note["imageList"] as? [[String: Any]])?.first?["urlDefault"] as? String)
            items.append(item)
        } else {
            let format = Prefs.imageFormat
            for img in note["imageList"] as? [[String: Any]] ?? [] {
                let fid = fileID(img) ?? ""
                let heic = originals(origImageHosts, fid)                                    // 原图，通常是 HEIC
                let jpeg = fid.isEmpty ? nil : URL(string: convertBase + fid + "?imageView2/2/format/jpeg")
                let png = fid.isEmpty ? nil : URL(string: convertBase + fid + "?imageView2/2/format/png")
                let web = https(img["urlDefault"] as? String)                                // 网页压缩图，最后的退路
                let original: [URL], fallback: [URL]
                switch format {
                case .heic: (original, fallback) = (heic, [jpeg, web].compactMap { $0 })
                case .jpeg: (original, fallback) = ([jpeg].compactMap { $0 }, heic + [web].compactMap { $0 })
                case .png: (original, fallback) = ([png].compactMap { $0 }, [jpeg, web].compactMap { $0 })
                }
                var item = NoteMedia(kind: .image, original: original, fallback: fallback)
                item.preview = web  // 预览用网页压缩图，不用下载原图
                if img["livePhoto"] as? Bool == true,
                   let h = ((img["stream"] as? [String: Any])?["h264"] as? [[String: Any]])?.first,
                   let master = https(h["masterUrl"] as? String) {
                    item.kind = .live
                    item.liveVideoURLs = [master] + (h["backupUrls"] as? [String] ?? []).compactMap { https($0) }
                }
                if !(original.isEmpty && fallback.isEmpty) { items.append(item) }
            }
            if items.isEmpty { throw XHSError("这篇笔记里没找到图片") }
        }
        var author: Author?
        if let user = note["user"] as? [String: Any], let uid = user["userId"] as? String, !uid.isEmpty {
            // primaryID 先留空：相册名要用小红书号（不是用户 ID），由 parse(url:) 去作者主页补上
            author = Author(name: user["nickname"] as? String ?? "", primaryID: "", ids: [uid], idLabel: "小红书号")
        }
        let published = (note["time"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
        let title = (note["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? note["desc"] as? String ?? ""
        var parsed = ParsedNote(platform: "小红书", id: noteID, title: title, items: items,
                                author: author, published: published)
        parsed.qualities = qualities
        if type == "video" {
            let key = (videoInfo["consumer"] as? [String: Any])?["originVideoKey"] as? String ?? ""
            let biz = ((videoInfo["media"] as? [String: Any])?["video"] as? [String: Any])?["bizName"].map { "\($0)" } ?? "无"
            let keyDir = key.split(separator: "/").dropLast().joined(separator: "/")
            let keyText = key.isEmpty ? "数据里没有原片地址" : keyDir.isEmpty ? "有原片地址" : "有原片地址（目录 \(keyDir)）"
            parsed.diagnosis = "笔记类型 video，\(keyText)，业务类型 \(biz)，"
                + "照片 \(photos.count) 张 → " + (slideshow ? "按照片合成的幻灯片处理，存照片" : "按视频处理")
        }
        return parsed
    }
}

/// 拦下重定向，让 resolve() 自己读 Location
final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
