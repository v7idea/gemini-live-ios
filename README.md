# Gemini Live 即時語音視覺助手 (iOS)

這是依照 `gemini-live-android` 規格打造的原生 iOS 版本（**Swift + SwiftUI + CoreAudio VoiceProcessingIO AudioUnit + AVCaptureSession + URLSessionWebSocketTask**），無任何第三方套件相依，直接以 Xcode 開啟即可編譯部署至 iPhone / iPad。

## 功能一覽（與 Android 版 1:1 對齊）

1. **自備 API Key 與音色／模型選擇**：
   - 於上方設定區輸入 Google AI Studio 產生的 API Key（支援眼睛圖示顯示／隱藏，自動存於本機 `UserDefaults`）。
   - 支援預設音色挑選（`Puck`、`Aoede`、`Kore`、`Zephyr`、`Charon`）與模型切換（預設 `gemini-4-live`，附 `gemini-2.5-flash-native-audio-preview-12-2025` 備援）。
2. **麥克風 ＋ 前置鏡頭即時串流（硬體回音消除）**：
   - **雙向語音引擎（`LiveAudioEngine`）**：直接驅動 CoreAudio `kAudioUnitSubType_VoiceProcessingIO` 全雙工硬體回音消除單元（搭配 `AVAudioSession` `.playAndRecord` + `.videoChat`），外放喇叭音量飽滿穩定且不會回音自我打斷；支援即時 `48kHz -> 16kHz Int16 PCM` 收音降採樣與 `24kHz -> 48kHz PCM` 插值播放，插話打斷時瞬間清空播放緩衝，且獨立 `controlQueue` 確保反覆關閉與切換音色不死結。
   - **前置鏡頭（`FrontCameraManager`）**：畫面左上顯示即時前置相機預覽，對話開啟期間以 `1 FPS` 自動縮放壓縮為 JPEG Base64 傳送至 Gemini Live。
3. **「開始 ↔ 關閉」單鍵切換**：
   - 待機時顯示 **「開始」**；按下開啟對話後立即變為紅色 **「關閉」**；按下 **「關閉」** 即斷開對話並變回 **「開始」**。
4. **雙層持續記憶（滑掉 App 或跨天重開皆可接續）**：
   - **短期無縫續傳（`newHandle`）**：自動儲存 `resumable == true` 的最新 `newHandle`（90 分鐘內有效），支援 10 分鐘 `goAway` 自動換線與過期無感降級重連。
   - **長期記憶與歷史對話**：內建 `NON_BLOCKING + SILENT` 的 `save_memory` 工具自動記錄使用者重要資訊；App 退至背景或向上滑掉時，立即以 `.atomic` 原子寫入本機 JSON，重開畫面完整還原先前對話文字。
5. **清除紀錄與二次確認保護**：
   - 點擊右下角 **「清除」** 按鈕前，會先跳出系統確認視窗（`確認清除紀錄？`），按下 **「確定清除」** 才會清空歷史對話、`newHandle` 與長期記憶。

## 專案結構

- `GeminiLiveAssistant.xcodeproj`：Xcode 專案檔（iOS 16.0+，Bundle ID：`com.v7idea.geminilive`）
- `GeminiLiveAssistant/`
  - `GeminiLiveAssistantApp.swift`：App 入口與背景／終止生命週期同步落盤保護。
  - `Info.plist`：麥克風（`NSMicrophoneUsageDescription`）、相機（`NSCameraUsageDescription`）權限說明與直向鎖定。
  - `Models/ChatModels.swift`：對話訊息、連線狀態、音色與模型結構。
  - `Data/MemoryStore.swift`：API Key、`newHandle` 效期控管、長期記憶與歷史對話原子化存取。
  - `Media/LiveAudioEngine.swift`：CoreAudio `VoiceProcessingIO` 硬體 AEC 全雙工音訊單元、16kHz 收音轉換與 24kHz 播放佇列。
  - `Media/FrontCameraManager.swift`：`AVCaptureSession` 前置鏡頭預覽與 1 FPS JPEG 擷取。
  - `Network/GeminiLiveClient.swift`：`URLSessionWebSocketTask` `v1beta BidiGenerateContent` 雙向串流用戶端。
  - `UI/MainViewModel.swift` & `UI/MainScreen.swift`：SwiftUI 狀態管理與操作介面。

## 如何開啟與安裝到 iPhone 實機

1. 以 **Xcode** 開啟 `gemini-live-ios/GeminiLiveAssistant.xcodeproj`。
2. 點擊左側專案導覽器的 **GeminiLiveAssistant**，切至 **Signing & Capabilities** 分頁，在 **Team** 選擇你的開發者帳號（如嵐奕科技 Apple Developer Team）。
3. 以連接線或 Wi-Fi 接上 iPhone 實機（建議使用實機測試麥克風硬體回音消除與前置鏡頭）。
4. 點擊左上角執行按鈕（**Run / Cmd + R**）編譯並安裝至手機。
