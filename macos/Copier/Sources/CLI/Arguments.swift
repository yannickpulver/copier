import Foundation

/// A problem to print as `error: …`, with the exit code to leave with.
struct CLIError: Error {
    var message: String
    var code: Int32 = 1

    static func usage(_ message: String) -> CLIError {
        CLIError(message: message + " See `copier help`.", code: 2)
    }
}

/// Parsed `--flag`, `--option value` / `--option=value` and positional arguments.
struct Arguments {
    private(set) var positionals: [String] = []
    private var values: [String: [String]] = [:]
    private var flags: Set<String> = []

    /// Unknown options are an error: a typo must not turn into a different backup.
    init(_ raw: [String], options: Set<String> = [], flags known: Set<String> = []) throws {
        var rest = raw[...]
        while let argument = rest.popFirst() {
            if argument == "--" {
                positionals += rest
                break
            }
            guard argument.hasPrefix("--") else {
                if argument.count > 1, argument.hasPrefix("-") { throw CLIError.usage("Unknown option \(argument).") }
                positionals.append(argument)
                continue
            }
            let parts = argument.dropFirst(2).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts[0])
            if options.contains(name) {
                if parts.count == 2 {
                    values[name, default: []].append(String(parts[1]))
                } else if let value = rest.popFirst(), !value.hasPrefix("--") {
                    values[name, default: []].append(value)
                } else {
                    throw CLIError.usage("--\(name) needs a value.")
                }
            } else if parts.count == 1, known.contains(name) || name == "json" {
                flags.insert(name)
            } else {
                throw CLIError.usage("Unknown option \(argument).")
            }
        }
    }

    func has(_ flag: String) -> Bool { flags.contains(flag) }
    func all(_ option: String) -> [String] { values[option] ?? [] }
    func last(_ option: String) -> String? { values[option]?.last }

    func expect(atMost count: Int) throws {
        guard positionals.count > count else { return }
        throw CLIError.usage("Unexpected argument \"\(positionals[count])\".")
    }
}
