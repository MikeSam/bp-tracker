import SwiftUI
@preconcurrency import AVFoundation
import MessageUI

/// Reads the monitor live, like a QR scanner: the values appear under the picture as they're read, and the scan ends
/// by itself once several frames agree. The button ends it sooner, with whatever was read so far.
struct ScannerView: View {
    let onScan: (UIImage, Reading) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var camera = LiveCamera()

    var body: some View {
        NavigationStack {
            Group {
                if camera.unavailable {
                    ContentUnavailableView {
                        Label("No camera access", systemImage: "camera")
                    } description: {
                        Text("Allow camera access in Settings, or choose a photo instead.")
                    } actions: {
                        Button("Open Settings") { openURL(URL(string: UIApplication.openSettingsURLString)!) }
                    }
                } else {
                    VStack(spacing: 24) {
                        CameraPreview(session: camera.session)
                            #if DEBUG
                            .overlay { if let still = camera.still { Image(decorative: still, scale: 1).resizable() } }
                            #endif
                            .aspectRatio(LiveCamera.aspect, contentMode: .fit)
                            .clipShape(.rect(cornerRadius: 16))
                        HStack {
                            value("Systolic", camera.reading.sys)
                            value("Diastolic", camera.reading.dia)
                            value("Pulse", camera.reading.pulse)
                        }
                        Text("Point the camera at the monitor display.")
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                        Button(action: finish) {
                            Text(camera.reading.sys == nil ? "Enter by hand" : "Use these values").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(camera.photo == nil)
                    }
                    .padding()
                }
            }
            .navigationTitle("Scan monitor")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .task { await camera.start() }
        .onChange(of: camera.finished) { finish() }
        .onDisappear { camera.stop() }
    }

    private func value(_ title: LocalizedStringKey, _ n: Int?) -> some View {
        VStack {
            Text(title).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.6)
            Text(n.map(String.init) ?? "—").font(.largeTitle.bold().monospacedDigit())
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func finish() {
        guard let photo = camera.photo else { return }
        onScan(UIImage(cgImage: photo), camera.reading)
        dismiss()
    }
}

/// The back camera, with the reader run on its frames.
@MainActor @Observable
final class LiveCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    /// The viewfinder's shape. It shows, and the reader gets, the full width of the video and this much of its height.
    nonisolated static let aspect: CGFloat = 4 / 5

    let session = AVCaptureSession()
    private(set) var reading = Reading()
    private(set) var photo: CGImage?   // the latest frame read
    private(set) var finished = false
    private(set) var unavailable = false   // access denied, or no camera (Simulator)
    @ObservationIgnored nonisolated(unsafe) private var live = LiveScan()   // touched only on `frames`
    nonisolated private let context = CIContext()
    nonisolated private let frames = DispatchQueue(label: "camera.frames", qos: .userInitiated)
    nonisolated private let control = DispatchQueue(label: "camera.control")   // starting and stopping block

    #if DEBUG
    private(set) var still: CGImage?   // screenshot mode: a picture in place of the camera
    #endif

    func start() async {
        #if DEBUG
        if let path = UserDefaults.standard.string(forKey: "demoFrame"), let image = UIImage(contentsOfFile: path)?.cgImage {
            still = image
            photo = image
            reading = await Task.detached { readDisplay(image) }.value
            return
        }
        #endif
        guard await AVCaptureDevice.requestAccess(for: .video),
              let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device) else { unavailable = true; return }
        let output = AVCaptureVideoDataOutput()   // drops frames that arrive during a read
        output.setSampleBufferDelegate(self, queue: frames)
        session.beginConfiguration()
        session.sessionPreset = .hd1920x1080
        session.addInput(input)
        session.addOutput(output)
        output.connection(with: .video)?.videoRotationAngle = 90   // portrait, like the app
        session.commitConfiguration()
        // Pro iPhones can't focus closer than about 24 cm, where a monitor is small in the picture: zoom in instead.
        if (try? device.lockForConfiguration()) != nil {
            device.videoZoomFactor = min(2, device.maxAvailableVideoZoomFactor)
            device.unlockForConfiguration()
        }
        control.async { [session] in session.startRunning() }
    }

    func stop() { control.async { [session] in session.stopRunning() } }

    nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixels = buffer.imageBuffer else { return }
        let frame = CIImage(cvPixelBuffer: pixels)
        let hidden = frame.extent.height - frame.extent.width / Self.aspect
        guard let image = context.createCGImage(frame, from: frame.extent.insetBy(dx: 0, dy: hidden / 2)) else { return }
        let finished = live.add(readDisplay(image)), reading = live.reading
        Task { @MainActor in
            guard !self.finished else { return }   // a late frame can't replace the one that ended the scan
            self.photo = image
            self.reading = reading
            self.finished = finished
        }
    }
}

/// SwiftUI has no camera preview; this is the smallest bridge.
private struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView(), layer = view.layer as! AVCaptureVideoPreviewLayer
        view.backgroundColor = .black
        layer.session = session
        layer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}
}

extension UIImage {
    /// Camera photos carry EXIF orientation the CGImage lacks; redraw so the reader sees it upright.
    var uprightCGImage: CGImage? {
        UIGraphicsImageRenderer(size: size).image { _ in draw(in: CGRect(origin: .zero, size: size)) }.cgImage
    }
}

/// The system mail form, prefilled. Only present it when `MFMailComposeViewController.canSendMail()`.
struct MailView: UIViewControllerRepresentable {
    var to: String, subject: String, body: String
    var attachment: (data: Data, mimeType: String, fileName: String)?
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let mail = MFMailComposeViewController()
        mail.mailComposeDelegate = context.coordinator
        mail.setToRecipients([to])
        mail.setSubject(subject)
        mail.setMessageBody(body, isHTML: false)
        if let a = attachment { mail.addAttachmentData(a.data, mimeType: a.mimeType, fileName: a.fileName) }
        return mail
    }

    func updateUIViewController(_ uiViewController: MFMailComposeViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        let parent: MailView
        init(_ parent: MailView) { self.parent = parent }

        func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?) {
            parent.dismiss()
        }
    }
}
