import Foundation

/// Why a call was refused, in words the agent can act on.
struct AgentArgumentError: Error, Equatable {
    var message: String
}

/// The arguments of one call, checked against the tool's own input schema: the
/// SDK does not do that. Out-of-range values are refused, never adjusted.
struct AgentArguments: Equatable {
    private let fields: [String: AgentJSON]

    init(_ arguments: [String: AgentJSON], schema: AgentJSON) throws {
        var fields = arguments
        for (name, property) in schema["properties"]?.object ?? [:] where fields[name] == nil {
            fields[name] = property["default"]
        }
        try Self.check(.object(fields), against: schema, path: "")
        self.fields = fields
    }

    func has(_ name: String) -> Bool { fields[name] != nil }
    func string(_ name: String) -> String? { fields[name]?.string }
    func int(_ name: String) -> Int? { fields[name]?.int }
    func number(_ name: String) -> Double? { fields[name]?.number }
    func strings(_ name: String) -> [String]? { fields[name]?.array?.compactMap(\.string) }
    subscript(name: String) -> AgentJSON? { fields[name] }

    /// The part of JSON Schema that the tools use.
    private static func check(_ value: AgentJSON, against schema: AgentJSON, path: String) throws {
        let name = path.isEmpty ? "The arguments" : "`\(path)`"
        func refuse(_ reason: String) -> AgentArgumentError {
            AgentArgumentError(message: "\(name) \(reason).")
        }
        func inner(_ key: String) -> String { path.isEmpty ? key : "\(path).\(key)" }

        if let options = schema["enum"]?.array, !options.contains(value) {
            throw refuse("must be one of: "
                + options.map { $0.string ?? $0.text }.joined(separator: ", "))
        }
        if let type = schema["type"] {
            let types = type.array?.compactMap(\.string) ?? [type.string].compactMap { $0 }
            guard types.contains(where: { matches(value, type: $0) }) else {
                throw refuse("must be of type \(types.joined(separator: " or "))")
            }
        }
        if let number = value.number {
            if let limit = schema["minimum"]?.number, number < limit {
                throw refuse("must be at least \(schema["minimum"]?.text ?? "")")
            }
            if let limit = schema["maximum"]?.number, number > limit {
                throw refuse("must be at most \(schema["maximum"]?.text ?? "")")
            }
        }
        if let text = value.string {
            if let limit = schema["minLength"]?.int, text.count < limit {
                throw refuse("must have at least \(limit) characters")
            }
            if let limit = schema["maxLength"]?.int, text.count > limit {
                throw refuse("must have at most \(limit) characters")
            }
        }
        if let items = value.array {
            if let limit = schema["maxItems"]?.int, items.count > limit {
                throw refuse("must have at most \(limit) entries")
            }
            if let itemSchema = schema["items"] {
                for (index, item) in items.enumerated() {
                    try check(item, against: itemSchema, path: "\(path)[\(index)]")
                }
            }
        }
        if let object = value.object {
            let properties = schema["properties"]?.object ?? [:]
            for key in schema["required"]?.array?.compactMap(\.string) ?? [] where object[key] == nil {
                throw AgentArgumentError(message: "`\(inner(key))` is required.")
            }
            if let limit = schema["minProperties"]?.int, object.count < limit {
                throw refuse("must contain at least \(limit) of: "
                    + properties.keys.sorted().joined(separator: ", "))
            }
            for key in object.keys.sorted() {
                if let property = properties[key], let field = object[key] {
                    try check(field, against: property, path: inner(key))
                } else if schema["additionalProperties"] == false {
                    throw AgentArgumentError(message: "`\(inner(key))` is not an argument of this tool.")
                }
            }
        }
    }

    private static func matches(_ value: AgentJSON, type: String) -> Bool {
        switch type {
        case "object": value.object != nil
        case "array": value.array != nil
        case "string": value.string != nil
        case "integer": value.int != nil
        case "number": value.number != nil
        case "boolean": value.bool != nil
        case "null": value == .null
        default: false
        }
    }
}

// MARK: - What the calls mean

/// `start_recording`, beyond its schema.
struct AgentStartRequest: Equatable {
    enum Mode: Equatable {
        case last
        case focusedWindow
        /// Nil: the main display.
        case display(UInt32?)
        /// No rectangle: the user draws one. Points from the display's top left.
        case region(UInt32?, CGRect?)
        /// Nil: the user picks one.
        case window(UInt32?)
    }

    var mode: Mode
    var requestID: String?

    init(_ arguments: AgentArguments) throws {
        requestID = arguments.string("request_id")
        let name = arguments.string("mode") ?? ""
        func identifier(_ key: String) throws -> UInt32? {
            guard let value = arguments.int(key) else { return nil }
            guard let id = UInt32(exactly: value) else {
                throw AgentArgumentError(message: "`\(key)` is not an ID from list_targets.")
            }
            return id
        }
        // An ignored argument would record something else than was asked for.
        func only(_ allowed: String...) throws {
            for key in ["display_id", "region", "window_id"]
            where arguments.has(key) && !allowed.contains(key) {
                throw AgentArgumentError(message: "`\(key)` does not go with mode `\(name)`.")
            }
        }
        switch name {
        case "focused_window":
            try only()
            mode = .focusedWindow
        case "display":
            try only("display_id")
            mode = .display(try identifier("display_id"))
        case "region":
            try only("display_id", "region")
            let rect = arguments["region"].map { region in
                CGRect(x: region["x"]?.number ?? 0, y: region["y"]?.number ?? 0,
                       width: region["width"]?.number ?? 0, height: region["height"]?.number ?? 0)
            }
            if rect == nil, arguments.has("display_id") {
                throw AgentArgumentError(
                    message: "`display_id` needs `region`; without it the user picks both.")
            }
            mode = .region(try identifier("display_id"), rect)
        case "window":
            try only("window_id")
            mode = .window(try identifier("window_id"))
        default:
            try only()
            mode = .last
        }
    }
}

/// `change_settings`, applied to a configuration.
enum AgentSettingsChange {
    static func apply(_ arguments: AgentArguments, to current: RecordingConfig,
                      presets: [RecordingPresetDef]) throws -> RecordingConfig {
        var config = current
        if let name = arguments.string("preset") {
            guard let preset = presets.first(where: {
                $0.name.compare(name, options: .caseInsensitive) == .orderedSame
            }) else {
                throw AgentArgumentError(message: "There is no preset `\(name)`. Presets: "
                    + presets.map(\.name).joined(separator: ", ") + ".")
            }
            // A preset names an output format, not how much of it to keep.
            config = preset.config.withoutRing
            config.ringSeconds = current.ringSeconds
        }
        if let format = arguments.string("format").flatMap(RecordingConfig.Format.init) {
            let wasGIF = config.format == .gif
            config.format = format
            // As in Settings, the rate follows if it does not fit the format.
            if format == .gif, !RecordingConfig.gifFrameRates.contains(config.maxFPS) {
                config.maxFPS = 12
            } else if wasGIF, format != .gif,
                      !RecordingConfig.videoFrameRates.contains(config.maxFPS) {
                config.maxFPS = 30
            }
        }
        if arguments.has("max_width") { config.maxWidth = arguments.int("max_width") }
        if arguments.has("max_height") { config.maxHeight = arguments.int("max_height") }
        if arguments.has("max_width") || arguments.has("max_height") {
            // Linked means equal; an absent height would be read as the width.
            config.resolutionLinked = config.maxWidth == config.maxHeight
        }
        if let fps = arguments.int("fps") { config.maxFPS = fps }
        if let rate = arguments.int("video_kbps") { config.videoBitrateKbps = rate }
        if let ring = arguments.int("ring_buffer_s") {
            guard ring == 0 || ring >= 10 else {
                throw AgentArgumentError(
                    message: "`ring_buffer_s` must be 0 (off) or at least 10.")
            }
            config.ringSeconds = ring
        }
        return config
    }
}
