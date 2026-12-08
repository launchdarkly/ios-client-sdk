import Foundation
import LDSwiftEventSource
@testable import LaunchDarkly

final class ClientServiceMockFactory: ClientServiceCreating {
    private let config: LDConfig

    init(config: LDConfig) {
        self.config = config
    }

    var makeKeyedValueCacheReturnValue = KeyedValueCachingMock()
    var makeKeyedValueCacheCallCount = 0
    var makeKeyedValueCacheReceivedCacheKey: String? = nil
    func makeKeyedValueCache(cacheKey: String?) -> KeyedValueCaching {
        makeKeyedValueCacheCallCount += 1
        makeKeyedValueCacheReceivedCacheKey = cacheKey
        return makeKeyedValueCacheReturnValue
    }

    var makeFeatureFlagCacheReturnValue = FeatureFlagCachingMock()
    var makeFeatureFlagCacheCallback: (() -> Void)?
    var makeFeatureFlagCacheCallCount = 0
    var makeFeatureFlagCacheReceivedParameters: (mobileKey: MobileKey, maxCachedContexts: Int)? = nil
    func makeFeatureFlagCache(mobileKey: MobileKey, maxCachedContexts: Int = 5) -> FeatureFlagCaching {
        makeFeatureFlagCacheCallCount += 1
        makeFeatureFlagCacheReceivedParameters = (mobileKey: mobileKey, maxCachedContexts: maxCachedContexts)
        makeFeatureFlagCacheCallback?()
        return makeFeatureFlagCacheReturnValue
    }

    var makeCacheConverterReturnValue = CacheConvertingMock()
    func makeCacheConverter() -> CacheConverting {
        return makeCacheConverterReturnValue
    }

    func makeDarklyServiceProvider(config: LDConfig, context: LDContext, envReporter: EnvironmentReporting) -> DarklyServiceProvider {
        DarklyServiceMock(config: config, context: context)
    }

    var makeFlagSynchronizerCallCount = 0
    var makeFlagSynchronizerReceivedParameters: (streamingMode: LDStreamingMode, pollingInterval: TimeInterval, useReport: Bool, lastUpdated: Date?, service: DarklyServiceProvider)? = nil
    var madeFlagSynchronizer: LDFlagSynchronizingMock? = nil
    /// Read back from the synchronizer, since the client gives this at construction everywhere except in its own
    /// initializer, where it has to assign it afterwards.
    var onFlagSyncComplete: FlagSyncCompleteClosure? {
        madeFlagSynchronizer?.onSyncComplete
    }
    func makeFlagSynchronizer(streamingMode: LDStreamingMode,
                              pollingInterval: TimeInterval,
                              useReport: Bool,
                              lastUpdated: Date?,
                              service: DarklyServiceProvider,
                              onSyncComplete: FlagSyncCompleteClosure?) -> LDFlagSynchronizing {
        makeFlagSynchronizerCallCount += 1
        makeFlagSynchronizerReceivedParameters = (streamingMode, pollingInterval, useReport, lastUpdated, service)

        let flagSynchronizingMock = LDFlagSynchronizingMock()
        flagSynchronizingMock.streamingMode = streamingMode
        flagSynchronizingMock.pollingInterval = pollingInterval
        flagSynchronizingMock.onSyncComplete = onSyncComplete
        madeFlagSynchronizer = flagSynchronizingMock
        return flagSynchronizingMock
    }

    func makeFlagSynchronizer(streamingMode: LDStreamingMode, pollingInterval: TimeInterval, useReport: Bool, lastUpdated: Date?, service: DarklyServiceProvider) -> LDFlagSynchronizing {
        makeFlagSynchronizer(streamingMode: streamingMode, pollingInterval: pollingInterval, useReport: useReport, lastUpdated: lastUpdated, service: service, onSyncComplete: nil)
    }

    var makeFlagChangeNotifierReturnValue: FlagChangeNotifying = FlagChangeNotifyingMock()
    /// Where set, makes each client's notifier, as the SDK gives each environment its own, rather than sharing the return value.
    var makeFlagChangeNotifierCallback: (() -> FlagChangeNotifying)?
    func makeFlagChangeNotifier() -> FlagChangeNotifying {
        return makeFlagChangeNotifierCallback?() ?? makeFlagChangeNotifierReturnValue
    }

    var makeEventProcessorCallCount = 0
    var makeEventProcessorReceivedConfig: LDConfig? = nil
    var makeEventProcessorReceivedService: DarklyServiceProvider? = nil
    var onEventSyncComplete: EventSyncCompleteClosure? = nil
    func makeEventProcessor(config: LDConfig,
                            service: DarklyServiceProvider,
                            onSyncComplete: EventSyncCompleteClosure?) -> EventProcessor {
        makeEventProcessorCallCount += 1
        makeEventProcessorReceivedConfig = config
        makeEventProcessorReceivedService = service
        onEventSyncComplete = onSyncComplete

        let mock = EventProcessorMock()
        // Answer by default so backgrounding does not hold its activity assertion until timeout.
        mock.flushReportingOutcomeCallback = { [weak mock] in
            mock?.flushReportingOutcomeReceivedCompletion?(true)
        }
        // Closed at once by default, so that a start after a close does not wait on a store that never answers.
        mock.flushAtCloseCallback = { [weak mock] in
            mock?.flushAtCloseReceivedClosed?()
        }
        return mock
    }

    func makeEventProcessor(config: LDConfig, service: DarklyServiceProvider) -> EventProcessor {
        return makeEventProcessor(config: config, service: service, onSyncComplete: nil)
    }

    var makeStreamingProviderCallCount = 0
    var makeStreamingProviderReceivedArguments: (url: URL,
                                                 httpHeaders: [String: String],
                                                 connectMethod: String?,
                                                 connectBody: Data?,
                                                 handler: EventHandler,
                                                 delegate: RequestHeaderTransform?,
                                                 errorHandler: ConnectionErrorHandler?)?
    func makeStreamingProvider(url: URL, httpHeaders: [String: String], connectMethod: String, connectBody: Data?, handler: EventHandler, delegate: RequestHeaderTransform?, errorHandler: ConnectionErrorHandler?) -> DarklyStreamingProvider {
        makeStreamingProviderCallCount += 1
        makeStreamingProviderReceivedArguments = (url, httpHeaders, connectMethod, connectBody, handler, delegate, errorHandler)
        return DarklyStreamingProviderMock()
    }

    var makeDiagnosticCacheCallCount = 0
    var makeDiagnosticCacheReceivedSdkKey: String? = nil
    func makeDiagnosticCache(sdkKey: String) -> DiagnosticCaching {
        makeDiagnosticCacheCallCount += 1
        makeDiagnosticCacheReceivedSdkKey = sdkKey
        return DiagnosticCachingMock()
    }

    var makeDiagnosticReporterCallCount = 0
    var makeDiagnosticReporterReceivedService: DarklyServiceProvider? = nil
    var makeDiagnosticReporterReceivedConfig: LDConfig? = nil
    func makeDiagnosticReporter(config: LDConfig, service: DarklyServiceProvider, environmentReporter: EnvironmentReporting) -> DiagnosticReporting {
        makeDiagnosticReporterCallCount += 1
        makeDiagnosticReporterReceivedService = service
        makeDiagnosticReporterReceivedConfig = config
        return DiagnosticReportingMock()
    }

    var makeEnvironmentReporterReturnValue: EnvironmentReportingMock = EnvironmentReportingMock()
    func makeEnvironmentReporter(config: LDConfig) -> EnvironmentReporting {
        return makeEnvironmentReporterReturnValue
    }

    func makeThrottler(environmentReporter: EnvironmentReporting) -> Throttling {
        let throttlingMock = ThrottlingMock()
        throttlingMock.runThrottledCallback = {
            throttlingMock.runThrottledReceivedRunClosure?()
        }
        return throttlingMock
    }

    func makeConnectionInformation() -> ConnectionInformation {
        ConnectionInformation(currentConnectionMode: .offline, lastConnectionFailureReason: .none)
    }

    /// Connected unless a test says otherwise, which is what a test asking the client to go online means by it. Before
    /// this was injectable the answer came from the machine running the tests, so going online only worked where the
    /// machine itself was online.
    var makeNetworkReporterReturnValue: NetworkReportingMock = {
        let reporter = NetworkReportingMock()
        reporter.isConnectedToNetworkReturnValue = true
        return reporter
    }()
    func makeNetworkReporter() -> NetworkReporting {
        return makeNetworkReporterReturnValue
    }

    var makeFlagStoreReturnValue = FlagMaintainingMock()
    /// Where set, makes each client's flag store, as the SDK gives each environment its own, rather than sharing the return value.
    var makeFlagStoreCallback: (() -> FlagMaintaining)?
    func makeFlagStore() -> FlagMaintaining {
        return makeFlagStoreCallback?() ?? makeFlagStoreReturnValue
    }
}
