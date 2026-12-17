import AppKit
import SwiftUI
import Vision
import XCTest
@testable import Climeter

private enum RenderedTextError: Error {
    case renderingFailed
}

@MainActor
private func renderedImage<V: View>(from view: V) throws -> CGImage {
    let renderer = ImageRenderer(content: view
        .background(Color.white)
        .environment(\.colorScheme, .light))
    renderer.scale = 8
    guard let image = renderer.cgImage else {
        throw RenderedTextError.renderingFailed
    }
    return image
}

@MainActor
private func hostedBitmap<V: View>(from view: V) throws -> CGImage {
    // ImageRenderer substitutes a placeholder for Button, so capture the live hosted view.
    let host = NSHostingView(rootView: view
        .background(Color.white)
        .environment(\.colorScheme, .light))
    let size = host.fittingSize
    guard size.width > 0, size.height > 0 else {
        throw RenderedTextError.renderingFailed
    }

    let window = NSWindow(
        contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
        styleMask: .borderless,
        backing: .buffered,
        defer: false
    )
    window.isReleasedWhenClosed = false
    window.contentView = host
    host.frame = NSRect(origin: .zero, size: size)
    window.orderFrontRegardless()
    defer {
        window.orderOut(nil)
        window.close()
    }

    host.layoutSubtreeIfNeeded()
    host.displayIfNeeded()

    let scale: CGFloat = 8
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(ceil(size.width * scale)),
        pixelsHigh: Int(ceil(size.height * scale)),
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bitmapFormat: [],
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        throw RenderedTextError.renderingFailed
    }
    bitmap.size = size
    host.cacheDisplay(in: host.bounds, to: bitmap)
    guard let image = bitmap.cgImage else {
        throw RenderedTextError.renderingFailed
    }
    return image
}

private func bottomCrop(of image: CGImage, pointHeight: CGFloat = 48, scale: CGFloat = 8) throws -> CGImage {
    let height = min(image.height, Int(ceil(pointHeight * scale)))
    let rect = CGRect(x: 0, y: image.height - height, width: image.width, height: height)
    guard let crop = image.cropping(to: rect) else {
        throw RenderedTextError.renderingFailed
    }
    return crop
}

private func recognizedText(in image: CGImage, maximumCandidates: Int = 1) throws -> [VNRecognizedText] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.recognitionLanguages = ["en-US"]
    request.usesLanguageCorrection = false
    request.minimumTextHeight = 0

    let handler = VNImageRequestHandler(cgImage: image)
    try handler.perform([request])
    return (request.results ?? []).flatMap { observation in
        observation.topCandidates(maximumCandidates)
    }
}

private func recognizedTokens(in text: String) -> [String] {
    text.split { !$0.isLetter && !$0.isNumber }.map(String.init)
}

final class ClimeterTests: XCTestCase {
    func test_testTargetIsWired() {
        XCTAssertEqual(UsageWindow(utilization: 12, resetsAt: nil).utilization, 12)
    }

    func test_profileManagerCredentialSourceWiring() {
        XCTAssertTrue(ProfileManager.usesReadOnlyCoordinator(for: .cliSynced))
        XCTAssertFalse(ProfileManager.shouldPersistSecret(for: .cliSynced))

        XCTAssertFalse(ProfileManager.usesReadOnlyCoordinator(for: .selfOwned))
        XCTAssertTrue(ProfileManager.shouldPersistSecret(for: .selfOwned))
    }

    func test_activeProfileCanUseCLIKeychainCredentialBeforeAccountUUIDBackfill() {
        let profileID = UUID()
        let credential = Credential(jsonString: #"{"claudeAiOauth":{"accessToken":"a","refreshToken":"r","expiresAt":9000000000000}}"#)!

        XCTAssertTrue(ProfileManager.canUseCLICredential(
            credential,
            for: profileID,
            expectedAccountUUID: "acct-1",
            activeProfileID: profileID
        ))
    }

    func test_profileCardStaleWaitingMessageUsesCoordinatorFlagOrTenMinuteAge() {
        let now = Date(timeIntervalSince1970: 1_000)

        XCTAssertNil(ClaudeStalePresentation.waitingMessage(
            usageSource: .keychainManual,
            credentialSource: .cliSynced,
            isStale: false,
            lastSuccessAt: now.addingTimeInterval(-599),
            currentTime: now
        ))
        XCTAssertEqual(
            ClaudeStalePresentation.waitingMessage(
                usageSource: .keychainManual,
                credentialSource: .cliSynced,
                isStale: false,
                lastSuccessAt: now.addingTimeInterval(-601),
                currentTime: now
            ),
            "Updated 10m ago — waiting for Claude Code"
        )
        XCTAssertEqual(
            ClaudeStalePresentation.waitingMessage(
                usageSource: .keychainManual,
                credentialSource: .cliSynced,
                isStale: true,
                lastSuccessAt: now.addingTimeInterval(-60),
                currentTime: now
            ),
            "Updated 1m ago — waiting for Claude Code"
        )
        XCTAssertEqual(
            ClaudeStalePresentation.waitingMessage(
                usageSource: .keychainManual,
                credentialSource: .cliSynced,
                isStale: true,
                lastSuccessAt: nil,
                currentTime: now
            ),
            "Waiting for Claude Code"
        )
        XCTAssertNil(ClaudeStalePresentation.waitingMessage(
            usageSource: .keychainManual,
            credentialSource: .selfOwned,
            isStale: true,
            lastSuccessAt: now.addingTimeInterval(-601),
            currentTime: now
        ))
    }

    func test_statusLineSourceUsesWaitingPresentationRegardlessOfCredentialSource() {
        let now = Date(timeIntervalSince1970: 1_000)

        XCTAssertEqual(
            ClaudeStalePresentation.waitingMessage(
                usageSource: .statusLineFile,
                credentialSource: .selfOwned,
                isStale: false,
                lastSuccessAt: now.addingTimeInterval(-601),
                currentTime: now
            ),
            "Updated 10m ago — waiting for Claude Code"
        )
    }

    func test_manualSelfOwnedSourcePreservesExistingNonWaitingPresentation() {
        XCTAssertNil(ClaudeStalePresentation.waitingMessage(
            usageSource: .keychainManual,
            credentialSource: .selfOwned,
            isStale: true,
            lastSuccessAt: Date(timeIntervalSince1970: 1),
            currentTime: Date(timeIntervalSince1970: 1_000)
        ))
    }

    func test_profileCardStaleMessageExplainsRateLimitInsteadOfClaudeCodeWait() {
        let now = Date(timeIntervalSince1970: 1_000)

        XCTAssertEqual(
            ClaudeStalePresentation.waitingMessage(
                usageSource: .keychainManual,
                credentialSource: .cliSynced,
                isStale: true,
                lastSuccessAt: now.addingTimeInterval(-660),
                currentTime: now,
                errorMessage: "Rate limited — retrying soon"
            ),
            "Updated 11m ago — rate limited, retrying"
        )
    }

    func test_profileCardPresentationPrioritizesValidationErrorOverStaleStatus() {
        let now = Date(timeIntervalSince1970: 20_000)
        let errors = [
            "Climeter usage exporter needs an update.",
            "Claude usage file is invalid."
        ]

        for error in errors {
            let presentation = ClaudeProfileCardPresentation.make(
                usageSource: .statusLineFile,
                credentialSource: .selfOwned,
                hasUsageData: true,
                errorMessage: error,
                lastSuccessAt: now.addingTimeInterval(-601),
                isStale: true,
                currentTime: now
            )

            XCTAssertNil(presentation.staleAge)
            XCTAssertEqual(presentation.rows, [.usage, .error(error)])
        }
    }

    @MainActor
    func test_profileCardRendersOneLineStaleStatusWithoutRetryControl() throws {
        let now = Date(timeIntervalSince1970: 20_000)
        let expectedStatus = "Updated 4h 6m ago — rate limited, retrying"
        XCTAssertEqual(
            ClaudeStalePresentation.waitingMessage(
                usageSource: .keychainManual,
                credentialSource: .cliSynced,
                isStale: true,
                lastSuccessAt: now.addingTimeInterval(-(4 * 3_600 + 6 * 60)),
                currentTime: now,
                errorMessage: "Rate limited — retrying soon"
            ),
            expectedStatus
        )

        let card = ProfileCard(
            profile: Profile(name: "Claude", credentialSource: .cliSynced),
            usageSource: .keychainManual,
            usageData: UsageData(
                fiveHour: UsageWindow(utilization: 5, resetsAt: now.addingTimeInterval(-60)),
                sevenDay: UsageWindow(utilization: 80, resetsAt: now.addingTimeInterval(48 * 3_600))
            ),
            errorMessage: "Rate limited — retrying soon",
            lastSuccessAt: now.addingTimeInterval(-(4 * 3_600 + 6 * 60)),
            isStale: true,
            isCLIActive: false,
            showProfileName: false,
            currentTime: now
        )
        .padding(10)
        .frame(width: 260)

        let image = try renderedImage(from: card)
        let observations = try recognizedText(in: image)
        let recognizedStrings = observations.map(\.string)
        let tokens = recognizedStrings.flatMap(recognizedTokens)

        XCTAssertTrue(tokens.contains("Claude"), "Rendered card text: \(recognizedStrings)")

        let expectedTokens = recognizedTokens(in: expectedStatus)
        let status = try XCTUnwrap(observations.first {
            recognizedTokens(in: $0.string) == expectedTokens
        }, "Rendered card text: \(recognizedStrings)")

        var tokenMidpoints: [CGFloat] = []
        var searchStart = status.string.startIndex
        for token in expectedTokens {
            let searchRange = searchStart..<status.string.endIndex
            let range = try XCTUnwrap(status.string.range(of: token, range: searchRange))
            let box = try XCTUnwrap(try status.boundingBox(for: range))
            tokenMidpoints.append(box.boundingBox.midY)
            searchStart = range.upperBound
        }

        let baselineSpread = try XCTUnwrap(tokenMidpoints.max()) - XCTUnwrap(tokenMidpoints.min())
        XCTAssertLessThanOrEqual(baselineSpread, 0.01)

        let calibration = VStack(alignment: .leading, spacing: 8) {
            Text("Calibration")
            Button("Retry") {}
                .font(.system(size: 10, weight: .medium))
                .controlSize(.small)
                .buttonStyle(.borderless)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(10)
        .frame(width: 260)
        let calibrationFooter = try bottomCrop(of: hostedBitmap(from: calibration))
        let calibrationStrings = try recognizedText(in: calibrationFooter, maximumCandidates: 10).map(\.string)
        XCTAssertTrue(
            calibrationStrings.flatMap(recognizedTokens).contains("Retry"),
            "Hosted calibration footer text: \(calibrationStrings)"
        )

        let hostedFooter = try bottomCrop(of: hostedBitmap(from: card))
        let hostedFooterStrings = try recognizedText(in: hostedFooter).map(\.string)
        XCTAssertTrue(
            hostedFooterStrings.contains { recognizedTokens(in: $0) == expectedTokens },
            "Hosted production footer text: \(hostedFooterStrings)"
        )
        let hostedFooterCandidates = try recognizedText(in: hostedFooter, maximumCandidates: 10).map(\.string)
        XCTAssertFalse(
            hostedFooterCandidates.flatMap(recognizedTokens).contains("Retry"),
            "Hosted production footer text candidates: \(hostedFooterCandidates)"
        )
    }

    @MainActor
    func test_profileCardRendersStatusLineFileErrorBelowLastGoodUsage() throws {
        let now = Date(timeIntervalSince1970: 20_000)
        let errors = [
            "Climeter usage exporter needs an update.",
            "Claude usage file is invalid."
        ]

        for error in errors {
            let card = ProfileCard(
                profile: Profile(name: "Claude", credentialSource: .selfOwned),
                usageSource: .statusLineFile,
                usageData: UsageData(
                    fiveHour: UsageWindow(utilization: 5, resetsAt: now.addingTimeInterval(3_600)),
                    sevenDay: UsageWindow(utilization: 80, resetsAt: now.addingTimeInterval(48 * 3_600))
                ),
                errorMessage: error,
                lastSuccessAt: now.addingTimeInterval(-601),
                isStale: true,
                isCLIActive: false,
                showProfileName: false,
                currentTime: now
            )
            .padding(10)
            .frame(width: 260)

            let recognizedStrings = try recognizedText(in: renderedImage(from: card)).map(\.string)
            let recognized = recognizedStrings.flatMap(recognizedTokens)
            let normalized = recognized.map { $0.lowercased() }

            XCTAssertTrue(recognized.contains("Session"), "Rendered card text: \(recognizedStrings)")
            XCTAssertTrue(recognized.contains("Week"), "Rendered card text: \(recognizedStrings)")
            for token in recognizedTokens(in: error) {
                XCTAssertTrue(
                    recognized.contains(token),
                    "Missing \(token) in rendered card text: \(recognizedStrings)"
                )
            }
            XCTAssertFalse(
                normalized.contains("waiting"),
                "Rendered card text: \(recognizedStrings)"
            )
            XCTAssertFalse(
                normalized.contains("stale"),
                "Rendered card text: \(recognizedStrings)"
            )
        }
    }

    func test_fileLogUsesTemporaryDirectoryUnderXCTest() {
        let home = URL(fileURLWithPath: "/Users/test")
        let temp = URL(fileURLWithPath: "/tmp")

        XCTAssertEqual(
            FileLog.logsDirectory(
                homeDirectory: home,
                temporaryDirectory: temp,
                environment: ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"]
            ).path,
            "/tmp/ClimeterTests/Logs"
        )

        XCTAssertEqual(
            FileLog.logsDirectory(
                homeDirectory: home,
                temporaryDirectory: temp,
                environment: [:]
            ).path,
            "/Users/test/Library/Logs/Climeter"
        )
    }
}

final class UsageWindowExpiryTests: XCTestCase {
    func test_menuBarFallsBackToWeekWhenSessionMissingOrExpired() {
        let now = Date(timeIntervalSince1970: 1_797_476_000)
        let week = UsageWindow(utilization: 45, resetsAt: now.addingTimeInterval(3600))
        let expiredSession = UsageWindow(utilization: 0, resetsAt: now.addingTimeInterval(-60))
        let activeSession = UsageWindow(utilization: 12, resetsAt: now.addingTimeInterval(60))

        XCTAssertEqual(UsageData(fiveHour: nil, sevenDay: week).menuBarWindow(at: now).utilization, 45)
        XCTAssertEqual(UsageData(fiveHour: expiredSession, sevenDay: week).menuBarWindow(at: now).utilization, 45)
        XCTAssertEqual(UsageData(fiveHour: activeSession, sevenDay: week).menuBarWindow(at: now).utilization, 12)
    }

    func test_expiredWindowReadsAsEmptyUntilProviderReportsNewOne() {
        let now = Date(timeIntervalSince1970: 1_797_476_000)
        let expired = UsageWindow(utilization: 80, resetsAt: now.addingTimeInterval(-60))
        let active = UsageWindow(utilization: 80, resetsAt: now.addingTimeInterval(60))

        XCTAssertEqual(expired.current(at: now).utilization, 0)
        XCTAssertNil(expired.current(at: now).resetsAt)
        XCTAssertEqual(active.current(at: now).utilization, 80)
    }
}
