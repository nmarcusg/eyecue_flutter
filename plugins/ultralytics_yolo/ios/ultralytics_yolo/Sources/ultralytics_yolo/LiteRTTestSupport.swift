// Ultralytics 🚀 AGPL-3.0 License - https://ultralytics.com/license
#if canImport(TensorFlowLite)
import Foundation

extension YOLOPlugin {
  /// Exercises decoder and depth-grid geometry with tiny deterministic inputs.
  /// This is public only so the host app's XCTest target can verify the exact
  /// production implementation without loading a second copy of the decoder.
  public nonisolated static func validateLiteRTGeometryForTesting() throws -> [String: Any] {
    let labels = ["class-a", "class-b"]
    // Feature-major [1, 6, 2]: two identical normalized boxes with different
    // winning classes. Class agnostic NMS should retain only the stronger one.
    let output: [Float] = [
      0.5, 0.5, // center x
      0.5, 0.5, // center y
      0.2, 0.2, // width
      0.2, 0.2, // height
      0.9, 0.2, // class-a confidence
      0.1, 0.8, // class-b confidence
    ]
    let transform = LiteRTLetterbox.make(
      sourceWidth: 720, sourceHeight: 1280, targetWidth: 640, targetHeight: 640
    )
    let detections = try LiteRTDetectionDecoder.decode(
      output: output,
      shape: [1, 6, 2],
      labels: labels,
      sourceWidth: 720,
      sourceHeight: 1280,
      transform: transform,
      confidence: 0.25,
      iou: 0.45,
      maxDetections: 10
    )

    // At width 96 the compaction keeps one sample per cell. Values exactly at
    // either documented bound are retained; those just outside become NaN.
    let depthValues: [Float] = [0.09, 0.1, 80, 80.01] + Array(repeating: 4, count: 92)
    let depth = try LiteRTDepthGeometry.compact96(
      output: depthValues,
      width: 96,
      height: 1,
      sourceWidth: 96,
      sourceHeight: 1
    )
    let firstDetection = detections.first
    let rect = firstDetection?.normalizedRect ?? .zero

    return [
      "detectionCount": detections.count,
      "classIndex": firstDetection?.classIndex ?? -1,
      "normalizedRect": [
        Double(rect.minX), Double(rect.minY), Double(rect.width), Double(rect.height),
      ],
      "depthWidth": depth.width,
      "depthHeight": depth.height,
      "depthFirstFour": Array(depth.values.prefix(4)),
    ]
  }
}
#endif
