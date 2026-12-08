import Foundation
import MLSearchCore
import Testing

@testable import MLSearchAppleAdapter

struct MLModelNetworkSessionTests {
    @Test func productionDownloadTransportKeepsNoURLCacheAndNoSharedStores() throws {
        try expectNoStoredResponses(URLSessionMLModelArtifactTransport().downloadConfiguration)
    }

    @Test func productionEndpointCatalogKeepsNoURLCacheAndNoSharedStores() async throws {
        let provider = SignedRemoteMLModelCatalogProvider(
            trustedCatalog: .builtIn,
            cacheDirectory: cacheDirectory,
            endpoint: .production
        )
        let configuration = await provider.sessionConfiguration
        try expectNoStoredResponses(configuration)
    }

    @Test func keyedEndpointCatalogKeepsNoURLCacheAndNoSharedStores() async throws {
        let provider = SignedRemoteMLModelCatalogProvider(
            trustedCatalog: .builtIn,
            cacheDirectory: cacheDirectory,
            endpoint: .production,
            publicKey: Data(repeating: 1, count: 32)
        )
        let configuration = await provider.sessionConfiguration
        try expectNoStoredResponses(configuration)
    }

    @Test func versionedCatalogKeepsNoURLCacheAndNoSharedStores() async throws {
        for version in [MLRemoteCatalogVersion.v1, .v2] {
            let provider = SignedRemoteMLModelCatalogProvider(
                trustedCatalog: .builtIn,
                cacheDirectory: cacheDirectory,
                version: version,
                catalogURL: SignedRemoteMLModelCatalogProvider.catalogURL,
                signatureURL: signatureURL,
                artifactBaseURL: SignedRemoteMLModelCatalogProvider.artifactBaseURL,
                publicKey: Data(repeating: 1, count: 32)
            )
            let configuration = await provider.sessionConfiguration
            try expectNoStoredResponses(configuration)
        }
    }

    private var cacheDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("model-session-\(UUID().uuidString)")
    }

    private var signatureURL: URL { URL(string: "https://models.oncloud.at/catalog-v1.sig")! }

    private func expectNoStoredResponses(_ configuration: URLSessionConfiguration) throws {
        #expect(configuration.urlCache == nil)
        let cookies = try #require(configuration.httpCookieStorage)
        #expect(cookies !== HTTPCookieStorage.shared)
        #expect(configuration.urlCredentialStorage !== URLCredentialStorage.shared)
    }
}
