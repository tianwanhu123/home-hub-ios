import SwiftUI
import PhotosUI
import QuickLook
import UniformTypeIdentifiers

// MARK: - 共享页（家庭共用文件夹 = 中枢共享空间 + 电脑额外共享的文件夹）
//
// 只显示共享了什么：页面以文件列表为主，不做上传二级页/大区块。
// 顶部共享根切换：共享空间 + 电脑上额外共享的文件夹（/api/shares），
// 只有一个根时不显示切换条，老样子。
// 浏览：文件夹层层进、返回、下拉刷新、搜索当前目录；
// 打开：点文件下载到本机后 QuickLook 预览（图片/视频/PDF/文档）；
// 下载/分享：长按文件「下载并分享」走系统分享（存文件/发微信等）；
// 直传桌面：工具栏菜单最上面两项，选文件/照片直接落电脑桌面，
// 不经共享空间中转（代替以前微信先上传再下载）；
// 上传到当前目录仍是菜单里的选项，长按文件夹传进该文件夹，带进度
// 提示，成功才报完成。更多工具只在主共享根目录列表下方留一行入口。

struct FilesView: View {
    @EnvironmentObject var store: HubStore
    @State private var shares: [ShareRoot] = [.main]
    @State private var currentRoot = ShareRoot.main.id
    @State private var pathStack: [String] = [""]
    @State private var items: [FileItem] = []
    @State private var loading = false
    // 传到当前文件夹（工具栏菜单/长按）
    @State private var showImporter = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showPhotos = false
    /// 本次上传的目标目录（工具栏菜单=当前目录，长按文件夹=该文件夹）
    @State private var uploadFolder = ""
    // 直传电脑桌面（与传到当前文件夹完全独立的状态，目的地不混）
    @State private var showDesktopImporter = false
    @State private var desktopPhotoItems: [PhotosPickerItem] = []
    @State private var showDesktopPhotos = false
    @State private var showMkdir = false
    @State private var newFolder = ""
    @State private var shareURL: URL? = nil
    @State private var previewURL: URL? = nil
    @State private var busyText: String? = nil   // 下载/上传进度提示
    @State private var searchText = ""
    @State private var error: String? = nil

    private var visibleItems: [FileItem] {
        let sorted = items.sorted {
            ($0.is_dir ? 0 : 1, $0.name.lowercased())
                < ($1.is_dir ? 0 : 1, $1.name.lowercased())
        }
        guard !searchText.isEmpty else { return sorted }
        return sorted.filter { $0.name.lowercased().contains(searchText.lowercased()) }
    }

    var currentPath: String { pathStack.last ?? "" }
    private var currentRootName: String {
        shares.first { $0.id == currentRoot }?.name ?? "共享空间"
    }
    private var isMainRoot: Bool { currentRoot == ShareRoot.main.id }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 8) {
                        Circle().fill(store.connected ? .green : .orange).frame(width: 9, height: 9)
                        Text(store.statusText).font(.subheadline).foregroundStyle(.secondary)
                        Spacer()
                        Text(currentPath.isEmpty ? currentRootName : currentPath)
                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                if shares.count > 1 {
                    Section {
                        shareRootChips
                            .listRowInsets(EdgeInsets(top: 6, leading: 12,
                                                      bottom: 6, trailing: 12))
                    }
                }
                if let busyText {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(busyText).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                if loading {
                    HStack { Spacer(); ProgressView(); Spacer() }
                } else if visibleItems.isEmpty {
                    Text(searchText.isEmpty ? "这里还没有共享文件。点右上角菜单，可选上传到这里，或直传电脑桌面"
                                            : "没找到匹配的文件")
                        .foregroundStyle(.secondary)
                }
                ForEach(visibleItems) { item in
                    Button { tap(item) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: icon(for: item))
                                .font(.title3)
                                .foregroundStyle(item.is_dir ? .orange : .blue)
                                .frame(width: 32)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name).foregroundStyle(.primary).lineLimit(1)
                                if !item.is_dir {
                                    Text(formatSize(item.size)).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if item.is_dir {
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            } else {
                                Image(systemName: "eye").foregroundStyle(.secondary)
                            }
                        }
                    }
                    .contextMenu {
                        if !item.is_dir {
                            Button { open(item, share: false) } label: {
                                Label("打开预览", systemImage: "eye")
                            }
                            Button { open(item, share: true) } label: {
                                Label("下载并分享", systemImage: "square.and.arrow.up")
                            }
                        }
                        // 上传只是文件菜单里的选项：长按文件夹传进该
                        // 文件夹，长按文件传到当前目录（带当前共享根）
                        Button {
                            uploadFolder = item.is_dir
                                ? join(currentPath, item.name) : currentPath
                            showPhotos = true
                        } label: {
                            Label(item.is_dir ? "上传照片/视频到此文件夹"
                                              : "上传照片/视频到这里",
                                  systemImage: "photo.on.rectangle")
                        }
                        Button {
                            uploadFolder = item.is_dir
                                ? join(currentPath, item.name) : currentPath
                            showImporter = true
                        } label: {
                            Label(item.is_dir ? "上传文件到此文件夹"
                                              : "上传文件到这里",
                                  systemImage: "doc.badge.plus")
                        }
                        Button(role: .destructive) { delete(item) } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) { delete(item) } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
                // 更多工具二级页入口只在主共享根目录、文件列表下方留一行，
                // 不占 Tab、不进子文件夹、不压过文件列表
                if isMainRoot && currentPath.isEmpty && searchText.isEmpty {
                    MoreToolsSection()
                }
            }
            .navigationTitle(currentPath.isEmpty ? currentRootName
                                                 : (currentPath as NSString).lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "搜索当前文件夹")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if pathStack.count > 1 {
                        Button { pathStack.removeLast(); Task { await load() } } label: {
                            Label("返回", systemImage: "chevron.left")
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        // 直传桌面放最上面：选完直接落电脑桌面，不用再去电脑下载
                        Button { showDesktopImporter = true } label: {
                            Label("选文件传到电脑桌面", systemImage: "desktopcomputer")
                        }
                        Button { showDesktopPhotos = true } label: {
                            Label("选照片/视频传到电脑桌面", systemImage: "photo.on.rectangle.angled")
                        }
                        Divider()
                        Button {
                            uploadFolder = currentPath
                            showPhotos = true
                        } label: { Label("上传照片/视频到这里", systemImage: "photo.on.rectangle") }
                        Button {
                            uploadFolder = currentPath
                            showImporter = true
                        } label: { Label("上传文件到这里", systemImage: "doc.badge.plus") }
                        Button { showMkdir = true } label: { Label("新建文件夹", systemImage: "folder.badge.plus") }
                        Button { Task { await load() } } label: { Label("刷新", systemImage: "arrow.clockwise") }
                    } label: { Image(systemName: "plus.circle.fill").font(.title3) }
                    .accessibilityLabel("传到桌面、上传和更多操作")
                }
            }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.item],
                          allowsMultipleSelection: true) { result in
                if case .success(let urls) = result {
                    Task { await uploadFiles(urls, toDesktop: false) }
                }
            }
            .photosPicker(isPresented: $showPhotos, selection: $photoItems,
                          matching: .any(of: [.images, .videos]))
            .onChange(of: photoItems) { newItems in
                if !newItems.isEmpty {
                    Task { await uploadPhotos(newItems, toDesktop: false); photoItems = [] }
                }
            }
            .onChange(of: desktopPhotoItems) { newItems in
                if !newItems.isEmpty {
                    Task { await uploadPhotos(newItems, toDesktop: true); desktopPhotoItems = [] }
                }
            }
            // 直传桌面的选择器挂独立锚点：同一视图挂两套 fileImporter/
            // photosPicker 在部分 iOS 版本会互相顶掉，分开挂最稳
            .background {
                Color.clear
                    .fileImporter(isPresented: $showDesktopImporter,
                                  allowedContentTypes: [.item],
                                  allowsMultipleSelection: true) { result in
                        if case .success(let urls) = result {
                            Task { await uploadFiles(urls, toDesktop: true) }
                        }
                    }
                    .photosPicker(isPresented: $showDesktopPhotos,
                                  selection: $desktopPhotoItems,
                                  matching: .any(of: [.images, .videos]))
            }
            .alert("新建文件夹", isPresented: $showMkdir) {
                TextField("文件夹名", text: $newFolder)
                Button("取消", role: .cancel) { newFolder = "" }
                Button("创建") {
                    let name = newFolder.trimmingCharacters(in: .whitespaces)
                    newFolder = ""
                    if !name.isEmpty {
                        Task {
                            do {
                                try await store.mkdir(path: join(currentPath, name),
                                                      root: currentRoot)
                                await load()
                            } catch { self.error = error.localizedDescription }
                        }
                    }
                }
            }
            .sheet(item: $shareURL) { url in
                ShareSheet(items: [url])
            }
            .quickLookPreview($previewURL)
            .alert("出错了", isPresented: Binding(get: { error != nil },
                                                  set: { if !$0 { error = nil } })) {
                Button("好", role: .cancel) { error = nil }
            } message: { Text(error ?? "") }
            .refreshable { await load() }
            .task { await load() }
        }
    }

    /// 共享根切换条：横向 chips，选中实心强调色、未选浅灰底，深浅色都适配
    private var shareRootChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(shares) { share in
                    let selected = share.id == currentRoot
                    Button { switchRoot(share) } label: {
                        HStack(spacing: 5) {
                            Image(systemName: share.id == ShareRoot.main.id
                                  ? "house.fill" : "folder.fill")
                                .font(.caption)
                            Text(share.name).font(.subheadline)
                                .fontWeight(selected ? .semibold : .regular)
                        }
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 7)
                        .background(selected ? Color.accentColor
                                             : Color(.secondarySystemFill),
                                    in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 2)
        }
    }

    func switchRoot(_ share: ShareRoot) {
        guard share.id != currentRoot else { return }
        currentRoot = share.id
        pathStack = [""]
        searchText = ""
        items = []
        Task { await load() }
    }

    func join(_ base: String, _ name: String) -> String {
        base.isEmpty ? name : base + "/" + name
    }

    func icon(for item: FileItem) -> String {
        if item.is_dir { return "folder.fill" }
        let ext = (item.name as NSString).pathExtension.lowercased()
        switch ext {
        case "jpg", "jpeg", "png", "gif", "heic", "webp": return "photo.fill"
        case "mp4", "mov", "mkv", "avi": return "film.fill"
        case "mp3", "m4a", "wav", "flac": return "music.note"
        case "pdf": return "doc.richtext.fill"
        case "zip", "rar", "7z": return "archivebox.fill"
        default: return "doc.fill"
        }
    }

    func load() async {
        loading = true
        // 先刷新共享根列表；旧版桌面端没 /api/shares 时保留现状（只有共享空间）
        if let fetched = try? await store.listShares() {
            shares = fetched
            if !shares.contains(where: { $0.id == currentRoot }) {
                currentRoot = ShareRoot.main.id
                pathStack = [""]
            }
        }
        do {
            items = try await store.listFiles(path: currentPath, root: currentRoot)
            await store.checkStatus()
        } catch { self.error = error.localizedDescription }
        loading = false
    }

    func tap(_ item: FileItem) {
        if item.is_dir {
            searchText = ""
            pathStack.append(join(currentPath, item.name))
            Task { await load() }
        } else {
            open(item, share: false)
        }
    }

    /// 下载到本机后打开：share=false 直接预览，true 走系统分享（保存/转发）
    func open(_ item: FileItem, share: Bool) {
        guard busyText == nil else { return }
        busyText = "正在下载 \(item.name)…"
        let root = currentRoot
        Task {
            do {
                let url = try await store.download(path: join(currentPath, item.name),
                                                   root: root)
                if share { shareURL = url } else { previewURL = url }
            } catch { self.error = error.localizedDescription }
            busyText = nil
        }
    }

    func delete(_ item: FileItem) {
        let root = currentRoot
        Task {
            do {
                try await store.delete(path: join(currentPath, item.name), root: root)
                await load()
            } catch { self.error = error.localizedDescription }
        }
    }

    func uploadFiles(_ urls: [URL], toDesktop: Bool) async {
        let folder = uploadFolder
        let root = currentRoot
        var ok = 0
        for (index, url) in urls.enumerated() {
            busyText = toDesktop
                ? "正在传到电脑桌面 \(index + 1)/\(urls.count)：\(url.lastPathComponent)"
                : "正在上传 \(index + 1)/\(urls.count)：\(url.lastPathComponent)"
            let scoped = url.startAccessingSecurityScopedResource()
            do {
                let data = try Data(contentsOf: url)
                if toDesktop {
                    try await store.uploadToDesktop(data: data, name: url.lastPathComponent)
                } else {
                    try await store.upload(data: data, name: url.lastPathComponent,
                                           folder: folder, root: root)
                }
                ok += 1
            } catch { self.error = error.localizedDescription }
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        busyText = nil
        if ok > 0 {
            store.showToast(toDesktop
                ? (ok == 1 ? "已传到电脑桌面" : "已传到电脑桌面（\(ok) 个）")
                : "已上传 \(ok) 个文件到\(currentRootName)")
        }
        if !toDesktop { await load() }
    }

    func uploadPhotos(_ picked: [PhotosPickerItem], toDesktop: Bool) async {
        let folder = uploadFolder
        let root = currentRoot
        var ok = 0
        for (i, item) in picked.enumerated() {
            busyText = toDesktop
                ? "正在传照片/视频到电脑桌面 \(i + 1)/\(picked.count)…"
                : "正在上传照片/视频 \(i + 1)/\(picked.count)…"
            do {
                if let data = try await item.loadTransferable(type: Data.self) {
                    let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                    let name = "IMG_\(Int(Date().timeIntervalSince1970))_\(i).\(ext)"
                    // 传到菜单选定的目录（当前目录或长按的文件夹），
                    // 所见即所得，根目录不再偷偷进「照片」；直传桌面走桌面特例
                    if toDesktop {
                        try await store.uploadToDesktop(data: data, name: name)
                    } else {
                        try await store.upload(data: data, name: name,
                                               folder: folder, root: root)
                    }
                    ok += 1
                }
            } catch { self.error = error.localizedDescription }
        }
        busyText = nil
        if ok > 0 {
            store.showToast(toDesktop
                ? (ok == 1 ? "已传到电脑桌面" : "已传到电脑桌面（\(ok) 个）")
                : "已上传 \(ok) 个到\(currentRootName)")
        }
        if !toDesktop { await load() }
    }
}

extension URL: Identifiable {
    public var id: String { absoluteString }
}

struct ShareSheet: UIViewControllerRepresentable {
    var items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
