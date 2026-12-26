import SwiftUI

struct MainScreen: View {
    @ObservedObject var viewModel: MainViewModel
    @State private var showApiKey: Bool = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                // 1. 可收合的 API Key、音色與模型設定卡
                if viewModel.isSettingsExpanded {
                    settingsCard
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                // 2. 前置鏡頭即時預覽 ＋ 續傳狀態與長期記憶摘要列
                cameraAndMemoryHeader

                // 3. Gemini 回傳與雙向對話文字視窗
                conversationWindow

                // 4. 底部控制列：「開始 ↔ 關閉」切換按鈕 ＋ 「清除」按鈕
                bottomActionBar
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Gemini Live 即時語音視覺助手")
                            .font(.headline)
                        Text(connectionStateLabel)
                            .font(.caption2)
                            .foregroundStyle(
                                viewModel.connectionState == .active
                                    ? Color(red: 0.11, green: 0.53, blue: 0.25)
                                    : .secondary
                            )
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            viewModel.toggleSettingsExpanded()
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(viewModel.isSettingsExpanded ? "收合設定" : "API 設定")
                                .font(.subheadline)
                            Image(systemName: viewModel.isSettingsExpanded ? "chevron.up" : "chevron.down")
                                .font(.caption)
                        }
                    }
                }
            }
            // 清除前的二次確認視窗
            .alert("確認清除紀錄？", isPresented: $viewModel.showClearConfirmDialog) {
                Button("取消", role: .cancel) {}
                Button("確定清除", role: .destructive) {
                    viewModel.confirmClearHistory()
                }
            } message: {
                Text("確定要清除之前所有的對話紀錄、續傳狀態（newHandle）與長期記憶嗎？\n\n清除後將無法復原。")
            }
        }
    }

    private var connectionStateLabel: String {
        switch viewModel.connectionState {
        case .idle:
            return "待機中"
        case .connecting:
            return "連線中..."
        case .active:
            return "對話進行中（麥克風＋前置鏡頭）"
        case .reconnecting:
            return "自動續傳連線中..."
        }
    }

    // MARK: - 1. API Key 與音色設定卡

    private var settingsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Gemini API Key（自備 Key，自動儲存於本機）")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Group {
                    if showApiKey {
                        TextField(
                            "貼上 Google AI Studio 產生的 API Key",
                            text: Binding(
                                get: { viewModel.apiKey },
                                set: { viewModel.updateApiKey($0) }
                            )
                        )
                    } else {
                        SecureField(
                            "貼上 Google AI Studio 產生的 API Key",
                            text: Binding(
                                get: { viewModel.apiKey },
                                set: { viewModel.updateApiKey($0) }
                            )
                        )
                    }
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.subheadline)

                Button {
                    showApiKey.toggle()
                } label: {
                    Image(systemName: showApiKey ? "eye.slash" : "eye")
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .background(Color(.systemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color(.separator), lineWidth: 0.8)
            )
            .disabled(viewModel.isSessionStarted)

            Text("選擇語音音色：")
                .font(.caption)
                .foregroundStyle(.secondary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(defaultVoices) { voice in
                        SelectableChip(
                            title: voice.displayName,
                            isSelected: viewModel.selectedVoice == voice.voiceName,
                            isEnabled: !viewModel.isSessionStarted
                        ) {
                            viewModel.updateVoice(voice.voiceName)
                        }
                    }
                }
            }

            Text("Live 模型：")
                .font(.caption)
                .foregroundStyle(.secondary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(defaultModels) { model in
                        SelectableChip(
                            title: model.displayName,
                            isSelected: viewModel.selectedModel == model.modelId,
                            isEnabled: !viewModel.isSessionStarted
                        ) {
                            viewModel.updateModel(model.modelId)
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - 2. 前置鏡頭與記憶狀態列

    private var cameraAndMemoryHeader: some View {
        let isLive = (viewModel.connectionState == .active)

        return HStack(alignment: .center, spacing: 12) {
            ZStack(alignment: .topLeading) {
                if viewModel.hasCameraPermission {
                    FrontCameraPreviewView(session: viewModel.cameraManager.captureSession)
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "video.fill")
                            .foregroundStyle(.white.opacity(0.75))
                        Text("需相機權限")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
                }

                HStack(spacing: 4) {
                    Circle()
                        .fill(isLive ? Color.green : Color.gray)
                        .frame(width: 7, height: 7)
                    Text(isLive ? "前鏡頭 1FPS" : "前鏡頭待機")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Color.black.opacity(0.6))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .padding(5)
            }
            .frame(width: 108, height: 140)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(
                        isLive ? Color(red: 0.11, green: 0.53, blue: 0.25) : Color(.separator),
                        lineWidth: isLive ? 2 : 1
                    )
            )

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    StatusPill(
                        text: viewModel.hasValidHandle ? "newHandle：已就緒" : "newHandle：待建立",
                        highlighted: viewModel.hasValidHandle
                    )
                    StatusPill(
                        text: "長期記憶：\(viewModel.longTermFacts.count) 筆",
                        highlighted: !viewModel.longTermFacts.isEmpty
                    )
                }

                Text(viewModel.errorText ?? viewModel.statusText)
                    .font(.footnote)
                    .foregroundStyle(viewModel.errorText != nil ? Color.red : Color.primary)
                    .lineLimit(3)

                if viewModel.connectionState == .active {
                    HStack(spacing: 6) {
                        Image(systemName: "waveform")
                            .font(.caption2)
                            .foregroundStyle(Color(red: 0.11, green: 0.53, blue: 0.25))
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Color(.tertiarySystemFill))
                                Capsule()
                                    .fill(Color(red: 0.11, green: 0.53, blue: 0.25))
                                    .frame(width: max(6, geo.size.width * CGFloat(viewModel.micInputLevel)))
                                    .animation(.easeOut(duration: 0.12), value: viewModel.micInputLevel)
                            }
                        }
                        .frame(height: 6)

                        Text("收音:\(viewModel.sentAudioPackets) 回覆:\(viewModel.receivedAudioPackets)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }

                if let latestFact = viewModel.longTermFacts.last {
                    Text("最新記憶：\(latestFact)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color(.tertiarySystemFill))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - 3. 對話文字視窗

    private var conversationWindow: some View {
        ScrollViewReader { proxy in
            ZStack {
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color(.secondarySystemBackground).opacity(0.65))

                if viewModel.messages.isEmpty {
                    Text("對話文字視窗\n\n點擊下方「開始」後即可直接開口對話，\nGemini 回傳的語音內容會即時顯示於此，\n滑掉或關閉 App 重開後仍會自動保留並接續。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(24)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(viewModel.messages) { msg in
                                ChatBubbleRow(message: msg)
                                    .id(msg.id)
                            }
                        }
                        .padding(12)
                    }
                    .onChange(of: viewModel.messages.count) { _ in
                        scrollToLatest(proxy: proxy)
                    }
                    .onChange(of: viewModel.messages.last?.text ?? "") { _ in
                        scrollToLatest(proxy: proxy)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func scrollToLatest(proxy: ScrollViewProxy) {
        guard let lastId = viewModel.messages.last?.id else { return }
        withAnimation(.easeOut(duration: 0.15)) {
            proxy.scrollTo(lastId, anchor: .bottom)
        }
    }

    // MARK: - 4. 底部按鈕列

    private var bottomActionBar: some View {
        HStack(spacing: 12) {
            // 主控制按鈕：待機顯示「開始」，開啟後顯示紅色「關閉」，按下關閉變回「開始」
            Button {
                viewModel.toggleStartStop()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: viewModel.isSessionStarted ? "phone.down.fill" : "mic.fill")
                    Text(viewModel.isSessionStarted ? "關閉" : "開始")
                        .font(.system(size: 17, weight: .bold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(
                    viewModel.isSessionStarted
                        ? Color(red: 0.85, green: 0.19, blue: 0.15)
                        : Color.accentColor
                )
                .clipShape(RoundedRectangle(cornerRadius: 14))
            }

            // 清除按鈕（觸發二次確認彈窗）
            Button {
                viewModel.requestClearHistory()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "trash")
                    Text("清除")
                        .font(.system(size: 15, weight: .semibold))
                }
                .padding(.horizontal, 16)
                .frame(height: 52)
                .background(Color(.systemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(
                            viewModel.hasAnythingToClear ? Color.primary.opacity(0.35) : Color.secondary.opacity(0.2),
                            lineWidth: 1
                        )
                )
            }
            .disabled(!viewModel.hasAnythingToClear)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - 子元件

private struct SelectableChip: View {
    let title: String
    let isSelected: Bool
    let isEnabled: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            Text(title)
                .font(.caption)
                .fontWeight(isSelected ? .semibold : .regular)
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(isSelected ? Color.accentColor : Color(.systemBackground))
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .stroke(isSelected ? Color.clear : Color(.separator), lineWidth: 0.8)
                )
        }
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1.0 : 0.6)
    }
}

private struct StatusPill: View {
    let text: String
    let highlighted: Bool

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(highlighted ? Color.accentColor : Color.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                highlighted
                    ? Color.accentColor.opacity(0.14)
                    : Color(.tertiarySystemFill)
            )
            .clipShape(Capsule())
    }
}

private struct ChatBubbleRow: View {
    let message: ChatMessage

    var body: some View {
        let isUser = (message.role == .user)

        VStack(alignment: isUser ? .trailing : .leading, spacing: 3) {
            Text(isUser ? "你" : "Gemini")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)

            Text(message.isStreaming ? "\(message.text) ▍" : message.text)
                .font(.body)
                .foregroundStyle(isUser ? Color.white : Color.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(isUser ? Color.accentColor : Color(.systemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .shadow(color: .black.opacity(0.05), radius: 1, x: 0, y: 1)
                .frame(maxWidth: 300, alignment: isUser ? .trailing : .leading)
        }
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
    }
}
