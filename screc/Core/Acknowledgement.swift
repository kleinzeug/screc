import Foundation

/// Software by others inside screc. The list is written by `tools/acknowledgements.py`.
struct Acknowledgement: Decodable, Identifiable, Hashable {
    let name: String
    let version: String
    let licence: String
    /// The licence, with the copyright notices it wants shown.
    let text: String
    /// Exactly the code that was used.
    let source: URL

    var id: String { name }

    static func load(from file: URL?) -> [Acknowledgement] {
        file.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([Acknowledgement].self, from: $0) } ?? []
    }

    static var bundled: [Acknowledgement] {
        load(from: Bundle.main.url(forResource: "Acknowledgements", withExtension: "json"))
    }
}
