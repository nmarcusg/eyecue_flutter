import Foundation
import XCTest
import ultralytics_yolo

@MainActor
final class RunnerTests: XCTestCase {
  func testBundledCampusDetectorRunsLiteRTCPUPreflight() throws {
    let model = try bundledModel(named: "eyecue_v8_campus_only_w8a32")
    let report = try YOLOPlugin.validateLiteRTModelForTesting(path: model.path, task: "detect")

    XCTAssertEqual(report["task"] as? String, "detect")
    XCTAssertEqual(report["accelerator"] as? String, "cpu")
    XCTAssertEqual(report["classCount"] as? Int, 14)
    XCTAssertEqual((report["labels"] as? [String])?.count, 14)
  }

  func testBundledDepthModelRunsLiteRTCPUPreflight() throws {
    let model = try bundledModel(named: "yolo26n-depth_w8a32")
    let report = try YOLOPlugin.validateLiteRTModelForTesting(path: model.path, task: "depth")

    XCTAssertEqual(report["task"] as? String, "depth")
    XCTAssertEqual(report["accelerator"] as? String, "cpu")
  }

  func testNormalizedDecoderBoxesUseUprightSourceGeometryAndClassAgnosticNMS() throws {
    let report = try YOLOPlugin.validateLiteRTGeometryForTesting()

    XCTAssertEqual(report["detectionCount"] as? Int, 1)
    XCTAssertEqual(report["classIndex"] as? Int, 0)
    let rect = try XCTUnwrap(report["normalizedRect"] as? [Double])
    XCTAssertEqual(rect.count, 4)
    XCTAssertEqual(rect[0], 232.0 / 720.0, accuracy: 0.00001)
    XCTAssertEqual(rect[1], 512.0 / 1280.0, accuracy: 0.00001)
    XCTAssertEqual(rect[2], 256.0 / 720.0, accuracy: 0.00001)
    XCTAssertEqual(rect[3], 256.0 / 1280.0, accuracy: 0.00001)
  }

  func testDepthCompactionKeepsOnlyInclusivePointOneThroughEightyRange() throws {
    let report = try YOLOPlugin.validateLiteRTGeometryForTesting()

    XCTAssertEqual(report["depthWidth"] as? Int, 96)
    XCTAssertEqual(report["depthHeight"] as? Int, 1)
    let samples = try XCTUnwrap(report["depthFirstFour"] as? [Float])
    XCTAssertTrue(samples[0].isNaN)
    XCTAssertEqual(samples[1], 0.1, accuracy: 0.00001)
    XCTAssertEqual(samples[2], 80, accuracy: 0.00001)
    XCTAssertTrue(samples[3].isNaN)
  }

  private func bundledModel(named name: String) throws -> URL {
    // Flutter packages pubspec assets inside App.framework in the host app.
    // RunnerTests.xctest is at Runner.app/PlugIns/RunnerTests.xctest.
    let appBundleURL = Bundle(for: RunnerTests.self).bundleURL
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    let asset = appBundleURL
      .appendingPathComponent("Frameworks/App.framework/flutter_assets/assets", isDirectory: true)
      .appendingPathComponent("\(name).tflite")
    guard FileManager.default.fileExists(atPath: asset.path) else {
      throw NSError(
        domain: "EyeCueRunnerTests",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Bundled model asset missing: \(asset.path)"]
      )
    }
    return asset
  }
}
