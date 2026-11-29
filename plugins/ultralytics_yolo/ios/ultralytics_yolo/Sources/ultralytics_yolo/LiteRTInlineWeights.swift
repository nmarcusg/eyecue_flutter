// Ultralytics 🚀 AGPL-3.0 License - https://ultralytics.com/license
import CryptoKit
import Foundation

#if canImport(TensorFlowLite)

enum LiteRTInlineWeightsError: Error, LocalizedError {
  case invalid(String)
  var errorDescription: String? {
    if case .invalid(let message) = self { return message }
    return "Invalid external TFLite weights"
  }
}

/// TensorFlowLiteSwift 2.17's C API path does not give InterpreterBuilder the model allocation
/// needed to resolve Buffer.offset/size weights. This bounded adapter writes equivalent inline
/// Buffer tables into a cached copy; graph/subgraph/operator/tensor records and every source byte
/// remain intact. It only redirects the model's buffers vector for entries that use external data.
enum LiteRTInlineWeights {
  private static let maxSourceBytes = 40 * 1024 * 1024
  private static let maxExternalBuffers = 4096
  private static let maxInlineBytes = 40 * 1024 * 1024

  static func prepare(path: String) throws -> String {
    let sourceURL = URL(fileURLWithPath: path)
    let source = try Data(contentsOf: sourceURL, options: .mappedIfSafe)
    guard source.count >= 8, source.count <= maxSourceBytes,
          Array(source[4..<8]) == Array("TFL3".utf8) else {
      throw LiteRTInlineWeightsError.invalid("Cannot inline weights from an unsupported TFLite file")
    }
    let modelTable = try u32(source, 0)
    let buffersField = try field(source, table: Int(modelTable), fieldIndex: 4)
    guard let buffersField else { return path }
    let vector = try relativeTarget(source, from: buffersField)
    let count = try u32(source, vector)
    guard Int(count) <= maxExternalBuffers else { throw LiteRTInlineWeightsError.invalid("Too many TFLite buffers") }

    var external: [(element: Int, index: Int, size: Int, bytes: Data)] = []
    var totalInlineBytes = 0
    let zipStart = try appendedArchiveStart(source) ?? source.count
    for index in 0..<Int(count) {
      let element = vector + 4 + index * 4
      let table = try relativeTarget(source, from: element)
      let dataField = try field(source, table: table, fieldIndex: 0)
      let offsetField = try field(source, table: table, fieldIndex: 1)
      let sizeField = try field(source, table: table, fieldIndex: 2)
      let offset = try offsetField.map { try u64(source, $0) } ?? 0
      let size = try sizeField.map { try u64(source, $0) } ?? 0
      guard offset != 0 || size != 0 else { continue }
      guard offset > 0, size > 0, offset % 16 == 0,
            offset <= UInt64(zipStart), size <= UInt64(zipStart) - offset,
            offset <= UInt64(Int.max), size <= UInt64(Int.max) else {
        throw LiteRTInlineWeightsError.invalid("TFLite external weight range is invalid")
      }
      if let dataField {
        let existing = try relativeTarget(source, from: dataField)
        let existingSize = try u32(source, existing)
        guard existingSize == 0 else {
          throw LiteRTInlineWeightsError.invalid("TFLite buffer mixes inline and external weight data")
        }
      }
      let start = Int(offset)
      let end = start + Int(size) // bounds were checked above without overflowing
      guard Int(size) <= maxInlineBytes - totalInlineBytes else {
        throw LiteRTInlineWeightsError.invalid("TFLite external weights exceed the supported size")
      }
      totalInlineBytes += Int(size)
      external.append((element, index, Int(size), Data(source[start..<end])))
    }
    guard !external.isEmpty else { return path }

    let digest = SHA256.hash(data: source).map { String(format: "%02x", $0) }.joined()
    let cacheDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
      .appendingPathComponent("eyecue-litert-inline-v1", isDirectory: true)
    try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    let outputURL = cacheDirectory.appendingPathComponent("\(digest).tflite")
    // Rebuild the derived file from the hash-identified source every load. This avoids trusting a
    // stale or externally modified cache while the atomic replacement prevents partial outputs.
    var output = source
    var appended = Data()
    for item in external {
      // Buffer table: vtable { size=6, object-size=8, data-field-offset=4 }, followed by
      // signed vtable distance and a forward uoffset to a 16-byte-aligned byte vector.
      let tablePadding = (4 - (output.count + appended.count) % 4) % 4
      appendZeros(tablePadding, to: &appended)
      let vtablePosition = output.count + appended.count
      appendU16(6, to: &appended)
      appendU16(8, to: &appended)
      appendU16(4, to: &appended)
      appendZeros(2, to: &appended)
      let tablePosition = output.count + appended.count
      appendI32(Int32(tablePosition - vtablePosition), to: &appended)
      let dataOffsetPosition = output.count + appended.count
      appendU32(0, to: &appended)

      let alignedDataStart = alignUp(output.count + appended.count + 4, to: 16)
      let vectorPosition = alignedDataStart - 4
      appendZeros(vectorPosition - (output.count + appended.count), to: &appended)
      appendU32(UInt32(item.bytes.count), to: &appended)
      appended.append(item.bytes)

      let relativeVector = vectorPosition - dataOffsetPosition
      let relativeTable = tablePosition - item.element
      guard relativeVector > 0, relativeVector <= Int(UInt32.max),
            relativeTable > 0, relativeTable <= Int(UInt32.max),
            item.bytes.count <= Int(UInt32.max) else {
        throw LiteRTInlineWeightsError.invalid("TFLite inline buffer exceeds FlatBuffer limits")
      }
      writeU32(UInt32(relativeVector), into: &appended, at: dataOffsetPosition - output.count)
      writeU32(UInt32(relativeTable), into: &output, at: item.element)
    }
    output.append(appended)
    try output.write(to: outputURL, options: .atomic)
    return outputURL.path
  }

  private static func field(_ data: Data, table: Int, fieldIndex: Int) throws -> Int? {
    guard table >= 0, table + 4 <= data.count else { throw LiteRTInlineWeightsError.invalid("Invalid TFLite table") }
    let distance = Int(Int32(bitPattern: try u32(data, table)))
    let vtable = table - distance
    guard vtable >= 0, vtable + 4 <= data.count else { throw LiteRTInlineWeightsError.invalid("Invalid TFLite vtable") }
    let vtableSize = Int(try u16(data, vtable))
    guard vtableSize >= 4, vtable + vtableSize <= data.count else { throw LiteRTInlineWeightsError.invalid("Invalid TFLite vtable size") }
    let entry = vtable + 4 + fieldIndex * 2
    guard entry + 2 <= vtable + vtableSize else { return nil }
    let fieldOffset = Int(try u16(data, entry))
    guard fieldOffset != 0 else { return nil }
    let result = table + fieldOffset
    guard result < data.count else { throw LiteRTInlineWeightsError.invalid("Invalid TFLite field offset") }
    return result
  }

  private static func relativeTarget(_ data: Data, from location: Int) throws -> Int {
    let relative = Int(try u32(data, location))
    guard relative > 0, location <= data.count - 4, relative <= data.count - location else {
      throw LiteRTInlineWeightsError.invalid("Invalid TFLite relative offset")
    }
    return location + relative
  }

  /// Finds the first local ZIP entry from the EOCD and central-directory records. ZIP metadata
  /// stays byte-for-byte at its original location; new FlatBuffer data is appended after it.
  private static func appendedArchiveStart(_ data: Data) throws -> Int? {
    guard data.count >= 22 else { return nil }
    let earliest = max(0, data.count - 65_557)
    var eocd: Int? = nil
    var cursor = data.count - 22
    while cursor >= earliest {
      if try u32(data, cursor) == 0x06054b50,
         cursor + 22 + Int(try u16(data, cursor + 20)) == data.count {
        eocd = cursor
        break
      }
      if cursor == earliest { break }
      cursor -= 1
    }
    guard let eocd else { return nil }
    let entries = Int(try u16(data, eocd + 10))
    let directorySize = Int(try u32(data, eocd + 12))
    let directoryOffset = Int(try u32(data, eocd + 16))
    guard entries > 0, entries <= 4096, directorySize >= 0, directoryOffset >= 0 else {
      throw LiteRTInlineWeightsError.invalid("Invalid appended model metadata archive")
    }
    let archiveBase = eocd - directorySize - directoryOffset
    let directory = archiveBase + directoryOffset
    guard archiveBase >= 0, directory >= 0, directory + directorySize == eocd else {
      throw LiteRTInlineWeightsError.invalid("Invalid appended model metadata offsets")
    }
    var position = directory
    var firstLocal = Int.max
    for _ in 0..<entries {
      guard position + 46 <= eocd, try u32(data, position) == 0x02014b50 else {
        throw LiteRTInlineWeightsError.invalid("Invalid model metadata directory")
      }
      let nameLength = Int(try u16(data, position + 28))
      let extraLength = Int(try u16(data, position + 30))
      let commentLength = Int(try u16(data, position + 32))
      let localOffset = Int(try u32(data, position + 42))
      let next = position + 46 + nameLength + extraLength + commentLength
      guard next <= eocd else { throw LiteRTInlineWeightsError.invalid("Truncated model metadata directory") }
      firstLocal = min(firstLocal, archiveBase + localOffset)
      position = next
    }
    guard position == eocd, firstLocal >= 0, firstLocal < directory else {
      throw LiteRTInlineWeightsError.invalid("Invalid model metadata local offsets")
    }
    return firstLocal
  }

  private static func u16(_ data: Data, _ offset: Int) throws -> UInt16 {
    guard offset >= 0, offset + 2 <= data.count else { throw LiteRTInlineWeightsError.invalid("Truncated TFLite file") }
    return UInt16(data[offset]) | UInt16(data[offset + 1]) << 8
  }
  private static func u32(_ data: Data, _ offset: Int) throws -> UInt32 {
    guard offset >= 0, offset + 4 <= data.count else { throw LiteRTInlineWeightsError.invalid("Truncated TFLite file") }
    return UInt32(data[offset]) | UInt32(data[offset + 1]) << 8 |
      UInt32(data[offset + 2]) << 16 | UInt32(data[offset + 3]) << 24
  }
  private static func u64(_ data: Data, _ offset: Int) throws -> UInt64 {
    let low = UInt64(try u32(data, offset))
    let high = UInt64(try u32(data, offset + 4))
    return low | high << 32
  }
  private static func appendU16(_ value: UInt16, to data: inout Data) {
    data.append(UInt8(truncatingIfNeeded: value)); data.append(UInt8(truncatingIfNeeded: value >> 8))
  }
  private static func appendU32(_ value: UInt32, to data: inout Data) {
    for shift in stride(from: 0, through: 24, by: 8) { data.append(UInt8(truncatingIfNeeded: value >> shift)) }
  }
  private static func appendI32(_ value: Int32, to data: inout Data) { appendU32(UInt32(bitPattern: value), to: &data) }
  private static func appendZeros(_ count: Int, to data: inout Data) {
    if count > 0 { data.append(contentsOf: repeatElement(0, count: count)) }
  }
  private static func alignUp(_ value: Int, to alignment: Int) -> Int { value + (alignment - value % alignment) % alignment }
  private static func writeU32(_ value: UInt32, into data: inout Data, at offset: Int) {
    for index in 0..<4 { data[offset + index] = UInt8(truncatingIfNeeded: value >> (index * 8)) }
  }
}
#endif
