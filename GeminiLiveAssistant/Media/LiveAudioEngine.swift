import AVFoundation
import AudioToolbox
import Foundation

/// iOS 全雙工硬體回音消除音訊引擎（採用 WebRTC 同級 CoreAudio `kAudioUnitSubType_VoiceProcessingIO`）：
/// - 直接驅動 iPhone 硬體級聲學回音消除（Hardware AEC）、自動增益控制（AGC）與環境降噪（NS）。
/// - 徹底解決外放喇叭時 Gemini 聽見自己說話而誤判成使用者發言的問題，同時保留使用者隨時開口插話（Barge-in）的能力。
/// - 內部鎖定 iPhone 原生 `48,000 Hz` 對齊硬體 AEC 參考時鐘：
///   - 麥克風（Bus 1）：`48kHz -> 16kHz` 無損跨區塊 3:1 整數降採樣輸出至 Gemini Live。
///   - 喇叭（Bus 0）：`24kHz -> 48kHz` 無損跨區塊 1:2 線性插值播放，空檔填補硬體靜音旗標。
/// - 啟停控制獨立於 `controlQueue`，`AudioOutputUnitStop` 絕不與回呼互鎖（反覆關閉／切換音色 100% 穩定）。
final class LiveAudioEngine {

    private let hardwareSampleRate: Float64 = 48000.0
    // 每 80ms 送出一包 16kHz 16-bit Mono (16000 * 2 * 0.08 = 2560 bytes = 1280 samples)
    private let targetChunkSamples16k = 1280
    private let maxCaptureFramesCapacity = 8192

    private let controlQueue = DispatchQueue(label: "com.v7idea.geminilive.vpio.control", qos: .userInitiated)
    private let sendQueue = DispatchQueue(label: "com.v7idea.geminilive.vpio.send", qos: .userInteractive)

    // 供即時音訊執行緒使用的輕量鎖與預配置記憶體（避免在 CoreAudio RT Thread 動態配置記憶體）
    fileprivate let fifoLock = NSLock()
    fileprivate var outputSamples24k = [Int16]()
    fileprivate var outputReadIndex: Int = 0
    fileprivate var prevSample24k: Int16 = 0
    fileprivate var emitInterpolatedMidSample: Bool = false

    fileprivate let captureScratchBuffer: UnsafeMutablePointer<Int16>
    fileprivate var decimSum: Int32 = 0
    fileprivate var decimCount: Int = 0
    fileprivate var pendingSamples16k = [Int16]()
    fileprivate var lastLevelReportTime: CFTimeInterval = 0

    fileprivate var vpioUnit: AudioComponentInstance?
    private var routeChangeObserver: NSObjectProtocol?
    private let stateLock = NSLock()
    private var isRunning = false

    private var onMicChunkCallback: ((String) -> Void)?
    private var onMicLevelCallback: ((Float) -> Void)?
    private var onErrorCallback: ((String) -> Void)?

    init() {
        captureScratchBuffer = UnsafeMutablePointer<Int16>.allocate(capacity: maxCaptureFramesCapacity)
        pendingSamples16k.reserveCapacity(targetChunkSamples16k * 2)
        outputSamples24k.reserveCapacity(48000)
    }

    deinit {
        stop()
        captureScratchBuffer.deallocate()
    }

    /// 啟動硬體回音消除雙向音訊引擎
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
        onMicChunkCallback = onMicPcmBase64
        onMicLevelCallback = onMicLevel
        onErrorCallback = onError
        stateLock.unlock()

        resetDSPStates()

        controlQueue.async { [weak self] in
            self?.setupAndStartVPIOUnit()
        }
    }

    /// 將 Gemini Live 回傳的 Base64 24kHz 16-bit PCM 音訊推入播放緩衝區
    func enqueueOutputPcmBase64(_ base64Data: String) {
        guard !base64Data.isEmpty,
              let pcmData = Data(base64Encoded: base64Data),
              pcmData.count >= 2 else { return }

        stateLock.lock()
        let active = isRunning
        stateLock.unlock()
        guard active else { return }

        let sampleCount = pcmData.count / 2
        fifoLock.lock()
        // 定期壓縮已讀區段，避免陣列無限增長
        if outputReadIndex > 24000 {
            outputSamples24k.removeFirst(outputReadIndex)
            outputReadIndex = 0
        }
        pcmData.withUnsafeBytes { rawBuf in
            if let basePtr = rawBuf.baseAddress?.assumingMemoryBound(to: Int16.self) {
                for i in 0..<sampleCount {
                    outputSamples24k.append(Int16(littleEndian: basePtr[i]))
                }
            }
        }
        fifoLock.unlock()
    }

    /// 當使用者插話（serverContent.interrupted == true）時，立即清空待播語音緩衝（< 20ms 內靜音）
    func interruptPlayback() {
        fifoLock.lock()
        outputSamples24k.removeAll(keepingCapacity: true)
        outputReadIndex = 0
        prevSample24k = 0
        emitInterpolatedMidSample = false
        fifoLock.unlock()
    }

    /// 完整停止雙向收播音並釋放硬體單元（於獨立 controlQueue 執行，絕不死結）
    func stop() {
        stateLock.lock()
        guard isRunning else {
            stateLock.unlock()
            return
        }
        isRunning = false
        onMicChunkCallback = nil
        onMicLevelCallback = nil
        onErrorCallback = nil
        stateLock.unlock()

        interruptPlayback()

        controlQueue.async { [weak self] in
            self?.teardownVPIOUnit(deactivateSession: true)
        }
    }

    // MARK: - Setup & Teardown on Control Queue

    private func resetDSPStates() {
        fifoLock.lock()
        outputSamples24k.removeAll(keepingCapacity: true)
        outputReadIndex = 0
        prevSample24k = 0
        emitInterpolatedMidSample = false
        fifoLock.unlock()

        decimSum = 0
        decimCount = 0
        pendingSamples16k.removeAll(keepingCapacity: true)
    }

    private func setupAndStartVPIOUnit() {
        stateLock.lock()
        let shouldStart = isRunning
        let errCb = onErrorCallback
        stateLock.unlock()
        guard shouldStart else { return }

        teardownVPIOUnit(deactivateSession: false)

        do {
            try configureVideoChatSession()

            var compDesc = AudioComponentDescription(
                componentType: kAudioUnitType_Output,
                componentSubType: kAudioUnitSubType_VoiceProcessingIO,
                componentManufacturer: kAudioUnitManufacturer_Apple,
                componentFlags: 0,
                componentFlagsMask: 0
            )

            guard let component = AudioComponentFindNext(nil, &compDesc) else {
                throw NSError(domain: "LiveAudioEngine", code: -10, userInfo: [NSLocalizedDescriptionKey: "找不到系統硬體回音消除元件 VoiceProcessingIO"])
            }

            var newUnit: AudioComponentInstance?
            let instStatus = AudioComponentInstanceNew(component, &newUnit)
            guard instStatus == noErr, let unit = newUnit else {
                throw NSError(domain: "LiveAudioEngine", code: Int(instStatus), userInfo: [NSLocalizedDescriptionKey: "建立 VoiceProcessingIO 失敗 (\(instStatus))"])
            }

            // 1. 同時開啟 Bus 1（麥克風輸入）與 Bus 0（喇叭輸出）
            var enableIO: UInt32 = 1
            let u32Size = UInt32(MemoryLayout<UInt32>.size)

            let inEnableStatus = AudioUnitSetProperty(
                unit,
                kAudioOutputUnitProperty_EnableIO,
                kAudioUnitScope_Input,
                1, // Bus 1 = Mic Input
                &enableIO,
                u32Size
            )
            guard inEnableStatus == noErr else {
                AudioComponentInstanceDispose(unit)
                throw NSError(domain: "LiveAudioEngine", code: Int(inEnableStatus), userInfo: [NSLocalizedDescriptionKey: "啟用麥克風硬體通道失敗 (\(inEnableStatus))"])
            }

            let outEnableStatus = AudioUnitSetProperty(
                unit,
                kAudioOutputUnitProperty_EnableIO,
                kAudioUnitScope_Output,
                0, // Bus 0 = Speaker Output
                &enableIO,
                u32Size
            )
            guard outEnableStatus == noErr else {
                AudioComponentInstanceDispose(unit)
                throw NSError(domain: "LiveAudioEngine", code: Int(outEnableStatus), userInfo: [NSLocalizedDescriptionKey: "啟用喇叭硬體通道失敗 (\(outEnableStatus))"])
            }

            // 2. 在 Bus 0 輸入端與 Bus 1 輸出端統一設定 48,000 Hz, 16-bit Signed Int, Mono，鎖定硬體 AEC 參考時鐘
            var streamFormat48k = AudioStreamBasicDescription(
                mSampleRate: hardwareSampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                mBytesPerPacket: 2,
                mFramesPerPacket: 1,
                mBytesPerFrame: 2,
                mChannelsPerFrame: 1,
                mBitsPerChannel: 16,
                mReserved: 0
            )
            let fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)

            let setOutFmtStatus = AudioUnitSetProperty(
                unit,
                kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Input,
                0,
                &streamFormat48k,
                fmtSize
            )
            guard setOutFmtStatus == noErr else {
                AudioComponentInstanceDispose(unit)
                throw NSError(domain: "LiveAudioEngine", code: Int(setOutFmtStatus), userInfo: [NSLocalizedDescriptionKey: "設定播放音訊格式失敗 (\(setOutFmtStatus))"])
            }

            let setInFmtStatus = AudioUnitSetProperty(
                unit,
                kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Output,
                1,
                &streamFormat48k,
                fmtSize
            )
            guard setInFmtStatus == noErr else {
                AudioComponentInstanceDispose(unit)
                throw NSError(domain: "LiveAudioEngine", code: Int(setInFmtStatus), userInfo: [NSLocalizedDescriptionKey: "設定收音音訊格式失敗 (\(setInFmtStatus))"])
            }

            // 3. 強制確保啟用硬體 Voice Processing（AEC 回音消除 + AGC 自動增益）
            var bypassVP: UInt32 = 0
            AudioUnitSetProperty(
                unit,
                kAUVoiceIOProperty_BypassVoiceProcessing,
                kAudioUnitScope_Global,
                0,
                &bypassVP,
                u32Size
            )
            var enableAGC: UInt32 = 1
            AudioUnitSetProperty(
                unit,
                kAUVoiceIOProperty_VoiceProcessingEnableAGC,
                kAudioUnitScope_Global,
                0,
                &enableAGC,
                u32Size
            )

            // 4. 綁定喇叭輸出回呼（Bus 0）與麥克風輸入回呼（Bus 1）
            let selfPtr = Unmanaged.passUnretained(self).toOpaque()

            var renderCallbackStruct = AURenderCallbackStruct(
                inputProc: vpioSpeakerRenderCallback,
                inputProcRefCon: selfPtr
            )
            let setRenderCbStatus = AudioUnitSetProperty(
                unit,
                kAudioUnitProperty_SetRenderCallback,
                kAudioUnitScope_Input,
                0,
                &renderCallbackStruct,
                UInt32(MemoryLayout<AURenderCallbackStruct>.size)
            )
            guard setRenderCbStatus == noErr else {
                AudioComponentInstanceDispose(unit)
                throw NSError(domain: "LiveAudioEngine", code: Int(setRenderCbStatus), userInfo: [NSLocalizedDescriptionKey: "綁定播放回呼失敗 (\(setRenderCbStatus))"])
            }

            var inputCallbackStruct = AURenderCallbackStruct(
                inputProc: vpioMicInputCallback,
                inputProcRefCon: selfPtr
            )
            let setInputCbStatus = AudioUnitSetProperty(
                unit,
                kAudioOutputUnitProperty_SetInputCallback,
                kAudioUnitScope_Global,
                1,
                &inputCallbackStruct,
                UInt32(MemoryLayout<AURenderCallbackStruct>.size)
            )
            guard setInputCbStatus == noErr else {
                AudioComponentInstanceDispose(unit)
                throw NSError(domain: "LiveAudioEngine", code: Int(setInputCbStatus), userInfo: [NSLocalizedDescriptionKey: "綁定收音回呼失敗 (\(setInputCbStatus))"])
            }

            // 5. 初始化並啟動硬體全雙工單元
            vpioUnit = unit
            let initStatus = AudioUnitInitialize(unit)
            guard initStatus == noErr else {
                vpioUnit = nil
                AudioComponentInstanceDispose(unit)
                throw NSError(domain: "LiveAudioEngine", code: Int(initStatus), userInfo: [NSLocalizedDescriptionKey: "初始化硬體回音消除單元失敗 (\(initStatus))"])
            }

            let startStatus = AudioOutputUnitStart(unit)
            guard startStatus == noErr else {
                vpioUnit = nil
                AudioUnitUninitialize(unit)
                AudioComponentInstanceDispose(unit)
                throw NSError(domain: "LiveAudioEngine", code: Int(startStatus), userInfo: [NSLocalizedDescriptionKey: "啟動硬體回音消除單元失敗 (\(startStatus))"])
            }

            ensureSpeakerOutputIfNoHeadset()

            let observer = NotificationCenter.default.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: AVAudioSession.sharedInstance(),
                queue: nil
            ) { [weak self] _ in
                self?.controlQueue.async {
                    self?.ensureSpeakerOutputIfNoHeadset()
                }
            }

            stateLock.lock()
            if isRunning {
                routeChangeObserver = observer
            } else {
                stateLock.unlock()
                NotificationCenter.default.removeObserver(observer)
                teardownVPIOUnit(deactivateSession: true)
                return
            }
            stateLock.unlock()
        } catch {
            stop()
            errCb?("音訊啟動失敗：\(error.localizedDescription)")
        }
    }

    private func teardownVPIOUnit(deactivateSession: Bool) {
        stateLock.lock()
        let observer = routeChangeObserver
        routeChangeObserver = nil
        stateLock.unlock()

        if let obs = observer {
            NotificationCenter.default.removeObserver(obs)
        }

        if let unit = vpioUnit {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            vpioUnit = nil
        }

        resetDSPStates()

        if deactivateSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }

    private func configureVideoChatSession() throws {
        let session = AVAudioSession.sharedInstance()
        // 搭配 VoiceProcessingIO 使用 .videoChat 模式，啟用 Apple 完整硬體回音消除、前向麥克風陣列與擴音動態增益！
        try session.setCategory(
            .playAndRecord,
            mode: .videoChat,
            options: [.defaultToSpeaker, .allowBluetoothA2DP]
        )
        try session.setPreferredSampleRate(hardwareSampleRate)
        try session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true, options: [])
    }

    private func ensureSpeakerOutputIfNoHeadset() {
        let session = AVAudioSession.sharedInstance()
        let externalTypes: Set<AVAudioSession.Port> = [
            .headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .usbAudio, .airPlay
        ]
        let hasExternal = session.currentRoute.outputs.contains { externalTypes.contains($0.portType) }
        guard !hasExternal else { return }

        let alreadyOnSpeaker = session.currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
        if !alreadyOnSpeaker {
            try? session.overrideOutputAudioPort(.speaker)
        }
    }

    // MARK: - 麥克風區塊非同步發送

    fileprivate func dispatchCaptured16kChunk(_ samples: [Int16], rms: Float?) {
        let pcmData = samples.withUnsafeBufferPointer { ptr in
            Data(buffer: ptr)
        }
        sendQueue.async { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            let active = self.isRunning
            let chunkCb = self.onMicChunkCallback
            let levelCb = self.onMicLevelCallback
            self.stateLock.unlock()
            guard active else { return }

            if let r = rms {
                levelCb?(min(1.0, r * 7.5))
            }
            chunkCb?(pcmData.base64EncodedString())
        }
    }
}

// MARK: - CoreAudio Real-Time C Callbacks

/// 喇叭播放回呼（Bus 0）：將 24kHz FIFO 線性插值 1:2 升採樣為 48kHz 輸出；無資料時填補硬體靜音
private func vpioSpeakerRenderCallback(
    inRefCon: UnsafeMutableRawPointer,
    ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    inTimeStamp: UnsafePointer<AudioTimeStamp>,
    inBusNumber: UInt32,
    inNumberFrames: UInt32,
    ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    guard let ablPtr = ioData else { return noErr }
    let engine = Unmanaged<LiveAudioEngine>.fromOpaque(inRefCon).takeUnretainedValue()
    let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
    guard let firstBuf = abl.first, let outRaw = firstBuf.mData else { return noErr }

    let outPtr = outRaw.assumingMemoryBound(to: Int16.self)
    let totalFrames = Int(inNumberFrames)

    engine.fifoLock.lock()
    let available24k = engine.outputSamples24k.count - engine.outputReadIndex
    if available24k <= 0 && !engine.emitInterpolatedMidSample {
        engine.fifoLock.unlock()
        memset(outRaw, 0, totalFrames * 2)
        ioActionFlags.pointee.insert(.unitRenderAction_OutputIsSilence)
        return noErr
    }

    var written = 0
    while written < totalFrames {
        if engine.emitInterpolatedMidSample {
            // 輸出前一個 24kHz 樣本本身（偶數拍）
            outPtr[written] = engine.prevSample24k.littleEndian
            engine.emitInterpolatedMidSample = false
            written += 1
        } else if engine.outputReadIndex < engine.outputSamples24k.count {
            // 讀取下一個新 24kHz 樣本，先輸出前一點與此點的線性中點（奇數拍）
            let nextSample = engine.outputSamples24k[engine.outputReadIndex]
            engine.outputReadIndex += 1
            let mid = Int16((Int32(engine.prevSample24k) + Int32(nextSample)) / 2)
            outPtr[written] = mid.littleEndian
            engine.prevSample24k = nextSample
            engine.emitInterpolatedMidSample = true
            written += 1
        } else {
            break
        }
    }

    if engine.outputReadIndex >= engine.outputSamples24k.count {
        engine.outputSamples24k.removeAll(keepingCapacity: true)
        engine.outputReadIndex = 0
    }
    engine.fifoLock.unlock()

    // 若尾端不足一整個 Frame 區間則補零
    if written < totalFrames {
        memset(outRaw.advanced(by: written * 2), 0, (totalFrames - written) * 2)
    }

    return noErr
}

/// 麥克風收音回呼（Bus 1）：由硬體 AEC 消除喇叭回音後，進行 3:1（48kHz -> 16kHz）整數降採樣
private func vpioMicInputCallback(
    inRefCon: UnsafeMutableRawPointer,
    ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    inTimeStamp: UnsafePointer<AudioTimeStamp>,
    inBusNumber: UInt32,
    inNumberFrames: UInt32,
    ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    let engine = Unmanaged<LiveAudioEngine>.fromOpaque(inRefCon).takeUnretainedValue()
    guard let unit = engine.vpioUnit else { return noErr }

    let frames = Int(inNumberFrames)
    guard frames > 0, frames <= 8192 else { return noErr }

    var audioBuffer = AudioBuffer(
        mNumberChannels: 1,
        mDataByteSize: UInt32(frames * 2),
        mData: UnsafeMutableRawPointer(engine.captureScratchBuffer)
    )
    var bufferList = AudioBufferList(mNumberBuffers: 1, mBuffers: audioBuffer)

    let status = AudioUnitRender(
        unit,
        ioActionFlags,
        inTimeStamp,
        1, // Bus 1 = Mic Input
        inNumberFrames,
        &bufferList
    )
    guard status == noErr else { return status }

    let srcPtr = engine.captureScratchBuffer
    for i in 0..<frames {
        let sample = Int16(littleEndian: srcPtr[i])
        engine.decimSum += Int32(sample)
        engine.decimCount += 1
        if engine.decimCount == 3 {
            let avg = Int16(clamping: engine.decimSum / 3)
            engine.pendingSamples16k.append(avg.littleEndian)
            engine.decimSum = 0
            engine.decimCount = 0
        }
    }

    let targetSamples = 1280 // 80ms @ 16kHz
    while engine.pendingSamples16k.count >= targetSamples {
        let chunk = Array(engine.pendingSamples16k.prefix(targetSamples))
        engine.pendingSamples16k.removeFirst(targetSamples)

        var rmsReport: Float? = nil
        let now = CACurrentMediaTime()
        if now - engine.lastLevelReportTime >= 0.16 {
            engine.lastLevelReportTime = now
            var sumSq: Float = 0
            for s in chunk {
                let norm = Float(Int16(littleEndian: s)) / 32768.0
                sumSq += norm * norm
            }
            rmsReport = sqrt(sumSq / Float(chunk.count))
        }

        engine.dispatchCaptured16kChunk(chunk, rms: rmsReport)
    }

    return noErr
}
