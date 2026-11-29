#if canImport(TensorFlowLite)
// Ultralytics 🚀 AGPL-3.0 License - https://ultralytics.com/license
import CoreVideo
import Foundation

/// Each interpreter/delegate is created, invoked and released on its own serial queue.
final class LiteRTWorker: @unchecked Sendable {
  let queue = DispatchQueue(label: "eyecue.litert.\(UUID().uuidString)", qos: .userInitiated)
  private var engine: LiteRTInferenceEngine?
  private var disposed = false

  func load(path: String, task: String, useGpu: Bool,
            completion: @escaping (Result<Void, Error>) -> Void) {
    let callback = SendableBox(completion)
    queue.async { [self] in
      let outcome: Result<Void, Error>
      do {
        guard !disposed else { throw LiteRTMetadataError.invalid("Model was disposed") }
        let metadata = try LiteRTModelMetadata.read(path)
        guard metadata.task == task else { throw LiteRTMetadataError.invalid("Model task mismatch") }
        engine = try LiteRTInferenceEngine(modelPath: metadata.path, useGpu: useGpu,
                                          labels: metadata.labels, task: task)
        outcome = .success(())
      } catch { outcome = .failure(error) }
      let boxed = SendableBox(outcome)
      DispatchQueue.main.async { callback.value(boxed.value) }
    }
  }

  func predict(_ buffer: CVPixelBuffer, confidence: Double = 0.25, iou: Double = 0.45,
               maxDetections: Int = 30,
               completion: @escaping (Result<LiteRTInferenceResult, Error>) -> Void) {
    let callback = SendableBox(completion)
    let image = SendableBox(buffer) // Retains the immutable camera buffer until inference completes.
    queue.async { [self] in
      let outcome: Result<LiteRTInferenceResult, Error>
      do {
        guard !disposed, let engine else { throw LiteRTMetadataError.invalid("Model is not loaded") }
        outcome = .success(try engine.run(pixelBuffer: image.value, confidence: confidence,
                                          iou: iou, maxDetections: maxDetections))
      } catch { outcome = .failure(error) }
      let boxed = SendableBox(outcome)
      DispatchQueue.main.async { callback.value(boxed.value) }
    }
  }

  func dispose() { queue.async { [self] in disposed = true; engine = nil } }
}

/// App-local instance channels load the depth model; the live view shares that exact worker.
@MainActor
enum LiteRTInstanceRegistry {
  private static var workers: [String: LiteRTWorker] = [:]
  static func get(_ id: String) -> LiteRTWorker? { workers[id] }
  static func load(id: String, path: String, task: String, useGpu: Bool,
                   completion: @escaping (Result<Void, Error>) -> Void) {
    remove(id)
    let worker = LiteRTWorker()
    workers[id] = worker
    worker.load(path: path, task: task, useGpu: useGpu) { outcome in
      guard workers[id] === worker else {
        completion(.failure(LiteRTMetadataError.invalid("Model load was superseded")))
        return
      }
      if case .failure = outcome { remove(id) }
      completion(outcome)
    }
  }
  static func remove(_ id: String) { workers.removeValue(forKey: id)?.dispose() }
}

#endif
