import Foundation

/// 訊息角色類型
enum MessageRole: String, Codable {
    case user = "USER"
    case model = "MODEL"
    case system = "SYSTEM"
}

/// 畫面顯示與本地持久化儲存的對話訊息結構
struct ChatMessage: Identifiable, Codable, Equatable {
    var id: String = UUID().uuidString
    var role: MessageRole
    var text: String
    var timestamp: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    var isStreaming: Bool = false
}

/// Gemini Live 連線狀態（對齊 Android 規格）
enum LiveConnectionState: Equatable {
    case idle           // 待機中（按鈕顯示「開始」）
    case connecting     // 建立連線與傳送 setup 中（按鈕顯示「關閉」）
    case active         // 即時語音＋前置鏡頭對話進行中（按鈕顯示「關閉」）
    case reconnecting   // GoAway 或斷線自動帶入 newHandle 重連中（按鈕顯示「關閉」）
}

/// 預設音色選項
struct VoiceOption: Identifiable, Equatable {
    var id: String { voiceName }
    let voiceName: String
    let displayName: String
}

let defaultVoices: [VoiceOption] = [
    VoiceOption(voiceName: "Puck", displayName: "Puck（活潑開朗）"),
    VoiceOption(voiceName: "Aoede", displayName: "Aoede（自然溫和）"),
    VoiceOption(voiceName: "Kore", displayName: "Kore（清晰穩重）"),
    VoiceOption(voiceName: "Zephyr", displayName: "Zephyr（清亮輕快）"),
    VoiceOption(voiceName: "Charon", displayName: "Charon（低沉磁性）")
]

/// 支援的 Live 模型選項（預設 gemini-4-live，對齊 Android 版）
struct ModelOption: Identifiable, Equatable {
    var id: String { modelId }
    let modelId: String
    let displayName: String
}

let defaultModels: [ModelOption] = [
    ModelOption(modelId: "gemini-4-live", displayName: "gemini-4-live（預設推薦）"),
    ModelOption(modelId: "gemini-2.5-flash-native-audio-preview-12-2025", displayName: "gemini-2.5-flash-native-audio（相容備援）")
]
