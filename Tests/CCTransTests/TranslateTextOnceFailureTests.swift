import CCTransCore
import Foundation
import Testing

struct TranslateTextOnceFailureTests {
    @Test func toastRetranslationReportsTheSameMessageAsTheFirstTranslation() throws {
        let missingKey = try translateOnce("Hello", provider: "openrouter", emitPartials: true)
        #expect(missingKey.exitedNormally)
        #expect(missingKey.status == 1)
        #expect(try errorEvent(in: missingKey.stdout) == TranslationError.missingCredential("OPENROUTER_API_KEY").localizedDescription)
        #expect(missingKey.stderr.isEmpty)

        let emptyInput = try translateOnce("", provider: "managed", emitPartials: true)
        #expect(emptyInput.exitedNormally)
        #expect(emptyInput.status == 1)
        #expect(try errorEvent(in: emptyInput.stdout) == TranslationError.emptyInput.localizedDescription)
        #expect(emptyInput.stderr.isEmpty)
    }

    @Test func plainCommandLineReportsTheFailureOnStandardError() throws {
        let result = try translateOnce("Hello", provider: "openrouter", emitPartials: false)
        #expect(result.exitedNormally)
        #expect(result.status == 1)
        #expect(result.stdout.isEmpty)
        #expect(result.stderr == "ERROR: \(TranslationError.missingCredential("OPENROUTER_API_KEY").localizedDescription)\n")
    }
}

private struct OneShotResult {
    let exitedNormally: Bool
    let status: Int32
    let stdout: String
    let stderr: String
}

private final class TestBundleToken {}

private func translateOnce(_ text: String, provider: String, emitPartials: Bool) throws -> OneShotResult {
    let home = FileManager.default.temporaryDirectory
        .appendingPathComponent("cctrans-one-shot-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }

    let process = Process()
    process.executableURL = Bundle(for: TestBundleToken.self).bundleURL
        .deletingLastPathComponent()
        .appendingPathComponent("CCTrans")
    process.arguments = ["--translate-text-once", text, "--provider", provider]
        + (emitPartials ? ["--emit-partials"] : [])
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
