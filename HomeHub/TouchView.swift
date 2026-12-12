import SwiftUI

struct TouchView: View {
    @EnvironmentObject var store: HubStore
    @State private var lastTranslation: CGSize = .zero
    @State private var sensitivity: Double = 1.6

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Text("滑动移鼠标，轻点是左键。躺床上操控电脑。")
                    .font(.subheadline).foregroundStyle(.secondary)

                RoundedRectangle(cornerRadius: 22)
                    .fill(Color(.secondarySystemBackground))
                    .overlay {
                        VStack(spacing: 8) {
                            Image(systemName: "hand.tap.fill")
                                .font(.system(size: 40)).foregroundStyle(.tertiary)
                            Text("触控板").foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxHeight: .infinity)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                let dx = Int((value.translation.width - lastTranslation.width) * sensitivity)
                                let dy = Int((value.translation.height - lastTranslation.height) * sensitivity)
                                lastTranslation = value.translation
                                if dx != 0 || dy != 0 {
                                    store.touch(type: "move", dx: dx, dy: dy)
                                }
                            }
                            .onEnded { value in
                                let moved = hypot(value.translation.width, value.translation.height)
                                if moved < 6 {
                                    store.touch(type: "click", button: "left")
                                }
                                lastTranslation = .zero
                            }
                    )

                HStack(spacing: 12) {
                    padButton("左键", "cursorarrow.click") { store.touch(type: "click", button: "left") }
                    padButton("右键", "cursorarrow.click.2") { store.touch(type: "click", button: "right") }
                    padButton("上滚", "chevron.up") { store.touch(type: "scroll", dy: 3) }
                    padButton("下滚", "chevron.down") { store.touch(type: "scroll", dy: -3) }
                }

                HStack(spacing: 12) {
                    keyButton("回车", "enter")
                    keyButton("退格", "backspace")
                    keyButton("空格", "space")
                    keyButton("Esc", "esc")
                    keyButton("Tab", "tab")
                }

                HStack(spacing: 12) {
                    padButton("上一首", "backward.fill") { store.touch(type: "key", key: "media_prev") }
                    padButton("播放/暂停", "playpause.fill") { store.touch(type: "key", key: "media_play_pause") }
                    padButton("下一首", "forward.fill") { store.touch(type: "key", key: "media_next") }
                    padButton("音量-", "speaker.wave.1.fill") { store.touch(type: "key", key: "volume_down") }
                    padButton("音量+", "speaker.wave.3.fill") { store.touch(type: "key", key: "volume_up") }
                }

                HStack {
                    Text("灵敏度").font(.subheadline).foregroundStyle(.secondary)
                    Slider(value: $sensitivity, in: 0.6...3.2)
                }
            }
            .padding(20)
            .navigationTitle("操控电脑")
        }
    }

    func padButton(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                Text(title).font(.caption)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
        }
        .buttonStyle(.bordered)
    }

    func keyButton(_ title: String, _ key: String) -> some View {
        Button(title) { store.touch(type: "key", key: key) }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(Color(.secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 12))
    }
}
