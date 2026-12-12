import Foundation
import Photos
import SwiftUI

/// 下载记录。两份文件：
/// - history.json（老的）：作品 → 最后一次保存的时间，只用来提醒「这个作品已经保存过」
/// - history-records.jsonl（新的）：每次保存一行，记下存进去的照片、作者、标题、链接、放进的相册。
///   「没放进相册的下载记录」页（ReclassifyView）用它。一行一条、只往后追加，存的时候不用把整个文件读一遍；
///   同一条记录后来补放进了相册，就再追加一行同样 id 的，读的时候后面的盖住前面的。
/// 以前保存的作品只有时间，没有照片和作者，那一页用不上
enum History {
    /// 一次保存的完整记录
    struct Record: Codable, Identifiable {
        var id = UUID()
        /// 和老记录一样的作品标识（平台:作品 ID）
        var key: String
        var date: Date
        var platform: String
        var title: String
        var link: String
        var authorName: String
        /// 起相册名用的 ID（小红书号、抖音号…）
        var authorID: String
        /// 匹配相册用的全部 ID
        var authorIDs: [String]
        var idLabel: String
        /// 存进相册的照片（系统给的标识，换手机、从备份恢复后会对不上）
        var assetIDs: [String]
        /// 放进的相册（没放就是空的）
        var albumID: String
        var albumTitle: String

        var author: Author {
            Author(name: authorName, primaryID: authorID, ids: authorIDs, idLabel: idLabel)
        }
    }

    private static var folder: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private static var file: URL { folder.appendingPathComponent("history.json") }
    private static var recordsFile: URL { folder.appendingPathComponent("history-records.jsonl") }

    /// 老的那份读一次就留在内存里：每次保存都要查，不用每次都读文件
    private static var cache: [String: Double]?

    private static func load() -> [String: Double] {
        if let cache { return cache }
        var d: [String: Double] = [:]
        if let data = try? Data(contentsOf: file),
           let decoded = try? JSONDecoder().decode([String: Double].self, from: data) {
            d = decoded
        }
        cache = d
        return d
    }

    static func savedDate(_ key: String) -> Date? {
        load()[key].map { Date(timeIntervalSince1970: $0) }
    }

    static func record(_ key: String) {
        var d = load()
        d[key] = Date().timeIntervalSince1970
        cache = d
        if let data = try? JSONEncoder().encode(d) { try? data.write(to: file, options: .atomic) }
    }

    /// 记一次保存的详细内容（追加一行）
    static func add(_ r: Record) {
        guard let line = try? JSONEncoder().encode(r) else { return }
        let data = line + Data("\n".utf8)
        if let handle = try? FileHandle(forWritingTo: recordsFile) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: recordsFile, options: .atomic)
        }
    }

    /// 全部详细记录，新的在前。同一个 id 出现多次时用最后写的那一份
    static func records() -> [Record] {
        guard let data = try? Data(contentsOf: recordsFile) else { return [] }
        let decoder = JSONDecoder()
        var byID: [UUID: Record] = [:]
        var order: [UUID] = []
        for line in data.split(separator: UInt8(ascii: "\n")) where !line.isEmpty {
            guard let r = try? decoder.decode(Record.self, from: Data(line)) else { continue }
            if byID[r.id] == nil { order.append(r.id) }
            byID[r.id] = r
        }
        return order.compactMap { byID[$0] }.sorted { $0.date > $1.date }
    }

    static var count: Int { load().count }

    /// 这个作者之前存过、现在还不在任何（自己建的）相册里的照片。
    /// 同一个平台、作者的 ID 有一个对得上就算；照片已经删掉的不算
    static func unplaced(platform: String, author: Author) -> [PHAsset] {
        let mine = Set(([author.primaryID] + author.ids).filter { !$0.isEmpty })
        guard !mine.isEmpty else { return [] }
        var ids: [String] = []
        for r in records() where r.platform == platform && !r.assetIDs.isEmpty {
            let theirs = Set(([r.authorID] + r.authorIDs).filter { !$0.isEmpty })
            if !theirs.isDisjoint(with: mine) { ids += r.assetIDs }
        }
        guard !ids.isEmpty else { return [] }
        return notInAnyAlbum(Array(Set(ids)))
    }

    /// 这些照片里还没放进任何自己建的相册的
    static func notInAnyAlbum(_ ids: [String]) -> [PHAsset] {
        var out: [PHAsset] = []
        PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { a, _, _ in
            if PHAssetCollection.fetchAssetCollectionsContaining(a, with: .album, options: nil).count == 0 {
                out.append(a)
            }
        }
        return out
    }

    /// 有照片和作者、能列进「没放进相册的下载记录」的记录条数
    static var detailedCount: Int { records().filter { !$0.assetIDs.isEmpty }.count }

    static func clear() {
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.removeItem(at: recordsFile)
        cache = [:]
    }
}

// MARK: - 没放进相册的下载记录

/// 一个作者还没放进任何相册的照片，和建议放进的相册
struct ReclassifyGroup: Identifiable {
    enum Target {
        /// 恰好一个完全匹配的相册
        case album(PHAssetCollection, String)
        /// 没有匹配的相册：可以按规则新建一个
        case create(String)
        /// 好几个相册都完全匹配：让用户从里面挑一个
        case ambiguous([(PHAssetCollection, String)])
    }

    let id: String
    let platform: String
    let author: Author
    /// 这些照片所在的下载记录（新的在前）
    let records: [History.Record]
    /// 还在图库里、还不在任何自己建的相册里的照片
    let assets: [PHAsset]
    let target: Target
}

enum Reclassify {
    /// 只找还不在任何相册里的照片，按作者分组，再给每一组找相册。
    /// 在后台线程做：相册上千个、记录上千条时会有一阵子
    static func plan() async -> [ReclassifyGroup] {
        await Task.detached(priority: .userInitiated) { () -> [ReclassifyGroup] in
            // 同一个平台、同一个作者 ID 的记录放一组；没有 ID 的按昵称
            var groups: [String: (platform: String, author: Author, records: [History.Record])] = [:]
            var order: [String] = []
            for r in History.records() where !r.assetIDs.isEmpty {
                let who = r.authorID.isEmpty ? (r.authorIDs.first ?? "") : r.authorID
                if who.isEmpty && r.authorName.isEmpty { continue }
                let key = r.platform + ":" + (who.isEmpty ? "name:" + r.authorName : who)
                if groups[key] == nil {
                    groups[key] = (r.platform, r.author, [])
                    order.append(key)
                }
                groups[key]?.records.append(r)
            }

            // 相册只读一遍，每一组拿去比
            var albums: [(PHAssetCollection, String)] = []
            PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
                .enumerateObjects { c, _, _ in albums.append((c, c.localizedTitle ?? "")) }
            let reader = Albums.NameReader()

            var out: [ReclassifyGroup] = []
            for key in order {
                guard let g = groups[key] else { continue }
                let all = Array(Set(g.records.flatMap(\.assetIDs)))
                // 已经在任何一个相册里的（包括手动放进别的相册的）都不算；删掉的照片也查不到
                let assets = History.notInAnyAlbum(all)
                guard !assets.isEmpty else { continue }
                let left = Set(assets.map(\.localIdentifier))
                let records = g.records.filter { !left.isDisjoint(with: $0.assetIDs) }

                let entries = Albums.entries(platform: g.platform, author: g.author)
                let ids = Set(entries.map(\.cleanID).filter { $0.count >= 4 })
                let names = Set(entries.map { $0.name.trimmingCharacters(in: .whitespaces) }.filter { $0.count >= 2 })
                let exact = albums.filter {
                    Albums.level(of: $0.1, entries: entries, ids: ids, names: names, reader: reader) == .exact
                }
                let target: ReclassifyGroup.Target
                switch exact.count {
                case 1: target = .album(exact[0].0, exact[0].1)
                case 0: target = .create(Albums.ruleName(platform: g.platform, author: g.author))
                default: target = .ambiguous(exact)
                }
                out.append(ReclassifyGroup(id: key, platform: g.platform, author: g.author,
                                           records: records, assets: assets, target: target))
            }
            return out
        }.value
    }
}

/// 「设置 → 没放进相册的下载记录」：只列出存过、但还不在任何相册里的照片，按作者分组。
/// 用户勾选、点确认才放；放好的那一组从列表里去掉，并在下载记录里记下放进了哪个相册。
/// 只「放入」，不从别的相册移出，也不删照片。按规则不能不经确认往已有相册里放东西，所以默认一个都不勾
struct ReclassifyView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var groups: [ReclassifyGroup]?
    @State private var chosen: Set<String> = []
    /// 好几个相册都对得上的那几组，用户挑的是第几个
    @State private var picks: [String: Int] = [:]
    @State private var working = false
    @State private var result: (title: String, message: String)?
    @State private var placedAny = false

    var body: some View {
        NavigationStack {
            Group {
                if let groups {
                    if groups.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "checkmark.circle")
                                .font(.system(size: 40))
                                .foregroundStyle(.green)
                            Text(placedAny ? "都放好了" : "没有还没放进相册的下载记录")
                                .font(.headline)
                            Text("这里只列出存过、但还不在任何相册里的照片。这个功能加上之前保存的作品没有记下照片，不在这里。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .padding(24)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        list(groups)
                    }
                } else {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在找还没放进相册的照片…").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("没放进相册的")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(placedAny ? "完成" : "关闭") { dismiss() }
                        .disabled(working)
                }
            }
            .task {
                groups = await Reclassify.plan()
            }
            .alert(result?.title ?? "", isPresented: Binding(
                get: { result != nil }, set: { if !$0 { result = nil } }
            )) {
                Button("好") { result = nil }
            } message: {
                Text(result?.message ?? "")
            }
        }
        .interactiveDismissDisabled(working)
    }

    /// 这一组现在会放进哪个相册（好几个对得上、还没挑的是 nil）
    private func destination(_ g: ReclassifyGroup) -> (album: PHAssetCollection?, title: String)? {
        switch g.target {
        case .album(let a, let t): return (a, t)
        case .create(let name): return (nil, name)
        case .ambiguous(let list):
            guard let i = picks[g.id], list.indices.contains(i) else { return nil }
            return (list[i].0, list[i].1)
        }
    }

    private var selected: [ReclassifyGroup] {
        (groups ?? []).filter { chosen.contains($0.id) && destination($0) != nil }
    }

    private func list(_ groups: [ReclassifyGroup]) -> some View {
        let found = groups.filter { if case .album = $0.target { return true } else { return false } }
        let missing = groups.filter { if case .create = $0.target { return true } else { return false } }
        let unclear = groups.filter { if case .ambiguous = $0.target { return true } else { return false } }
        let total = selected.reduce(0) { $0 + $1.assets.count }
        return List {
            Section {
                Text("下面是存过、但还不在任何相册里的照片，按作者分组。勾上的放进写着的相册，放好的会从这里消失。只放入，不删照片。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if !found.isEmpty {
                section("已经有这个作者的相册", found, footer: nil)
            }
            if !missing.isEmpty {
                section("还没有这个作者的相册", missing,
                        footer: "勾上的会按命名规则新建一个相册再放进去。")
            }
            if !unclear.isEmpty {
                section("有几个相册都对得上", unclear,
                        footer: "点「选相册」挑一个，挑好才能勾。")
            }
        }
        .safeAreaInset(edge: .bottom) {
            Button(working ? "正在放入…" : (total == 0 ? "勾选要放的作者" : "放入相册（\(selected.count) 个作者，\(total) 项）")) {
                Task { await run() }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(working || total == 0)
            .accessibilityIdentifier("reclassify-confirm")
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }

    private func section(_ title: String, _ items: [ReclassifyGroup], footer: String?) -> some View {
        Section {
            ForEach(items) { row($0) }
        } header: {
            HStack {
                Text("\(title)（\(items.count)）")
                Spacer()
                let ids = Set(items.filter { destination($0) != nil }.map(\.id))
                if !ids.isEmpty {
                    let all = ids.isSubset(of: chosen)
                    Button(all ? "全不选" : "全选") {
                        if all { chosen.subtract(ids) } else { chosen.formUnion(ids) }
                    }
                    .font(.footnote)
                    .disabled(working)
                }
            }
        } footer: {
            if let footer { Text(footer) }
        }
    }

    @ViewBuilder
    private func row(_ g: ReclassifyGroup) -> some View {
        let dest = destination(g)
        let on = chosen.contains(g.id) && dest != nil
        HStack(alignment: .top, spacing: 10) {
            Button {
                guard dest != nil else { return }
                if on { chosen.remove(g.id) } else { chosen.insert(g.id) }
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(on ? Color.accentColor : Color.secondary)
                        .opacity(dest == nil ? 0.3 : 1)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(g.platform) · \(g.author.name.isEmpty ? g.author.primaryID : g.author.name)")
                        Text("\(g.records.count) 条记录，\(g.assets.count) 项")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        ForEach(g.records.prefix(3)) { r in
                            Text(r.title.isEmpty ? r.link : r.title)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        if g.records.count > 3 {
                            Text("…还有 \(g.records.count - 3) 条")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let dest {
                            Text((dest.album == nil ? "新建「" : "放进「") + dest.title + "」")
                                .font(.footnote)
                                .foregroundStyle(dest.album == nil ? Color.orange : Color.green)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if case .ambiguous(let list) = g.target {
                Menu {
                    ForEach(list.indices, id: \.self) { i in
                        Button(list[i].1) {
                            picks[g.id] = i
                            chosen.insert(g.id)
                        }
                    }
                } label: {
                    Text(dest == nil ? "选相册" : "换一个").font(.footnote)
                }
            }
        }
        .disabled(working)
    }

    private func run() async {
        let todo = selected
        guard !todo.isEmpty else { return }
        working = true
        defer { working = false }
        var placed: Set<String> = []
        var moved = 0, created = 0, failed: [String] = []
        for g in todo {
            guard let dest = destination(g) else { continue }
            do {
                let album: PHAssetCollection
                if let a = dest.album {
                    album = a
                } else {
                    album = try await Albums.create(dest.title)
                    created += 1
                }
                try await Albums.add(g.assets, to: album)
                // 下载记录里记下放进了哪个相册（追加一行同样 id 的，盖住原来的）
                for var r in g.records {
                    r.albumID = album.localIdentifier
                    r.albumTitle = dest.title
                    History.add(r)
                }
                moved += g.assets.count
                placed.insert(g.id)
            } catch {
                failed.append(g.author.name.isEmpty ? g.author.primaryID : g.author.name)
            }
        }
        chosen.subtract(placed)
        withAnimation { groups?.removeAll { placed.contains($0.id) } }
        if !placed.isEmpty { placedAny = true }

        var message = "\(placed.count) 个作者、\(moved) 项放进了相册"
        if created > 0 { message += "，其中新建了 \(created) 个相册" }
        message += "。"
        if !failed.isEmpty {
            message += "\n\(failed.count) 个没放进去：" + failed.prefix(5).joined(separator: "、")
                + (failed.count > 5 ? " 等" : "") + "，还留在列表里，可以再试。"
        }
        result = (failed.isEmpty ? "放好了" : (placed.isEmpty ? "没放进去" : "部分放好了"), message)
        UINotificationFeedbackGenerator().notificationOccurred(failed.isEmpty ? .success : .error)
    }
}
