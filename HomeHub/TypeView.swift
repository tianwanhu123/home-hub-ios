import SwiftUI
import UIKit

struct TypeView: View {
    @EnvironmentObject var store: HubStore
    @State private var text = ""
    @State private var realtime = false
    @State private var sentLength = 0
    @State private var computerClipboard = ""
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("手机打字，电脑出字。用微信输入法语音说也行。")
                        .font(.subheadline).foregroundStyle(.secondary)

                    TextEditor(text: $text)
                        .frame(minHeight: 170)
                        .padding(10)
                        .background(Color(.secondarySystemBackground),
                                    in: RoundedRectangle(cornerRadius: 16))
                        .focused($focused)
                        .onChange(of: text) { newValue in
                            guard realtime else { return }
                            // 实时上屏：新增的整句（以标点/换行结尾）立即发送
                            let chars = Array(newValue)
                            guard chars.count > sentLength else { sentLength = chars.count; return }
                            let pending = String(chars[sentLength...])
                            if let last = pending.last, "。！？；\n.!?;".contains(last) {
                                sentLength = chars.count
                                Task { try? await store.sendText(pending) }
                            }
                        }

                    Toggle("实时上屏（说一句，电脑出一句）", isOn: $realtime)
                        .padding(.horizontal, 4)
                        .onChange(of: realtime) { on in if on { sentLength = Array(text).count } }

                    HStack(spacing: 12) {
                        Button {
                            let toSend = text
                            Task {
                                do {
                                    try await store.sendText(toSend)
                                    store.showToast("已发送到电脑")
                                    text = ""; sentLength = 0
                                } catch { store.showToast(error.localizedDescription) }
                            }
                        } label: {
                            Label("发送到电脑", systemImage: "paperplane.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(text.isEmpty)

                        Button {
                            Task {
                                do {
                                    try await store.sendClipboard(text)
                                    store.showToast("已发到电脑剪贴板")
                                } catch { store.showToast(error.localizedDescription) }
                            }
                        } label: {
                            Label("发剪贴板", systemImage: "doc.on.clipboard")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .disabled(text.isEmpty)
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("剪贴板自动同步").font(.headline)
                            Spacer()
                            Toggle("", isOn: $store.clipAutoSync).labelsHidden()
                        }
                        Text(store.clipSyncStatus)
                            .font(.subheadline).foregroundStyle(.secondary)
                        Text("打开 App 即自动同步，不用点按钮。下面的手动拉取只是兜底。")
                            .font(.footnote).foregroundStyle(.secondary)
                        HStack {
                            Text("最近剪贴板").font(.subheadline).foregroundStyle(.secondary)
                            Spacer()
                            NavigationLink {
                                ClipboardHistoryView()
                            } label: {
                                Text(store.clipHistoryTotal > 0
                                     ? "全部历史（\(store.clipHistoryTotal) 条）"
                                     : "全部历史")
                                    .font(.subheadline)
                            }
                        }
                        ForEach(store.clipHistory.prefix(5)) { entry in
                            Button {
                                Task { await store.restoreClipHistoryWithToast(entry) }
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(entry.text)
                                            .font(.subheadline)
                                            .lineLimit(1)
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        Image(systemName: "doc.on.doc")
                                            .foregroundStyle(.secondary)
                                    }
                                    Text("\(entry.timeText) · \(entry.fromLabel)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                .padding(10)
                                .background(Color(.secondarySystemBackground),
                                            in: RoundedRectangle(cornerRadius: 12))
                            }
                        }
                        Text("点一条：复制到手机，并恢复成电脑当前剪贴板。历史存在中枢上，电脑关机也不丢。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("电脑剪贴板").font(.headline)
                            Spacer()
                            Button {
                                Task {
                                    do {
                                        computerClipboard = try await store.fetchClipboard()
                                    } catch { store.showToast(error.localizedDescription) }
                                }
                            } label: { Label("拉取", systemImage: "arrow.down.doc") }
                        }
                        Text(computerClipboard.isEmpty ? "点拉取，把电脑复制的内容拿过来" : computerClipboard)
                            .font(.subheadline)
                            .foregroundStyle(computerClipboard.isEmpty ? .secondary : .primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(Color(.secondarySystemBackground),
                                        in: RoundedRectangle(cornerRadius: 14))
                        if !computerClipboard.isEmpty {
                            Button {
                                UIPasteboard.general.string = computerClipboard
                                store.showToast("已复制到手机")
                            } label: { Label("复制到手机", systemImage: "doc.on.doc") }
                        }
                    }
                }
                .padding(20)
            }
            .navigationTitle("打字上电脑")
            .onAppear { focused = true }
        }
    }
}

// MARK: - 剪贴板历史（服务端持久化，分页 50 条/页）

struct ClipboardHistoryView: View {
    @EnvironmentObject var store: HubStore
    @State private var searchText = ""
    @State private var searchTask: Task<Void, Never>? = nil
    @State private var showClearConfirm = false

    private var isFiltering: Bool {
        !store.clipHistoryQuery.isEmpty || store.clipHistoryFrom != nil
    }

    var body: some View {
        List {
            Section {
                HStack {
                    Menu {
                        Button {
                            selectSource(nil)
                        } label: {
                            if store.clipHistoryFrom == nil {
                                Label("全部来源", systemImage: "checkmark")
                            } else {
                                Text("全部来源")
                            }
                        }
                        ForEach(store.clipSources) { source in
                            Button {
                                selectSource(source.from)
                            } label: {
                                if store.clipHistoryFrom == source.from {
                                    Label("\(source.label)（\(source.count)）",
                                          systemImage: "checkmark")
                                } else {
                                    Text("\(source.label)（\(source.count)）")
                                }
                            }
                        }
                    } label: {
                        Label(store.clipHistoryFrom.map { clipboardFromLabel($0) } ?? "全部来源",
                              systemImage: "line.3.horizontal.decrease.circle")
                    }
                    Spacer()
                    Text(isFiltering
                         ? "筛选出 \(store.clipHistoryCount) 条 / 共 \(store.clipHistoryTotal) 条"
                         : "共 \(store.clipHistoryTotal) 条")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }

            Section {
                if store.clipHistory.isEmpty && !store.clipHistoryLoading {
                    VStack(spacing: 6) {
                        Image(systemName: "doc.on.clipboard")
                            .font(.title2).foregroundStyle(.secondary)
                        Text(isFiltering ? "没找到匹配的记录" : "暂无剪贴板历史")
                            .foregroundStyle(.secondary)
                        if !isFiltering {
                            Text("在电脑或手机复制内容后会自动存到这里")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                }

                ForEach(store.clipHistory) { entry in
                    Button {
                        Task { await store.restoreClipHistoryWithToast(entry) }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.text)
                                .font(.subheadline)
                                .lineLimit(3)
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                            HStack(spacing: 8) {
                                Text(entry.timeText)
                                Text(entry.fromLabel)
                                Spacer()
                                Image(systemName: "doc.on.doc")
                            }
                            .font(.caption).foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onAppear {
                        if entry.seq == store.clipHistory.last?.seq {
                            Task { await store.loadMoreClipHistory() }
                        }
                    }
                }
                .onDelete { offsets in
                    let entries = offsets.map { store.clipHistory[$0] }
                    Task {
                        for entry in entries {
                            do { try await store.deleteClipHistory(entry) }
                            catch { store.showToast("删除失败：\(error.localizedDescription)") }
                        }
                    }
                }

                if store.clipHistoryLoading {
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                } else if let error = store.clipHistoryError {
                    Button {
                        Task { await store.reloadClipHistory() }
                    } label: {
                        Label("加载失败，点这里重试（\(error)）",
                              systemImage: "arrow.clockwise")
                            .font(.footnote)
                    }
                } else if !store.clipHistoryHasMore && !store.clipHistory.isEmpty {
                    Text("已显示全部 \(store.clipHistoryCount) 条")
                        .font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            } footer: {
                Text("点一条复制到手机并恢复成电脑当前剪贴板；左滑删除单条。")
            }
        }
        .navigationTitle("剪贴板历史")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜索剪贴板内容")
        .onChange(of: searchText) { newValue in
            searchTask?.cancel()
            searchTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard !Task.isCancelled else { return }
                store.clipHistoryQuery = newValue
                await store.reloadClipHistory()
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button(role: .destructive) {
                        showClearConfirm = true
                    } label: {
                        Label("清空全部历史", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .disabled(store.clipHistoryTotal == 0)
            }
        }
        .confirmationDialog("清空全部剪贴板历史？",
                            isPresented: $showClearConfirm,
                            titleVisibility: .visible) {
            Button("清空全部", role: .destructive) {
                Task {
                    do {
                        try await store.clearClipHistory()
                        store.showToast("剪贴板历史已清空")
                    } catch {
                        store.showToast("清空失败：\(error.localizedDescription)")
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("中枢上保存的 \(store.clipHistoryTotal) 条记录会全部删除，删了找不回来。")
        }
        .refreshable {
            await store.loadClipSources()
            await store.reloadClipHistory()
        }
        .onAppear {
            store.clipHistoryBrowsing = true
            Task {
                await store.loadClipSources()
                await store.reloadClipHistory()
            }
        }
        .onDisappear {
            store.clipHistoryBrowsing = false
            searchTask?.cancel()
            // 离开历史页后打字页预览恢复为最新记录，不带筛选
            if isFiltering {
                store.clipHistoryQuery = ""
                store.clipHistoryFrom = nil
                Task { await store.reloadClipHistory() }
            }
        }
    }

    private func selectSource(_ from: String?) {
        guard store.clipHistoryFrom != from else { return }
        store.clipHistoryFrom = from
        Task { await store.reloadClipHistory() }
    }
}
