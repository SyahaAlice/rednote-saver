import Foundation
import Photos
import SwiftUI

/// 下载记录。两份文件：
/// - history.json（老的）：作品 → 最后一次保存的时间，只用来提醒「这个作品已经保存过」
/// - history-records.jsonl（新的）：每次保存一行，记下存进去的照片、作者、标题、链接、放进的相册。
///   按作者重新归类（ReclassifyView）用它。一行一条、只往后追加，存的时候不用把整个文件读一遍；
///   同一条记录后来补放进了相册，就再追加一行同样 id 的，读的时候后面的盖住前面的。
/// 以前保存的作品只有时间，没有照片和作者，重新归类时用不上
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

    /// 有照片和作者、能用来重新归类的记录条数
    static var detailedCount: Int { records().filter { !$0.assetIDs.isEmpty }.count }

    static func clear() {
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.removeItem(at: recordsFile)
        cache = [:]
    }
}

// MARK: - 按作者重新归类

/// 重新归类的计划：同一个作者的照片放一组，找好放进哪个相册
struct ReclassifyGroup: Identifiable {
    enum Target {
        /// 恰好一个完全匹配的相册
        case album(PHAssetCollection, String)
        /// 没有匹配的相册：可以按规则新建一个
        case create(String)
        /// 好几个相册都完全匹配，分不清：跳过
        case ambiguous(Int)
    }

    let id: String
    let platform: String
    let author: Author
    /// 还在图库里的照片（删掉的已经去掉）
    let assets: [PHAsset]
    let target: Target
}

enum Reclassify {
    /// 按作者分组，并给每一组找相册。在后台线程做：相册上千个、记录上千条时会有一阵子
    static func plan() async -> [ReclassifyGroup] {
        await Task.detached(priority: .userInitiated) { () -> [ReclassifyGroup] in
            // 同一个平台、同一个作者 ID 的记录放一组；没有 ID 的按昵称
            var groups: [String: (platform: String, author: Author, ids: [String])] = [:]
            var order: [String] = []
            for r in History.records() where !r.assetIDs.isEmpty {
                let who = r.authorID.isEmpty ? (r.authorIDs.first ?? "") : r.authorID
                let key = r.platform + ":" + (who.isEmpty ? "name:" + r.authorName : who)
                if who.isEmpty && r.authorName.isEmpty { continue }
                if groups[key] == nil {
                    groups[key] = (r.platform, r.author, [])
                    order.append(key)
                }
                groups[key]?.ids.append(contentsOf: r.assetIDs)
            }

            // 相册只读一遍，每一组拿去比
            var albums: [(PHAssetCollection, String)] = []
            PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
                .enumerateObjects { c, _, _ in albums.append((c, c.localizedTitle ?? "")) }
            let reader = Albums.NameReader()

            var out: [ReclassifyGroup] = []
            for key in order {
                guard let g = groups[key] else { continue }
                var assets: [PHAsset] = []
                PHAsset.fetchAssets(withLocalIdentifiers: Array(Set(g.ids)), options: nil)
                    .enumerateObjects { a, _, _ in assets.append(a) }
                guard !assets.isEmpty else { continue }
                let entries = Albums.entries(platform: g.platform, author: g.author)
                let ids = Set(entries.map(\.cleanID).filter { $0.count >= 4 })
                let names = Set(entries.map { $0.name.trimmingCharacters(in: .whitespaces) }.filter { $0.count >= 2 })
                let exact = albums.filter {
                    Albums.level(of: $0.1, entries: entries, ids: ids, names: names, reader: reader) == .exact
                }
                let target: ReclassifyGroup.Target
                var take = assets
                switch exact.count {
                case 1: target = .album(exact[0].0, exact[0].1)
                case 0:
                    // 没有这个作者的相册：只算还不在任何相册里的照片（已经被手动放进别的相册的不动）
                    take = History.notInAnyAlbum(assets.map(\.localIdentifier))
                    target = .create(Albums.ruleName(platform: g.platform, author: g.author))
                default: target = .ambiguous(exact.count)
                }
                guard !take.isEmpty else { continue }
                out.append(ReclassifyGroup(id: key, platform: g.platform, author: g.author, assets: take, target: target))
            }
            return out
        }.value
    }
}

/// 「设置 → 下载记录 → 按作者重新归类」：列出每个作者的照片要放进哪个相册，用户勾选、确认后才放。
/// 只「放入」，不从原来的相册里移出，也不删照片。按规则不能不经确认往已有相册里放东西，所以一定先列计划
struct ReclassifyView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var groups: [ReclassifyGroup]?
    @State private var chosen: Set<String> = []
    @State private var working = false
    @State private var done = ""

    private var selectedCount: Int {
        (groups ?? []).filter { chosen.contains($0.id) }.reduce(0) { $0 + $1.assets.count }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let groups {
                    if groups.isEmpty {
                        Text("下载记录里还没有能用来归类的照片。\n这个功能加上之后保存的作品才会记下照片和作者，以前的记录用不上。")
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                            .padding(24)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        list(groups)
                    }
                } else {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在对照下载记录和相册…").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("按作者重新归类")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(done.isEmpty ? "取消" : "完成") { dismiss() }
                }
            }
            .task {
                let found = await Reclassify.plan()
                groups = found
                // 默认只勾完全匹配到一个相册的；新建相册的、分不清的不勾
                chosen = Set(found.filter { if case .album = $0.target { return true } else { return false } }.map(\.id))
            }
        }
        .interactiveDismissDisabled(working)
    }

    private func list(_ groups: [ReclassifyGroup]) -> some View {
        List {
            Section {
                Text("每一组是一个作者在下载记录里的照片。勾上的会放进右边写的相册：只放入，不从原来的相册里移出，也不删照片。已经在那个相册里的不会重复。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            let found = groups.filter { if case .album = $0.target { return true } else { return false } }
            let missing = groups.filter { if case .create = $0.target { return true } else { return false } }
            let unclear = groups.filter { if case .ambiguous = $0.target { return true } else { return false } }
            if !found.isEmpty {
                Section("已经有相册的作者（\(found.count)）") {
                    ForEach(found) { row($0) }
                }
            }
            if !missing.isEmpty {
                Section {
                    ForEach(missing) { row($0) }
                } header: {
                    HStack {
                        Text("还没有相册的作者（\(missing.count)）")
                        Spacer()
                        let ids = Set(missing.map(\.id))
                        let all = ids.isSubset(of: chosen)
                        Button(all ? "全不选" : "全选") {
                            if all { chosen.subtract(ids) } else { chosen.formUnion(ids) }
                        }
                        .font(.footnote)
                        .disabled(working)
                    }
                } footer: {
                    Text("勾上哪个作者，就给他新建一个按命名规则起名的相册，把他还没放进相册的照片放进去。")
                }
            }
            if !unclear.isEmpty {
                Section("分不清放哪个相册的（\(unclear.count)）") {
                    ForEach(unclear) { row($0) }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                if !done.isEmpty {
                    Text(done).font(.footnote).foregroundStyle(.secondary)
                }
                Button(working ? "正在放入…" : "放入相册（\(selectedCount) 项）") {
                    Task { await run(groups) }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(working || selectedCount == 0)
                .accessibilityIdentifier("reclassify-confirm")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }

    @ViewBuilder
    private func row(_ g: ReclassifyGroup) -> some View {
        let on = chosen.contains(g.id)
        let selectable: Bool = { if case .ambiguous = g.target { return false } else { return true } }()
        Button {
            guard selectable else { return }
            if on { chosen.remove(g.id) } else { chosen.insert(g.id) }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(on ? Color.accentColor : Color.secondary)
                    .opacity(selectable ? 1 : 0.3)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(g.platform) · \(g.author.name.isEmpty ? g.author.primaryID : g.author.name)")
                    Text(targetText(g.target) + " · \(g.assets.count) 项")
                        .font(.footnote)
                        .foregroundStyle(targetColor(g.target))
                }
            }
        }
        .foregroundStyle(.primary)
        .disabled(working)
    }

    private func targetText(_ t: ReclassifyGroup.Target) -> String {
        switch t {
        case .album(_, let title): return "放进「\(title)」"
        case .create(let name): return "新建「\(name)」"
        case .ambiguous(let n): return "有 \(n) 个相册都对得上，分不清，跳过"
        }
    }

    private func targetColor(_ t: ReclassifyGroup.Target) -> Color {
        switch t {
        case .album: return .green
        case .create: return .orange
        case .ambiguous: return .secondary
        }
    }

    private func run(_ groups: [ReclassifyGroup]) async {
        working = true
        defer { working = false }
        var moved = 0, albums = 0, failed = 0
        for g in groups where chosen.contains(g.id) {
            do {
                let album: PHAssetCollection
                switch g.target {
                case .album(let a, _): album = a
                case .create(let name): album = try await Albums.create(name)
                case .ambiguous: continue
                }
                try await Albums.add(g.assets, to: album)
                moved += g.assets.count
                albums += 1
                chosen.remove(g.id)
            } catch {
                failed += 1
            }
        }
        done = "放好了：\(albums) 个相册，\(moved) 项" + (failed > 0 ? "；\(failed) 组没放进去" : "")
        if failed == 0 {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } else {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }
}
