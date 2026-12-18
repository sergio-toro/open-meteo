/// Decoded time series of neighbouring grid cells, shared by the locations of one API request.
///
/// Time-series files compress neighbouring cells of a grid row into one chunk. Without sharing, nearby locations decode the same chunk again.
final class DecodedChunks {
    struct Key: Hashable {
        /// Time-series directory of the variable. The request keeps it alive
        let directory: ObjectIdentifier
        let timeChunk: Int
        let y: UInt64
        let xChunk: UInt64
        let fileTime: Range<UInt64>
    }

    /// Limits memory to 16 MB per request. Requests with 100 locations and 88 variables decode chunks again if the limit is 4 MB; 64 MB are not faster.
    private static let maximumValues = 16 * 1024 * 1024 / MemoryLayout<Float>.stride

    private var chunks = [Key: [Float]]()
    private var values = 0

    /// Starts over if the limit is reached. Requests usually list neighbouring locations together and rarely return to old chunks.
    func get(_ key: Key, decode: () async throws -> [Float]) async throws -> [Float] {
        if let data = chunks[key] {
            return data
        }
        let data = try await decode()
        if values + data.count > Self.maximumValues {
            chunks.removeAll(keepingCapacity: true)
            values = 0
        }
        chunks[key] = data
        values += data.count
        return data
    }
}
