// Ultralytics 🚀 AGPL-3.0 License - https://ultralytics.com/license
// EyeCue iOS baseline: read the existing offline TFLite artifact, without conversion.
import Foundation
import zlib

enum LiteRTMetadataError: Error, LocalizedError {
  case invalid(String)
  var errorDescription: String? {
    if case .invalid(let message) = self { return message }
    return "Invalid TFLite metadata"
  }
}

struct LiteRTModelMetadata {
  let path: String
  let task: String
  let labels: [String]

  static func read(_ source: String) throws -> LiteRTModelMetadata {
    let path = try resolve(source)
    let data = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
    guard data.count >= 22, data.count <= 40 * 1024 * 1024,
      Array(data[4..<8]) == Array("TFL3".utf8)
    else { throw LiteRTMetadataError.invalid("Not a supported TFLite file") }
    func u16(_ p: Int) -> Int {
      guard p >= 0, p + 2 <= data.count else { return -1 }
      return Int(data[p]) | Int(data[p + 1]) << 8
    }
    func u32(_ p: Int) -> Int {
      guard p >= 0, p + 4 <= data.count else { return -1 }
      return Int(data[p]) | Int(data[p + 1]) << 8 | Int(data[p + 2]) << 16 | Int(data[p + 3]) << 24
    }
    guard let end = stride(from: data.count - 22, through: max(8, data.count - 65557), by: -1)
      .first(where: { u32($0) == 0x06054b50 && $0 + 22 + u16($0 + 20) == data.count }),
      u16(end + 4) == 0, u16(end + 6) == 0, u16(end + 8) == u16(end + 10)
    else { throw LiteRTMetadataError.invalid("Missing model label archive") }
    let count = u16(end + 10)
    let size = u32(end + 12)
    let offset = u32(end + 16)
    let base = end - size - offset // Handles ZIPs appended to a FlatBuffer.
    var position = base + offset
    var payloads: [Data] = []
    guard count > 0, count <= 100, size >= 0, base >= 0, position >= 8 else {
      throw LiteRTMetadataError.invalid("Invalid model label archive")
    }
    let centralStart = position
    for _ in 0..<count {
      guard position + 46 <= end, u32(position) == 0x02014b50 else {
        throw LiteRTMetadataError.invalid("Invalid label archive directory")
      }
      let nameLength = u16(position + 28)
      let next = position + 46 + nameLength + u16(position + 30) + u16(position + 32)
      guard next <= end else { throw LiteRTMetadataError.invalid("Truncated label archive") }
      let name = String(data: data[(position + 46)..<(position + 46 + nameLength)], encoding: .utf8)
      if name == "metadata.json" || name == "TFLITE_ULTRALYTICS_METADATA.json" {
        let compressed = u32(position + 20)
        let expanded = u32(position + 24)
        let method = u16(position + 10)
        let local = base + u32(position + 42)
        guard u16(position + 8) & 1 == 0, compressed >= 0, expanded > 0,
          expanded <= 1024 * 1024, compressed <= 1024 * 1024,
          local >= max(8, base), local + 30 <= centralStart, u32(local) == 0x04034b50,
          u16(local + 8) == method, u16(local + 6) & 1 == 0
        else { throw LiteRTMetadataError.invalid("Unsupported label archive entry") }
        let start = local + 30 + u16(local + 26) + u16(local + 28)
        guard start >= local + 30, start + compressed <= centralStart,
          local + 30 + u16(local + 26) <= centralStart,
          String(data: data[(local + 30)..<(local + 30 + u16(local + 26))], encoding: .utf8) == name
        else {
          throw LiteRTMetadataError.invalid("Truncated model labels")
        }
        let encoded = Data(data[start..<(start + compressed)])
        let decoded: Data
        if method == 0 { decoded = encoded }
        else if method == 8 { decoded = try inflateEntry(encoded, size: expanded) }
        else { throw LiteRTMetadataError.invalid("Unsupported label compression") }
        guard decoded.count == expanded else { throw LiteRTMetadataError.invalid("Invalid label size") }
        let checksum = decoded.withUnsafeBytes { bytes in
          crc32(0, bytes.bindMemory(to: Bytef.self).baseAddress, uInt(bytes.count))
        }
        guard Int(checksum) == u32(position + 16) else {
          throw LiteRTMetadataError.invalid("Corrupt model labels")
        }
        payloads.append(decoded)
      }
      position = next
    }
    guard position == end else { throw LiteRTMetadataError.invalid("Invalid label directory size") }
    guard payloads.count == 1,
      let json = try JSONSerialization.jsonObject(with: payloads[0]) as? [String: Any],
      let task = json["task"] as? String, ["detect", "depth"].contains(task)
    else { throw LiteRTMetadataError.invalid("Expected one detector/depth metadata entry") }
    guard json["end2end"] as? Bool != true, json["nms"] as? Bool != true else {
      throw LiteRTMetadataError.invalid("End-to-end/NMS exports are not supported by this baseline")
    }
    let labels: [String]
    if let names = json["names"] as? [String: String] {
      guard names.count <= 1000 else { throw LiteRTMetadataError.invalid("Too many labels") }
      labels = try (0..<names.count).map { index in
        guard let label = names[String(index)], !label.isEmpty, label.count <= 64 else {
          throw LiteRTMetadataError.invalid("Model labels must have consecutive IDs")
        }
        return label
      }
    } else if let names = json["names"] as? [String] { labels = names }
    else { labels = [] }
    guard labels.count <= 1000,
      labels.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.count <= 64 })
    else { throw LiteRTMetadataError.invalid("Invalid model labels") }
    guard task == "depth" || !labels.isEmpty else {
      throw LiteRTMetadataError.invalid("Detector has no embedded labels")
    }
    return LiteRTModelMetadata(path: path, task: task, labels: labels)
  }

  static func resolve(_ source: String) throws -> String {
    let candidates = [source,
      Bundle.main.bundlePath + "/Frameworks/App.framework/flutter_assets/" + source,
      Bundle.main.bundlePath + "/flutter_assets/" + source]
    guard let path = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
      throw LiteRTMetadataError.invalid("Bundled TFLite model is missing")
    }
    return path
  }

  private static func inflateEntry(_ input: Data, size: Int) throws -> Data {
    var output = Data(count: size)
    var stream = z_stream()
    guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
      throw LiteRTMetadataError.invalid("Cannot read compressed model labels")
    }
    defer { inflateEnd(&stream) }
    let result = input.withUnsafeBytes { source in
      output.withUnsafeMutableBytes { destination in
        stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: Bytef.self).baseAddress)
        stream.avail_in = uInt(source.count)
        stream.next_out = destination.bindMemory(to: Bytef.self).baseAddress
        stream.avail_out = uInt(destination.count)
        return inflate(&stream, Z_FINISH)
      }
    }
    guard result == Z_STREAM_END, stream.total_out == size else {
      throw LiteRTMetadataError.invalid("Corrupt compressed model labels")
    }
    return output
  }
}
