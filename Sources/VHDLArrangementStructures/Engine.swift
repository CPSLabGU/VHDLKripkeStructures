/// The computation engine to be used for generating Kripke structures.
public enum Engine: String, CaseIterable, Equatable, Hashable, Codable, Sendable {
    // swift-format-ignore: AlwaysUseLowerCamelCase
    /// The GPU.
    case GPU
    // swift-format-ignore: AlwaysUseLowerCamelCase
    /// The CPU.
    case CPU

    /// The default engine for the current system.
    @inlinable public static var `default`: Engine {
        #if canImport(Metal)
        return .GPU
        #else
        return .CPU
        #endif
    }
}
