import Foundation

/// Gemini Live WebSocket 事件回呼介面（完整對齊 Android 版 Listener）
protocol GeminiLiveClientDelegate: AnyObject {
    func onSessionReady(resumedWithHandle: Bool)
    func onAudioChunkBase64(_ pcm24kBase64: String)
    func onInputTranscriptDelta(_ text: String)
    func onOutputTranscriptDelta(_ text: String)
    func onInterrupted()
    func onTurnComplete()
    func onNewResumptionHandle(_ newHandle: String)
    func onSaveMemoryFact(_ fact: String)
    func onServerGoAway(_ timeLeft: String)
    func onResumptionHandleRejected(_ reason: String)
    func onDisconnected(_ errorMessage: String?)
}

/// Gemini Live API (v1beta BidiGenerateContent) 原生 URLSessionWebSocketTask 用戶端
final class GeminiLiveClient: NSObject, URLSessionWebSocketDelegate {

    weak var delegate: GeminiLiveClientDelegate?

    private let endpointBase = "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
    private let stateLock = NSLock()

    private var urlSession: URLSession?
    private var webSocketTask: URLSessionWebSocketTask?
    private var pingTimer: DispatchSourceTimer?

    private var pendingModelId: String = "gemini-4-live"
    private var pendingVoiceName: String = "Puck"
    private var pendingSystemInstruction: String = ""
    private var activeResumptionHandle: String?

    private var isSetupCompleted = false
    private var isManuallyClosed = false

    func connect(
        apiKey: String,
        modelId: String,
        voiceName: String,
        systemInstruction: String,
        resumptionHandle: String?
    ) {
        disconnectInternal()

        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: endpointBase) else {
            delegate?.onDisconnected("無效的 WebSocket 網址")
            return
        }
        components.queryItems = [URLQueryItem(name: "key", value: trimmedKey)]
        guard let url = components.url else {
            delegate?.onDisconnected("API Key 格式無效")
            return
        }

        stateLock.lock()
        pendingModelId = modelId
        pendingVoiceName = voiceName
        pendingSystemInstruction = systemInstruction
        activeResumptionHandle = resumptionHandle
        isSetupCompleted = false
        isManuallyClosed = false

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        let task = session.webSocketTask(with: url)
        // 放寬單一 WebSocket 封包上限至 16MB，避免較長 PCM 音訊塊溢位
        task.maximumMessageSize = 16 * 1024 * 1024

        urlSession = session
        webSocketTask = task
        stateLock.unlock()

        task.resume()
        receiveNextMessage(for: task)
        startPingTimer(for: task)
    }

    func sendAudioChunk(_ pcm16kBase64: String) {
        stateLock.lock()
        let ready = isSetupCompleted && !isManuallyClosed
        let task = webSocketTask
        stateLock.unlock()
        guard ready, let activeTask = task else { return }

        let payload: [String: Any] = [
            "realtimeInput": [
                "audio": [
                    "mimeType": "audio/pcm;rate=16000",
                    "data": pcm16kBase64
                ]
            ]
        ]
        sendJSONObject(payload, on: activeTask)
    }

    func sendVideoFrame(_ jpegBase64: String) {
        stateLock.lock()
        let ready = isSetupCompleted && !isManuallyClosed
        let task = webSocketTask
        stateLock.unlock()
        guard ready, let activeTask = task else { return }

        let payload: [String: Any] = [
            "realtimeInput": [
                "video": [
                    "mimeType": "image/jpeg",
                    "data": jpegBase64
                ]
            ]
        ]
        sendJSONObject(payload, on: activeTask)
    }

    func disconnect() {
        disconnectInternal()
    }

    // MARK: - URLSessionWebSocketDelegate

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocolName: String?
    ) {
        stateLock.lock()
        guard self.webSocketTask === webSocketTask, !isManuallyClosed else {
            stateLock.unlock()
            return
        }
        let setupDict = buildSetupDictionary(
            modelId: pendingModelId,
            voiceName: pendingVoiceName,
            systemInstruction: pendingSystemInstruction,
            resumptionHandle: activeResumptionHandle
        )
        stateLock.unlock()

        sendJSONObject(setupDict, on: webSocketTask)
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        let reasonStr = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        handleConnectionTerminated(
            for: webSocketTask,
            closeCodeRaw: closeCode.rawValue,
            reason: reasonStr
        )
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let wsTask = task as? URLSessionWebSocketTask, let err = error else { return }
        handleConnectionTerminated(
            for: wsTask,
            closeCodeRaw: -1,
            reason: err.localizedDescription
        )
    }

    // MARK: - Private Implementation

    private func disconnectInternal() {
        stateLock.lock()
        isManuallyClosed = true
        isSetupCompleted = false
        pingTimer?.cancel()
        pingTimer = nil
        let oldTask = webSocketTask
        let oldSession = urlSession
        webSocketTask = nil
        urlSession = nil
        stateLock.unlock()

        oldTask?.cancel(with: .normalClosure, reason: nil)
        oldSession?.invalidateAndCancel()
    }

    private func startPingTimer(for task: URLSessionWebSocketTask) {
        pingTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 20, repeating: 20)
        timer.setEventHandler { [weak self, weak task] in
            guard let self = self, let activeTask = task else { return }
            self.stateLock.lock()
            let valid = (self.webSocketTask === activeTask) && !self.isManuallyClosed
            self.stateLock.unlock()
            if valid {
                activeTask.sendPing { _ in }
            }
        }
        pingTimer = timer
        timer.resume()
    }

    private func receiveNextMessage(for task: URLSessionWebSocketTask) {
        task.receive { [weak self, weak task] result in
            guard let self = self, let activeTask = task else { return }

            self.stateLock.lock()
            let stillActive = (self.webSocketTask === activeTask) && !self.isManuallyClosed
            self.stateLock.unlock()
            guard stillActive else { return }

            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    self.handleServerMessage(rawString: text, task: activeTask)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        self.handleServerMessage(rawString: text, task: activeTask)
                    }
                @unknown default:
                    break
                }
                self.receiveNextMessage(for: activeTask)

            case .failure(let error):
                self.handleConnectionTerminated(
                    for: activeTask,
                    closeCodeRaw: -1,
                    reason: error.localizedDescription
                )
            }
        }
    }

    private func handleConnectionTerminated(
        for task: URLSessionWebSocketTask,
        closeCodeRaw: Int,
        reason: String
    ) {
        stateLock.lock()
        guard self.webSocketTask === task else {
            stateLock.unlock()
            return
        }
        let manual = isManuallyClosed
        let setupDone = isSetupCompleted
        let usedHandle = activeResumptionHandle
        pingTimer?.cancel()
        pingTimer = nil
        webSocketTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
        stateLock.unlock()

        guard !manual else { return }

        // 若帶舊 newHandle 連線但尚未完成 setup 就被拒絕，自動觸發無感降級重連
        if !setupDone, let handle = usedHandle, !handle.isEmpty {
            let msg = reason.isEmpty ? "續傳代碼已失效 (code=\(closeCodeRaw))" : reason
            delegate?.onResumptionHandleRejected(msg)
            return
        }

        if closeCodeRaw == URLSessionWebSocketTask.CloseCode.normalClosure.rawValue {
            delegate?.onDisconnected(nil)
        } else {
            let detail = reason.isEmpty ? "請檢查 API Key 或網路狀態" : reason
            delegate?.onDisconnected("連線已中斷：\(detail)")
        }
    }

    private func buildSetupDictionary(
        modelId: String,
        voiceName: String,
        systemInstruction: String,
        resumptionHandle: String?
    ) -> [String: Any] {
        let fullModelName = modelId.hasPrefix("models/") ? modelId : "models/\(modelId)"

        var generationConfig: [String: Any] = [
            "responseModalities": ["AUDIO"],
            "speechConfig": [
                "voiceConfig": [
                    "prebuiltVoiceConfig": [
                        "voiceName": voiceName
                    ]
                ],
                "languageCode": "cmn-TW"
            ]
        ]

        if modelId.contains("gemini-4") {
            generationConfig["thinkingConfig"] = [
                "thinkingLevel": "MINIMAL"
            ]
        }

        let saveMemoryDecl: [String: Any] = [
            "name": "save_memory",
            "description": "將使用者的重要個人資訊、名字、喜好、習慣或要求記住的事項存入永久記憶庫。",
            "behavior": "NON_BLOCKING",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "fact": [
                        "type": "STRING",
                        "description": "要永久記住的一句話具體事實，例如：使用者名字叫 Louis"
                    ]
                ],
                "required": ["fact"]
            ]
        ]

        var sessionResumptionDict: [String: Any] = [:]
        if let handle = resumptionHandle, !handle.isEmpty {
            sessionResumptionDict["handle"] = handle
        }

        let setupDict: [String: Any] = [
            "model": fullModelName,
            "generationConfig": generationConfig,
            "systemInstruction": [
                "parts": [
                    ["text": systemInstruction]
                ]
            ],
            "inputAudioTranscription": [String: Any](),
            "outputAudioTranscription": [String: Any](),
            "contextWindowCompression": [
                "triggerTokens": 12000,
                "slidingWindow": [
                    "targetTokens": 6000
                ]
            ],
            "sessionResumption": sessionResumptionDict,
            "tools": [
                [
                    "functionDeclarations": [saveMemoryDecl]
                ]
            ]
        ]

        return ["setup": setupDict]
    }

    private func handleServerMessage(rawString: String, task: URLSessionWebSocketTask) {
        guard let data = rawString.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }

        // 1. Setup 握手完成
        if root["setupComplete"] != nil {
            stateLock.lock()
            let firstReady = !isSetupCompleted
            isSetupCompleted = true
            let resumed = !(activeResumptionHandle ?? "").isEmpty
            stateLock.unlock()

            if firstReady {
                delegate?.onSessionReady(resumedWithHandle: resumed)
            }
            return
        }

        // 2. 擷取最新 Session Resumption Handle (newHandle)
        if let update = root["sessionResumptionUpdate"] as? [String: Any] {
            let resumable = update["resumable"] as? Bool ?? false
            let newHandle = (update["newHandle"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if resumable && !newHandle.isEmpty {
                delegate?.onNewResumptionHandle(newHandle)
            }
        }

        // 3. 伺服器 GoAway 預警
        if let goAway = root["goAway"] as? [String: Any] {
            let timeLeft = goAway["timeLeft"] as? String ?? ""
            delegate?.onServerGoAway(timeLeft)
        }

        // 4. 伺服器內容（音訊串流、雙向逐字稿、插話打斷、回合完成）
        if let content = root["serverContent"] as? [String: Any] {
            if let interrupted = content["interrupted"] as? Bool, interrupted {
                delegate?.onInterrupted()
            }

            if let inTrans = content["inputTranscription"] as? [String: Any],
               let text = inTrans["text"] as? String, !text.isEmpty {
                delegate?.onInputTranscriptDelta(text)
            }

            if let outTrans = content["outputTranscription"] as? [String: Any],
               let text = outTrans["text"] as? String, !text.isEmpty {
                delegate?.onOutputTranscriptDelta(text)
            }

            if let modelTurn = content["modelTurn"] as? [String: Any],
               let parts = modelTurn["parts"] as? [[String: Any]] {
                for part in parts {
                    if let inlineData = part["inlineData"] as? [String: Any],
                       let mimeType = inlineData["mimeType"] as? String,
                       mimeType.hasPrefix("audio/"),
                       let b64 = inlineData["data"] as? String,
                       !b64.isEmpty {
                        delegate?.onAudioChunkBase64(b64)
                    }
                }
            }

            if let turnComplete = content["turnComplete"] as? Bool, turnComplete {
                delegate?.onTurnComplete()
            }
        }

        // 5. 處理工具呼叫（save_memory 長期記憶）
        if let toolCall = root["toolCall"] as? [String: Any],
           let functionCalls = toolCall["functionCalls"] as? [[String: Any]] {
            var responses: [[String: Any]] = []
            for fc in functionCalls {
                let callId = fc["id"] as? String ?? ""
                let name = fc["name"] as? String ?? ""
                let args = fc["args"] as? [String: Any] ?? [:]

                if name == "save_memory" {
                    let fact = (args["fact"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !fact.isEmpty {
                        delegate?.onSaveMemoryFact(fact)
                    }
                    responses.append([
                        "id": callId,
                        "name": name,
                        "response": [
                            "result": ["saved": true],
                            "scheduling": "SILENT"
                        ]
                    ])
                }
            }

            if !responses.isEmpty {
                let replyPayload: [String: Any] = [
                    "toolResponse": [
                        "functionResponses": responses
                    ]
                ]
                sendJSONObject(replyPayload, on: task)
            }
        }
    }

    private func sendJSONObject(_ dict: [String: Any], on task: URLSessionWebSocketTask) {
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict),
              let jsonStr = String(data: data, encoding: .utf8) else {
            return
        }
        task.send(.string(jsonStr)) { _ in }
    }
}
