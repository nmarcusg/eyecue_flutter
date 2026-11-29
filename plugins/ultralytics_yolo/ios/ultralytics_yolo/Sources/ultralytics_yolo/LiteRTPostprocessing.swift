#if canImport(TensorFlowLite)
// Ultralytics 🚀 AGPL-3.0 License - https://ultralytics.com/license
import CoreVideo
import Foundation

struct LiteRTLetterbox {
  let scale: Float
  let left: Float
  let top: Float
  let targetWidth: Int
  let targetHeight: Int

  static func make(sourceWidth: Int, sourceHeight: Int, targetWidth: Int, targetHeight: Int) -> Self {
    let scale = min(Float(targetWidth) / Float(sourceWidth), Float(targetHeight) / Float(sourceHeight))
    let resizedWidth = Float(sourceWidth) * scale
    let resizedHeight = Float(sourceHeight) * scale
    return Self(scale: scale, left: (Float(targetWidth) - resizedWidth) / 2,
                top: (Float(targetHeight) - resizedHeight) / 2,
                targetWidth: targetWidth, targetHeight: targetHeight)
  }
}

struct LiteRTImageLayout {
  let width: Int
  let height: Int
  let channelsFirst: Bool
}

enum LiteRTImagePreprocessor {
  /// Bilinear resize into a black letterbox, emitting normalized RGB float32 in tensor order.
  static func makeInput(pixelBuffer: CVPixelBuffer, layout: LiteRTImageLayout,
                       transform: LiteRTLetterbox) throws -> [Float] {
    guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
      throw LiteRTError.unsupportedPixelFormat(CVPixelBufferGetPixelFormatType(pixelBuffer))
    }
    CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt8.self) else {
      throw LiteRTError.emptyFrame
    }
    let sourceWidth = CVPixelBufferGetWidth(pixelBuffer)
    let sourceHeight = CVPixelBufferGetHeight(pixelBuffer)
    let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
    var result = [Float](repeating: 0, count: layout.width * layout.height * 3)
    let resizedWidth = Float(sourceWidth) * transform.scale
    let resizedHeight = Float(sourceHeight) * transform.scale
    for y in 0..<layout.height {
      let fy = (Float(y) + 0.5 - transform.top) / transform.scale - 0.5
      if fy < 0 || fy > Float(sourceHeight - 1) { continue }
      let y0 = Int(floor(fy)).clamped(to: 0...(sourceHeight - 1))
      let y1 = min(y0 + 1, sourceHeight - 1)
      let wy = fy - Float(y0)
      for x in 0..<layout.width {
        let fx = (Float(x) + 0.5 - transform.left) / transform.scale - 0.5
        if fx < 0 || fx > Float(sourceWidth - 1) || Float(x) >= transform.left + resizedWidth || Float(y) >= transform.top + resizedHeight { continue }
        let x0 = Int(floor(fx)).clamped(to: 0...(sourceWidth - 1))
        let x1 = min(x0 + 1, sourceWidth - 1)
        let wx = fx - Float(x0)
        let p00 = base.advanced(by: y0 * rowBytes + x0 * 4)
        let p10 = base.advanced(by: y0 * rowBytes + x1 * 4)
        let p01 = base.advanced(by: y1 * rowBytes + x0 * 4)
        let p11 = base.advanced(by: y1 * rowBytes + x1 * 4)
        for channel in 0..<3 {
          let sourceChannel = 2 - channel // BGRA -> RGB
          let top = Float(p00[sourceChannel]) * (1 - wx) + Float(p10[sourceChannel]) * wx
          let bottom = Float(p01[sourceChannel]) * (1 - wx) + Float(p11[sourceChannel]) * wx
          let value = (top * (1 - wy) + bottom * wy) / 255
          let index = layout.channelsFirst
            ? channel * layout.width * layout.height + y * layout.width + x
            : (y * layout.width + x) * 3 + channel
          result[index] = value
        }
      }
    }
    return result
  }
}

enum LiteRTDetectionDecoder {
  private struct Candidate {
    let classIndex: Int
    let score: Float
    let x1: Float
    let y1: Float
    let x2: Float
    let y2: Float
  }

  static func decode(output: [Float], shape: [Int], labels: [String],
                     sourceWidth: Int, sourceHeight: Int, transform: LiteRTLetterbox,
                     confidence: Float, iou: Float, maxDetections: Int) throws -> [LiteRTDetection] {
    guard shape.count == 3, shape[0] == 1 else { throw LiteRTError.unsupportedOutputShape(shape) }
    let classCount = labels.count
    let featureCount = classCount + 4
    let featureMajor = shape[1] == featureCount
    let anchorMajor = shape[2] == featureCount
    guard featureMajor || anchorMajor else { throw LiteRTError.invalidOutput }
    let anchors = featureMajor ? shape[2] : shape[1]
    guard output.count == featureCount * anchors else { throw LiteRTError.invalidOutput }
    @inline(__always) func value(_ feature: Int, _ anchor: Int) -> Float {
      featureMajor ? output[feature * anchors + anchor] : output[anchor * featureCount + feature]
    }
    var candidates: [Candidate] = []
    candidates.reserveCapacity(min(anchors, 512))
    for anchor in 0..<anchors {
      var bestClass = 0
      var bestScore = -Float.infinity
      for classIndex in 0..<classCount {
        let score = value(4 + classIndex, anchor)
        if score > bestScore { bestScore = score; bestClass = classIndex }
      }
      guard bestScore.isFinite, bestScore > confidence else { continue }
      var cx = value(0, anchor)
      var cy = value(1, anchor)
      var width = value(2, anchor)
      var height = value(3, anchor)
      guard cx.isFinite, cy.isFinite, width.isFinite, height.isFinite, width > 0, height > 0 else { continue }
      let coordinateMagnitude = max(max(abs(cx - width / 2), abs(cy - height / 2)),
                                    max(abs(cx + width / 2), abs(cy + height / 2)))
      if coordinateMagnitude <= 2 {
        cx *= Float(transform.targetWidth)
        width *= Float(transform.targetWidth)
        cy *= Float(transform.targetHeight)
        height *= Float(transform.targetHeight)
      }
      candidates.append(Candidate(classIndex: bestClass, score: bestScore,
                                  x1: cx - width / 2, y1: cy - height / 2,
                                  x2: cx + width / 2, y2: cy + height / 2))
    }
    candidates.sort { $0.score > $1.score }
    var selected: [Candidate] = []
    for candidate in candidates {
      if selected.contains(where: { overlap($0, candidate) > iou }) { continue }
      selected.append(candidate)
      if selected.count >= max(1, maxDetections) { break }
    }
    return selected.compactMap { detection in
      let left = (detection.x1 - transform.left) / transform.scale / Float(sourceWidth)
      let top = (detection.y1 - transform.top) / transform.scale / Float(sourceHeight)
      let right = (detection.x2 - transform.left) / transform.scale / Float(sourceWidth)
      let bottom = (detection.y2 - transform.top) / transform.scale / Float(sourceHeight)
      guard right > left, bottom > top else { return nil }
      return LiteRTDetection(classIndex: detection.classIndex, label: labels[detection.classIndex], confidence: Double(detection.score),
                             normalizedRect: CGRect(x: CGFloat(left), y: CGFloat(top),
                                                    width: CGFloat(right - left), height: CGFloat(bottom - top)))
    }
  }

  private static func overlap(_ a: Candidate, _ b: Candidate) -> Float {
    let width = max(0, min(a.x2, b.x2) - max(a.x1, b.x1))
    let height = max(0, min(a.y2, b.y2) - max(a.y1, b.y1))
    let intersection = width * height
    let union = (a.x2 - a.x1) * (a.y2 - a.y1) + (b.x2 - b.x1) * (b.y2 - b.y1) - intersection
    return union > 0 ? intersection / union : 0
  }
}

enum LiteRTDepthGeometry {
  static func dimensions(_ shape: [Int]) throws -> (Int, Int) {
    guard shape.count >= 2 else { throw LiteRTError.unsupportedOutputShape(shape) }
    var dims = shape
    while dims.count > 2 && dims.first == 1 { dims.removeFirst() }
    if dims.count == 3 && dims[2] == 1 { dims.removeLast() }
    guard dims.count == 2, dims[0] > 0, dims[1] > 0 else { throw LiteRTError.unsupportedOutputShape(shape) }
    return (dims[1], dims[0])
  }

  /// Center crop to the source image aspect ratio, then block-mean into an aspect-preserving grid
  /// with a longest side of 96, following Android DepthEstimator's native stream path.
  static func compact96(output: [Float], width: Int, height: Int,
                        sourceWidth: Int, sourceHeight: Int) throws -> (values: [Float], width: Int, height: Int, minDepth: Float, maxDepth: Float) {
    guard output.count == width * height, sourceWidth > 0, sourceHeight > 0 else { throw LiteRTError.invalidOutput }
    let sourceAspect = Float(sourceWidth) / Float(sourceHeight)
    let outputAspect = Float(width) / Float(height)
    var left = 0
    var top = 0
    var cropWidth = width
    var cropHeight = height
    if outputAspect > sourceAspect {
      cropWidth = max(1, Int((Float(height) * sourceAspect).rounded()))
      left = (width - cropWidth) / 2
    } else if outputAspect < sourceAspect {
      cropHeight = max(1, Int((Float(width) / sourceAspect).rounded()))
      top = (height - cropHeight) / 2
    }
    let scale = 96.0 / Float(max(cropWidth, cropHeight))
    let gridWidth = max(1, min(cropWidth, Int((Float(cropWidth) * scale).rounded())))
    let gridHeight = max(1, min(cropHeight, Int((Float(cropHeight) * scale).rounded())))
    var values = [Float](repeating: .nan, count: gridWidth * gridHeight)
    var minDepth = Float.infinity
    var maxDepth = -Float.infinity
    for gy in 0..<gridHeight {
      let y0 = top + gy * cropHeight / gridHeight
      let y1 = max(y0 + 1, top + (gy + 1) * cropHeight / gridHeight)
      for gx in 0..<gridWidth {
        let x0 = left + gx * cropWidth / gridWidth
        let x1 = max(x0 + 1, left + (gx + 1) * cropWidth / gridWidth)
        var sum: Double = 0
        var count = 0
        for y in y0..<y1 {
          for x in x0..<x1 {
            let value = output[y * width + x]
            if value.isFinite && value > 0 { minDepth = min(minDepth, value); maxDepth = max(maxDepth, value) }
            if value.isFinite && value >= 0.1 && value <= 80 { sum += Double(value); count += 1 }
          }
        }
        if count > 0 { values[gy * gridWidth + gx] = Float(sum / Double(count)) }
      }
    }
    guard minDepth.isFinite, maxDepth.isFinite else { throw LiteRTError.invalidOutput }
    return (values, gridWidth, gridHeight, minDepth, maxDepth)
  }
}

private extension Int {
  func clamped(to range: ClosedRange<Int>) -> Int { Swift.min(Swift.max(self, range.lowerBound), range.upperBound) }
}

private extension Float {
  func clamped(to range: ClosedRange<Float>) -> Float { Swift.min(Swift.max(self, range.lowerBound), range.upperBound) }
}

#endif
