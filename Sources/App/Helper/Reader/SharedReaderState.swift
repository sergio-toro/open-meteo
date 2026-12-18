/// State shared by the readers of all locations and models of one API request.
///
/// Locations of a request are prepared, prefetched and written one after another by the same task. There is no synchronisation.
final class SharedReaderState {
    private struct MappingKey: Hashable {
        let reader: ObjectIdentifier
        let domain: DomainRegistry
        let correctsElevation: Bool
    }

    private struct SeriesKey: Hashable {
        let domain: DomainRegistry
        let variable: String
        let ensembleMember: Int
        let previousDay: Int
    }

    let decodedChunks = DecodedChunks()

    private var hourlyMappings = [MappingKey: AnyObject]()

    private var seriesDirectories = [SeriesKey: OmFileSystemManager.SeriesDirectory?]()

    /// The mappings depend on the variables of the reader type, the domain and the elevation correction. `options` are the same for the entire request.
    func hourlyMappings<Reader: GenericReaderProtocol>(options: GenericReaderOptions, domainRegistry: DomainRegistry, correctsElevation: Bool) -> VariableHourlyMappings<Reader> {
        let key = MappingKey(reader: ObjectIdentifier(Reader.self), domain: domainRegistry, correctsElevation: correctsElevation)
        if let mappings = hourlyMappings[key] as? VariableHourlyMappings<Reader> {
            return mappings
        }
        let mappings = VariableHourlyMappings<Reader>(options: options, domainRegistry: domainRegistry, correctsElevation: correctsElevation)
        hourlyMappings[key] = mappings
        return mappings
    }

    /// Look up a directory once. All locations read the same files, even if a model update replaces them during the request.
    func seriesDirectory(domain: DomainRegistry, variable: String, time: TimerangeDtAndSettings) async throws -> OmFileSystemManager.SeriesDirectory? {
        let key = SeriesKey(domain: domain, variable: variable, ensembleMember: time.ensembleMember, previousDay: time.previousDay)
        if let directory = seriesDirectories[key] {
            return directory
        }
        let directory = try await OmFileSystemManager.instance.getSeriesDirectory(domain: domain, variable: variable, ensembleMember: time.ensembleMember, previousDay: time.previousDay)
        seriesDirectories[key] = .some(directory)
        return directory
    }
}
