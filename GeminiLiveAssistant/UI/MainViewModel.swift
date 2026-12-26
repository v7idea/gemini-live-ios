import AVFoundation
import Combine
import Foundation
import UIKit

@MainActor
final class MainViewModel: ObservableObject {

    @Published var apiKey: String = ""
    @Published var selectedVoice: String = "Puck"
    @Published var selectedModel: String = "gemini-4-live"
    @Published var connectionState: LiveConnectionState = .idle
    @Published var messages: [ChatMessage] = []
    @Published var longTermFacts: [String] = []
    @Published var hasValidHandle: Bool = false
    @Published var statusText: String = "請輸入 API Key 並點擊「開始」進行對話"
    @Published var errorText: String? = nil
    @Published var showClearConfirmDialog: Bool = false
    @Published var isSettingsExpanded: Bool = true
    @Published var hasCameraPermission: Bool = false
    @Published var hasMicPermission: Bool = false
    @Published var micInputLevel: Float = 0.0
    @Published var sentAudioPackets: Int = 0
    @Published var receivedAudioPackets: Int = 0

    /// 只要已點擊「開始」（連線中、對話中或自動續傳重連中），主按鈕一律顯示「關閉」；
    /// 按下「關閉」回到 .idle 後，按鈕變回「開始」。
    var isSessionStarted: Bool {
        connectionState != .idle
    }

    var hasAnythingToClear: Bool {
        !messages.isEmpty || !longTermFacts.isEmpty || hasValidHandle
    }

    let cameraManager = FrontCameraManager()

    private let memoryStore = MemoryStore()
    private let audioEngine = LiveAudioEngine()
    private let liveClient = GeminiLiveClient()
    private let delegateBridge = ClientDelegateBridge()

    private var streamingUserMsgId: String?
    private var streamingModelMsgId: String?

    init() {
        delegateBridge.owner = self
        liveClient.delegate = delegateBridge

        cameraManager.onFrameCapturedBase64 = { [weak self] jpegBase64 in
            Task { @MainActor [weak self] in
                guard let self = self, self.connectionState == .active else { return }
                self.liveClient.sendVideoFrame(jpegBase64)
            }
        }

        loadPersistedState()
        refreshPermissionsAndStartPreviewIfAllowed()
    }

    // MARK: - 初始化與權限檢查

    private func loadPersistedState() {
        let savedKey = memoryStore.getApiKey()
        let savedVoice = memoryStore.getVoiceName()
        let savedModel = memoryStore.getModelId()
        let validHandle = memoryStore.getValidResumptionHandle()
        let persisted = memoryStore.loadMemoryData()

        apiKey = savedKey
        selectedVoice = savedVoice
        selectedModel = savedModel
        messages = persisted.messages
        longTermFacts = persisted.facts
        hasValidHandle = (validHandle != nil)
        isSettingsExpanded = savedKey.isEmpty

        if savedKey.isEmpty {
            statusText = "請先輸入 Gemini API Key，再按下「開始」"
        } else if validHandle != nil {
            statusText = "偵測到有效續傳代碼（newHandle），按下「開始」即可接續對話"
        } else if !persisted.messages.isEmpty || !persisted.facts.isEmpty {
            statusText = "已載入先前對話紀錄與長期記憶，按下「開始」即可接續對話"
        } else {
            statusText = "準備就緒，按下「開始」開啟即時語音與鏡頭對話"
        }
    }

    func refreshPermissionsAndStartPreviewIfAllowed() {
        let camAuth = AVCaptureDevice.authorizationStatus(for: .video)
        let micGranted: Bool
        if #available(iOS 17.0, *) {
            micGranted = (AVAudioApplication.shared.recordPermission == .granted)
        } else {
            micGranted = (AVAudioSession.sharedInstance().recordPermission == .granted)
        }

        hasCameraPermission = (camAuth == .authorized)
        hasMicPermission = micGranted

        if hasCameraPermission {
            cameraManager.startPreviewSession()
        } else if camAuth == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    self.hasCameraPermission = granted
                    if granted {
                        self.cameraManager.startPreviewSession()
                    }
                }
            }
        }

        if !micGranted {
            requestMicrophonePermission { [weak self] granted in
                Task { @MainActor [weak self] in
                    self?.hasMicPermission = granted
                }
            }
        }
    }

    private func requestMicrophonePermission(completion: @escaping (Bool) -> Void) {
        if #available(iOS 17.0, *) {
            AVAudioApplication.requestRecordPermission(completionHandler: completion)
        } else {
            AVAudioSession.sharedInstance().requestRecordPermission(completion)
        }
    }

    // MARK: - 設定更新

    func updateApiKey(_ newKey: String) {
        apiKey = newKey
        errorText = nil
        memoryStore.saveApiKey(newKey)
    }

    func updateVoice(_ voiceName: String) {
        guard selectedVoice != voiceName else { return }
        selectedVoice = voiceName
        memoryStore.saveVoiceName(voiceName)
        memoryStore.invalidateResumptionHandle()
        hasValidHandle = false
    }

    func updateModel(_ modelId: String) {
        guard selectedModel != modelId else { return }
        selectedModel = modelId
        memoryStore.saveModelId(modelId)
        memoryStore.invalidateResumptionHandle()
        hasValidHandle = false
    }

    func toggleSettingsExpanded() {
        isSettingsExpanded.toggle()
    }

    // MARK: - 開始 ↔ 關閉對話控制

    func toggleStartStop() {
        if isSessionStarted {
            stopConversation()
        } else {
            ensurePermissionsThenStart()
        }
    }

    private func ensurePermissionsThenStart() {
        requestMicrophonePermission { [weak self] micOK in
            AVCaptureDevice.requestAccess(for: .video) { [weak self] camOK in
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    self.hasMicPermission = micOK
                    self.hasCameraPermission = camOK
                    if camOK {
                        self.cameraManager.startPreviewSession()
                    }
                    guard micOK && camOK else {
                        self.errorText = "請至 iOS「設定」開啟麥克風與相機權限後再開始對話"
                        return
                    }
                    self.startConversation()
                }
            }
        }
    }

    func startConversation() {
        guard !isSessionStarted else { return }

        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            errorText = "請先輸入有效的 Gemini API Key"
            isSettingsExpanded = true
            return
        }

        memoryStore.saveApiKey(trimmedKey)
        connectionState = .connecting
        sentAudioPackets = 0
        receivedAudioPackets = 0
        statusText = "正在連線至 Gemini Live..."
        errorText = nil
        isSettingsExpanded = false
        UIApplication.shared.isIdleTimerDisabled = true

        connectInternal(forceWithoutHandle: false)
    }

    private func connectInternal(forceWithoutHandle: Bool) {
        let handle = forceWithoutHandle ? nil : memoryStore.getValidResumptionHandle()
        let systemInstruction = memoryStore.buildSystemInstruction(
            facts: longTermFacts,
            historyMessages: messages,
            isResumingWithHandle: handle != nil
        )
        hasValidHandle = (handle != nil)

        liveClient.connect(
            apiKey: apiKey,
            modelId: selectedModel,
            voiceName: selectedVoice,
            systemInstruction: systemInstruction,
            resumptionHandle: handle
        )
    }

    func stopConversation(errorMessage: String? = nil, saveState: Bool = true) {
        cameraManager.setStreamingFrames(false)
        audioEngine.stop()
        liveClient.disconnect()
        UIApplication.shared.isIdleTimerDisabled = false

        finalizeStreamingBubble(role: .user)
        finalizeStreamingBubble(role: .model)

        if saveState {
            persistCurrentStateSync()
        }

        let validHandleNow = (memoryStore.getValidResumptionHandle() != nil)
        connectionState = .idle
        micInputLevel = 0.0
        hasValidHandle = validHandleNow
        errorText = errorMessage

        if errorMessage != nil {
            statusText = "對話已停止"
        } else if validHandleNow || !messages.isEmpty {
            statusText = "對話已關閉（下次按「開始」可接續對話）"
        } else {
            statusText = "對話已關閉，按下「開始」可重新開啟"
        }
    }

    // MARK: - 清除紀錄與二次確認

    func requestClearHistory() {
        showClearConfirmDialog = true
    }

    func confirmClearHistory() {
        if isSessionStarted {
            stopConversation(saveState: false)
        }
        streamingUserMsgId = nil
        streamingModelMsgId = nil
        memoryStore.clearAllConversationAndMemory()

        messages = []
        longTermFacts = []
        hasValidHandle = false
        showClearConfirmDialog = false
        statusText = "已清除所有對話紀錄與長期記憶"
        errorText = nil
    }

    // MARK: - App 退至背景或滑掉時立即同步落盤

    func onAppBackgroundedOrTerminating() {
        persistCurrentStateSync()
    }

    func onAppForegrounded() {
        if let importedKey = memoryStore.consumeImportedApiKeyIfPresent() {
            apiKey = importedKey
            isSettingsExpanded = false
            if connectionState == .idle {
                statusText = "已匯入 API Key，按下「開始」開啟即時語音與鏡頭對話"
                errorText = nil
            }
        }
    }

    // MARK: - WebSocket 事件處理

    fileprivate func handleSessionReady(resumedWithHandle: Bool) {
        let hint: String
        if resumedWithHandle {
            hint = "已透過 newHandle 無縫接續先前的對話"
        } else if !messages.isEmpty || !longTermFacts.isEmpty {
            hint = "已載入本地長期記憶與歷史紀錄，開始對話"
        } else {
            hint = "已連上 Gemini Live，請直接說話！"
        }

        connectionState = .active
        statusText = hint
        errorText = nil
        cameraManager.setStreamingFrames(true)

        let client = liveClient
        audioEngine.start(
            onMicPcmBase64: { [weak self] chunk in
                client.sendAudioChunk(chunk)
                Task { @MainActor [weak self] in
                    self?.sentAudioPackets += 1
                }
            },
            onMicLevel: { [weak self] level in
                Task { @MainActor [weak self] in
                    self?.micInputLevel = level
                }
            },
            onError: { [weak self] errMsg in
                Task { @MainActor [weak self] in
                    self?.stopConversation(errorMessage: errMsg)
                }
            }
        )
    }

    fileprivate func handleAudioChunk(_ pcm24kBase64: String) {
        receivedAudioPackets += 1
        audioEngine.enqueueOutputPcmBase64(pcm24kBase64)
    }

    fileprivate func handleInputTranscript(_ delta: String) {
        appendStreamingTranscript(role: .user, delta: delta)
    }

    fileprivate func handleOutputTranscript(_ delta: String) {
        finalizeStreamingBubble(role: .user)
        appendStreamingTranscript(role: .model, delta: delta)
    }

    fileprivate func handleInterrupted() {
        audioEngine.interruptPlayback()
        finalizeStreamingBubble(role: .model)
        persistCurrentStateAsync()
    }

    fileprivate func handleTurnComplete() {
        finalizeStreamingBubble(role: .user)
        finalizeStreamingBubble(role: .model)
        persistCurrentStateAsync()
    }

    fileprivate func handleNewResumptionHandle(_ newHandle: String) {
        memoryStore.saveResumptionHandle(newHandle)
        hasValidHandle = true
    }

    fileprivate func handleSaveMemoryFact(_ fact: String) {
        let snapshotMsgs = messages
        let store = memoryStore
        Task { [weak self] in
            let updated = await Task.detached(priority: .utility) {
                store.addLongTermFact(fact, currentMessages: snapshotMsgs)
            }.value
            self?.longTermFacts = updated
            self?.statusText = "已自動記住：\(fact)"
        }
    }

    fileprivate func handleServerGoAway() {
        guard connectionState != .idle else { return }
        cameraManager.setStreamingFrames(false)
        audioEngine.stop()
        connectionState = .reconnecting
        statusText = "連線週期輪替，正在透過 newHandle 自動續傳..."
        connectInternal(forceWithoutHandle: false)
    }

    fileprivate func handleResumptionHandleRejected() {
        memoryStore.invalidateResumptionHandle()
        hasValidHandle = false
        connectionState = .reconnecting
        statusText = "舊續傳代碼已過期，自動改以本地長期記憶接續對話..."
        connectInternal(forceWithoutHandle: true)
    }

    fileprivate func handleDisconnected(_ errorMessage: String?) {
        stopConversation(errorMessage: errorMessage)
    }

    // MARK: - 逐字稿串流氣泡管理與落盤

    private func appendStreamingTranscript(role: MessageRole, delta: String) {
        guard !delta.isEmpty else { return }
        let activeId = (role == .user) ? streamingUserMsgId : streamingModelMsgId

        if let targetId = activeId,
           let idx = messages.firstIndex(where: { $0.id == targetId }) {
            messages[idx].text += delta
            messages[idx].isStreaming = true
            return
        }

        let newMsg = ChatMessage(role: role, text: delta, isStreaming: true)
        if role == .user {
            streamingUserMsgId = newMsg.id
        } else {
            streamingModelMsgId = newMsg.id
        }
        messages.append(newMsg)
    }

    private func finalizeStreamingBubble(role: MessageRole) {
        let activeId = (role == .user) ? streamingUserMsgId : streamingModelMsgId
        guard let targetId = activeId else { return }

        messages = messages.compactMap { msg in
            guard msg.id == targetId else { return msg }
            var updated = msg
            updated.text = updated.text.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.isStreaming = false
            return updated.text.isEmpty ? nil : updated
        }

        if role == .user {
            streamingUserMsgId = nil
        } else {
            streamingModelMsgId = nil
        }
    }

    private func persistCurrentStateAsync() {
        let factsSnapshot = longTermFacts
        let messagesSnapshot = messages
        let store = memoryStore
        Task.detached(priority: .utility) {
            store.saveMemoryData(facts: factsSnapshot, messages: messagesSnapshot)
        }
    }

    private func persistCurrentStateSync() {
        memoryStore.saveMemoryData(facts: longTermFacts, messages: messages)
    }
}

/// 背景執行緒轉發至 MainActor 的橋接器
private final class ClientDelegateBridge: GeminiLiveClientDelegate {
    weak var owner: MainViewModel?

    func onSessionReady(resumedWithHandle: Bool) {
        Task { @MainActor [weak owner] in
            owner?.handleSessionReady(resumedWithHandle: resumedWithHandle)
        }
    }

    func onAudioChunkBase64(_ pcm24kBase64: String) {
        // 音訊塊直接於背景佇列排入播放器以保持最低延遲
        Task { @MainActor [weak owner] in
            owner?.handleAudioChunk(pcm24kBase64)
        }
    }

    func onInputTranscriptDelta(_ text: String) {
        Task { @MainActor [weak owner] in
            owner?.handleInputTranscript(text)
        }
    }

    func onOutputTranscriptDelta(_ text: String) {
        Task { @MainActor [weak owner] in
            owner?.handleOutputTranscript(text)
        }
    }

    func onInterrupted() {
        Task { @MainActor [weak owner] in
            owner?.handleInterrupted()
        }
    }

    func onTurnComplete() {
        Task { @MainActor [weak owner] in
            owner?.handleTurnComplete()
        }
    }

    func onNewResumptionHandle(_ newHandle: String) {
        Task { @MainActor [weak owner] in
            owner?.handleNewResumptionHandle(newHandle)
        }
    }

    func onSaveMemoryFact(_ fact: String) {
        Task { @MainActor [weak owner] in
            owner?.handleSaveMemoryFact(fact)
        }
    }

    func onServerGoAway(_ timeLeft: String) {
        Task { @MainActor [weak owner] in
            owner?.handleServerGoAway()
        }
    }

    func onResumptionHandleRejected(_ reason: String) {
        Task { @MainActor [weak owner] in
            owner?.handleResumptionHandleRejected()
        }
    }

    func onDisconnected(_ errorMessage: String?) {
        Task { @MainActor [weak owner] in
            owner?.handleDisconnected(errorMessage)
        }
    }
}
