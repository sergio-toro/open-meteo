import Foundation
import OmFileFormat

/// Decoded time series of neighbouring grid cells, shared by the locations of one API request.
///
/// Time-series files compress neighbouring cells of a grid row into one chunk. Without sharing, nearby locations decode the same chunk again.
final class DecodedChunks {
    struct Key: Hashable {
        let directory: ObjectIdentifier
        let timeChunk: Int
        let y: UInt64
        let xChunk: UInt64
        let fileTime: Range<UInt64>
    }

    /// Limits memory to 64 MB per request
    private static let maximumValues = (ProcessInfo.processInfo.environment["DECODED_MB"].flatMap(Int.init) ?? 64) * 1024 * 1024 / MemoryLayout<Float>.stride

    private var chunks = [Key: [Float]]()
    private var values = 0

    func get(_ key: Key) -> [Float]? {
        return chunks[key]
    }

    /// Start over if the limit is reached. Requests usually list neighbouring locations together and rarely return to old chunks.
    func insert(_ key: Key, _ data: [Float]) {
        if values + data.count > Self.maximumValues {
            chunks.removeAll(keepingCapacity: true)
            values = 0
        }
        chunks[key] = data
        values += data.count
    }
}

extension OmFileReaderArrayProtocol where OmType == Float {
    /// Read the time series of one grid cell. Decodes all cells of the chunk if it was not decoded before.
    /// `directory` and `timeChunk` identify this file.
    func read3D(into: inout [Float], ny: Int, nx: Int, location: Int, timeOffsets: (file: CountableRange<Int>, array: CountableRange<Int>), decoded: DecodedChunks, directory: OmFileSystemManager.SeriesDirectory, timeChunk: Int) async throws {
        let dimensions: InlineArray<3, UInt64> = getDimensionsInline()
        let chunkDimensions: InlineArray<3, UInt64> = getChunkDimensionsInline()
        guard ny == dimensions[0], nx == dimensions[1] else {
            return
        }
        let x = UInt64(location % nx)
        let y = UInt64(location / nx)
        let fileTime = timeOffsets.file.toUInt64()
        let key = DecodedChunks.Key(directory: ObjectIdentifier(directory), timeChunk: timeChunk, y: y, xChunk: x / chunkDimensions[1], fileTime: fileTime)
        let cells = key.xChunk * chunkDimensions[1] ..< min((key.xChunk + 1) * chunkDimensions[1], dimensions[1])
        let data: [Float]
        if let chunk = decoded.get(key) {
            data = chunk
        } else {
            data = try await read(range: [y ..< y + 1, cells, fileTime])
            decoded.insert(key, data)
        }
        let start = Int(x - cells.lowerBound) * timeOffsets.file.count
        into.replaceSubrange(timeOffsets.array, with: data[start ..< start + timeOffsets.file.count])
    }
}
