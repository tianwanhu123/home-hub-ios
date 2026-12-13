import SwiftUI
import PhotosUI
import QuickLook
import UniformTypeIdentifiers

// MARK: - 共享页（家庭共用文件夹 = 中枢共享空间）
//
// 只显示共享了什么：页面以文件列表为主，不做上传二级页/大区块。
// 浏览：文件夹层层进、返回、下拉刷新、搜索当前目录；
// 打开：点文件下载到本机后 QuickLook 预览（图片/视频/PDF/文档）；
// 下载/分享：长按文件「下载并分享」走系统分享（存文件/发微信等）；
// 上传只是菜单里的一个选项：右上角工具栏菜单选上传到当前目录，
// 或长按文件/文件夹在文件菜单里选上传（长按文件夹传进该文件夹），
// 带进度提示，成功才报完成。更多工具只在根目录列表下方留一行入口。

struct FilesView: View {
    @EnvironmentObject var store: HubStore
    @State private var pathStack: [String] = [""]
    @State private var items: [FileItem] = []
    @State private var loading = false
    @State private var showImporter = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showPhotos = false
    @State private var showMkdir = false
    @State private var newFolder = ""
    @State private var shareURL: URL? = nil
    @State private var previewURL: URL? = nil
    @State private var busyText: String? = nil   // 下载/上传进度提示
    @State private var searchText = ""
    @State private var error: String? = nil
    /// 本次上传的目标目录（工具栏菜单=当前目录，长按文件夹=该文件夹）
    @State private var uploadFolder = ""

    private var visibleItems: [FileItem] {
        let sorted = items.sorted {
            ($0.is_dir ? 0 : 1, $0.name.lowercased())
                < ($1.is_dir ? 0 : 1, $1.name.lowercased())
        }
        guard !searchText.isEmpty else { return sorted }
        return sorted.filter { $0.name.lowercased().contains(searchText.lowercased()) }
    }

    var currentPath: String { pathStack.last ?? "" }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 8) {
                        Circle().fill(store.connected ? .green : .orange).frame(width: 9, height: 9)
                        Text(store.statusText).font(.subheadline).foregroundStyle(.secondary)
                        Spacer()
                        Text(currentPath.isEmpty ? "共享空间" : currentPath)
                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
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
                    Text(searchText.isEmpty ? "这里还没有共享文件。点右上角菜单，可选上传到这里"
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
                        // 文件夹，长按文件传到当前目录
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
                // 更多工具二级页入口只在共享根目录、文件列表下方留一行，
                // 不占 Tab、不进子文件夹、不压过文件列表
                if currentPath.isEmpty && searchText.isEmpty {
                    MoreToolsSection()
                }
            }
            .navigationTitle(currentPath.isEmpty ? "共享空间"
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
                    // 上传只是工具栏菜单里的选项，不单独做上传页/大区块
                    Menu {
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
                    .accessibilityLabel("上传和更多操作")
                }
            }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.item],
                          allowsMultipleSelection: true) { result in
                if case .success(let urls) = result {
                    Task { await uploadFiles(urls) }
                }
            }
            .photosPicker(isPresented: $showPhotos, selection: $photoItems,
                          matching: .any(of: [.images, .videos]))
            .onChange(of: photoItems) { newItems in
                if !newItems.isEmpty { Task { await uploadPhotos(newItems); photoItems = [] } }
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
                                try await store.mkdir(path: join(currentPath, name))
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
        do {
            items = try await store.listFiles(path: currentPath)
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
        Task {
            do {
                let url = try await store.download(path: join(currentPath, item.name))
                if share { shareURL = url } else { previewURL = url }
            } catch { self.error = error.localizedDescription }
            busyText = nil
        }
    }

    func delete(_ item: FileItem) {
        Task {
            do {
                try await store.delete(path: join(currentPath, item.name))
                await load()
            } catch { self.error = error.localizedDescription }
        }
    }

    func uploadFiles(_ urls: [URL]) async {
        let folder = uploadFolder
        var ok = 0
        for (index, url) in urls.enumerated() {
            busyText = "正在上传 \(index + 1)/\(urls.count)：\(url.lastPathComponent)"
            let scoped = url.startAccessingSecurityScopedResource()
            do {
                let data = try Data(contentsOf: url)
                try await store.upload(data: data, name: url.lastPathComponent,
                                       folder: folder)
                ok += 1
            } catch { self.error = error.localizedDescription }
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        busyText = nil
        if ok > 0 { store.showToast("已上传 \(ok) 个文件到共享空间") }
        await load()
    }

    func uploadPhotos(_ picked: [PhotosPickerItem]) async {
        let folder = uploadFolder
        var ok = 0
        for (i, item) in picked.enumerated() {
            busyText = "正在上传照片/视频 \(i + 1)/\(picked.count)…"
            do {
                if let data = try await item.loadTransferable(type: Data.self) {
                    let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                    let name = "IMG_\(Int(Date().timeIntervalSince1970))_\(i).\(ext)"
                    // 传到菜单选定的目录（当前目录或长按的文件夹），
                    // 所见即所得，根目录不再偷偷进「照片」
                    try await store.upload(data: data, name: name, folder: folder)
                    ok += 1
                }
            } catch { self.error = error.localizedDescription }
        }
        busyText = nil
        if ok > 0 { store.showToast("已上传 \(ok) 个到共享空间") }
        await load()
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
