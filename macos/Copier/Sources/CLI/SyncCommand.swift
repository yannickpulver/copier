import CopierCore
import Foundation

/// `sync`: the Folder Sync screen.
extension CommandLineTool {
    private struct SyncOutput: Encodable {
        struct Source: Encodable {
            var source: String
            var destination: String
            var missing: Int
            var different: Int
            var identical: Int
            var tagUpdates: Int
        }

        struct File: Encodable {
            var path: String
            var bytes: Int64
            /// The target has this file with another size.
            var different: Bool
        }

        struct Failure: Encodable {
            var file: String
            var reason: String
        }

        var sources: [Source]
        /// Of the missing files, plus the different ones with `--replace`.
        var bytes: Int64
        var files: [File]?
        /// `false` for a preview.
        var ran = false
        var copied: Int?
        var tagged: Int?
        var failures: [Failure]?
        var cancelled: Bool?
    }

    func sync(_ raw: [String]) async throws {
        let arguments = try Arguments(
            raw,
            options: ["to"],
            flags: ["append-name", "no-append-name", "no-tags", "replace", "files", "run"]
        )
        let sources = arguments.positionals.map(Self.url)
        guard !sources.isEmpty else { throw CLIError.usage("Name at least one source folder.") }
        for source in sources {
            // An unreadable folder would compare as empty, so nothing would seem missing.
            do { _ = try FileManager.default.contentsOfDirectory(atPath: source.path) } catch {
                throw CLIError(message: "\(source.path) can't be read: \(error.localizedDescription)")
            }
        }

        let model = SyncModel(settings: settings, log: log, remembersChoices: false)
        if let target = arguments.last("to") { model.target = try destination(target) }
        guard model.target != nil else { throw CLIError(message: "No target is set, pick one with --to.") }
        if arguments.has("append-name") { model.appendSourceName = true }
        if arguments.has("no-append-name") {
            guard sources.count == 1 else { throw CLIError.usage("Several sources always keep their folder names.") }
            model.appendSourceName = false
        }
        model.syncFinderTags = !arguments.has("no-tags")
        model.addSources(sources)

        await withProgress({
            guard case let .comparing(step) = model.phase else { return nil }
            return "Comparing: \(step)"
        }, cancel: model.cancel) {
            model.compare()
            await model.settle()
        }
        if let message = model.errorMessage { throw CLIError(message: message) }
        guard case .compared = model.phase, !model.results.isEmpty else { throw CLIError(message: "Cancelled.", code: 130) }

        let replaces = arguments.has("replace")
        let rows = model.displayFiles
        var result = SyncOutput(
            sources: model.results.map {
                .init(
                    source: $0.source.path,
                    destination: $0.destination.path,
                    missing: $0.diff.missing.count,
                    different: $0.diff.different.count,
                    identical: $0.diff.present.count,
                    tagUpdates: $0.tagUpdates.count
                )
            },
            bytes: rows.filter { replaces || !$0.replaces }.reduce(0) { $0 + $1.size },
            files: arguments.has("files") ? rows.map { .init(path: $0.path, bytes: $0.size, different: $0.replaces) } : nil
        )
        let different = model.replacedCount
        let count = model.addedCount + (replaces ? different : 0)
        let isJSON = arguments.has("json")

        if !isJSON {
            for source in result.sources {
                output("\(source.source) → \(source.destination)")
                output("  \(source.missing) missing, \(source.different) with another size, \(source.identical) identical, \(source.tagUpdates) tag updates")
            }
            for file in result.files ?? [] { output("  \(file.different ? "different" : "missing")  \(file.path)  \(Format.bytes(file.bytes))") }
            if different > 0, !replaces { output("Files with another size are left alone. Add --replace to overwrite them in the target.") }
        }
        guard arguments.has("run") else {
            if isJSON { return try printJSON(result) }
            return output(count > 0 || !model.tagUpdates.isEmpty
                ? "Preview only: \(Self.files(count)), \(Format.bytes(result.bytes)). Add --run to copy."
                : "Nothing to copy.")
        }

        await withProgress({
            guard case let .copying(done, total, _) = model.phase else { return nil }
            let fraction = model.bytesTotal > 0 ? Double(model.bytesCopied) / Double(model.bytesTotal) : 0
            return Self.progressLine(files: done, of: total, fraction: fraction, speed: model.bytesPerSecond, left: model.secondsRemaining)
        }, cancel: model.cancel) {
            model.copyMissing(replacing: replaces)
            await model.settle()
        }
        if let message = model.errorMessage { throw CLIError(message: message) }

        result.ran = true
        result.copied = 0
        result.tagged = 0
        result.failures = []
        result.cancelled = false
        // Still `.compared` when there was nothing to do.
        if case let .finished(copied, tagged, failures, cancelled) = model.phase {
            result.copied = copied
            result.tagged = tagged
            result.failures = failures.map { .init(file: $0.file, reason: $0.reason) }
            result.cancelled = cancelled
        }
        if isJSON {
            try printJSON(result)
        } else {
            output("Copied and verified \(result.copied ?? 0) of \(Self.files(count)), updated tags on \(result.tagged ?? 0).")
        }
        let failures = result.failures ?? []
        for failure in failures { note("failed: \(failure.file): \(failure.reason)") }
        if result.cancelled == true { throw CLIError(message: "Cancelled.", code: 130) }
        if !failures.isEmpty {
            throw CLIError(message: "\(Self.files(failures.count)) not copied. Run the same command again to retry.")
        }
    }
}
