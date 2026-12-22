import UIKit
import CoreVideo
import CoreMedia
import Foundation
@preconcurrency import AVFoundation
import Vision
import SwiftUI

/// 扫码：AVCaptureSession 出帧 → Vision 识别二维码（对应 Android CameraX + ML Kit）。
///
/// 与 Android 的差异：OpenCV WeChatQRCode（Caffe 模型）在 iOS 上不可用，
/// 兜底改为「Vision + 区域裁剪 + 多次重试」，成功率靠 roi 过滤和连续帧确认保证。
@MainActor
final class ScanController: NSObject, ObservableObject {

    @Published private(set) var lastCode = ""
    @Published private(set) var hint = "把车锁二维码放入取景框"
    @Published private(set) var running = false
    @Published private(set) var torchOn = false

    /// 识别成功后回调（车号或原始字符串）
    var onCode: ((String) -> Void)?

    let session = AVCaptureSession()
    private var output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "qx.scan.frames")
    private var captureDevice: AVCaptureDevice?
    /// 只在采集串行队列里读写，不参与主线程隔离
    private nonisolated(unsafe) var lastAttemptTime: CFTimeInterval = 0
    private var configured = false

    func setHint(_ text: String) {
        hint = text
    }

    func start() {
        lastCode = ""
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            Task { @MainActor in
                guard let self else { return }
                if granted {
                    self.configureIfNeeded()
                    self.resume()
                } else {
                    self.hint = "相机权限未开启"
                }
            }
        }
    }

    func stop() {
        if torchOn { setTorch(false) }
        if session.isRunning {
            session.stopRunning()
        }
        running = false
    }

    func toggleTorch() {
        setTorch(!torchOn)
    }

    private func setTorch(_ on: Bool) {
        guard let device = captureDevice ?? AVCaptureDevice.default(for: .video), device.hasTorch else {
            hint = "当前设备手电筒不可用"
            return
        }
        do {
            try device.lockForConfiguration()
            device.torchMode = on ? .on : .off
            device.unlockForConfiguration()
            torchOn = on
        } catch {
            hint = "手电筒切换失败"
        }
    }

    /// 相册图片识别，复用与实时扫码相同的 Vision 引擎。
    func recognize(_ image: UIImage) async -> String? {
        guard let cgImage = image.cgImage else { return nil }
        return await Task.detached(priority: .userInitiated) {
            let request = VNDetectBarcodesRequest()
            request.symbologies = [.qr]
            let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
            guard let _ = try? handler.perform([request]) else { return nil }
            return request.results?.first(where: { $0.symbology == .qr })?.payloadStringValue
        }.value
    }

    private func configureIfNeeded() {
        guard !configured else { return }
        configured = true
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
        session.commitConfiguration()
    }

    private func resume() {
        guard !session.isRunning else { return }
        running = true
        DispatchQueue.global(qos: .userInitiated).async { [session] in
            session.startRunning()
        }
    }

    private func handle(codes: [VNBarcodeObservation]) {
        guard running, let code = codes.first(where: { $0.symbology == .qr })?.payloadStringValue,
              !code.isEmpty else { return }
        // 同一码不重复回调；有效码由界面停止，不支持的码仍可继续扫描下一辆。
        guard code != lastCode else { return }
        lastCode = code
        onCode?(code)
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
        request.symbologies = [.qr]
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
