import Foundation

/// 本地持久化記憶庫（完整對齊 Android 版規格）：
/// 1. 儲存使用者輸入的 API Key、音色與模型設定。
/// 2. 儲存短期續傳代碼（newHandle）與時間戳記（90 分鐘內有效，支援滑掉重開無縫接續）。
/// 3. 原子寫入（Atomic Write）長期記憶事實與完整對話紀錄至本機 JSON，隔天重開仍可接續上下文。
final class MemoryStore {

    private enum Keys {
        static let apiKey = "gemini_live_api_key"
        static let voiceName = "gemini_live_voice_name"
        static let modelId = "gemini_live_model_id"
        static let resumptionHandle = "gemini_live_resumption_handle"
        static let handleUpdatedAt = "gemini_live_handle_updated_at"
    }

    struct PersistedMemoryData: Codable {
        var facts: [String]
        var messages: [ChatMessage]
    }

    // Google 官方保留 Resumption Handle 約 2 小時，保守抓 90 分鐘內有效
    private let handleTTLSeconds: TimeInterval = 90 * 60
    private let maxStoredFacts = 60
    private let maxStoredMessages = 200
    private let recentTranscriptPromptCount = 30

    private let defaults = UserDefaults.standard
    private let fileLock = NSLock()
    private let memoryFileURL: URL

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.memoryFileURL = dir.appendingPathComponent("gemini_live_memory.json")
        _ = consumeImportedApiKeyIfPresent()
    }

    /// 檢查 Documents/import_api_key.txt 是否存在（供開發期 devicectl 安全匯入金鑰），讀取寫入 UserDefaults 後立即刪除暫存檔
    @discardableResult
    func consumeImportedApiKeyIfPresent() -> String? {
        guard let docDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        let seedURL = docDir.appendingPathComponent("import_api_key.txt")
        guard FileManager.default.fileExists(atPath: seedURL.path),
              let raw = try? String(contentsOf: seedURL, encoding: .utf8) else {
            return nil
        }
        try? FileManager.default.removeItem(at: seedURL)
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        saveApiKey(clean)
        return clean
    }

    // MARK: - API Key 與偏好設定

    func getApiKey() -> String {
        defaults.string(forKey: Keys.apiKey) ?? ""
    }

    func saveApiKey(_ apiKey: String) {
        defaults.set(apiKey.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Keys.apiKey)
    }

    func getVoiceName() -> String {
        defaults.string(forKey: Keys.voiceName) ?? defaultVoices[0].voiceName
    }

    func saveVoiceName(_ voiceName: String) {
        defaults.set(voiceName, forKey: Keys.voiceName)
    }

    func getModelId() -> String {
        defaults.string(forKey: Keys.modelId) ?? defaultModels[0].modelId
    }

    func saveModelId(_ modelId: String) {
        defaults.set(modelId, forKey: Keys.modelId)
    }

    // MARK: - Session Resumption (newHandle)

    func saveResumptionHandle(_ newHandle: String) {
        let trimmed = newHandle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        defaults.set(trimmed, forKey: Keys.resumptionHandle)
        defaults.set(Date().timeIntervalSince1970, forKey: Keys.handleUpdatedAt)
    }

    func getValidResumptionHandle() -> String? {
        guard let handle = defaults.string(forKey: Keys.resumptionHandle),
              !handle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let updatedAt = defaults.double(forKey: Keys.handleUpdatedAt)
        let elapsed = Date().timeIntervalSince1970 - updatedAt
        if updatedAt > 0 && elapsed <= handleTTLSeconds {
            return handle
        } else {
            invalidateResumptionHandle()
            return nil
        }
    }

    func invalidateResumptionHandle() {
        defaults.removeObject(forKey: Keys.resumptionHandle)
        defaults.removeObject(forKey: Keys.handleUpdatedAt)
    }

    // MARK: - 長期記憶事實與歷史對話紀錄

    func loadMemoryData() -> PersistedMemoryData {
        fileLock.lock()
        defer { fileLock.unlock() }

        guard FileManager.default.fileExists(atPath: memoryFileURL.path),
              let data = try? Data(contentsOf: memoryFileURL),
              var decoded = try? JSONDecoder().decode(PersistedMemoryData.self, from: data) else {
            return PersistedMemoryData(facts: [], messages: [])
        }

        decoded.messages = decoded.messages.map { msg in
            var copy = msg
            copy.isStreaming = false
            return copy
        }.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        return decoded
    }

    func saveMemoryData(facts: [String], messages: [ChatMessage]) {
        fileLock.lock()
        defer { fileLock.unlock() }

        var uniqueFacts: [String] = []
        for item in facts {
            let clean = item.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && !uniqueFacts.contains(clean) {
                uniqueFacts.append(clean)
            }
        }
        let trimmedFacts = Array(uniqueFacts.suffix(maxStoredFacts))

        let trimmedMessages = Array(
            messages
                .filter { $0.role != .system && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .map { msg -> ChatMessage in
                    var cleanMsg = msg
                    cleanMsg.isStreaming = false
                    return cleanMsg
                }
                .suffix(maxStoredMessages)
        )

        let payload = PersistedMemoryData(facts: trimmedFacts, messages: trimmedMessages)
        if let encoded = try? JSONEncoder().encode(payload) {
            // 使用 .atomic 確保即使使用者滑掉 App 瞬間也不會造成檔案損毀
            try? encoded.write(to: memoryFileURL, options: [.atomic])
        }
    }

    func addLongTermFact(_ newFact: String, currentMessages: [ChatMessage]) -> [String] {
        let clean = newFact.trimmingCharacters(in: .whitespacesAndNewlines)
        var current = loadMemoryData().facts
        if !clean.isEmpty && !current.contains(clean) {
            current.append(clean)
        }
        let updated = Array(current.suffix(maxStoredFacts))
        saveMemoryData(facts: updated, messages: currentMessages)
        return updated
    }

    func clearAllConversationAndMemory() {
        fileLock.lock()
        defer { fileLock.unlock() }

        invalidateResumptionHandle()
        if FileManager.default.fileExists(atPath: memoryFileURL.path) {
            try? FileManager.default.removeItem(at: memoryFileURL)
        }
    }

    /// 組裝給 Gemini Live 的 System Instruction（結合人設＋長期記憶＋近期對話脈絡）
    func buildSystemInstruction(
        facts: [String],
        historyMessages: [ChatMessage],
        isResumingWithHandle: Bool
    ) -> String {
        var lines: [String] = []
        lines.append("你是一位親切、聰明且反應自然的語音與視覺 AI 夥伴，請一律使用「繁體中文（台灣日常口語）」簡潔自然地與使用者對話。")
        lines.append("你可以聽見使用者的聲音，也能透過手機前置鏡頭即時看見使用者與眼前的畫面（當使用者問你看到什麼時，請直接根據鏡頭畫面回答）。")
        lines.append("【長期記憶規則】當使用者在對話中提到自己的名字、身分、喜好、習慣、重要計畫或希望你記住的資訊時，請主動呼叫 `save_memory` 工具將該重點記錄下來，無須刻意口頭報告「我已呼叫工具」。")

        if !facts.isEmpty {
            lines.append("")
            lines.append("【你已經記住的使用者長期記憶】")
            for fact in facts {
                lines.append("- \(fact)")
            }
        }

        let recentTurns = Array(
            historyMessages
                .filter { ($0.role == .user || $0.role == .model) && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .suffix(recentTranscriptPromptCount)
        )

        if !isResumingWithHandle && !recentTurns.isEmpty {
            lines.append("")
            lines.append("【你們先前的對話紀錄（使用者剛重新開啟 App，請自然接續先前的脈絡，不要假裝第一次見面）】")
            for msg in recentTurns {
                let speaker = (msg.role == .user) ? "使用者" : "你（AI）"
                lines.append("\(speaker)：\(msg.text)")
            }
        }

        return lines.joined(separator: "\n")
    }
}
