#if canImport(TensorFlowLite)
// Ultralytics 🚀 AGPL-3.0 License - https://ultralytics.com/license
import AVFoundation
import CoreVideo
@preconcurrency import Flutter
import QuartzCore
import UIKit

/// Native camera surface used only for the bounded LiteRT detect/depth path.
@MainActor
final class LiteRTPlatformView: NSObject, @preconcurrency FlutterPlatformView {
  private let rootView: UIView
  private let viewId: Int64
  private let eventChannel: FlutterEventChannel
  private let methodChannel: FlutterMethodChannel
  private lazy var streamHandler = LiteRTStreamHandler(owner: self)
  private var sink: FlutterEventSink?
  private let pipeline: LiteRTCameraPipeline
  private let previewLayer: AVCaptureVideoPreviewLayer
  private let boxesLayer = CAShapeLayer()
  private let labelsLayer = CALayer()
  private var worker: LiteRTWorker?
  private var modelPath: String
  private var task: String
  private var useGpu: Bool
  private var confidence = 0.25
  private var iou = 0.45
  private var maxDetections = 30
  private var showOverlays = true
  private var desiredRunning = false
  private var modelReady = false
  private var cameraPermissionPending = false
  private var generation = 0
  private var streamConfig: [String: Any]
  private let cameraPosition: AVCaptureDevice.Position
  private var depthWorker: LiteRTWorker?
  private var observers: [NSObjectProtocol] = []

  init(frame: CGRect, viewId: Int64, args: Any?, messenger: FlutterBinaryMessenger) {
    self.viewId = viewId
    let params = args as? [String: Any] ?? [:]
    self.modelPath = params["modelPath"] as? String ?? ""
    self.task = (params["task"] as? String ?? "detect").lowercased()
    self.useGpu = params["useGpu"] as? Bool ?? true
    self.cameraPosition = (params["lensFacing"] as? String)?.lowercased() == "front" ? .front : .back
    self.confidence = params["confidenceThreshold"] as? Double ?? 0.25
    self.iou = params["iouThreshold"] as? Double ?? 0.45
    self.maxDetections = params["numItemsThreshold"] as? Int ?? 30
    self.streamConfig = params["streamingConfig"] as? [String: Any] ?? [:]
    let channelId = params["viewId"] as? String ?? "\(viewId)"
    self.eventChannel = FlutterEventChannel(name: "com.ultralytics.yolo/detectionResults_\(channelId)", binaryMessenger: messenger)
    self.methodChannel = FlutterMethodChannel(name: "com.ultralytics.yolo/controlChannel_\(channelId)", binaryMessenger: messenger)

    let container = LiteRTViewContainer(frame: frame)
    container.backgroundColor = .black
    self.rootView = container
    let session = AVCaptureSession()
    self.previewLayer = AVCaptureVideoPreviewLayer(session: session)
    self.previewLayer.videoGravity = .resizeAspectFill
    self.pipeline = LiteRTCameraPipeline(session: session, previewLayer: previewLayer)
    super.init()
    pipeline.setStreamConfig(streamConfig)

    previewLayer.frame = container.bounds
    previewLayer.connection?.videoOrientation = .portrait
    container.layer.addSublayer(previewLayer)
    boxesLayer.frame = container.bounds
    boxesLayer.fillColor = UIColor.clear.cgColor
    boxesLayer.strokeColor = UIColor.systemGreen.cgColor
    boxesLayer.lineWidth = 2
    container.layer.addSublayer(boxesLayer)
    labelsLayer.frame = container.bounds
    container.layer.addSublayer(labelsLayer)
    container.onLayout = { [weak self] bounds in
      self?.previewLayer.frame = bounds
      self?.boxesLayer.frame = bounds
      self?.labelsLayer.frame = bounds
    }
    eventChannel.setStreamHandler(streamHandler)
    methodChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(FlutterError(code: "not_available", message: "LiteRT view disposed", details: nil)); return }
      self.handle(call, result: result)
    }
    pipeline.onDetection = { [weak self] inference, frameNumber, timestamp, fps in
      guard let self, self.desiredRunning else { return }
      self.emitDetection(inference, frameNumber: frameNumber, timestamp: timestamp, fps: fps)
    }
    pipeline.onDepth = { [weak self] payload in
      guard let self, self.desiredRunning else { return }
      self.send(payload)
    }
    pipeline.onFailure = { [weak self] error in
      guard let self, self.desiredRunning else { return }
      self.send(["type": "modelError", "message": error.localizedDescription])
    }
    let center = NotificationCenter.default
    observers.append(center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
      Task { @MainActor in self?.pipeline.stop(); self?.clearOverlays() }
    })
    observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
      Task { @MainActor in self?.startIfReady() }
    })
  }

  func view() -> UIView { rootView }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    desiredRunning = true
    loadDetectorAndStart()
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    desiredRunning = false
    generation &+= 1
    modelReady = false
    worker?.dispose()
    worker = nil
    pipeline.stop()
    clearOverlays()
    return nil
  }

  private func loadDetectorAndStart() {
    guard !modelReady else { startIfReady(); return }
    let token = generation
    let replacement = LiteRTWorker()
    worker?.dispose()
    worker = replacement
    replacement.load(path: modelPath, task: task, useGpu: useGpu) { [weak self] result in
      guard let self, self.generation == token, self.desiredRunning else { replacement.dispose(); return }
      switch result {
      case .success:
        self.modelReady = true
        self.pipeline.setDetector(replacement, confidence: self.confidence, iou: self.iou, maxDetections: self.maxDetections)
        self.refreshDepthWorker()
        self.startIfReady()
      case .failure(let error):
        replacement.dispose()
        self.send(["type": "modelError", "message": error.localizedDescription])
      }
    }
  }

  private func startIfReady() {
    guard desiredRunning, modelReady, UIApplication.shared.applicationState == .active else { return }
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized:
      pipeline.start(position: cameraPosition)
    case .notDetermined:
      guard !cameraPermissionPending else { return }
      cameraPermissionPending = true
      AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
        DispatchQueue.main.async {
          guard let self else { return }
          self.cameraPermissionPending = false
          guard self.desiredRunning else { return }
          if granted { self.startIfReady() }
          else { self.send(["type": "modelError", "message": "Camera permission was denied"]) }
        }
      }
    case .denied, .restricted:
      send(["type": "modelError", "message": "Camera permission is denied or restricted"])
    @unknown default:
      send(["type": "modelError", "message": "Camera permission is unavailable"])
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "setThreshold", "setConfidenceThreshold":
      confidence = args["threshold"] as? Double ?? confidence
      updatePipelineThresholds(); result(nil)
    case "setIoUThreshold", "setIouThreshold":
      iou = args["threshold"] as? Double ?? iou
      updatePipelineThresholds(); result(nil)
    case "setNumItemsThreshold":
      maxDetections = args["numItems"] as? Int ?? maxDetections
      updatePipelineThresholds(); result(nil)
    case "setThresholds":
      confidence = args["confidenceThreshold"] as? Double ?? confidence
      iou = args["iouThreshold"] as? Double ?? iou
      maxDetections = args["numItemsThreshold"] as? Int ?? maxDetections
      updatePipelineThresholds(); result(nil)
    case "setShowOverlays":
      showOverlays = args["visible"] as? Bool ?? true
      if !showOverlays { clearOverlays() }; result(nil)
    case "setStreamingConfig":
      streamConfig = args
      pipeline.setStreamConfig(args)
      refreshDepthWorker()
      result(nil)
    case "stop":
      desiredRunning = false; generation &+= 1; pipeline.stop(); clearOverlays(); result(nil)
    case "pause":
      desiredRunning = false; generation &+= 1; pipeline.stop(); clearOverlays(); result(nil)
    case "resume":
      desiredRunning = true; loadDetectorAndStart(); result(nil)
    case "restartCamera":
      desiredRunning = true; pipeline.stop(); loadDetectorAndStart(); result(nil)
    case "setModel":
      guard let path = args["modelPath"] as? String, let nextTask = args["task"] as? String else {
        result(FlutterError(code: "invalid_args", message: "modelPath and task are required", details: nil)); return
      }
      modelPath = path; task = nextTask.lowercased(); useGpu = args["useGpu"] as? Bool ?? true
      generation &+= 1; modelReady = false; pipeline.stop(); clearOverlays()
      loadDetectorAndStart(); result(nil)
    case "setZoomLevel", "switchCamera", "setTorchMode", "tapToFocus", "setLens", "getAvailableLenses":
      result(FlutterError(code: "unsupported", message: "Camera control is not available in the LiteRT baseline view", details: nil))
    default: result(FlutterMethodNotImplemented)
    }
  }

  private func updatePipelineThresholds() {
    pipeline.setThresholds(confidence: confidence, iou: iou, maxDetections: maxDetections)
  }

  private func refreshDepthWorker() {
    guard let id = streamConfig["depthInstanceId"] as? String else { depthWorker = nil; pipeline.setDepth(nil, intervalMs: nil); return }
    depthWorker = LiteRTInstanceRegistry.get(id)
    pipeline.setDepth(depthWorker, intervalMs: streamConfig["depthIntervalMs"] as? Int)
  }

  private func emitDetection(_ inference: LiteRTInferenceResult, frameNumber: Int, timestamp: Int64, fps: Double) {
    let detections: [[String: Any]] = inference.detections.map { detection in
      let rect = detection.normalizedRect
      let left = Double(rect.minX) * Double(inference.imageWidth)
      let top = Double(rect.minY) * Double(inference.imageHeight)
      let right = Double(rect.maxX) * Double(inference.imageWidth)
      let bottom = Double(rect.maxY) * Double(inference.imageHeight)
      return ["classIndex": detection.classIndex, "className": detection.label, "confidence": detection.confidence,
              "normalizedBox": ["left": Double(rect.minX), "top": Double(rect.minY), "right": Double(rect.maxX), "bottom": Double(rect.maxY)],
              "boundingBox": ["left": left, "top": top, "right": right, "bottom": bottom]]
    }
    if showOverlays { draw(inference.detections, width: inference.imageWidth, height: inference.imageHeight) }
    send(["detections": detections,
          "imageWidth": inference.imageWidth, "imageHeight": inference.imageHeight,
          "fps": fps, "preMs": inference.preMs, "inferenceMs": inference.inferenceMs, "postMs": inference.postMs,
          "processingTimeMs": inference.preMs + inference.inferenceMs + inference.postMs,
          "accelerator": inference.accelerator, "timestamp": timestamp, "wallTimestamp": timestamp, "frameNumber": frameNumber])
  }

  private func draw(_ detections: [LiteRTDetection], width: Int, height: Int) {
    let scale = max(rootView.bounds.width / max(1, CGFloat(width)), rootView.bounds.height / max(1, CGFloat(height)))
    let cropX = (CGFloat(width) * scale - rootView.bounds.width) / 2
    let cropY = (CGFloat(height) * scale - rootView.bounds.height) / 2
    labelsLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
    let path = UIBezierPath()
    for detection in detections {
      let box = detection.normalizedRect
      let rect = CGRect(x: box.minX * CGFloat(width) * scale - cropX,
                        y: box.minY * CGFloat(height) * scale - cropY,
                        width: box.width * CGFloat(width) * scale,
                        height: box.height * CGFloat(height) * scale)
      path.append(UIBezierPath(rect: rect))
      let title = CATextLayer()
      title.contentsScale = UIScreen.main.scale
      title.fontSize = 12
      title.foregroundColor = UIColor.white.cgColor
      title.backgroundColor = UIColor.systemGreen.cgColor
      let text = "\(detection.label) \(Int(detection.confidence * 100))%"
      title.string = text
      title.frame = CGRect(x: rect.minX, y: max(0, rect.minY - 16), width: max(50, CGFloat(text.count * 7)), height: 16)
      labelsLayer.addSublayer(title)
    }
    boxesLayer.path = path.cgPath
  }

  private func clearOverlays() { boxesLayer.path = nil; labelsLayer.sublayers?.forEach { $0.removeFromSuperlayer() } }
  private func send(_ payload: [String: Any]) { sink?(payload) }

  deinit {
    MainActor.assumeIsolated {
      eventChannel.setStreamHandler(nil)
      methodChannel.setMethodCallHandler(nil)
      observers.forEach { NotificationCenter.default.removeObserver($0) }
      pipeline.stop()
      worker?.dispose()
    }
  }
}

/// The channel retains its handler; a weak owner allows Flutter to release the view.
@MainActor
private final class LiteRTStreamHandler: NSObject, @preconcurrency FlutterStreamHandler {
  weak var owner: LiteRTPlatformView?
  init(owner: LiteRTPlatformView) { self.owner = owner; super.init() }
  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    guard let owner else { return FlutterError(code: "disposed", message: "Camera view disposed", details: nil) }
    return owner.onListen(withArguments: arguments, eventSink: events)
  }
  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    return owner?.onCancel(withArguments: arguments)
  }
}

@MainActor
private final class LiteRTViewContainer: UIView {
  var onLayout: ((CGRect) -> Void)?
  override func layoutSubviews() {
    super.layoutSubviews()
    onLayout?(bounds)
  }
}

private final class LiteRTGenerationGate: @unchecked Sendable {
  private let lock = NSLock()
  private var value: UInt64 = 0
  func advance() -> UInt64 { lock.lock(); defer { lock.unlock() }; value &+= 1; return value }
  func snapshot() -> UInt64 { lock.lock(); defer { lock.unlock() }; return value }
  func isCurrent(_ token: UInt64) -> Bool { lock.lock(); defer { lock.unlock() }; return value == token }
}

/// Camera/worker scheduling is isolated on one serial queue. A pixel buffer remains retained by the
/// worker until its completion, while the next detector frame is skipped instead of queued.
private final class LiteRTCameraPipeline: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
  private let session: AVCaptureSession
  private let previewLayer: AVCaptureVideoPreviewLayer
  private let generationGate = LiteRTGenerationGate()
  private let queue = DispatchQueue(label: "com.ultralytics.yolo.litert.camera", qos: .userInitiated)
  private let output = AVCaptureVideoDataOutput()
  private var detector: LiteRTWorker?
  private var depthWorker: LiteRTWorker?
  private var confidence = 0.25
  private var iou = 0.45
  private var maxDetections = 30
  private var stream: [String: Any] = [:]
  private var intervalMs: Int?
  private var lastDetectorTime: CFTimeInterval = 0
  private var lastDepthTime: CFTimeInterval = 0
  private var detectorInFlight = false
  private var depthInFlight = false
  private var depthDisabled = false
  private var depthDroppedTicks = 0
  private var frameNumber = 0
  private var previousFrameTime: CFTimeInterval = 0
  private var fps = 0.0
  private var configured = false
  private(set) var sourceWidth = 0
  private(set) var sourceHeight = 0
  var onDetection: ((LiteRTInferenceResult, Int, Int64, Double) -> Void)?
  var onDepth: (([String: Any]) -> Void)?
  var onFailure: ((Error) -> Void)?

  init(session: AVCaptureSession, previewLayer: AVCaptureVideoPreviewLayer) {
    self.session = session
    self.previewLayer = previewLayer
    super.init()
  }

  func start(position: AVCaptureDevice.Position) {
    queue.async { [self] in
      guard !session.isRunning else { return }
      if !configured { configured = configure(position: position) }
      guard configured else {
        DispatchQueue.main.async { self.onFailure?(NSError(domain: "LiteRTCamera", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not configure the camera"])) }
        return
      }
      session.startRunning()
    }
  }

  func stop() {
    generationGate.advance()
    queue.async { [self] in if session.isRunning { session.stopRunning() } }
  }

  func setDetector(_ worker: LiteRTWorker, confidence: Double, iou: Double, maxDetections: Int) {
    generationGate.advance()
    queue.async { [self] in detector = worker; self.confidence = confidence; self.iou = iou; self.maxDetections = maxDetections; depthDisabled = false; depthDroppedTicks = 0 }
  }
  func setThresholds(confidence: Double, iou: Double, maxDetections: Int) {
    queue.async { [self] in self.confidence = confidence; self.iou = iou; self.maxDetections = maxDetections }
  }
  func setStreamConfig(_ values: [String: Any]) {
    generationGate.advance()
    queue.async { [self] in stream = values; depthDisabled = false; depthDroppedTicks = 0 }
  }
  func setDepth(_ worker: LiteRTWorker?, intervalMs: Int?) {
    generationGate.advance()
    queue.async { [self] in depthWorker = worker; self.intervalMs = intervalMs; depthDisabled = false; depthDroppedTicks = 0 }
  }

  private func configure(position: AVCaptureDevice.Position) -> Bool {
    session.beginConfiguration()
    session.sessionPreset = .hd1280x720
    guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position),
          let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
      session.commitConfiguration()
      reportCameraSetupFailure()
      return false
    }
    session.addInput(input)
    output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    output.alwaysDiscardsLateVideoFrames = true
    guard session.canAddOutput(output) else {
      session.commitConfiguration()
      reportCameraSetupFailure()
      return false
    }
    session.addOutput(output)
    output.setSampleBufferDelegate(self, queue: queue)
    if let connection = output.connection(with: .video), connection.isVideoOrientationSupported { connection.videoOrientation = .portrait }
    if let connection = previewLayer.connection, connection.isVideoOrientationSupported { connection.videoOrientation = .portrait }
    session.commitConfiguration()
    return true
  }

  private func reportCameraSetupFailure() {
    DispatchQueue.main.async { self.onFailure?(NSError(domain: "LiteRTCamera", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not open the requested camera"])) }
  }

  func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
    guard let detector, !detectorInFlight else { return }
    let now = CACurrentMediaTime()
    if let frequency = stream["inferenceFrequency"] as? Int, frequency > 0, now - lastDetectorTime < 1 / Double(frequency) { return }
    if let skips = stream["skipFrames"] as? Int, skips > 0 { frameNumber += 1; if frameNumber % (skips + 1) != 0 { return } }
    guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
    sourceWidth = CVPixelBufferGetWidth(pixelBuffer); sourceHeight = CVPixelBufferGetHeight(pixelBuffer)
    detectorInFlight = true; lastDetectorTime = now; frameNumber += 1
    if previousFrameTime > 0 { let instantaneous = 1 / max(0.001, now - previousFrameTime); fps = fps == 0 ? instantaneous : fps * 0.8 + instantaneous * 0.2 }
    previousFrameTime = now
    let token = generationGate.snapshot()
    let frameId = frameNumber
    let timestamp = Int64(Date().timeIntervalSince1970 * 1000)
    let started = now
    detector.predict(pixelBuffer, confidence: confidence, iou: iou, maxDetections: maxDetections) { [weak self] outcome in
      guard let self else { return }
      self.queue.async {
        guard self.generationGate.isCurrent(token) else { self.detectorInFlight = false; return }
        self.detectorInFlight = false
        switch outcome {
        case .success(let result):
          let deliveredFPS = self.fps
          DispatchQueue.main.async { if self.generationGate.isCurrent(token) { self.onDetection?(result, frameId, timestamp, deliveredFPS) } }
          self.maybeDepth(pixelBuffer: pixelBuffer, sourceWidth: result.imageWidth, sourceHeight: result.imageHeight,
                          detectorStarted: started, timestamp: timestamp, detectorResult: result, token: token)
        case .failure(let error): DispatchQueue.main.async { if self.generationGate.isCurrent(token) { self.onFailure?(error) } }
        }
      }
    }
  }

  private func maybeDepth(pixelBuffer: CVPixelBuffer, sourceWidth: Int, sourceHeight: Int,
                          detectorStarted: CFTimeInterval, timestamp: Int64, detectorResult: LiteRTInferenceResult,
                          token: UInt64) {
    guard let worker = depthWorker, let intervalMs, intervalMs > 0, !depthDisabled else { return }
    guard !depthInFlight else { depthDroppedTicks += 1; return }
    let now = CACurrentMediaTime()
    guard now - lastDepthTime >= Double(intervalMs) / 1000 else { depthDroppedTicks += 1; return }
    lastDepthTime = now; depthInFlight = true
    let started = now
    worker.predict(pixelBuffer, confidence: confidence, iou: iou, maxDetections: maxDetections) { [weak self] outcome in
      guard let self else { return }
      self.queue.async {
        guard self.generationGate.isCurrent(token) else { self.depthInFlight = false; return }
        self.depthInFlight = false
        switch outcome {
        case .success(let result):
          guard let grid = result.depth else {
            self.depthDisabled = true
            DispatchQueue.main.async { if self.generationGate.isCurrent(token) { self.onDepth?(["type": "depth", "error": "inference_failed", "timestamp": timestamp]) } }
            return
          }
          let bytes = grid.values.withUnsafeBufferPointer { FlutterStandardTypedData(float32: Data(buffer: $0)) }
          let payload: [String: Any] = ["type": "depth", "depthGrid": bytes, "width": grid.width, "height": grid.height,
            "minDepth": Double(grid.minDepth), "maxDepth": Double(grid.maxDepth),
            "imageWidth": sourceWidth, "imageHeight": sourceHeight, "coordinateSpace": "upright", "rotationDegrees": 0,
            "timestamp": timestamp, "wallTimestamp": timestamp, "latencyMs": (CACurrentMediaTime() - started) * 1000,
            "accelerator": result.accelerator == "metal" ? "gpu" : "cpu", "backend": result.accelerator,
            "preMs": result.preMs, "inferenceMs": result.inferenceMs, "postMs": result.postMs,
            "droppedTicks": self.depthDroppedTicks]
          DispatchQueue.main.async { if self.generationGate.isCurrent(token) { self.onDepth?(payload) } }
        case .failure:
          self.depthDisabled = true
          DispatchQueue.main.async { if self.generationGate.isCurrent(token) { self.onDepth?(["type": "depth", "error": "inference_failed", "timestamp": timestamp]) } }
        }
      }
    }
  }
}

#endif
