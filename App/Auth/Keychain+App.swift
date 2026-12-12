import RenderAPI

extension Keychain {
    /// The Keychain this app keeps its Render secrets in.
    ///
    /// The service name is what existing installs already have their API key, OAuth token pair and
    /// audit log key stored under. Despite the `.apiKey` suffix it holds all three; renaming it would
    /// sign every user out and lose their audit log key.
    static let app = Keychain(service: "com.veverkap.RenderiOS.apiKey")
}
