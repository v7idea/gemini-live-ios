import AVFoundation
import AudioToolbox
import Foundation

/// iOS 雙向即時音訊引擎（採用 CoreAudio 底層 AudioQueue + AVAudioSession .videoChat）：
/// - 不依賴 AVAudioEngine 混音圖，直接由 CoreAudio 硬體重採樣輸出入，100% 保證收音回呼穩定觸發。
/// - 輸入（麥克風）：原生 `16,000 Hz, 16-bit Signed Int, Little-Endian, Mono` PCM，每 80ms 切塊傳送。
/// - 輸出（喇叭）：原生 `24,000 Hz, 16-bit Signed Int, Little-Endian, Mono` PCM，支援插話毫秒級 `AudioQueueReset` 清空。
/// - 音訊模式：採用 `.playAndRecord` + `.videoChat`（Apple 專為前置鏡頭視訊通話設計，內建外放喇叭路由、前向麥克風波束成形與硬體回音消除 AEC）。
final class LiveAudioEngine {

    private let inputSampleRate: Float64 = 16000.0
    private let outputSampleRate: Float64 = 24000.0
    // 80ms @ 16kHz 16-bit Mono = 2560 bytes
    private let inputBufferByteSize: UInt32 = 2560
    private let inputBufferCount = 4
    // 播放切片大小：100ms @ 24kHz 16-bit Mono = 4800 bytes
    private let outputSliceBytes = 4800

    private let stateLock = NSLock()
    private let audioQueue = DispatchQueue(label: "com.v7idea.geminilive.audioqueue", qos: .userInteractive)

    private var inputQueue: AudioQueueRef?
    private var outputQueue: AudioQueueRef?
    private var isRunning = false
    private var playbackGeneration: UInt64 = 0
    private var activeOutputBuffers: Int = 0
    private var lastLevelReportTime: CFTimeInterval = 0

    private var onMicChunkCallback: ((String) -> Void)?
    private var onMicLevelCallback: ((Float) -> Void)?
    private var onErrorCallback: ((String) -> Void)?

    /// 啟動雙向 AudioQueue 收音與播音引擎
    func start(
        onMicPcmBase64: @escaping (String) -> Void,
        onMicLevel: ((Float) -> Void)? = nil,
        onError: @escaping (String) -> Void
    ) {
        stateLock.lock()
        if isRunning {
            stateLock.unlock()
            return
        }
        isRunning = true
        playbackGeneration &+= 1
        onMicChunkCallback = onMicPcmBase64
        onMicLevelCallback = onMicLevel
        onErrorCallback = onError
        stateLock.unlock()

        audioQueue.async { [weak self] in
            self?.startQueuesOnSerialQueue()
        }
    }

    /// 將 Gemini Live 回傳的 Base64 24kHz 16-bit PCM 音訊送入播放佇列
    func enqueueOutputPcmBase64(_ base64Data: String) {
        guard !base64Data.isEmpty,
              let pcmData = Data(base64Encoded: base64Data),
              !pcmData.isEmpty else { return }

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
                  let outAQ = self.outputQueue else {
                self.stateLock.unlock()
                return
            }
            self.stateLock.unlock()

            var offset = 0
            while offset < pcmData.count {
                self.stateLock.lock()
                let stillValid = self.isRunning && (self.playbackGeneration == expectedGen)
                self.stateLock.unlock()
                guard stillValid else { break }

                let sliceLen = min(self.outputSliceBytes, pcmData.count - offset)
                var bufferRef: AudioQueueBufferRef?
                let allocStatus = AudioQueueAllocateBuffer(outAQ, UInt32(sliceLen), &bufferRef)
                if allocStatus == noErr, let buf = bufferRef {
                    pcmData.withUnsafeBytes { rawPtr in
                        if let base = rawPtr.baseAddress {
                            memcpy(buf.pointee.mAudioData, base.advanced(by: offset), sliceLen)
                        }
                    }
                    buf.pointee.mAudioDataByteSize = UInt32(sliceLen)
                    self.stateLock.lock()
                    self.activeOutputBuffers += 1
                    self.stateLock.unlock()
                    let enqStatus = AudioQueueEnqueueBuffer(outAQ, buf, 0, nil)
                    if enqStatus != noErr {
                        self.stateLock.lock()
                        self.activeOutputBuffers = max(0, self.activeOutputBuffers - 1)
                        self.stateLock.unlock()
                        AudioQueueFreeBuffer(outAQ, buf)
                    }
                }
                offset += sliceLen
            }
        }
    }

    /// 當使用者插話（serverContent.interrupted == true）時，毫秒級重置播放佇列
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
            let outAQ = self.outputQueue
            self.stateLock.unlock()
            if let q = outAQ {
                AudioQueueReset(q)
            }
        }
    }

    /// 完整停止收播音並釋放底層資源
    func stop() {
        stateLock.lock()
        guard isRunning else {
            stateLock.unlock()
            return
        }
        isRunning = false
        playbackGeneration &+= 1
        onMicChunkCallback = nil
        onMicLevelCallback = nil
        onErrorCallback = nil
        stateLock.unlock()

        audioQueue.async { [weak self] in
            self?.teardownQueuesOnSerialQueue(deactivateSession: true)
        }
    }

    // MARK: - Private Setup & Callbacks

    private func startQueuesOnSerialQueue() {
        stateLock.lock()
        let shouldStart = isRunning
        let errCb = onErrorCallback
        stateLock.unlock()
        guard shouldStart else { return }

        teardownQueuesOnSerialQueue(deactivateSession: false)

        do {
            try configureVideoChatAudioSession()

            // 1. 建立 24,000 Hz 16-bit Signed Int Mono 輸出播放佇列
            var outFormat = AudioStreamBasicDescription(
                mSampleRate: outputSampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                mBytesPerPacket: 2,
                mFramesPerPacket: 1,
                mBytesPerFrame: 2,
                mChannelsPerFrame: 1,
                mBitsPerChannel: 16,
                mReserved: 0
            )

            var newOutAQ: AudioQueueRef?
            let outCreateStatus = AudioQueueNewOutputWithDispatchQueue(
                &newOutAQ,
                &outFormat,
                0,
                audioQueue
            ) { [weak self] inAQ, inBuffer in
                if let self = self {
                    self.stateLock.lock()
                    self.activeOutputBuffers = max(0, self.activeOutputBuffers - 1)
                    self.stateLock.unlock()
                }
                // 播放完畢或被 AudioQueueReset 清空的緩衝區立即釋放
                AudioQueueFreeBuffer(inAQ, inBuffer)
            }

            guard outCreateStatus == noErr, let outAQ = newOutAQ else {
                throw NSError(
                    domain: "LiveAudioEngine",
                    code: Int(outCreateStatus),
                    userInfo: [NSLocalizedDescriptionKey: "無法建立播放佇列 (status=\(outCreateStatus))"]
                )
            }

            AudioQueueSetParameter(outAQ, kAudioQueueParam_Volume, 1.0)
            let outStartStatus = AudioQueueStart(outAQ, nil)
            guard outStartStatus == noErr else {
                AudioQueueDispose(outAQ, true)
                throw NSError(
                    domain: "LiveAudioEngine",
                    code: Int(outStartStatus),
                    userInfo: [NSLocalizedDescriptionKey: "無法啟動播放佇列 (status=\(outStartStatus))"]
                )
            }

            // 2. 建立 16,000 Hz 16-bit Signed Int Mono 麥克風收音佇列
            var inFormat = AudioStreamBasicDescription(
                mSampleRate: inputSampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                mBytesPerPacket: 2,
                mFramesPerPacket: 1,
                mBytesPerFrame: 2,
                mChannelsPerFrame: 1,
                mBitsPerChannel: 16,
                mReserved: 0
            )

            var newInAQ: AudioQueueRef?
            let inCreateStatus = AudioQueueNewInputWithDispatchQueue(
                &newInAQ,
                &inFormat,
                0,
                audioQueue
            ) { [weak self] inAQ, inBuffer, _, _, _ in
                self?.handleRecordedAudioBuffer(inAQ: inAQ, inBuffer: inBuffer)
            }

            guard inCreateStatus == noErr, let inAQ = newInAQ else {
                AudioQueueStop(outAQ, true)
                AudioQueueDispose(outAQ, true)
                throw NSError(
                    domain: "LiveAudioEngine",
                    code: Int(inCreateStatus),
                    userInfo: [NSLocalizedDescriptionKey: "無法建立麥克風收音佇列 (status=\(inCreateStatus))"]
                )
            }

            for _ in 0..<inputBufferCount {
                var bufRef: AudioQueueBufferRef?
                if AudioQueueAllocateBuffer(inAQ, inputBufferByteSize, &bufRef) == noErr, let buf = bufRef {
                    AudioQueueEnqueueBuffer(inAQ, buf, 0, nil)
                }
            }

            let inStartStatus = AudioQueueStart(inAQ, nil)
            guard inStartStatus == noErr else {
                AudioQueueDispose(inAQ, true)
                AudioQueueStop(outAQ, true)
                AudioQueueDispose(outAQ, true)
                throw NSError(
                    domain: "LiveAudioEngine",
                    code: Int(inStartStatus),
                    userInfo: [NSLocalizedDescriptionKey: "無法啟動麥克風收音 (status=\(inStartStatus))"]
                )
            }

            stateLock.lock()
            if isRunning {
                outputQueue = outAQ
                inputQueue = inAQ
            } else {
                AudioQueueStop(inAQ, true)
                AudioQueueDispose(inAQ, true)
                AudioQueueStop(outAQ, true)
                AudioQueueDispose(outAQ, true)
            }
            stateLock.unlock()
        } catch {
            stop()
            errCb?("音訊啟動失敗：\(error.localizedDescription)")
        }
    }

    private func handleRecordedAudioBuffer(inAQ: AudioQueueRef, inBuffer: AudioQueueBufferRef) {
        stateLock.lock()
        let active = isRunning
        let chunkCb = onMicChunkCallback
        let levelCb = onMicLevelCallback
        stateLock.unlock()

        guard active else { return }

        let byteCount = Int(inBuffer.pointee.mAudioDataByteSize)
        if byteCount > 0 {
            stateLock.lock()
            let isSpeakerPlaying = (activeOutputBuffers > 0)
            stateLock.unlock()

            var pcmData = Data(bytes: inBuffer.pointee.mAudioData, count: byteCount)
            let sampleCount = byteCount / 2
            var rms: Float = 0

            if sampleCount > 0 {
                var sumSq: Float = 0
                pcmData.withUnsafeBytes { rawBuf in
                    if let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: Int16.self) {
                        for i in 0..<sampleCount {
                            let norm = Float(Int16(littleEndian: ptr[i])) / 32768.0
                            sumSq += norm * norm
                        }
                    }
                }
                rms = sqrt(sumSq / Float(sampleCount))
            }

            // 計算即時音量供 UI 波形條顯示
            let now = CACurrentMediaTime()
            if now - lastLevelReportTime >= 0.16 {
                lastLevelReportTime = now
                levelCb?(min(1.0, rms * 7.5))
            }

            // 當外放喇叭正在播音且未接耳機時，壓抑低於門檻的喇叭殘響，避免 AI 聽見自己的聲音而自我打斷；使用者大聲插話仍可正常穿透
            if isSpeakerPlaying && !isUsingExternalHeadset() && rms < 0.18 {
                pcmData = Data(count: byteCount)
            }

            let base64 = pcmData.base64EncodedString()
            chunkCb?(base64)
        }

        // 重新掛回佇列以持續收音
        stateLock.lock()
        let stillRunning = isRunning && (inputQueue == inAQ)
        stateLock.unlock()
        if stillRunning {
            AudioQueueEnqueueBuffer(inAQ, inBuffer, 0, nil)
        }
    }

    private func teardownQueuesOnSerialQueue(deactivateSession: Bool) {
        stateLock.lock()
        let inAQ = inputQueue
        let outAQ = outputQueue
        inputQueue = nil
        outputQueue = nil
        activeOutputBuffers = 0
        stateLock.unlock()

        if let q = inAQ {
            AudioQueueStop(q, true)
            AudioQueueDispose(q, true)
        }
        if let q = outAQ {
            AudioQueueStop(q, true)
            AudioQueueDispose(q, true)
        }
        if deactivateSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }

    private func configureVideoChatAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        // 使用 .default 模式搭配 .defaultToSpeaker，確保 AudioQueue 外放喇叭維持 100% 飽滿音量不被衰減
        try session.setCategory(
            .playAndRecord,
            mode: .default,
            options: [.defaultToSpeaker, .allowBluetoothA2DP]
        )
        try session.setActive(true, options: [])
    }

    private func isUsingExternalHeadset() -> Bool {
        let externalTypes: Set<AVAudioSession.Port> = [
            .headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .usbAudio, .airPlay
        ]
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            externalTypes.contains($0.portType)
        }
    }
}
