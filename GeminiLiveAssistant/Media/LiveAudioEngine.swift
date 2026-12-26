import AVFoundation
import Foundation

/// iOS 雙向即時音訊引擎（基於 AVAudioEngine + 硬體級 VoiceProcessingIO 回音消除）：
/// - 輸入（麥克風）：透過 AVAudioConverter 即時降採樣為 16,000 Hz, 16-bit Signed Int PCM, Mono，每 80ms 切塊傳送。
/// - 輸出（喇叭）：透過 AVAudioPlayerNode 播放 24,000 Hz PCM 音訊，支援使用者插話（interrupted）時瞬間清空緩衝區。
/// - 路由保護：啟用 `.playAndRecord` + `.voiceChat` + `.defaultToSpeaker`，無外接耳機時強制路由至底部主喇叭，音量穩定不忽大忽小。
final class LiveAudioEngine {

    private let inputSampleRate: Double = 16000
    private let outputSampleRate: Double = 24000
    // 每 80ms 送出一包 16kHz 16-bit Mono (16000 * 2 * 0.08 = 2560 bytes)
    private let inputChunkBytes = 2560

    private let stateLock = NSLock()
    private let audioQueue = DispatchQueue(label: "com.v7idea.geminilive.audio.queue", qos: .userInteractive)

    private var audioEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var playbackFormat: AVAudioFormat?
    private var pcmInputAccumulator = Data()
    private var isRunning = false
    private var playbackGeneration: UInt64 = 0

    /// 啟動麥克風收音與喇叭播放引擎
    func start(
        onMicPcmBase64: @escaping (String) -> Void,
        onError: @escaping (String) -> Void
    ) {
        stateLock.lock()
        if isRunning {
            stateLock.unlock()
            return
        }
        isRunning = true
        playbackGeneration &+= 1
        pcmInputAccumulator.removeAll(keepingCapacity: true)
        stateLock.unlock()

        audioQueue.async { [weak self] in
            guard let self = self else { return }
            do {
                try self.configureAudioSession()

                let engine = AVAudioEngine()
                let player = AVAudioPlayerNode()
                engine.attach(player)

                let inputNode = engine.inputNode
                // 啟用 Apple 原生硬體回音消除（VoiceProcessingIO AEC）
                if #available(iOS 13.0, *) {
                    try? inputNode.setVoiceProcessingEnabled(true)
                }

                guard let playFmt = AVAudioFormat(standardFormatWithSampleRate: self.outputSampleRate, channels: 1) else {
                    throw NSError(domain: "LiveAudioEngine", code: -1, userInfo: [NSLocalizedDescriptionKey: "無法建立 24kHz 播放音訊格式"])
                }
                engine.connect(player, to: engine.mainMixerNode, format: playFmt)

                let hwInputFormat = inputNode.outputFormat(forBus: 0)
                guard hwInputFormat.sampleRate > 0, hwInputFormat.channelCount > 0 else {
                    throw NSError(domain: "LiveAudioEngine", code: -2, userInfo: [NSLocalizedDescriptionKey: "找不到可用的麥克風輸入裝置（請在 iPhone 實機測試或確認麥克風權限）"])
                }

                guard let targetRecordFormat = AVAudioFormat(
                    commonFormat: .pcmFormatInt16,
                    sampleRate: self.inputSampleRate,
                    channels: 1,
                    interleaved: true
                ),
                let converter = AVAudioConverter(from: hwInputFormat, to: targetRecordFormat) else {
                    throw NSError(domain: "LiveAudioEngine", code: -3, userInfo: [NSLocalizedDescriptionKey: "無法初始化 16kHz 音訊轉換器"])
                }

                inputNode.installTap(onBus: 0, bufferSize: 2048, format: hwInputFormat) { [weak self] buffer, _ in
                    self?.processMicrophoneBuffer(
                        buffer: buffer,
                        converter: converter,
                        targetFormat: targetRecordFormat,
                        onMicPcmBase64: onMicPcmBase64
                    )
                }

                engine.prepare()
                try engine.start()
                player.play()

                self.stateLock.lock()
                if self.isRunning {
                    self.audioEngine = engine
                    self.playerNode = player
                    self.playbackFormat = playFmt
                } else {
                    inputNode.removeTap(onBus: 0)
                    player.stop()
                    engine.stop()
                }
                self.stateLock.unlock()
            } catch {
                self.stop()
                onError("啟動音訊引擎失敗：\(error.localizedDescription)")
            }
        }
    }

    /// 將 Gemini Live 回傳的 Base64 24kHz 16-bit PCM 音訊排入播放佇列
    func enqueueOutputPcmBase64(_ base64Data: String) {
        guard !base64Data.isEmpty,
              let pcmData = Data(base64Encoded: base64Data),
              pcmData.count >= 2 else { return }

        stateLock.lock()
        let active = isRunning
        let expectedGen = playbackGeneration
        stateLock.unlock()
        guard active else { return }

        audioQueue.async { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            guard self.isRunning,
                  self.playbackGeneration == expectedGen,
                  let player = self.playerNode,
                  let playFmt = self.playbackFormat,
                  let engine = self.audioEngine,
                  engine.isRunning else {
                self.stateLock.unlock()
                return
            }
            self.stateLock.unlock()

            let sampleCount = pcmData.count / 2
            guard sampleCount > 0,
                  let pcmBuffer = AVAudioPCMBuffer(pcmFormat: playFmt, frameCapacity: AVAudioFrameCount(sampleCount)),
                  let floatChannel = pcmBuffer.floatChannelData?[0] else {
                return
            }

            pcmBuffer.frameLength = AVAudioFrameCount(sampleCount)

            // 將 Little-Endian Int16 轉換為 CoreAudio 標準 Float32 (-1.0 ~ 1.0)
            pcmData.withUnsafeBytes { rawBuf in
                guard let basePtr = rawBuf.baseAddress?.assumingMemoryBound(to: Int16.self) else { return }
                for i in 0..<sampleCount {
                    let sample = Int16(littleEndian: basePtr[i])
                    floatChannel[i] = Float(sample) / 32768.0
                }
            }

            if !player.isPlaying {
                player.play()
            }
            player.scheduleBuffer(pcmBuffer, completionHandler: nil)
        }
    }

    /// 當使用者插話（serverContent.interrupted == true）時，立即清空尚未播放的語音緩衝
    func interruptPlayback() {
        stateLock.lock()
        guard isRunning else {
            stateLock.unlock()
            return
        }
        playbackGeneration &+= 1
        stateLock.unlock()

        audioQueue.async { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            let player = self.playerNode
            let engineRunning = self.audioEngine?.isRunning ?? false
            self.stateLock.unlock()

            player?.stop()
            if engineRunning {
                player?.play()
            }
        }
    }

    /// 完整停止收音與播音並釋放資源
    func stop() {
        stateLock.lock()
        guard isRunning else {
            stateLock.unlock()
            return
        }
        isRunning = false
        playbackGeneration &+= 1
        let engine = audioEngine
        let player = playerNode
        audioEngine = nil
        playerNode = nil
        playbackFormat = nil
        pcmInputAccumulator.removeAll()
        stateLock.unlock()

        audioQueue.async {
            engine?.inputNode.removeTap(onBus: 0)
            player?.stop()
            engine?.stop()
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }

    // MARK: - Private Helpers

    private func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.defaultToSpeaker, .allowBluetoothA2DP]
        )
        try session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true, options: [])

        // 若未連接藍牙或有線耳機，強制路由至主外放喇叭，避免落入聽筒造成聲音過小
        let externalPortTypes: Set<AVAudioSession.Port> = [
            .headphones,
            .bluetoothA2DP,
            .bluetoothHFP,
            .bluetoothLE,
            .usbAudio,
            .airPlay
        ]
        let hasExternalOutput = session.currentRoute.outputs.contains { externalPortTypes.contains($0.portType) }
        if !hasExternalOutput {
            try? session.overrideOutputAudioPort(.speaker)
        }
    }

    private func processMicrophoneBuffer(
        buffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        targetFormat: AVAudioFormat,
        onMicPcmBase64: @escaping (String) -> Void
    ) {
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let estimatedFrames = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 32
        guard let convertedBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: estimatedFrames) else {
            return
        }

        var didProvideInput = false
        var conversionError: NSError?
        let status = converter.convert(to: convertedBuffer, error: &conversionError) { _, outStatus in
            if didProvideInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            didProvideInput = true
            outStatus.pointee = .haveData
            return buffer
        }

        guard status != .error, conversionError == nil, convertedBuffer.frameLength > 0 else {
            return
        }

        let byteCount = Int(convertedBuffer.frameLength) * 2
        guard let int16Ptr = convertedBuffer.int16ChannelData?[0] else { return }
        let chunkData = Data(bytes: int16Ptr, count: byteCount)

        var readyBase64Chunks: [String] = []
        stateLock.lock()
        if isRunning {
            pcmInputAccumulator.append(chunkData)
            while pcmInputAccumulator.count >= inputChunkBytes {
                let slice = pcmInputAccumulator.prefix(inputChunkBytes)
                readyBase64Chunks.append(Data(slice).base64EncodedString())
                pcmInputAccumulator.removeFirst(inputChunkBytes)
            }
        }
        stateLock.unlock()

        for b64 in readyBase64Chunks {
            onMicPcmBase64(b64)
        }
    }
}
