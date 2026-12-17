import Foundation
import OmFileFormat

/// A prepared hourly forecast source whose location-independent resources (native grid, run
/// validation, static files, series handles, and compiled `HourlyDeriverPlan`) are resolved once
/// per request and bound cheaply to each coordinate or output grid cell.
protocol PreparedHourlySourceProtocol {
    var hasAvailableRun: Bool { get }
    var unavailableRun: ForecastApiError? { get }

    func bind(
        lat: Float,
        lon: Float,
        elevation: Float,
        mode: GridSelectionMode,
        locationIndex: Int
    ) async throws -> MultiDomains.RawReaderResult?

    func bindOutputGridCell(
        gridpoint: Int,
        outputDomain: DomainRegistry,
        coordinate: (latitude: Float, longitude: Float),
        locationIndex: Int
    ) async throws -> (any GenericReaderOptionalProtocol<ForecastVariable>)?
}

/// Prepared single-domain hourly source (`.domain(Domain, Variable.Type)`).
final class PreparedSingleDomainHourlySource<Domain: GenericDomain, Variable: GenericVariable>: PreparedHourlySourceProtocol {
    typealias CachedReader = BoundCachedDomainReader<Domain, Variable>

    private enum State {
        case ready(
            prepared: PreparedDomain<Domain, Variable>,
            deriverPlan: HourlyDeriverPlan<CachedReader>
        )
        case missingRun(ForecastApiError)
    }

    private let state: State

    var hasAvailableRun: Bool {
        if case .ready = state { return true }
        return false
    }

    var unavailableRun: ForecastApiError? {
        if case .missingRun(let error) = state { return error }
        return nil
    }

    init(
        domain: Domain,
        variableType: Variable.Type = Variable.self,
        options: GenericReaderOptions,
        context: RequestPlanContext
    ) async throws {
        do {
            let prepared = try await PreparedDomain<Domain, Variable>(
                domain: domain,
                options: options,
                context: context
            )
            let deriverPlan = HourlyDeriverPlan<CachedReader>(
                options: options,
                domainRegistry: domain.domainRegistry
            )
            self.state = .ready(prepared: prepared, deriverPlan: deriverPlan)
        } catch let error as ForecastApiError {
            guard case .modelRunUnavailable = error else { throw error }
            self.state = .missingRun(error)
        }
    }

    func bind(
        lat: Float,
        lon: Float,
        elevation: Float,
        mode: GridSelectionMode,
        locationIndex: Int
    ) async throws -> MultiDomains.RawReaderResult? {
        switch state {
        case .missingRun(let error):
            throw error
        case .ready:
            guard let reader = try await bindDerived(
                lat: lat,
                lon: lon,
                elevation: elevation,
                mode: mode,
                locationIndex: locationIndex
            ) else {
                return nil
            }
            return (reader, reader.resolvedTargetElevation)
        }
    }

    func bindDerived(
        lat: Float,
        lon: Float,
        elevation: Float,
        mode: GridSelectionMode,
        locationIndex: Int
    ) async throws -> VariableHourlyDeriver<CachedReader>? {
        switch state {
        case .missingRun(let error):
            throw error
        case .ready(let prepared, let deriverPlan):
            guard let bound = try await prepared.bind(
                lat: lat,
                lon: lon,
                elevation: elevation,
                mode: mode,
                locationIndex: locationIndex
            ) else {
                return nil
            }
            return VariableHourlyDeriver(
                reader: BoundCachedDomainReader(reader: bound),
                plan: deriverPlan
            )
        }
    }

    func bindOutputGridCell(
        gridpoint: Int,
        outputDomain: DomainRegistry,
        coordinate: (latitude: Float, longitude: Float),
        locationIndex: Int
    ) async throws -> (any GenericReaderOptionalProtocol<ForecastVariable>)? {
        switch state {
        case .missingRun(let error):
            throw error
        case .ready(let prepared, let deriverPlan):
            let position = prepared.domain.domainRegistry == outputDomain
                ? gridpoint
                : prepared.domain.grid.findPoint(lat: coordinate.latitude, lon: coordinate.longitude)
            guard let position else { return nil }
            let bound = try await prepared.bind(
                position: position,
                modelCoordinates: coordinate,
                locationIndex: locationIndex
            )
            return VariableHourlyDeriver(
                reader: BoundCachedDomainReader(reader: bound),
                plan: deriverPlan
            )
        }
    }
}

extension GenericDomain {
    func prepareSingleHourlySource<Variable: GenericVariable>(
        variableType: Variable.Type,
        options: GenericReaderOptions,
        context: RequestPlanContext
    ) async throws -> some PreparedHourlySourceProtocol {
        try await PreparedSingleDomainHourlySource<Self, Variable>(
            domain: self,
            variableType: variableType,
            options: options,
            context: context
        )
    }

    fileprivate func prepareRawProbabilityDomain(
        options: GenericReaderOptions,
        context: RequestPlanContext
    ) async throws -> (any PreparedRawProbabilityDomainProtocol)? {
        do {
            return try await PreparedDomain<Self, ProbabilityVariable>(
                domain: self,
                options: options,
                context: context
            )
        } catch ForecastApiError.modelRunUnavailable {
            return nil
        }
    }
}

/// Prepared raw-mixed group sharing one variable schema (`SameVariableReaderGroup`).
final class PreparedSameVariableGroupSource<Domain: GenericDomain, Variable: GenericVariable & Hashable>: PreparedHourlySourceProtocol {
    typealias CachedReader = BoundCachedDomainReader<Domain, Variable>
    typealias Mixer = GenericReaderMixerSameVariableType<CachedReader>

    private let preparedDomains: [PreparedDomain<Domain, Variable>]
    private let derivationDomain: DomainRegistry
    private let options: GenericReaderOptions
    private let deriverPlan: HourlyDeriverPlan<Mixer>
    let hasAvailableRun: Bool
    let unavailableRun: ForecastApiError?

    init(
        domains: [Domain],
        derivationDomain: Domain,
        options: GenericReaderOptions,
        context: RequestPlanContext
    ) async throws {
        var missingError: ForecastApiError?
        var anyAvailable = false
        let initialized: [PreparedDomain<Domain, Variable>] = try await domains.reversed().asyncCompactMap { domain in
            do {
                let prepared = try await PreparedDomain<Domain, Variable>(
                    domain: domain,
                    options: options,
                    context: context
                )
                anyAvailable = true
                return prepared
            } catch let error as ForecastApiError {
                guard case .modelRunUnavailable = error else { throw error }
                missingError = missingError ?? error
                return nil
            }
        }.reversed()

        self.preparedDomains = initialized
        self.derivationDomain = derivationDomain.domainRegistry
        self.options = options
        self.deriverPlan = HourlyDeriverPlan<Mixer>(
            options: options,
            domainRegistry: derivationDomain.domainRegistry
        )
        self.hasAvailableRun = anyAvailable
        self.unavailableRun = anyAvailable ? nil : missingError
    }

    func bind(
        lat: Float,
        lon: Float,
        elevation: Float,
        mode: GridSelectionMode,
        locationIndex: Int
    ) async throws -> MultiDomains.RawReaderResult? {
        if !hasAvailableRun, let unavailableRun {
            throw unavailableRun
        }
        var resolvedElevation = elevation
        var derivationDomainInitialized = false
        let initialized: [CachedReader] = try await preparedDomains.reversed().asyncCompactMap { prepared in
            guard let raw = try await prepared.bind(
                lat: lat,
                lon: lon,
                elevation: resolvedElevation,
                mode: mode,
                locationIndex: locationIndex
            ) else {
                return nil
            }
            let cached = BoundCachedDomainReader(reader: raw)
            if resolvedElevation.isNaN {
                resolvedElevation = cached.resolvedTargetElevation
            }
            if prepared.domain.domainRegistry == derivationDomain {
                derivationDomainInitialized = true
            }
            return cached
        }.reversed()

        guard !initialized.isEmpty else { return nil }
        guard derivationDomainInitialized || options.run != nil else { return nil }
        let mixer = GenericReaderMixerSameVariableType(reader: initialized)
        let reader = VariableHourlyDeriver(reader: mixer, plan: deriverPlan)
        return (reader, resolvedElevation)
    }

    func bindOutputGridCell(
        gridpoint: Int,
        outputDomain: DomainRegistry,
        coordinate: (latitude: Float, longitude: Float),
        locationIndex: Int
    ) async throws -> (any GenericReaderOptionalProtocol<ForecastVariable>)? {
        if !hasAvailableRun, let unavailableRun {
            throw unavailableRun
        }
        var resolvedElevation = Float.nan
        var derivationDomainInitialized = false
        let initialized: [CachedReader] = try await preparedDomains.reversed().asyncCompactMap { prepared in
            guard let pos = prepared.domain.grid.findPoint(lat: coordinate.latitude, lon: coordinate.longitude) else {
                return nil
            }
            let raw = try await prepared.bind(
                position: pos,
                modelCoordinates: coordinate,
                elevation: resolvedElevation,
                locationIndex: locationIndex
            )
            let cached = BoundCachedDomainReader(reader: raw)
            if resolvedElevation.isNaN {
                resolvedElevation = cached.resolvedTargetElevation
            }
            if prepared.domain.domainRegistry == derivationDomain {
                derivationDomainInitialized = true
            }
            return cached
        }.reversed()

        guard !initialized.isEmpty else { return nil }
        guard derivationDomainInitialized || options.run != nil else { return nil }
        let mixer = GenericReaderMixerSameVariableType(reader: initialized)
        return VariableHourlyDeriver(reader: mixer, plan: deriverPlan)
    }
}

/// Prepared two-schema raw-mixed group (`SupplementalReaderGroup`), dispatching by static union case
/// via `SupplementalReaderMixer` instead of per-location string round-trips.
final class PreparedSupplementalGroupSource<
    PrimaryDomain: GenericDomain,
    PrimaryVariable: GenericVariable,
    SupplementalDomain: GenericDomain,
    SupplementalVariable: GenericVariable
>: PreparedHourlySourceProtocol {
    typealias PrimaryCached = BoundCachedDomainReader<PrimaryDomain, PrimaryVariable>
    typealias SupplementalCached = BoundCachedDomainReader<SupplementalDomain, SupplementalVariable>
    typealias Mixer = SupplementalReaderMixer<PrimaryCached, SupplementalCached>

    private enum State {
        case ready(
            primary: PreparedDomain<PrimaryDomain, PrimaryVariable>,
            supplemental: PreparedDomain<SupplementalDomain, SupplementalVariable>?,
            variableMap: SupplementalVariableMap<PrimaryVariable, SupplementalVariable>,
            deriverPlan: HourlyDeriverPlan<Mixer>
        )
        case missingPrimaryRun(ForecastApiError)
    }

    private let state: State

    var hasAvailableRun: Bool {
        if case .ready = state { return true }
        return false
    }

    var unavailableRun: ForecastApiError? {
        if case .missingPrimaryRun(let error) = state { return error }
        return nil
    }

    init(
        primary: (PrimaryDomain, PrimaryVariable.Type),
        supplemental: (SupplementalDomain, SupplementalVariable.Type),
        options: GenericReaderOptions,
        context: RequestPlanContext
    ) async throws {
        let preparedPrimary: PreparedDomain<PrimaryDomain, PrimaryVariable>
        do {
            preparedPrimary = try await PreparedDomain<PrimaryDomain, PrimaryVariable>(
                domain: primary.0,
                options: options,
                context: context
            )
        } catch let error as ForecastApiError {
            guard case .modelRunUnavailable = error else { throw error }
            self.state = .missingPrimaryRun(error)
            return
        }

        let preparedSupplemental: PreparedDomain<SupplementalDomain, SupplementalVariable>?
        do {
            preparedSupplemental = try await PreparedDomain<SupplementalDomain, SupplementalVariable>(
                domain: supplemental.0,
                options: options,
                context: context
            )
        } catch let error as ForecastApiError {
            guard case .modelRunUnavailable = error else { throw error }
            preparedSupplemental = nil
        }

        self.state = .ready(
            primary: preparedPrimary,
            supplemental: preparedSupplemental,
            variableMap: SupplementalVariableMap(),
            deriverPlan: HourlyDeriverPlan<Mixer>(
                options: options,
                domainRegistry: primary.0.domainRegistry
            )
        )
    }

    func bind(
        lat: Float,
        lon: Float,
        elevation: Float,
        mode: GridSelectionMode,
        locationIndex: Int
    ) async throws -> MultiDomains.RawReaderResult? {
        switch state {
        case .missingPrimaryRun(let error):
            throw error
        case .ready(let primary, let supplemental, let variableMap, let deriverPlan):
            guard let primaryRaw = try await primary.bind(
                lat: lat,
                lon: lon,
                elevation: elevation,
                mode: mode,
                locationIndex: locationIndex
            ) else {
                return nil
            }
            let primaryCached = BoundCachedDomainReader(reader: primaryRaw)
            let resolvedElevation = elevation.isFinite ? elevation : primaryCached.resolvedTargetElevation
            let supplementalCached: SupplementalCached?
            if let supplemental,
               let suppRaw = try await supplemental.bind(
                   lat: lat,
                   lon: lon,
                   elevation: resolvedElevation,
                   mode: mode,
                   locationIndex: locationIndex
               ) {
                supplementalCached = BoundCachedDomainReader(reader: suppRaw)
            } else {
                supplementalCached = nil
            }
            let mixer = SupplementalReaderMixer(
                primary: primaryCached,
                supplemental: supplementalCached,
                variableMap: variableMap
            )
            let reader = VariableHourlyDeriver(reader: mixer, plan: deriverPlan)
            return (reader, resolvedElevation)
        }
    }

    func bindOutputGridCell(
        gridpoint: Int,
        outputDomain: DomainRegistry,
        coordinate: (latitude: Float, longitude: Float),
        locationIndex: Int
    ) async throws -> (any GenericReaderOptionalProtocol<ForecastVariable>)? {
        switch state {
        case .missingPrimaryRun(let error):
            throw error
        case .ready(let primary, let supplemental, let variableMap, let deriverPlan):
            guard let primaryPos = primary.domain.grid.findPoint(lat: coordinate.latitude, lon: coordinate.longitude) else {
                return nil
            }
            let primaryRaw = try await primary.bind(
                position: primaryPos,
                modelCoordinates: coordinate,
                elevation: .nan,
                locationIndex: locationIndex
            )
            let primaryCached = BoundCachedDomainReader(reader: primaryRaw)
            let resolvedElevation = primaryCached.resolvedTargetElevation
            let supplementalCached: SupplementalCached?
            if let supplemental,
               let suppPos = supplemental.domain.grid.findPoint(lat: coordinate.latitude, lon: coordinate.longitude) {
                let suppRaw = try await supplemental.bind(
                    position: suppPos,
                    modelCoordinates: coordinate,
                    elevation: resolvedElevation,
                    locationIndex: locationIndex
                )
                supplementalCached = BoundCachedDomainReader(reader: suppRaw)
            } else {
                supplementalCached = nil
            }
            let mixer = SupplementalReaderMixer(
                primary: primaryCached,
                supplemental: supplementalCached,
                variableMap: variableMap
            )
            return VariableHourlyDeriver(reader: mixer, plan: deriverPlan)
        }
    }
}

/// Prepared priority stack of primary and optional secondary sources (`DomainReaderMapping`).
final class PreparedSourceStack {
    let primary: [any PreparedHourlySourceProtocol]
    private let unvalidatedSecondary: [MultiDomains.DomainReaderMapping.Source]
    private var preparedSecondary: [any PreparedHourlySourceProtocol]?
    private let options: GenericReaderOptions
    private let context: RequestPlanContext
    let gridForBoundingBoxRequests: (any GenericDomain)?
    let prefetchAllReaders: Bool
    let smoothTransitions: Bool
    let requirePrimaryCoverage: Bool
    /// First primary source without the requested run. Bounding-box cells that no other primary source
    /// covers report it, as the per-cell path did.
    private let missingPrimaryRun: ForecastApiError?

    init(
        mapping: MultiDomains.DomainReaderMapping,
        options: GenericReaderOptions,
        context: RequestPlanContext
    ) async throws {
        var missingPrimaryRun: ForecastApiError?
        /// Bounding-box cells checked the primary sources in forward order: keep the first one missing in that order.
        var firstMissingPrimaryRun: ForecastApiError?
        var anyPrimaryRunAvailable = false
        let preparedPrimary: [any PreparedHourlySourceProtocol] = try await mapping.primary.reversed().asyncCompactMap { source in
            let prepared = try await source.prepareHourlySource(options: options, context: context)
            if prepared.hasAvailableRun {
                anyPrimaryRunAvailable = true
                return prepared
            }
            missingPrimaryRun = missingPrimaryRun ?? prepared.unavailableRun
            firstMissingPrimaryRun = prepared.unavailableRun ?? firstMissingPrimaryRun
            return nil
        }.reversed()

        if !anyPrimaryRunAvailable, let missingPrimaryRun {
            throw missingPrimaryRun
        }

        self.primary = preparedPrimary
        self.missingPrimaryRun = firstMissingPrimaryRun
        self.unvalidatedSecondary = mapping.secondary
        self.options = options
        self.context = context
        self.gridForBoundingBoxRequests = mapping.gridForBoundingBoxRequests
        self.prefetchAllReaders = mapping.prefetchAllReaders
        self.smoothTransitions = mapping.smoothTransitions
        self.requirePrimaryCoverage = mapping.requirePrimaryCoverage

        if !mapping.requirePrimaryCoverage {
            self.preparedSecondary = try await Self.prepareSecondarySources(
                mapping.secondary,
                options: options,
                context: context
            )
        }
    }

    private static func prepareSecondarySources(
        _ sources: [MultiDomains.DomainReaderMapping.Source],
        options: GenericReaderOptions,
        context: RequestPlanContext
    ) async throws -> [any PreparedHourlySourceProtocol] {
        try await sources.reversed().asyncCompactMap { source in
            let prepared = try await source.prepareHourlySource(options: options, context: context)
            return prepared.hasAvailableRun ? prepared : nil
        }.reversed()
    }

    private func resolveSecondary() async throws -> [any PreparedHourlySourceProtocol] {
        if let preparedSecondary {
            return preparedSecondary
        }
        let resolved = try await Self.prepareSecondarySources(
            unvalidatedSecondary,
            options: options,
            context: context
        )
        preparedSecondary = resolved
        return resolved
    }

    static func bindSources(
        _ sources: [any PreparedHourlySourceProtocol],
        lat: Float,
        lon: Float,
        elevation: Float,
        mode: GridSelectionMode,
        locationIndex: Int
    ) async throws -> (readers: [any GenericReaderOptionalProtocol<ForecastVariable>], elevation: Float) {
        var elevation = elevation
        let readers: [any GenericReaderOptionalProtocol<ForecastVariable>] = try await sources.reversed().asyncCompactMap { source in
            guard let result = try await source.bind(
                lat: lat,
                lon: lon,
                elevation: elevation,
                mode: mode,
                locationIndex: locationIndex
            ) else {
                return nil
            }
            if elevation.isNaN {
                elevation = result.elevation
            }
            return result.reader
        }.reversed()
        return (readers, elevation)
    }

    func bind(
        lat: Float,
        lon: Float,
        elevation: Float,
        mode: GridSelectionMode,
        locationIndex: Int
    ) async throws -> MultiDomains.ForecastReaderResult? {
        let forecast = try await Self.bindSources(
            primary,
            lat: lat,
            lon: lon,
            elevation: elevation,
            mode: mode,
            locationIndex: locationIndex
        )
        if requirePrimaryCoverage && forecast.readers.isEmpty {
            return nil
        }
        let secondarySources = try await resolveSecondary()
        let supplemental = try await Self.bindSources(
            secondarySources,
            lat: lat,
            lon: lon,
            elevation: forecast.elevation,
            mode: mode,
            locationIndex: locationIndex
        )
        return MultiDomains.hourlyToMultiSameType(
            supplemental.readers + forecast.readers,
            prefetchAllReaders: prefetchAllReaders,
            smoothTransitions: smoothTransitions
        )
    }

    func bindGridpoint(_ gridpoint: Int, locationIndex: Int) async throws -> MultiDomains.ForecastReaderResult {
        guard let gridDomain = gridForBoundingBoxRequests else {
            return (nil, nil, nil, nil)
        }
        let coordinate = gridDomain.grid.getCoordinates(gridpoint: gridpoint)
        let readers: [any GenericReaderOptionalProtocol<ForecastVariable>] = try await primary.asyncCompactMap { source in
            try await source.bindOutputGridCell(
                gridpoint: gridpoint,
                outputDomain: gridDomain.domainRegistry,
                coordinate: coordinate,
                locationIndex: locationIndex
            )
        }
        if readers.isEmpty, let missingPrimaryRun {
            throw missingPrimaryRun
        }
        let hourly = GenericReaderMultiSameType<ForecastVariable>(
            reader: readers,
            prefetchAllReaders: prefetchAllReaders,
            smoothTransitions: smoothTransitions
        )
        return (hourly, hourly.makeDailyAggregator(), nil, nil)
    }
}

// MARK: - Prepared Probability & Best-Match Plans

private protocol PreparedRawProbabilityDomainProtocol {
    func bindRaw(
        lat: Float,
        lon: Float,
        elevation: Float,
        mode: GridSelectionMode,
        locationIndex: Int
    ) async throws -> (any GenericReaderProtocol)?
}

extension PreparedDomain: PreparedRawProbabilityDomainProtocol where Variable == ProbabilityVariable {
    func bindRaw(
        lat: Float,
        lon: Float,
        elevation: Float,
        mode: GridSelectionMode,
        locationIndex: Int
    ) async throws -> (any GenericReaderProtocol)? {
        try await bind(
            lat: lat,
            lon: lon,
            elevation: elevation,
            mode: mode,
            locationIndex: locationIndex
        )
    }
}

/// Prepared legacy + native ICON storage pair used by `best_match` (`makeBestMatchIconReader`).
/// Preserves `best_match`'s exact priority ordering (`forecast.readers + supplemental.readers`)
/// and missing-run propagation semantics.
final class PreparedBestMatchIconPair {
    private let primary: [any PreparedHourlySourceProtocol]
    private let primaryUnavailableRun: ForecastApiError?
    private let modelLevelDefinition: IconNativeDomains?
    private var preparedSecondary: [any PreparedHourlySourceProtocol]?
    private let options: GenericReaderOptions
    private let context: RequestPlanContext

    init(
        domain: IconDomains,
        native: IconNativeDomains,
        options: GenericReaderOptions,
        context: RequestPlanContext
    ) async throws {
        var sources: [MultiDomains.DomainReaderMapping.Source] = [.domain(domain, IconVariable.self)]
        if let nativeGrid = try? await context.loadNativeDomain(native) {
            sources.append(.domain(nativeGrid, IconVariable.self))
        }
        var unavailableRun: ForecastApiError?
        let preparedPrimary: [any PreparedHourlySourceProtocol] = try await sources.reversed().asyncCompactMap { source in
            let prepared = try await source.prepareHourlySource(options: options, context: context)
            if prepared.hasAvailableRun {
                return prepared
            }
            unavailableRun = unavailableRun ?? prepared.unavailableRun
            return nil
        }.reversed()

        self.primary = preparedPrimary
        self.primaryUnavailableRun = unavailableRun
        self.modelLevelDefinition = native.modelLevelDomain
        self.options = options
        self.context = context
    }

    private func resolveSecondary() async throws -> [any PreparedHourlySourceProtocol] {
        if let preparedSecondary {
            return preparedSecondary
        }
        var secondarySources: [MultiDomains.DomainReaderMapping.Source] = []
        if let modelLevel = modelLevelDefinition,
           let modelLevelGrid = try? await context.loadNativeDomain(modelLevel) {
            secondarySources.append(.domain(modelLevelGrid, IconModelLevelVariable.self))
        }
        let resolved: [any PreparedHourlySourceProtocol] = try await secondarySources.reversed().asyncCompactMap { source in
            let prepared = try await source.prepareHourlySource(options: options, context: context)
            return prepared.hasAvailableRun ? prepared : nil
        }.reversed()
        preparedSecondary = resolved
        return resolved
    }

    func bind(
        lat: Float,
        lon: Float,
        elevation: Float,
        mode: GridSelectionMode,
        locationIndex: Int
    ) async throws -> (any GenericReaderOptionalProtocol<ForecastVariable>)? {
        let forecast = try await PreparedSourceStack.bindSources(
            primary,
            lat: lat,
            lon: lon,
            elevation: elevation,
            mode: mode,
            locationIndex: locationIndex
        )
        guard !forecast.readers.isEmpty else {
            if let primaryUnavailableRun { throw primaryUnavailableRun }
            return nil
        }
        let secondarySources = try await resolveSecondary()
        let supplemental = try await PreparedSourceStack.bindSources(
            secondarySources,
            lat: lat,
            lon: lon,
            elevation: forecast.elevation,
            mode: mode,
            locationIndex: locationIndex
        )
        return GenericReaderMultiSameType<ForecastVariable>(
            reader: forecast.readers + supplemental.readers,
            prefetchAllReaders: true,
            smoothTransitions: false
        )
    }
}

/// Request-scoped query plan for `MultiDomains.best_match`.
///
/// Prepares the global baseline pool once at plan creation and initializes each regional specialist
/// (Benelux KNMI, Scandinavia MetNo, UKMO UKV, Central Europe ICON-D2/RUC, Western Europe AROME,
/// Northern Europe DMI, North America HRRR/NBM, Japan JMA MSM, Eastern Europe ICON-EU) lazily at
/// most once when a coordinate enters its geographic bounds. All coordinates across all regions
/// share the same prepared global and overlapping regional sources.
final class PreparedBestMatchPlan {
    private let options: GenericReaderOptions
    private let include15Min: Bool
    private let context: RequestPlanContext

    // Global core prepared upfront
    private let gfsProbDomains: [PreparedDomain<GfsDomain, ProbabilityVariable>]
    private let iconProbDomains: [any PreparedRawProbabilityDomainProtocol]
    private let ifsProbDomain: PreparedDomain<EcmwfDomain, ProbabilityVariable>?
    private let gfsForecast: PreparedSourceStack
    private let iconGlobal: PreparedBestMatchIconPair
    private let gfsUvIndex: PreparedSingleDomainHourlySource<GfsDomain, GfsUvIndexVariable>
    private let ifs025: PreparedSingleDomainHourlySource<EcmwfDomain, EcmwfIfsVariable>
    private let ifsHres: PreparedSingleDomainHourlySource<EcmwfEcpdsDomain, EcmwfEcdpsIfsVariable>

    // Shared lazy regional specialists (initialized at most once per request)
    private var iconEu: PreparedBestMatchIconPair?
    private var iconD2: PreparedBestMatchIconPair?
    private var iconD2_15min: PreparedBestMatchIconPair?
    private var iconD2RucLoaded = false
    private var iconD2Ruc: PreparedSourceStack?

    private var knmiNetherlands: PreparedSingleDomainHourlySource<KnmiDomain, KnmiVariable>?

    private var metnoNordicCheck: PreparedDomain<MetNoDomain, MetNoVariable>?
    private var metnoSeamless: PreparedSourceStack?

    private var ukmoSeamless: PreparedSourceStack?

    private var aromeFranceHd15Min: PreparedSingleDomainHourlySource<MeteoFranceDomain, MeteoFranceVariable>?
    private var aromeFrance15Min: PreparedSingleDomainHourlySource<MeteoFranceDomain, MeteoFranceVariable>?
    private var aromeFranceHd: PreparedSingleDomainHourlySource<MeteoFranceDomain, MeteoFranceVariable>?
    private var aromeFrance: PreparedSingleDomainHourlySource<MeteoFranceDomain, MeteoFranceVariable>?
    private var arpegeEurope: PreparedSingleDomainHourlySource<MeteoFranceDomain, MeteoFranceVariable>?

    private var dmiEurope: PreparedSingleDomainHourlySource<DmiDomain, DmiVariable>?

    private var hrrrPlan: PreparedSourceStack?
    private var nbmProbLoaded = false
    private var nbmProbDomain: PreparedDomain<NbmDomain, ProbabilityVariable>?

    private var jmaMsm: PreparedSingleDomainHourlySource<JmaDomain, JmaSurfaceVariable>?
    private var jmaMsmUpper: PreparedSingleDomainHourlySource<JmaDomain, JmaPressureVariable>?

    init(
        options: GenericReaderOptions,
        include15Min: Bool,
        context: RequestPlanContext
    ) async throws {
        self.options = options
        self.include15Min = include15Min
        self.context = context

        self.gfsProbDomains = try await [GfsDomain.gfs05_ens, .gfs025_ens].asyncCompactMap { domain in
            do {
                return try await PreparedDomain(domain: domain, options: options, context: context)
            } catch ForecastApiError.modelRunUnavailable {
                return nil
            }
        }

        let iconEpsCandidates: [any GenericDomain] = try await [
            (IconDomains.iconEps, IconNativeDomains.iconEpsNative),
            (IconDomains.iconEuEps, IconNativeDomains.iconEuEpsNative)
        ].asyncFlatMap { legacy, native -> [any GenericDomain] in
            do {
                return [legacy, try await context.loadNativeDomain(native)]
            } catch IconNativeDomainError.missingGridArtifact {
                return [legacy]
            }
        }
        self.iconProbDomains = try await iconEpsCandidates.asyncCompactMap { domain in
            try await domain.prepareRawProbabilityDomain(options: options, context: context)
        }

        do {
            self.ifsProbDomain = try await PreparedDomain<EcmwfDomain, ProbabilityVariable>(
                domain: .ifs025_ensemble,
                options: options,
                context: context
            )
        } catch ForecastApiError.modelRunUnavailable {
            self.ifsProbDomain = nil
        }

        self.gfsForecast = try await MultiDomains.DomainReaderMapping(
            primary: [
                .mixedBeforeDerivation(MultiDomains.SupplementalReaderGroup(
                    primary: (GfsDomain.gfs013, Gfs013Variable.self),
                    supplemental: (GfsDomain.gfs025, Gfs025Variable.self)
                ))
            ],
            prefetchAllReaders: true,
            requirePrimaryCoverage: true
        ).prepare(options: options, context: context)

        self.iconGlobal = try await PreparedBestMatchIconPair(
            domain: .icon,
            native: .iconNative,
            options: options,
            context: context
        )

        self.gfsUvIndex = try await PreparedSingleDomainHourlySource(
            domain: GfsDomain.gfs013,
            variableType: GfsUvIndexVariable.self,
            options: options,
            context: context
        )
        self.ifs025 = try await PreparedSingleDomainHourlySource(
            domain: EcmwfDomain.ifs025,
            variableType: EcmwfIfsVariable.self,
            options: options,
            context: context
        )
        self.ifsHres = try await PreparedSingleDomainHourlySource(
            domain: EcmwfEcpdsDomain.ifs,
            variableType: EcmwfEcdpsIfsVariable.self,
            options: options,
            context: context
        )
    }

    private func getIconEu() async throws -> PreparedBestMatchIconPair {
        if let iconEu { return iconEu }
        let plan = try await PreparedBestMatchIconPair(domain: .iconEu, native: .iconEuNative, options: options, context: context)
        iconEu = plan
        return plan
    }

    private func getIconD2() async throws -> PreparedBestMatchIconPair {
        if let iconD2 { return iconD2 }
        let plan = try await PreparedBestMatchIconPair(domain: .iconD2, native: .iconD2Native, options: options, context: context)
        iconD2 = plan
        return plan
    }

    private func getIconD2_15min() async throws -> PreparedBestMatchIconPair {
        if let iconD2_15min { return iconD2_15min }
        let plan = try await PreparedBestMatchIconPair(domain: .iconD2_15min, native: .iconD2Native15min, options: options, context: context)
        iconD2_15min = plan
        return plan
    }

    private func getIconD2Ruc() async throws -> PreparedSourceStack? {
        if iconD2RucLoaded { return iconD2Ruc }
        iconD2RucLoaded = true
        do {
            let rucDomain = try await context.loadNativeDomain(.iconD2RucNative)
            let rucModelLevel = try await context.loadNativeDomain(.iconD2RucNativeModelLevel)
            let ruc15Min = try await context.loadNativeDomain(.iconD2RucNative15min)
            let mapping = MultiDomains.DomainReaderMapping(
                primary: [.mixedBeforeDerivation(MultiDomains.SameVariableReaderGroup(
                    domains: [rucDomain, rucModelLevel, ruc15Min],
                    variableType: IconVariable.self,
                    derivationDomain: rucDomain
                ))],
                gridForBoundingBoxRequests: rucDomain
            )
            let stack = try await mapping.prepare(options: options, context: context)
            iconD2Ruc = stack
            return stack
        } catch IconNativeDomainError.missingGridArtifact, ForecastApiError.modelRunUnavailable {
            iconD2Ruc = nil
            return nil
        }
    }

    func bind(
        lat: Float,
        lon: Float,
        elevation: Float,
        mode: GridSelectionMode,
        locationIndex: Int
    ) async throws -> MultiDomains.ForecastReaderResult? {
        let gfsProbReaders = try await gfsProbDomains.asyncCompactMap {
            try await $0.bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)
        }
        let gfsProbabilities = gfsProbReaders.isEmpty ? nil : GenericReaderMixerSameVariableType(reader: gfsProbReaders)

        let iconProbReaders = try await iconProbDomains.asyncCompactMap {
            try await $0.bindRaw(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)
        }
        let iconProbabilities = GenericReaderMixerByVariableName<ProbabilityVariable>(reader: iconProbReaders)

        let ifsProbabilities = try await ifsProbDomain?.bind(
            lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex
        )

        let gfsForecastBound = try await gfsForecast.bind(
            lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex
        )
        let icon = try await iconGlobal.bind(
            lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex
        )

        guard
            let gfs = gfsForecastBound?.hourly,
            let gfsUv = try await gfsUvIndex.bindDerived(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex),
            let ifs025Bound = try await ifs025.bindDerived(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex),
            let ifsHresBound = try await ifsHres.bindDerived(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)
        else {
            throw ModelError.domainInitFailed(domain: IconDomains.icon.rawValue)
        }

        // 1. Netherlands & Belgium: KNMI Harmonie + IFS + ICON
        if (49.35..<53.79).contains(lat), (2.19..<7.66).contains(lon) {
            let knmiPlan: PreparedSingleDomainHourlySource<KnmiDomain, KnmiVariable>
            if let existing = knmiNetherlands {
                knmiPlan = existing
            } else {
                knmiPlan = try await PreparedSingleDomainHourlySource(
                    domain: KnmiDomain.harmonie_arome_netherlands,
                    variableType: KnmiVariable.self,
                    options: options,
                    context: context
                )
                knmiNetherlands = knmiPlan
            }
            if let knmiBound = try await knmiPlan.bindDerived(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex) {
                let iconEuBound = try await getIconEu().bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)
                let iconD2Bound = try await getIconD2().bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)
                let rucBound = try await getIconD2Ruc()?.bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)
                return MultiDomains.hourlyToMultiSameType([
                    iconProbabilities.asOptionalReader,
                    ifsProbabilities?.asOptionalReader,
                    gfsUv,
                    icon,
                    iconEuBound,
                    iconD2Bound,
                    rucBound?.hourly,
                    ifs025Bound,
                    ifsHresBound,
                    knmiBound
                ])
            }
        }

        // 2. Scandinavia: MetNo Nordic + IFS HRES
        if lat >= 54.9 {
            let nordicCheck: PreparedDomain<MetNoDomain, MetNoVariable>
            if let existing = metnoNordicCheck {
                nordicCheck = existing
            } else {
                nordicCheck = try await PreparedDomain(domain: MetNoDomain.nordic_pp, options: options, context: context)
                metnoNordicCheck = nordicCheck
            }
            if try await nordicCheck.bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex) != nil {
                let seamlessPlan: PreparedSourceStack
                if let existing = metnoSeamless {
                    seamlessPlan = existing
                } else {
                    guard let mapping = try await MultiDomains.metno_seamless.getDomainAndVariable() else {
                        throw ModelError.domainInitFailed(domain: MultiDomains.metno_seamless.rawValue)
                    }
                    seamlessPlan = try await mapping.prepare(options: options, context: context)
                    metnoSeamless = seamlessPlan
                }
                return try await seamlessPlan.bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)
            }
        }

        // 3. UK (excluding English Channel triangle): MetOffice UKV + Global 10km + IFS
        if RegionGeometry.isInUKVArea(lat: lat, lon: lon) {
            let ukmoPlan: PreparedSourceStack
            if let existing = ukmoSeamless {
                ukmoPlan = existing
            } else {
                let mapping = MultiDomains.DomainReaderMapping.multipleWithPrecipitationProbability([
                    .domain(GfsDomain.gfs013, GfsUvIndexVariable.self),
                    .domain(EcmwfDomain.ifs025, EcmwfIfsVariable.self),
                    .domain(EcmwfEcpdsDomain.ifs, EcmwfEcdpsIfsVariable.self),
                    .domain(UkmoDomain.global_deterministic_10km, SurfaceAndPressureVariable<UkmoGlobalDeterministicSurfaceVariable, UkmoPressureVariable>.self),
                    .domain(UkmoDomain.uk_deterministic_2km, UkmoVariable.self)
                ], precipitationProb: EcmwfDomain.ifs025_ensemble)
                ukmoPlan = try await mapping.prepare(options: options, context: context)
                ukmoSeamless = ukmoPlan
            }
            return try await ukmoPlan.bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)
        }

        // 4. Central Europe: ICON-D2 + ICON-EU + ICON + IFS + GFS
        if let iconD2Bound = try await getIconD2().bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex),
           let iconD2_15minBound = try await getIconD2_15min().bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex) {
            let iconEuBound = try await getIconEu().bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)
            let rucBound = try await getIconD2Ruc()?.bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)
            return MultiDomains.hourlyToMultiSameType([
                ifsProbabilities?.asOptionalReader,
                iconProbabilities.asOptionalReader,
                gfs,
                ifsHresBound,
                icon,
                iconEuBound,
                iconD2Bound,
                include15Min ? iconD2_15minBound : nil,
                rucBound?.hourly
            ])
        }

        // 5. Western Europe: MeteoFrance AROME HD + AROME + ARPEGE + IFS + ICON + GFS
        if (42.10..<51.32).contains(lat), (-6.18..<8.35).contains(lon) {
            if aromeFranceHd15Min == nil {
                aromeFranceHd15Min = try await PreparedSingleDomainHourlySource(domain: MeteoFranceDomain.arome_france_hd_15min, variableType: MeteoFranceVariable.self, options: options, context: context)
                aromeFrance15Min = try await PreparedSingleDomainHourlySource(domain: MeteoFranceDomain.arome_france_15min, variableType: MeteoFranceVariable.self, options: options, context: context)
                aromeFranceHd = try await PreparedSingleDomainHourlySource(domain: MeteoFranceDomain.arome_france_hd, variableType: MeteoFranceVariable.self, options: options, context: context)
                aromeFrance = try await PreparedSingleDomainHourlySource(domain: MeteoFranceDomain.arome_france, variableType: MeteoFranceVariable.self, options: options, context: context)
                arpegeEurope = try await PreparedSingleDomainHourlySource(domain: MeteoFranceDomain.arpege_europe, variableType: MeteoFranceVariable.self, options: options, context: context)
            }
            var meteofranceElevation = elevation
            let hd15 = try await aromeFranceHd15Min!.bindDerived(lat: lat, lon: lon, elevation: meteofranceElevation, mode: mode, locationIndex: locationIndex)
            if meteofranceElevation.isNaN, let hd15 {
                meteofranceElevation = hd15.resolvedTargetElevation
            }
            let fr15 = try await aromeFrance15Min!.bindDerived(lat: lat, lon: lon, elevation: meteofranceElevation, mode: mode, locationIndex: locationIndex)
            if meteofranceElevation.isNaN, let fr15 {
                meteofranceElevation = fr15.resolvedTargetElevation
            }
            if let hd = try await aromeFranceHd!.bindDerived(lat: lat, lon: lon, elevation: meteofranceElevation, mode: mode, locationIndex: locationIndex) {
                if meteofranceElevation.isNaN {
                    meteofranceElevation = hd.resolvedTargetElevation
                }
                let fr = try await aromeFrance!.bindDerived(lat: lat, lon: lon, elevation: meteofranceElevation, mode: mode, locationIndex: locationIndex)
                let arpege = try await arpegeEurope!.bindDerived(lat: lat, lon: lon, elevation: meteofranceElevation, mode: mode, locationIndex: locationIndex)
                return MultiDomains.hourlyToMultiSameType([
                    gfsProbabilities?.asOptionalReader,
                    iconProbabilities.asOptionalReader,
                    gfs,
                    icon,
                    ifsHresBound,
                    arpege,
                    fr,
                    hd,
                    fr15,
                    hd15
                ])
            }
        }

        // 6. Northern Europe & Iceland: DMI Harmonie
        if (44..<66).contains(lat) {
            let dmiPlan: PreparedSingleDomainHourlySource<DmiDomain, DmiVariable>
            if let existing = dmiEurope {
                dmiPlan = existing
            } else {
                dmiPlan = try await PreparedSingleDomainHourlySource(domain: DmiDomain.harmonie_arome_europe, variableType: DmiVariable.self, options: options, context: context)
                dmiEurope = dmiPlan
            }
            if let dmiBound = try await dmiPlan.bindDerived(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex) {
                let iconEuBound = try await getIconEu().bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)
                return MultiDomains.hourlyToMultiSameType([
                    iconProbabilities.asOptionalReader,
                    gfsProbabilities?.asOptionalReader,
                    ifsProbabilities?.asOptionalReader,
                    gfs,
                    icon,
                    iconEuBound,
                    ifs025Bound,
                    ifsHresBound,
                    dmiBound
                ])
            }
        }

        // 7. North America: HRRR + NBM + GFS + ICON
        let resolvedHrrrPlan: PreparedSourceStack
        if let existing = hrrrPlan {
            resolvedHrrrPlan = existing
        } else {
            let hrrrDomains: [GfsDomain] = include15Min ? [.hrrr_conus, .hrrr_conus_15min] : [.hrrr_conus]
            resolvedHrrrPlan = try await MultiDomains.DomainReaderMapping(
                primary: [
                    .mixedBeforeDerivation(MultiDomains.SameVariableReaderGroup(
                        domains: hrrrDomains,
                        variableType: HrrrVariable.self,
                        derivationDomain: .hrrr_conus
                    ))
                ],
                gridForBoundingBoxRequests: GfsDomain.hrrr_conus,
                prefetchAllReaders: true,
                requirePrimaryCoverage: true
            ).prepare(options: options, context: context)
            hrrrPlan = resolvedHrrrPlan
        }
        if let hrrr = try await resolvedHrrrPlan.bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)?.hourly {
            if !nbmProbLoaded {
                nbmProbLoaded = true
                do {
                    nbmProbDomain = try await PreparedDomain(domain: NbmDomain.nbm_conus, options: options, context: context)
                } catch ForecastApiError.modelRunUnavailable {
                    nbmProbDomain = nil
                }
            }
            let nbmProbabilities = try await nbmProbDomain?.bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)
            return MultiDomains.hourlyToMultiSameType([
                iconProbabilities.asOptionalReader,
                gfsProbabilities?.asOptionalReader,
                nbmProbabilities?.asOptionalReader,
                icon,
                gfs,
                hrrr
            ])
        }

        // 8. Japan: JMA MSM + Upper + IFS + ICON + GFS
        if (22.4 + 5..<47.65 - 5).contains(lat), (120 + 5..<150 - 5).contains(lon) {
            if jmaMsm == nil {
                jmaMsm = try await PreparedSingleDomainHourlySource(domain: JmaDomain.msm, variableType: JmaSurfaceVariable.self, options: options, context: context)
                jmaMsmUpper = try await PreparedSingleDomainHourlySource(domain: JmaDomain.msm_upper_level, variableType: JmaPressureVariable.self, options: options, context: context)
            }
            if let msm = try await jmaMsm!.bindDerived(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex),
               let msmUpper = try await jmaMsmUpper!.bindDerived(lat: lat, lon: lon, elevation: msm.resolvedTargetElevation, mode: mode, locationIndex: locationIndex) {
                return MultiDomains.hourlyToMultiSameType([
                    iconProbabilities.asOptionalReader,
                    gfsProbabilities?.asOptionalReader,
                    ifsProbabilities?.asOptionalReader,
                    gfs,
                    icon,
                    ifsHresBound,
                    msmUpper,
                    msm
                ])
            }
        }

        // 9. Remaining Eastern Europe: ICON-EU
        if let iconEuBound = try await getIconEu().bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex) {
            return MultiDomains.hourlyToMultiSameType([
                gfsProbabilities?.asOptionalReader,
                ifsProbabilities?.asOptionalReader,
                iconProbabilities.asOptionalReader,
                gfs,
                ifsHresBound,
                icon,
                iconEuBound
            ])
        }

        // 10. Remaining World
        return MultiDomains.hourlyToMultiSameType([
            iconProbabilities.asOptionalReader,
            gfsProbabilities?.asOptionalReader,
            ifsProbabilities?.asOptionalReader,
            gfs,
            icon,
            ifsHresBound
        ])
    }
}

// MARK: - Prepared Satellite, Seasonal, Daily & CMIP6 Plans

final class PreparedSatellitePlan {
    private let options: GenericReaderOptions
    private let context: RequestPlanContext

    private var goes19: PreparedSingleDomainHourlySource<GoesDomain, GoesVariable>?
    private var dwdSis: PreparedSingleDomainHourlySource<DwdSisDomain, DwdSisVariable>?
    private var msg: PreparedSingleDomainHourlySource<EumetsatLsaSafDomain, EumetsatLsaSafVariable>?
    private var iodc: PreparedSingleDomainHourlySource<EumetsatLsaSafDomain, EumetsatLsaSafVariable>?
    private var himawari: PreparedSingleDomainHourlySource<JaxaHimawariDomain, JaxaHimawariVariable>?
    private var himawari70e: PreparedSingleDomainHourlySource<JaxaHimawariDomain, JaxaHimawariVariable>?

    init(options: GenericReaderOptions, context: RequestPlanContext) {
        self.options = options
        self.context = context
    }

    func bind(
        lat: Float,
        lon: Float,
        elevation: Float,
        mode: GridSelectionMode,
        locationIndex: Int
    ) async throws -> MultiDomains.ForecastReaderResult {
        if lon < -37.5 {
            if goes19 == nil {
                goes19 = try await PreparedSingleDomainHourlySource(domain: GoesDomain.goes19, variableType: GoesVariable.self, options: options, context: context)
            }
            guard let hourly = try await goes19!.bindDerived(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex) else {
                return (nil, nil, nil, nil)
            }
            return (hourly, hourly.makeDailyAggregator(), nil, nil)
        }
        if (-20..<60).contains(lon) {
            if dwdSis == nil {
                dwdSis = try await PreparedSingleDomainHourlySource(domain: DwdSisDomain.europe_africa_v4, variableType: DwdSisVariable.self, options: options, context: context)
            }
            guard let hourly = try await dwdSis!.bindDerived(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex) else {
                return (nil, nil, nil, nil)
            }
            return (hourly, hourly.makeDailyAggregator(), nil, nil)
        }
        if (-60..<50).contains(lon) {
            if msg == nil {
                msg = try await PreparedSingleDomainHourlySource(domain: EumetsatLsaSafDomain.msg, variableType: EumetsatLsaSafVariable.self, options: options, context: context)
            }
            guard let hourly = try await msg!.bindDerived(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex) else {
                return (nil, nil, nil, nil)
            }
            return (hourly, hourly.makeDailyAggregator(), nil, nil)
        }
        if (50..<90).contains(lon) {
            if iodc == nil {
                iodc = try await PreparedSingleDomainHourlySource(domain: EumetsatLsaSafDomain.iodc, variableType: EumetsatLsaSafVariable.self, options: options, context: context)
            }
            guard let hourly = try await iodc!.bindDerived(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex) else {
                return (nil, nil, nil, nil)
            }
            return (hourly, hourly.makeDailyAggregator(), nil, nil)
        }
        if (90...).contains(lon) {
            return try await bindHimawariPair(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)
        }
        return (nil, nil, nil, nil)
    }

    func bindHimawariPair(
        lat: Float,
        lon: Float,
        elevation: Float,
        mode: GridSelectionMode,
        locationIndex: Int
    ) async throws -> MultiDomains.ForecastReaderResult {
        if himawari == nil {
            himawari = try await PreparedSingleDomainHourlySource(domain: JaxaHimawariDomain.himawari_10min, variableType: JaxaHimawariVariable.self, options: options, context: context)
            himawari70e = try await PreparedSingleDomainHourlySource(domain: JaxaHimawariDomain.himawari_70e_10min, variableType: JaxaHimawariVariable.self, options: options, context: context)
        }
        let r1 = try await himawari!.bindDerived(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)
        let r2 = try await himawari70e!.bindDerived(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)
        let hourly = GenericReaderMultiSameType<ForecastVariable>(reader: [r1, r2].compactMap { $0 })
        return (hourly, hourly.makeDailyAggregator(), nil, nil)
    }
}

final class PreparedDailyStack<Domain: GenericDomain, Variable: GenericVariable> {
    private let domains: [PreparedDomain<Domain, Variable>]

    init(
        domains: [Domain],
        variableType: Variable.Type = Variable.self,
        options: GenericReaderOptions,
        context: RequestPlanContext
    ) async throws {
        // Validate runs in the order the per-location path did (lowest priority last), so the same domain is reported.
        self.domains = try await Array(domains.reversed().asyncMap {
            try await PreparedDomain<Domain, Variable>(domain: $0, options: options, context: context)
        }.reversed())
    }

    func bind(
        lat: Float,
        lon: Float,
        elevation: Float,
        mode: GridSelectionMode,
        locationIndex: Int
    ) async throws -> MultiDomains.ForecastReaderResult {
        var elevation = elevation
        let readers: [any GenericReaderOptionalProtocol<ForecastVariableDaily>] = try await domains.reversed().asyncCompactMap { prepared in
            guard let bound = try await prepared.bind(
                lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex
            ) else {
                return nil
            }
            let reader = VariableDailyDeriver(
                reader: BoundCachedDomainReader(reader: bound),
                countEnsembleMember: prepared.domain.countEnsembleMember
            )
            if elevation.isNaN {
                elevation = reader.modelElevation.numeric
            }
            return reader
        }.reversed()
        guard !readers.isEmpty else { return (nil, nil, nil, nil) }
        let daily = GenericReaderMultiSameType<ForecastVariableDaily>(reader: readers, prefetchAllReaders: true)
        return (nil, daily, nil, nil)
    }
}

final class PreparedSeasonalPlan {
    enum Kind {
        case seamless(isEnsembleMean: Bool)
        case seas5(isEnsembleMean: Bool)
        case ec46(isEnsembleMean: Bool)
    }

    private let kind: Kind
    private let options: GenericReaderOptions

    private let seas5Daily: PreparedDomain<EcmwfSeasDomain, EcmwfSeasVariableDailySingleLevel>?
    private let seas5Hourly: PreparedSingleDomainHourlySource<EcmwfSeasDomain, VariableOrSpread<EcmwfSeasVariableSingleLevel>>?
    private let seas5Monthly: PreparedDomain<EcmwfSeasDomain, EcmwfSeasVariableMonthly>?
    private let ec46HourlySeamless: PreparedSingleDomainHourlySource<EcmwfSeasDomain, EcmwfEC46Variable6Hourly>?
    private let ec46HourlyStandalone: PreparedSingleDomainHourlySource<EcmwfSeasDomain, VariableOrSpread<EcmwfEC46Variable6Hourly>>?
    private let ec46Weekly: PreparedDomain<EcmwfSeasDomain, EcmwfEC46VariableWeekly>?

    init(kind: Kind, options: GenericReaderOptions, context: RequestPlanContext) async throws {
        self.kind = kind
        self.options = options
        switch kind {
        case .seamless(let isEnsembleMean):
            let ec46Domain: EcmwfSeasDomain = isEnsembleMean ? .ec46_ensemble_mean : .ec46
            let seas5Domain: EcmwfSeasDomain = isEnsembleMean ? .seas5_ensemble_mean : .seas5
            let seas5DailyDomain: EcmwfSeasDomain = isEnsembleMean ? .seas5_daily_ensemble_mean : .seas5_daily
            self.seas5Daily = try await PreparedDomain(domain: seas5DailyDomain, options: options, context: context)
            self.seas5Hourly = try await PreparedSingleDomainHourlySource(domain: seas5Domain, options: options, context: context)
            self.seas5Monthly = try await PreparedDomain(domain: .seas5_monthly, options: options, context: context)
            self.ec46HourlySeamless = try await PreparedSingleDomainHourlySource(domain: ec46Domain, options: options, context: context)
            self.ec46HourlyStandalone = nil
            self.ec46Weekly = try await PreparedDomain(domain: .ec46_weekly, options: options, context: context)
        case .seas5(let isEnsembleMean):
            let seas5Domain: EcmwfSeasDomain = isEnsembleMean ? .seas5_ensemble_mean : .seas5
            let seas5DailyDomain: EcmwfSeasDomain = isEnsembleMean ? .seas5_daily_ensemble_mean : .seas5_daily
            self.seas5Daily = try await PreparedDomain(domain: seas5DailyDomain, options: options, context: context)
            self.seas5Hourly = try await PreparedSingleDomainHourlySource(domain: seas5Domain, options: options, context: context)
            self.seas5Monthly = try await PreparedDomain(domain: .seas5_monthly, options: options, context: context)
            self.ec46HourlySeamless = nil
            self.ec46HourlyStandalone = nil
            self.ec46Weekly = nil
        case .ec46(let isEnsembleMean):
            let ec46Domain: EcmwfSeasDomain = isEnsembleMean ? .ec46_ensemble_mean : .ec46
            self.seas5Daily = nil
            self.seas5Hourly = nil
            self.seas5Monthly = nil
            self.ec46HourlySeamless = nil
            self.ec46HourlyStandalone = try await PreparedSingleDomainHourlySource(domain: ec46Domain, options: options, context: context)
            self.ec46Weekly = try await PreparedDomain(domain: .ec46_weekly, options: options, context: context)
        }
    }

    func bind(
        lat: Float,
        lon: Float,
        elevation: Float,
        mode: GridSelectionMode,
        locationIndex: Int
    ) async throws -> MultiDomains.ForecastReaderResult {
        switch kind {
        case .seamless:
            let dailyRaw = try await seas5Daily!.bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)!
            let seas5daily = VariableDailyDeriver(reader: BoundCachedDomainReader(reader: dailyRaw), countEnsembleMember: seas5Daily!.domain.countEnsembleMember)
            let seas6hourly = try await seas5Hourly!.bindDerived(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)!
            let seas6hourlyToDaily = seas6hourly.makeDailyAggregator()
            let monthlyRaw = try await seas5Monthly!.bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)!
            let seas6monthly = SeasonalForecastDeriverMonthly(reader: BoundCachedDomainReader(reader: monthlyRaw), options: options)
            let ec46hourly = try await ec46HourlySeamless!.bindDerived(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)!
            let ec46hourlyToDaily = ec46hourly.makeDailyAggregator()
            let weeklyRaw = try await ec46Weekly!.bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)!
            let ec46weekly = SeasonalForecastDeriverWeekly(reader: BoundCachedDomainReader(reader: weeklyRaw), options: options)
            let hourly = GenericReaderMultiSameType<ForecastVariable>(reader: [seas6hourly, ec46hourly])
            let daily = GenericReaderMultiSameType<ForecastVariableDaily>(reader: [seas6hourlyToDaily, seas5daily, ec46hourlyToDaily])
            return (hourly, daily, ec46weekly, seas6monthly)
        case .seas5:
            let dailyRaw = try await seas5Daily!.bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)!
            let seas5daily = VariableDailyDeriver(reader: BoundCachedDomainReader(reader: dailyRaw), countEnsembleMember: seas5Daily!.domain.countEnsembleMember)
            let seas6hourly = try await seas5Hourly!.bindDerived(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)!
            let seas6hourlyToDaily = seas6hourly.makeDailyAggregator()
            let monthlyRaw = try await seas5Monthly!.bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)!
            let seas6monthly = SeasonalForecastDeriverMonthly(reader: BoundCachedDomainReader(reader: monthlyRaw), options: options)
            let daily = GenericReaderMultiSameType<ForecastVariableDaily>(reader: [seas6hourlyToDaily, seas5daily])
            return (seas6hourly, daily, nil, seas6monthly)
        case .ec46:
            let ec46hourly = try await ec46HourlyStandalone!.bindDerived(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)!
            let ec46hourlyToDaily = ec46hourly.makeDailyAggregator()
            let weeklyRaw = try await ec46Weekly!.bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)!
            let ec46weekly = SeasonalForecastDeriverWeekly(reader: BoundCachedDomainReader(reader: weeklyRaw), options: options)
            return (ec46hourly, ec46hourlyToDaily, ec46weekly, nil)
        }
    }
}

final class PreparedCmip6Plan {
    private let domain: Cmip6Domain
    private let biasCorrection: Bool
    private let options: GenericReaderOptions
    private let rawPrepared: PreparedDomain<Cmip6Domain, Cmip6Variable>?

    init(
        domain: Cmip6Domain,
        biasCorrection: Bool,
        options: GenericReaderOptions,
        context: RequestPlanContext
    ) async throws {
        self.domain = domain
        self.biasCorrection = biasCorrection
        self.options = options
        if biasCorrection {
            self.rawPrepared = nil
        } else {
            self.rawPrepared = try await PreparedDomain(domain: domain, options: options, context: context)
        }
    }

    func bind(
        lat: Float,
        lon: Float,
        elevation: Float,
        mode: GridSelectionMode,
        locationIndex: Int
    ) async throws -> MultiDomains.ForecastReaderResult {
        if let rawPrepared {
            guard let bound = try await rawPrepared.bind(
                lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex
            ) else {
                throw ForecastApiError.noDataAvailableForThisLocation
            }
            let preBias = Cmip6ReaderPreBiasCorrection(reader: bound, domain: domain)
            let postBias = Cmip6ReaderPostBiasCorrected(reader: preBias, domain: domain)
            return (nil, GenericReaderMulti<ForecastVariableDaily>(reader: [postBias]), nil, nil)
        }
        let reader = try await domain.makeReader(
            biasCorrection: true,
            lat: lat,
            lon: lon,
            elevation: elevation,
            mode: mode,
            options: options
        )
        return (nil, GenericReaderMulti<ForecastVariableDaily>(reader: [reader]), nil, nil)
    }
}

// MARK: - Unified Request-Scoped Model Query Plan

/// Top-level request-scoped query plan for one requested `MultiDomains` model.
///
/// Separates **Plan** (location-independent resolution of model topology, native grids, latest-run
/// metadata, run availability, static terrain/soil files, series directories, opened `.om` readers,
/// and compiled derivation graphs) from **Bind** (per-coordinate grid lookup and elevation cascade)
/// and **Stream** (sequential evaluation with liveness-scheduled spatial segment sharing).
struct PreparedModelPlan {
    enum Strategy {
        case sourceStack(PreparedSourceStack)
        case bestMatch(PreparedBestMatchPlan)
        case satelliteSeamless(PreparedSatellitePlan)
        case himawari(PreparedSatellitePlan)
        case seasonal(PreparedSeasonalPlan)
        case dailyGloFas(PreparedDailyStack<GloFasDomain, GloFasVariable>)
        case cmip6(PreparedCmip6Plan)
        case empty
    }

    let model: MultiDomains
    let options: GenericReaderOptions
    let strategy: Strategy

    var gridForBoundingBoxRequests: (any GenericDomain)? {
        if case .sourceStack(let stack) = strategy {
            return stack.gridForBoundingBoxRequests
        }
        return nil
    }

    func bind(
        lat: Float,
        lon: Float,
        elevation: Float,
        mode: GridSelectionMode,
        locationIndex: Int
    ) async throws -> MultiDomains.ForecastReaderResult? {
        switch strategy {
        case .sourceStack(let stack):
            return try await stack.bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)
        case .bestMatch(let plan):
            return try await plan.bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)
        case .satelliteSeamless(let plan):
            return try await plan.bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)
        case .himawari(let plan):
            return try await plan.bindHimawariPair(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)
        case .seasonal(let plan):
            return try await plan.bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)
        case .dailyGloFas(let stack):
            return try await stack.bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)
        case .cmip6(let plan):
            return try await plan.bind(lat: lat, lon: lon, elevation: elevation, mode: mode, locationIndex: locationIndex)
        case .empty:
            return nil
        }
    }

    func bindGridpoint(_ gridpoint: Int, locationIndex: Int) async throws -> MultiDomains.ForecastReaderResult {
        guard case .sourceStack(let stack) = strategy else {
            return (nil, nil, nil, nil)
        }
        return try await stack.bindGridpoint(gridpoint, locationIndex: locationIndex)
    }
}

// MARK: - Extensions Wiring MultiDomains & DomainReaderMapping to Prepared Plans

extension MultiDomains.SameVariableReaderGroup {
    func prepareHourlySource(options: GenericReaderOptions, context: RequestPlanContext) async throws -> any PreparedHourlySourceProtocol {
        try await PreparedSameVariableGroupSource<Domain, Variable>(
            domains: domains,
            derivationDomain: derivationDomain,
            options: options,
            context: context
        )
    }
}

extension MultiDomains.SupplementalReaderGroup {
    func prepareHourlySource(options: GenericReaderOptions, context: RequestPlanContext) async throws -> any PreparedHourlySourceProtocol {
        try await PreparedSupplementalGroupSource(
            primary: primary,
            supplemental: supplemental,
            options: options,
            context: context
        )
    }
}

extension MultiDomains.DomainReaderMapping.Source {
    func prepareHourlySource(options: GenericReaderOptions, context: RequestPlanContext) async throws -> any PreparedHourlySourceProtocol {
        switch self {
        case .domain(let domain, let variable):
            return try await domain.prepareSingleHourlySource(
                variableType: variable,
                options: options,
                context: context
            )
        case .mixedBeforeDerivation(let group):
            return try await group.prepareHourlySource(options: options, context: context)
        }
    }
}

extension MultiDomains.DomainReaderMapping {
    func prepare(
        options: GenericReaderOptions,
        context: RequestPlanContext = RequestPlanContext()
    ) async throws -> PreparedSourceStack {
        try await PreparedSourceStack(mapping: self, options: options, context: context)
    }
}

extension MultiDomains {
    /// Build a location-independent `PreparedModelPlan` once per request and model.
    func preparePlan(
        options baseOptions: GenericReaderOptions,
        biasCorrection: Bool = true,
        include15Min: Bool = false,
        context: RequestPlanContext = RequestPlanContext()
    ) async throws -> PreparedModelPlan {
        let mapping = try await getDomainAndVariable(include15Min: include15Min)
        var options = baseOptions
        if useLatestRun && options.run == nil {
            options.run = try await mapping?.gridForBoundingBoxRequests?.getLatestFullRun()?.toIsoDateTime()
        }

        if let mapping {
            let stack = try await mapping.prepare(options: options, context: context)
            return PreparedModelPlan(model: self, options: options, strategy: .sourceStack(stack))
        }

        let strategy: PreparedModelPlan.Strategy
        switch self {
        case .marine_best_match:
            let lastRunAvailabilityTime = try await MfWaveDomain.mfwave
                .getMetaJson()?
                .lastRunAvailabilityTime
            var sources: [DomainReaderMapping.Source] = [
                .domain(MfWaveDomain.mfcurrents, MfCurrentVariable.self),
                .domain(MfWaveDomain.mfsst, MfSSTVariable.self),
                .domain(IconWaveDomain.ewam, IconWaveVariable.self),
                .domain(MfWaveDomain.mfwave, MfWaveVariable.self)
            ]
            if let lastRunAvailabilityTime, lastRunAvailabilityTime <= Timestamp.now().subtract(hours: 26) {
                sources.append(.domain(EcmwfDomain.wam025, EcmwfWaveVariable.self))
            }
            let stack = try await DomainReaderMapping.multiple(sources).prepare(options: options, context: context)
            strategy = .sourceStack(stack)

        case .best_match:
            let plan = try await PreparedBestMatchPlan(
                options: options,
                include15Min: include15Min,
                context: context
            )
            strategy = .bestMatch(plan)

        case .ecmwf_seasonal_seamless, .ecmwf_seasonal_ensemble_mean_seamless:
            let plan = try await PreparedSeasonalPlan(
                kind: .seamless(isEnsembleMean: self == .ecmwf_seasonal_ensemble_mean_seamless),
                options: options,
                context: context
            )
            strategy = .seasonal(plan)

        case .ecmwf_seas5, .ecmwf_seas5_ensemble_mean:
            let plan = try await PreparedSeasonalPlan(
                kind: .seas5(isEnsembleMean: self == .ecmwf_seas5_ensemble_mean),
                options: options,
                context: context
            )
            strategy = .seasonal(plan)

        case .ecmwf_ec46, .ecmwf_ec46_ensemble_mean:
            let plan = try await PreparedSeasonalPlan(
                kind: .ec46(isEnsembleMean: self == .ecmwf_ec46_ensemble_mean),
                options: options,
                context: context
            )
            strategy = .seasonal(plan)

        case .CMCC_CM2_VHR4:
            strategy = .cmip6(try await PreparedCmip6Plan(domain: .CMCC_CM2_VHR4, biasCorrection: biasCorrection, options: options, context: context))
        case .FGOALS_f3_H:
            strategy = .cmip6(try await PreparedCmip6Plan(domain: .FGOALS_f3_H, biasCorrection: biasCorrection, options: options, context: context))
        case .HiRAM_SIT_HR:
            strategy = .cmip6(try await PreparedCmip6Plan(domain: .HiRAM_SIT_HR, biasCorrection: biasCorrection, options: options, context: context))
        case .MRI_AGCM3_2_S:
            strategy = .cmip6(try await PreparedCmip6Plan(domain: .MRI_AGCM3_2_S, biasCorrection: biasCorrection, options: options, context: context))
        case .EC_Earth3P_HR:
            strategy = .cmip6(try await PreparedCmip6Plan(domain: .EC_Earth3P_HR, biasCorrection: biasCorrection, options: options, context: context))
        case .MPI_ESM1_2_XR:
            strategy = .cmip6(try await PreparedCmip6Plan(domain: .MPI_ESM1_2_XR, biasCorrection: biasCorrection, options: options, context: context))
        case .NICAM16_8S:
            strategy = .cmip6(try await PreparedCmip6Plan(domain: .NICAM16_8S, biasCorrection: biasCorrection, options: options, context: context))

        case .flood_best_match, .seamless_v4:
            strategy = .dailyGloFas(try await PreparedDailyStack(domains: [.seasonal, .consolidated, .intermediate, .forecast], options: options, context: context))
        case .seamless_v3:
            strategy = .dailyGloFas(try await PreparedDailyStack(domains: [.seasonalv3, .consolidatedv3, .intermediatev3, .forecastv3], options: options, context: context))
        case .forecast_v3:
            strategy = .dailyGloFas(try await PreparedDailyStack(domains: [.seasonalv3, .intermediatev3, .forecastv3], options: options, context: context))
        case .consolidated_v3:
            strategy = .dailyGloFas(try await PreparedDailyStack(domains: [.consolidatedv3], options: options, context: context))
        case .forecast_v4:
            strategy = .dailyGloFas(try await PreparedDailyStack(domains: [.seasonal, .intermediate, .forecast], options: options, context: context))
        case .consolidated_v4:
            strategy = .dailyGloFas(try await PreparedDailyStack(domains: [.consolidated], options: options, context: context))

        case .satellite_radiation_seamless:
            strategy = .satelliteSeamless(PreparedSatellitePlan(options: options, context: context))

        case .jma_jaxa_himawari:
            strategy = .himawari(PreparedSatellitePlan(options: options, context: context))

        case .arpae_cosmo_seamless, .arpae_cosmo_2i, .arpae_cosmo_2i_ruc, .arpae_cosmo_5m:
            throw ForecastApiError.generic(message: "ARPAE COSMO models are not available anymore")

        default:
            strategy = .empty
        }

        return PreparedModelPlan(model: self, options: options, strategy: strategy)
    }
}
