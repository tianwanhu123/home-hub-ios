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
                        ForEach(store.clipHistory.prefix(5)) { entry in
                            Button {
                                store.adoptClipboardText(entry.text)
                                store.showToast("已复制到手机")
                            } label: {
                                HStack {
                                    Text(entry.text)
                                        .font(.subheadline)
                                        .lineLimit(1)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Image(systemName: "doc.on.doc")
                                        .foregroundStyle(.secondary)
                                }
                                .padding(10)
                                .background(Color(.secondarySystemBackground),
                                            in: RoundedRectangle(cornerRadius: 12))
                            }
                        }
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
