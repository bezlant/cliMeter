import Foundation

enum GeminiUsageError: Error, Equatable {
    case cliNotFound
    case commandFailed(Int32)
    case timedOut
    case invalidJSON
    case missingWindows
}

/// Reads Gemini plan limits from the Antigravity CLI (`agy usage --json`).
/// Shelling out keeps Climeter away from Antigravity's OAuth token entirely.
enum GeminiUsageService {
    static let timeout: TimeInterval = 30

    // Menu bar apps do not inherit the login shell PATH.
    static func cliCandidates(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        [
            homeDirectory.appendingPathComponent(".local/bin/agy"),
            URL(fileURLWithPath: "/opt/homebrew/bin/agy"),
            URL(fileURLWithPath: "/usr/local/bin/agy"),
        ]
    }

    static func findCLI() -> URL? {
        cliCandidates().first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    static func fetchUsage() async throws -> UsageData {
        guard let cli = findCLI() else { throw GeminiUsageError.cliNotFound }
        // Without --log-file, every agy invocation leaves a new file in ~/.gemini/antigravity-cli/log.
        let output = try await run(cli, arguments: ["--log-file", "/dev/null", "usage", "--json"])
        return try map(output)
    }

    static func map(_ data: Data) throws -> UsageData {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        let output: AgyUsageOutput
        do {
            output = try decoder.decode(AgyUsageOutput.self, from: data)
        } catch {
            throw GeminiUsageError.invalidJSON
        }

        let buckets = output.command?.data?.groups.flatMap(\.buckets) ?? []
        guard let session = buckets.first(where: { $0.id == "gemini-5h" }),
              let weekly = buckets.first(where: { $0.id == "gemini-weekly" }) else {
            throw GeminiUsageError.missingWindows
        }
        return UsageData(fiveHour: usageWindow(from: session), sevenDay: usageWindow(from: weekly))
    }

    private static func usageWindow(from bucket: AgyUsageOutput.Bucket) -> UsageWindow {
        UsageWindow(
            utilization: min(100, max(0, (1 - bucket.remainingFraction) * 100)),
            resetsAt: bucket.resetTime
        )
    }

    private static func run(_ executable: URL, arguments: [String]) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = executable
                process.arguments = arguments
                process.standardInput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                let stdout = Pipe()
                process.standardOutput = stdout

                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: GeminiUsageError.cliNotFound)
                    return
                }

                let killer = DispatchWorkItem { process.terminate() }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                let data = stdout.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                killer.cancel()

                if process.terminationReason == .uncaughtSignal {
                    continuation.resume(throwing: GeminiUsageError.timedOut)
                } else if process.terminationStatus != 0 {
                    continuation.resume(throwing: GeminiUsageError.commandFailed(process.terminationStatus))
                } else {
                    continuation.resume(returning: data)
                }
            }
        }
    }
}

private struct AgyUsageOutput: Decodable {
    let command: Command?

    struct Command: Decodable {
        let data: CommandData?
    }

    struct CommandData: Decodable {
        let groups: [Group]
    }

    struct Group: Decodable {
        let buckets: [Bucket]
    }

    struct Bucket: Decodable {
        let id: String
        let remainingFraction: Double
        let resetTime: Date?
    }
}
