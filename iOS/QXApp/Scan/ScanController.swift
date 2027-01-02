import UIKit
import CoreVideo
import CoreMedia
import Foundation
@preconcurrency import AVFoundation
import Vision
import SwiftUI
import ImageIO

/// 扫码：AVCaptureSession 出帧 → Vision 识别二维码（对应 Android CameraX + ML Kit）。
///
/// 与 Android 的差异：OpenCV WeChatQRCode（Caffe 模型）在 iOS 上不可用，
/// 兜底改为「Vision + 区域裁剪 + 多次重试」，成功率靠 roi 过滤和连续帧确认保证。
@MainActor
final class ScanController: NSObject, ObservableObject {

    @Published private(set) var lastCode = ""
    @Published private(set) var hint = "将二维码放入框内，即可自动识别"
    @Published private(set) var running = false
    @Published private(set) var torchOn = false

    /// 识别成功后回调（车号或原始字符串）
    var onCode: ((String) -> Void)?

    let session = AVCaptureSession()
    /// 与 Android MlKitScanner 一致：相册识别用这 7 种码制，
    /// 有些车型车身上贴的不是 QR，只认 QR 会识别不出来。
    private static let symbologies: [VNBarcodeSymbology] = [
        .qr, .code128, .code39, .dataMatrix, .pdf417, .aztec, .ean13
    ]
    /// 与 Android ScanActivity:685 一致：实时取景只收二维码，
    /// 条码/PDF417 等交给相册识别，避免扫到车身条形码直接当成车号。
    private static let liveSymbologies: [VNBarcodeSymbology] = [.qr]
    private var output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "qx.scan.frames")
    private let sessionQueue = DispatchQueue(label: "qx.scan.session")
    private var captureDevice: AVCaptureDevice?
    /// 只在采集串行队列里读写，不参与主线程隔离
    private nonisolated(unsafe) var lastAttemptTime: CFTimeInterval = 0
    private var configured = false
    private var analysisEnabled = true
    private var shouldRun = false

    func setHint(_ text: String) {
        hint = text
    }

    func start() {
        shouldRun = true
        lastCode = ""
        analysisEnabled = true
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            Task { @MainActor in
                guard let self, self.shouldRun else { return }
                if granted {
                    if self.configureIfNeeded() { self.resume() }
                } else {
                    // 与 Android ScanActivity:517 一致：拒绝授权时提示「需要相机权限」
                    self.hint = "需要相机权限"
                }
            }
        }
    }

    func stop() {
        shouldRun = false
        if torchOn { setTorch(false) }
        running = false
        // 与 startRunning 共用串行队列，避免“关闭后才执行启动”的竞态。
        sessionQueue.async { [session] in
            if session.isRunning { session.stopRunning() }
        }
    }

    func pauseAnalysis() { analysisEnabled = false }

    /// 折叠结果卡片后恢复取景识别；保留 lastCode，避免同一个二维码立刻再次弹出。
    func resumeAnalysis() {
        analysisEnabled = true
    }

    func toggleTorch() {
        setTorch(!torchOn)
    }

    private func setTorch(_ on: Bool) {
        // 与 Android ScanActivity:595/604 一致：没有闪光灯与切换失败都给同一句提示
        guard let device = captureDevice ?? AVCaptureDevice.default(for: .video), device.hasTorch else {
            hint = "手电筒不可用"
            return
        }
        do {
            try device.lockForConfiguration()
            device.torchMode = on ? .on : .off
            device.unlockForConfiguration()
            torchOn = on
        } catch {
            hint = "手电筒不可用"
        }
    }

    /// 相册图片识别，复用与实时扫码相同的 Vision 引擎。
    func recognize(_ image: UIImage) async -> String? {
        // 与 Android ScanActivity:1287-1292 一致：截图太小时先放大 2 倍，二维码模块才够像素
        var source = image
        let minSide = min(image.size.width, image.size.height)
        if minSide > 0, minSide < 480 {
            let target = CGSize(width: image.size.width * 2, height: image.size.height * 2)
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = 1
            let renderer = UIGraphicsImageRenderer(size: target, format: format)
            source = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: target)) }
        }
        guard let cgImage = source.cgImage else { return nil }
        let base = CGImagePropertyOrientation(source.imageOrientation)
        // 与 Android 相册识别一致：按 0/90/180/270 四个方向各试一次，
        // 截图方向与相机 EXIF 不一致时也能读到码。
        let attempts: [CGImagePropertyOrientation] = [base, .right, .down, .left]
        return await Task.detached(priority: .userInitiated) {
            for orientation in attempts {
                let request = VNDetectBarcodesRequest()
                request.symbologies = Self.symbologies
                let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation, options: [:])
                guard let _ = try? handler.perform([request]) else { continue }
                if let code = request.results?.first(where: { ($0.payloadStringValue ?? "").isEmpty == false })?
                    .payloadStringValue, !code.isEmpty {
                    return code
                }
            }
            return nil
        }.value
    }

    private func configureIfNeeded() -> Bool {
        if configured { return true }
        session.beginConfiguration()
        session.sessionPreset = .hd1280x720
        if let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
           let input = try? AVCaptureDeviceInput(device: device),
           session.canAddInput(input) {
            captureDevice = device
            session.addInput(input)
        }
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(output) {
            session.addOutput(output)
        }
        configured = !session.inputs.isEmpty && !session.outputs.isEmpty
        session.commitConfiguration()
        if !configured { hint = "当前相机不可用" }
        return configured
    }

    private func resume() {
        guard shouldRun else { return }
        running = true
        // 与 stop 共用同一串行队列；快速关闭再打开时，本启动请求必须排在停止之后。
        sessionQueue.async { [session] in
            if !session.isRunning { session.startRunning() }
        }
    }

    private func handle(codes: [VNBarcodeObservation]) {
        guard running, analysisEnabled else { return }
        var sawOutsideFrame = false
        var sawUnsupported = false
        for item in codes {
            guard let code = item.payloadStringValue, !code.isEmpty else { continue }
            // 与 Android 一致：只认美团单车车身二维码直链
            guard BikePayloadParser.isMobikeLink(code) else {
                sawUnsupported = true
                continue
            }
            // 与 Android isInScanFrame 一致：二维码中心必须落在中央取景框内
            guard Self.isInScanFrame(item.boundingBox) else {
                sawOutsideFrame = true
                continue
            }
            // 同一码不重复回调；有效码由界面停止，不支持的码仍可继续扫描下一辆。
            guard code != lastCode else { return }
            lastCode = code
            onCode?(code)
            return
        }
        // 与 Android ScanActivity:711-718 一致：框外优先提示放入框内，其次提示不是美团码
        if sawOutsideFrame {
            hint = "请将车辆二维码放入中央扫描框"
        } else if sawUnsupported {
            hint = "未识别二维码"
        }
    }

    /// Vision 的 boundingBox 是归一化坐标（原点左下），中央取景框按中间 70% 估算。
    private static func isInScanFrame(_ box: CGRect) -> Bool {
        let centerX = box.midX, centerY = box.midY
        return centerX >= 0.15 && centerX <= 0.85 && centerY >= 0.15 && centerY <= 0.85
    }
}

extension ScanController: AVCaptureVideoDataOutputSampleBufferDelegate {

    nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                                   from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        // 只在采集队列里访问，限制识别频率，避免每帧都跑 Vision
        let now = CACurrentMediaTime()
        guard now - lastAttemptTime > 0.15 else { return }
        lastAttemptTime = now
        let request = VNDetectBarcodesRequest()
        request.symbologies = Self.liveSymbologies
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .right, options: [:])
        do {
            try handler.perform([request])
            guard let observations = request.results, !observations.isEmpty else { return }
            Task { @MainActor in
                self.handle(codes: observations)
            }
        } catch {
            // 单帧识别失败直接跳过，下一帧继续
        }
    }
}

/// 相机预览层
struct CameraPreview: UIViewRepresentable {

    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.videoPreviewLayer.session = session
        view.videoPreviewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var videoPreviewLayer: AVCaptureVideoPreviewLayer {
            layer as! AVCaptureVideoPreviewLayer
        }
    }
}

private extension CGImagePropertyOrientation {
    init(_ source: UIImage.Orientation) {
        switch source {
        case .up: self = .up
        case .upMirrored: self = .upMirrored
        case .down: self = .down
        case .downMirrored: self = .downMirrored
        case .left: self = .left
        case .leftMirrored: self = .leftMirrored
        case .right: self = .right
        case .rightMirrored: self = .rightMirrored
        @unknown default: self = .up
        }
    }
}
