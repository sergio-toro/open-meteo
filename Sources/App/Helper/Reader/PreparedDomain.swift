import OmFileFormat

/// The part of a reader that does not depend on the location: the validated run, the static files and the series
/// directory of each variable. A request with many locations prepares each domain once and binds one
/// `GenericReader` per location to it, so these are resolved once per request instead of once per location and read.
///
/// Lives for one request. Readers of all locations share it, but a request constructs and reads its locations
/// sequentially, so it is used by one task at a time and needs no synchronisation.
/// Series directories are a snapshot for the request, as each read previously took one for its duration.
final class PreparedDomain<Domain: GenericDomain, Variable: GenericVariable> {
    private struct SeriesKey: Hashable {
        let variable: Variable
        let ensembleMember: Int
        let previousDay: Int
    }

    let domain: Domain

    /// Requested run, validated during initialization
    let run: IsoDateTime?

    let omFileSplitter: OmFileSplitter

    let elevationFile: (any OmFileReaderArrayProtocol<Float>)?

    /// Opened on first use. The outer optional is nil until then.
    private var soilTypeFile: (any OmFileReaderArrayProtocol<Float>)??

    /// One lookup per series and request, also when the series is not stored (nil)
    private var seriesDirectories = [SeriesKey: OmFileSystemManager.SeriesDirectory?]()

    /// Throws `modelRunUnavailable` if a requested run does not exist.
    init(domain: Domain, options: GenericReaderOptions) async throws {
        try await options.validateRun(domain: domain)
        self.domain = domain
        self.run = options.run
        self.omFileSplitter = OmFileSplitter(domain)
        self.elevationFile = await domain.getStaticFile(type: .elevation)
    }

    func getStaticFile(type: ReaderStaticVariable) async -> (any OmFileReaderArrayProtocol<Float>)? {
        switch type {
        case .elevation:
            return elevationFile
        case .soilType:
            if let soilTypeFile {
                return soilTypeFile
            }
            let file = await domain.getStaticFile(type: .soilType)
            soilTypeFile = .some(file)
            return file
        }
    }

    private func getSeriesDirectory(variable: Variable, time: TimerangeDtAndSettings) async throws -> OmFileSystemManager.SeriesDirectory? {
        let key = SeriesKey(variable: variable, ensembleMember: time.ensembleMember, previousDay: time.previousDay)
        if let directory = seriesDirectories[key] {
            return directory
        }
        let directory = try await OmFileSystemManager.instance.getSeriesDirectory(domain: omFileSplitter.domain, variable: variable.omFileName.file, ensembleMember: time.ensembleMember, previousDay: time.previousDay)
        seriesDirectories[key] = .some(directory)
        return directory
    }

    func read(variable: Variable, location: Range<Int>, level: Int, time: TimerangeDtAndSettings) async throws -> [Float] {
        if let run {
            return try await omFileSplitter.read(variable: variable, location: location, level: level, time: time, run: run)
        }
        let directory = try await getSeriesDirectory(variable: variable, time: time)
        return try await omFileSplitter.read(directory: directory, location: location, level: level, time: time)
    }

    func willNeed(variable: Variable, location: Range<Int>, level: Int, time: TimerangeDtAndSettings) async throws {
        if let run {
            return try await omFileSplitter.willNeed(variable: variable.omFileName.file, location: location, level: level, time: time, run: run)
        }
        let directory = try await getSeriesDirectory(variable: variable, time: time)
        try await omFileSplitter.willNeed(directory: directory, location: location, level: level, time: time)
    }
}
