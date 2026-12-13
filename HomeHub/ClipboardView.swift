import SwiftUI

// MARK: - 剪贴板（设置二级页：自动同步开关 + 内容列表）
//
// 不占底部 Tab，由「设置 → 剪贴板」进入（家庭设备 → 本机手机也可进），
// 本页不再自带 NavigationStack，挂在调用方的导航栈下、返回键正常。
// 顶部调自动同步开关/看状态/立即同步，下方是内容列表：历史存在中枢上
// （服务端持久化，分页 50 条/页，最新在前），点一条复制到手机并恢复
// 成电脑当前剪贴板。

struct ClipboardView: View {
    @EnvironmentObject var store: HubStore
    @State private var searchText = ""
    @State private var searchTask: Task<Void, Never>? = nil

    private var isSearching: Bool { !store.clipHistoryQuery.isEmpty }

    var body: some View {
        List {
            Section {
                Toggle("自动同步", isOn: $store.clipAutoSync)
                HStack(spacing: 8) {
                    Circle()
                        .fill(store.clipAutoSync && store.connected
                              ? .green : .secondary)
                        .frame(width: 8, height: 8)
                    Text(store.clipSyncStatus)
                        .font(.footnote).foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Text(isSearching
                         ? "找到 \(store.clipHistoryCount) 条 / 共 \(store.clipHistoryTotal) 条"
                         : "共 \(store.clipHistoryTotal) 条")
                        .font(.footnote).foregroundStyle(.secondary)
                        .fixedSize()
                }
                Button {
                    store.clipboardForeground()
                    store.showToast("已立即同步一次")
                } label: {
                    Label("立即同步一次",
                          systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(!store.clipAutoSync || !store.isPaired)
            } footer: {
                Text("打开 App 或切回前台时自动双向同步：手机复制的到电脑，电脑复制的到手机。iOS 不允许后台读写剪贴板，所以不在后台偷偷同步。下面点一条记录，恢复到电脑剪贴板。")
            }

            Section("剪贴板内容") {
                if store.clipHistory.isEmpty && !store.clipHistoryLoading {
                    Text(isSearching ? "没找到匹配的记录" : "暂无剪贴板记录")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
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
            }
        }
        .navigationTitle("剪贴板")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜索剪贴板内容")
        .dismissKeyboardToolbar()
        .onChange(of: searchText) { newValue in
            searchTask?.cancel()
            searchTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard !Task.isCancelled else { return }
                store.clipHistoryQuery = newValue
                await store.reloadClipHistory()
            }
        }
        .refreshable {
            await store.reloadClipHistory()
        }
        .onAppear {
            store.clipHistoryBrowsing = true
            Task { await store.reloadClipHistory() }
        }
        .onDisappear {
            store.clipHistoryBrowsing = false
            searchTask?.cancel()
            // 离开剪贴板页后清掉搜索，回来是最新记录
            if isSearching {
                searchText = ""
                store.clipHistoryQuery = ""
                Task { await store.reloadClipHistory() }
            }
        }
    }
}
