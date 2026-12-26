import AVFoundation
import CoreImage
import SwiftUI
import UIKit

/// 前置鏡頭管理與 1 FPS JPEG 即時擷取器（對齊 Android CameraX 規格）：
/// - 綁定前置相機（Front Camera）提供即時預覽畫面。
/// - 當 `isStreamingFrames == true`（對話進行中）時，每秒擷取 1 張壓縮後的 JPEG Base64 傳送至 Gemini Live。
final class FrontCameraManager: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {

    let captureSession = AVCaptureSession()

    private let sessionQueue = DispatchQueue(label: "com.v7idea.geminilive.camera.session")
    private let videoOutputQueue = DispatchQueue(label: "com.v7idea.geminilive.camera.output")
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let stateLock = NSLock()

    private var isConfigured = false
    private var isStreamingFrames = false
    private var lastCapturedTime: CFTimeInterval = 0
    var onFrameCapturedBase64: ((String) -> Void)?

    func setStreamingFrames(_ enabled: Bool) {
        stateLock.lock()
        isStreamingFrames = enabled
        stateLock.unlock()
    }

    func startPreviewSession() {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            if !self.isConfigured {
                self.configureSession()
            }
            if self.isConfigured && !self.captureSession.isRunning {
                self.captureSession.startRunning()
            }
        }
    }

    func stopPreviewSession() {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            if self.captureSession.isRunning {
                self.captureSession.stopRunning()
            }
        }
    }

    private func configureSession() {
        captureSession.beginConfiguration()
        defer { captureSession.commitConfiguration() }

        // 關鍵：禁止 AVCaptureSession 自動重設 AVAudioSession，避免干擾 AVAudioEngine 收播音
        captureSession.automaticallyConfiguresApplicationAudioSession = false
        captureSession.sessionPreset = .vga640x480

        // 優先選擇前置鏡頭（Front Camera），若無則退回後鏡頭
        let cameraDevice = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
            ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)

        guard let device = cameraDevice,
              let input = try? AVCaptureDeviceInput(device: device),
              captureSession.canAddInput(input) else {
            return
        }
        captureSession.addInput(input)

        let videoOutput = AVCaptureVideoDataOutput()
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
        ]
        videoOutput.setSampleBufferDelegate(self, queue: videoOutputQueue)

        guard captureSession.canAddOutput(videoOutput) else { return }
        captureSession.addOutput(videoOutput)

        if let connection = videoOutput.connection(with: .video) {
            if #available(iOS 17.0, *) {
                if connection.isVideoRotationAngleSupported(90) {
                    connection.videoRotationAngle = 90
                }
            } else if connection.isVideoOrientationSupported {
                connection.videoOrientation = .portrait
            }
            if connection.isVideoMirroringSupported && device.position == .front {
                connection.isVideoMirrored = true
            }
        }

        isConfigured = true
    }

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        stateLock.lock()
        let shouldSend = isStreamingFrames
        stateLock.unlock()
        guard shouldSend else { return }

        let now = CACurrentMediaTime()
        // 節流至 1 FPS（每 1.0 秒擷取一張，節省 Token 與頻寬）
        guard now - lastCapturedTime >= 1.0 else { return }
        lastCapturedTime = now

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = ciImage.extent
        guard extent.width > 0, extent.height > 0 else { return }

        let maxDimension: CGFloat = 512.0
        let scale = min(1.0, maxDimension / max(extent.width, extent.height))
        let scaledCIImage = scale < 1.0
            ? ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            : ciImage

        guard let cgImage = ciContext.createCGImage(scaledCIImage, from: scaledCIImage.extent) else {
            return
        }

        let uiImage = UIImage(cgImage: cgImage)
        if let jpegData = uiImage.jpegData(compressionQuality: 0.7), !jpegData.isEmpty {
            let base64 = jpegData.base64EncodedString()
            onFrameCapturedBase64?(base64)
        }
    }
}

/// SwiftUI 前置鏡頭即時預覽元件
struct FrontCameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession

    final class VideoPreviewUIView: UIView {
        override class var layerClass: AnyClass {
            AVCaptureVideoPreviewLayer.self
        }

        var videoPreviewLayer: AVCaptureVideoPreviewLayer {
            // swiftlint:disable:next force_cast
            layer as! AVCaptureVideoPreviewLayer
        }
    }

    func makeUIView(context: Context) -> VideoPreviewUIView {
        let view = VideoPreviewUIView()
        view.backgroundColor = .black
        view.videoPreviewLayer.session = session
        view.videoPreviewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: VideoPreviewUIView, context: Context) {
        if uiView.videoPreviewLayer.session !== session {
            uiView.videoPreviewLayer.session = session
        }
    }
}
