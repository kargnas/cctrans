import CCTransCore
import Foundation
import Testing

struct OneShotCommandFailureTests {
    private static let missingKeyMessage = TranslationError.missingCredential("OPENROUTER_API_KEY").localizedDescription

    @Test func toastRetranslationReportsTheSameMessageAsTheFirstTranslation() throws {
        let missingKey = try runCCTrans(["--translate-text-once", "Hello", "--provider", "openrouter", "--emit-partials"])
        #expect(missingKey.exitedNormally)
        #expect(missingKey.status == 1)
        #expect(try errorEvent(in: missingKey.stdout) == Self.missingKeyMessage)
        #expect(missingKey.stderr.isEmpty)

        let emptyInput = try runCCTrans(["--translate-text-once", "", "--provider", "managed", "--emit-partials"])
        #expect(emptyInput.exitedNormally)
        #expect(emptyInput.status == 1)
        #expect(try errorEvent(in: emptyInput.stdout) == TranslationError.emptyInput.localizedDescription)
        #expect(emptyInput.stderr.isEmpty)
    }

    @Test func plainTextTranslationReportsTheFailureOnStandardError() throws {
        expectPlainFailure(
            try runCCTrans(["--translate-text-once", "Hello", "--provider", "openrouter"]),
            message: Self.missingKeyMessage
        )
    }

    @Test func screenshotImageTranslationReportsTheFailureOnStandardError() throws {
        let image = FileManager.default.temporaryDirectory
            .appendingPathComponent("cctrans-one-shot-\(UUID().uuidString).png")
        try Data("not empty".utf8).write(to: image)
        defer { try? FileManager.default.removeItem(at: image) }

        expectPlainFailure(
            try runCCTrans(["--screenshot-image", image.path, "--provider", "openrouter"]),
            message: Self.missingKeyMessage
        )
        try FileManager.default.removeItem(at: image)
        let missingFile = #expect(throws: (any Error).self) { try Data(contentsOf: image) }
        expectPlainFailure(
            try runCCTrans(["--screenshot-image", image.path, "--provider", "openrouter"]),
            message: try #require(missingFile).localizedDescription
        )
    }
}

private struct OneShotResult {
    let exitedNormally: Bool
    let status: Int32
    let stdout: String
    let stderr: String
}

private final class TestBundleToken {}

private func expectPlainFailure(
    _ result: OneShotResult,
    message: String,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    #expect(result.exitedNormally, sourceLocation: sourceLocation)
    #expect(result.status == 1, sourceLocation: sourceLocation)
    #expect(result.stdout.isEmpty, sourceLocation: sourceLocation)
    #expect(result.stderr == "ERROR: \(message)\n", sourceLocation: sourceLocation)
}

private func runCCTrans(_ arguments: [String]) throws -> OneShotResult {
    let home = FileManager.default.temporaryDirectory
        .appendingPathComponent("cctrans-one-shot-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }

    let process = Process()
    process.executableURL = Bundle(for: TestBundleToken.self).bundleURL
        .deletingLastPathComponent()
        .appendingPathComponent("CCTrans")
    process.arguments = arguments
    process.environment = ["HOME": home.path, "CFFIXED_USER_HOME": home.path]
    process.currentDirectoryURL = home
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr
    try process.run()
    let stdoutData = stdout.fileHandleForReading.readDataToEndOfFile()
    let stderrData = stderr.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()

    return OneShotResult(
        exitedNormally: process.terminationReason == .exit,
        status: process.terminationStatus,
        stdout: String(decoding: stdoutData, as: UTF8.self),
        stderr: String(decoding: stderrData, as: UTF8.self)
    )
}

private func errorEvent(in stdout: String) throws -> String? {
    try JSONDecoder().decode([String: String].self, from: Data(stdout.utf8))["error"]
}
