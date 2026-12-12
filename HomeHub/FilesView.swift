import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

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
    @State private var error: String? = nil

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
                if loading {
                    HStack { Spacer(); ProgressView(); Spacer() }
                } else if items.isEmpty {
                    Text("这里是空的，点右上角上传文件").foregroundStyle(.secondary)
                }
                ForEach(items) { item in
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
                                Image(systemName: "arrow.down.circle").foregroundStyle(.secondary)
                            }
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) { delete(item) } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
            .navigationTitle("共享空间")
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
                        Button { showPhotos = true } label: { Label("上传照片/视频", systemImage: "photo.on.rectangle") }
                        Button { showImporter = true } label: { Label("上传文件", systemImage: "doc.badge.plus") }
                        Button { showMkdir = true } label: { Label("新建文件夹", systemImage: "folder.badge.plus") }
                        Button { Task { await load() } } label: { Label("刷新", systemImage: "arrow.clockwise") }
                    } label: { Image(systemName: "plus.circle.fill").font(.title3) }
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
            pathStack.append(join(currentPath, item.name))
            Task { await load() }
        } else {
            Task {
                do {
                    shareURL = try await store.download(path: join(currentPath, item.name))
                } catch { self.error = error.localizedDescription }
            }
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
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                try await store.upload(data: data, name: url.lastPathComponent, folder: currentPath)
            } catch { self.error = error.localizedDescription }
        }
        store.showToast("上传完成")
        await load()
    }

    func uploadPhotos(_ picked: [PhotosPickerItem]) async {
        for (i, item) in picked.enumerated() {
            do {
                if let data = try await item.loadTransferable(type: Data.self) {
                    let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                    let name = "IMG_\(Int(Date().timeIntervalSince1970))_\(i).\(ext)"
                    try await store.upload(data: data, name: name, folder: currentPath.isEmpty ? "照片" : currentPath)
                }
            } catch { self.error = error.localizedDescription }
        }
        store.showToast("上传完成")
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
