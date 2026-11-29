#if canImport(TensorFlowLite)
import CoreVideo
import CoreGraphics
// Ultralytics 🚀 AGPL-3.0 License - https://ultralytics.com/license
import QuartzCore
import Foundation
import TensorFlowLite
import Metal

struct LiteRTDetection {
  let classIndex: Int
  let label: String
  let confidence: Double
  let normalizedRect: CGRect
}

struct LiteRTDepthGrid {
  let values: [Float]
  let width: Int
  let height: Int
  let minDepth: Float
  let maxDepth: Float
}

struct LiteRTInferenceResult {
  let detections: [LiteRTDetection]
  let depth: LiteRTDepthGrid?
  let imageWidth: Int
  let imageHeight: Int
  let preMs: Double
  let inferenceMs: Double
  let postMs: Double
  let accelerator: String
}

/// A small, thread-confined TFLite inference engine for native camera frames.
/// The owner must serialize calls to `run` and must not use an instance from multiple queues.
final class LiteRTInferenceEngine {

  private enum Task { case detect, depth }
  private var interpreter: Interpreter
  private let inputLayout: LiteRTImageLayout
  private let outputShape: [Int]
  private let task: Task
  private let labels: [String]
  private(set) var accelerator: String
  private var retainedMetalDelegate: MetalDelegate?

  init(modelPath: String, useGpu: Bool, labels: [String], task: String) throws {
    self.labels = labels
    switch task.lowercased() {
    case "depth": self.task = .depth
    case "detect", "detection": self.task = .detect
    default: throw LiteRTError.unsupportedTask(task)
    }

    var options = Interpreter.Options()
    options.threadCount = 4
    // The TFLite 2.17 C API omits the model allocation when building the
    // interpreter, so offset-based weight buffers must be inlined in a
    // separate compatibility copy. The original asset is never modified.
    let compatibleModelPath = try LiteRTInlineWeights.prepare(path: modelPath)

    // The delegate is kept alive with the interpreter. Any delegate setup/allocation/warmup
    // failure retries on CPU; accelerator telemetry only reports Metal after successful invoke.
    if useGpu {
      do {
        let delegate = MetalDelegate()
        let accelerated = try Interpreter(modelPath: compatibleModelPath, options: options, delegates: [delegate])
        try accelerated.allocateTensors()
        try Self.warmup(accelerated)
        self.interpreter = accelerated
        self.accelerator = "metal"
        self.retainedMetalDelegate = delegate
      } catch {
        let cpu = try Interpreter(modelPath: compatibleModelPath, options: options)
        try cpu.allocateTensors()
        try Self.warmup(cpu)
        self.interpreter = cpu
        self.accelerator = "cpu"
        self.retainedMetalDelegate = nil
      }
    } else {
      let cpu = try Interpreter(modelPath: compatibleModelPath, options: options)
      try cpu.allocateTensors()
      try Self.warmup(cpu)
      self.interpreter = cpu
      self.accelerator = "cpu"
      self.retainedMetalDelegate = nil
    }

    let input = try self.interpreter.input(at: 0)
    let dims = input.shape.dimensions
    guard dims.count == 4, dims[0] == 1 else { throw LiteRTError.unsupportedInputShape(dims) }
    let channelsFirst = dims[1] == 3
    let height = channelsFirst ? dims[2] : dims[1]
    let width = channelsFirst ? dims[3] : dims[2]
    guard height > 0, width > 0, (channelsFirst ? dims[1] : dims[3]) == 3 else {
      throw LiteRTError.unsupportedInputShape(dims)
    }
    guard input.dataType == .float32 else { throw LiteRTError.unsupportedInputType(String(describing: input.dataType)) }
    self.inputLayout = LiteRTImageLayout(width: width, height: height, channelsFirst: channelsFirst)

    let outputs = try self.interpreter.output(at: 0)
    guard outputs.dataType == .float32 else { throw LiteRTError.unsupportedOutputType(String(describing: outputs.dataType)) }
    self.outputShape = outputs.shape.dimensions
    if self.task == .detect {
      let featureCount = labels.count + 4
      let hasExpectedFeatures = outputShape.count == 3 && outputShape[0] == 1 &&
        (outputShape[1] == featureCount || outputShape[2] == featureCount)
      guard hasExpectedFeatures else {
        throw LiteRTError.labelShapeMismatch(labels: labels.count, outputShape: outputShape)
      }
    } else {
      guard outputShape.count >= 2 else { throw LiteRTError.unsupportedOutputShape(outputShape) }
    }
  }

  func run(pixelBuffer: CVPixelBuffer, confidence: Double, iou: Double, maxDetections: Int) throws -> LiteRTInferenceResult {
    let started = CACurrentMediaTime()
    let sourceWidth = CVPixelBufferGetWidth(pixelBuffer)
    let sourceHeight = CVPixelBufferGetHeight(pixelBuffer)
    guard sourceWidth > 0, sourceHeight > 0 else { throw LiteRTError.emptyFrame }
    let transform = LiteRTLetterbox.make(sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                                         targetWidth: inputLayout.width, targetHeight: inputLayout.height)
    let inputValues = try LiteRTImagePreprocessor.makeInput(pixelBuffer: pixelBuffer,
                                                             layout: inputLayout,
                                                             transform: transform)
    var inputBytes = Data(count: inputValues.count * MemoryLayout<Float>.size)
    inputBytes.withUnsafeMutableBytes { raw in
      guard let base = raw.baseAddress else { return }
      inputValues.withUnsafeBufferPointer { src in base.copyMemory(from: src.baseAddress!, byteCount: raw.count) }
    }
    try interpreter.copy(inputBytes, toInputAt: 0)
    let preEnd = CACurrentMediaTime()
    try interpreter.invoke()
    let inferEnd = CACurrentMediaTime()
    let outputTensor = try interpreter.output(at: 0)
    let output = outputTensor.data.withUnsafeBytes { raw -> [Float] in
      let count = raw.count / MemoryLayout<Float>.size
      var floats = [Float](repeating: 0, count: count)
      floats.withUnsafeMutableBytes { destination in destination.copyBytes(from: raw) }
      return floats
    }

    var detections: [LiteRTDetection] = []
    var depth: LiteRTDepthGrid? = nil
    switch task {
    case .detect:
      detections = try LiteRTDetectionDecoder.decode(output: output, shape: outputShape,
                                                     labels: labels,
                                                     sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                                                     transform: transform,
                                                     confidence: Float(confidence), iou: Float(iou),
                                                     maxDetections: maxDetections)
    case .depth:
      let dimensions = try LiteRTDepthGeometry.dimensions(outputShape)
      let cropped = try LiteRTDepthGeometry.compact96(output: output, width: dimensions.0,
                                                       height: dimensions.1,
                                                       sourceWidth: sourceWidth, sourceHeight: sourceHeight)
      depth = LiteRTDepthGrid(values: cropped.values, width: cropped.width, height: cropped.height,
                              minDepth: cropped.minDepth, maxDepth: cropped.maxDepth)
    }
    let end = CACurrentMediaTime()
    return LiteRTInferenceResult(detections: detections, depth: depth,
                  imageWidth: sourceWidth, imageHeight: sourceHeight, preMs: (preEnd - started) * 1000,
                  inferenceMs: (inferEnd - preEnd) * 1000, postMs: (end - inferEnd) * 1000,
                  accelerator: accelerator)
  }

  private static func warmup(_ interpreter: Interpreter) throws {
    let input = try interpreter.input(at: 0)
    guard input.dataType == .float32 else { throw LiteRTError.unsupportedInputType(String(describing: input.dataType)) }
    try interpreter.copy(Data(repeating: 0, count: input.data.count), toInputAt: 0)
    try interpreter.invoke()
    let output = try interpreter.output(at: 0)
    guard output.dataType == .float32 else { throw LiteRTError.unsupportedOutputType(String(describing: output.dataType)) }
    let finite = output.data.withUnsafeBytes { raw -> Bool in
      guard raw.count % MemoryLayout<Float>.size == 0 else { return false }
      var values = [Float](repeating: 0, count: raw.count / MemoryLayout<Float>.size)
      values.withUnsafeMutableBytes { destination in destination.copyBytes(from: raw) }
      return !values.isEmpty && values.allSatisfy(\.isFinite)
    }
    guard finite else { throw LiteRTError.invalidOutput }
  }
}

enum LiteRTError: Error, LocalizedError {
  case unsupportedTask(String), unsupportedInputShape([Int]), unsupportedOutputShape([Int])
  case unsupportedInputType(String), unsupportedOutputType(String), labelShapeMismatch(labels: Int, outputShape: [Int])
  case emptyFrame, unsupportedPixelFormat(OSType), invalidOutput
  var errorDescription: String? {
    switch self {
    case .unsupportedTask(let value): return "Unsupported LiteRT task: \(value)"
    case .unsupportedInputShape(let shape): return "Unsupported LiteRT input shape: \(shape)"
    case .unsupportedOutputShape(let shape): return "Unsupported LiteRT output shape: \(shape)"
    case .unsupportedInputType(let type): return "LiteRT input must be float32 (got \(type))"
    case .unsupportedOutputType(let type): return "LiteRT output must be float32 (got \(type))"
    case .labelShapeMismatch(let labels, let shape): return "Label count \(labels) does not match detection output \(shape)"
    case .emptyFrame: return "Empty camera frame"
    case .unsupportedPixelFormat(let format): return "Expected BGRA camera pixels, got \(format)"
    case .invalidOutput: return "Invalid LiteRT output tensor"
    }
  }
}


#endif
