import SimctlShared
import XCTest

@testable import SimctlCLI

internal final class SimctlCommandTests: XCTestCase {
  private let device = UUID()
  private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  /// Stands in for `xcrun`: prints every argument followed by a NUL byte, then its standard input.
  private var recorder: URL { directory.appendingPathComponent("recorder") }
  private var marker: URL { directory.appendingPathComponent("marker") }
  /// Creates the marker file if any shell reads it.
  private var hostile: String {
    "x'; touch \(marker.path); echo \"$(touch \(marker.path))\" `touch \(marker.path)` > \(marker.path)"
  }

  override func setUpWithError() throws {
    try super.setUpWithError()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try writeScript("for argument in \"$@\"; do printf '%s\\0' \"$argument\"; done\ncat", to: recorder)
  }

  override func tearDownWithError() throws {
    try FileManager.default.removeItem(at: directory)
    try super.tearDownWithError()
  }

  func testDeviceNameWithShellMetacharactersIsOneArgument() throws {
    let received = try received(.simctlRename(device: device, to: hostile))

    XCTAssertEqual(received.arguments, ["simctl", "rename", device.uuidString, hostile])
    assertNothingWasExecuted()
  }

  func testURLWithShellMetacharactersIsOneArgument() throws {
    let url = try XCTUnwrap(URL(string: "https://example.com/?a=1&b=$(id);touch$IFS$9marker"))

    let received = try received(.simctlOpen(url: url, on: device))

    XCTAssertEqual(received.arguments, ["simctl", "openurl", device.uuidString, url.absoluteString])
  }

  func testPushFilePathWithSpacesAndMetacharactersIsOneArgument() throws {
    let file = URL(fileURLWithPath: "/tmp/push payload; echo.apns")

    let received = try received(.simctlPush(to: device, pushContent: .file(file), bundleIdentifier: "com.example.app"))

    XCTAssertEqual(received.arguments, ["simctl", "push", device.uuidString, "com.example.app", file.path])
  }

  func testPushPayloadArrivesUnchangedOnStandardInput() throws {
    let payload = "{\"aps\":{\"alert\":\"it's \(hostile.replacingOccurrences(of: "\"", with: "\\\""))\"}}\n{}"

    let received = try received(.simctlPush(to: device, pushContent: .jsonPayload(Data(payload.utf8))))

    XCTAssertEqual(received.arguments, ["simctl", "push", device.uuidString, "-"])
    XCTAssertEqual(received.input, payload)
    assertNothingWasExecuted()
  }

  func testIdentifiersWithShellMetacharactersArePassedOnAsText() {
    for command in commandsTaking(identifier: hostile) {
      XCTAssertEqual(command.arguments.filter { $0 == hostile }.count, 1)
      XCTAssertNoThrow(try command.run(executable: recorder))
    }
    assertNothingWasExecuted()
  }

  func testEveryCommandRefusesAnIdentifierThatLooksLikeAnOption() {
    for command in commandsTaking(identifier: "--help") {
      XCTAssertThrowsError(try command.run(executable: recorder), "\(command.arguments)") { error in
        XCTAssertEqual(error as? SimctlCommand.Failure, .rejectedIdentifier("--help"))
      }
    }
  }

  func testEmptyAndDashLeadingIdentifiersAreNotAcceptable() {
    // The last one is a single Swift character, but `simctl` sees a leading dash.
    for identifier in ["", "-", "--help", "-\u{301}"] {
      XCTAssertFalse(SimctlCommand.isAcceptableIdentifier(identifier), identifier)
    }
  }

  func testCommonIdentifiersAreAccepted() {
    let identifiers = [
      "com.apple.Preferences",
      "com.example.my-app",
      "com.example.my_app",
      "com.example.App2.UITests.xctrunner",
      "group.com.example.shared",
      "app",
      "data",
      "groups"
    ]

    for identifier in identifiers {
      XCTAssertTrue(SimctlCommand.isAcceptableIdentifier(identifier), identifier)
    }
  }

  func testMissingOrEmptyBundleIdentifierIsLeftOut() {
    for bundleIdentifier in [nil, ""] {
      let command = SimctlCommand.simctlPrivacy(.reset, permissionsFor: .all, on: device, bundleIdentifier: bundleIdentifier)

      XCTAssertEqual(command.arguments, ["simctl", "privacy", device.uuidString, "reset", "all"])
    }
  }

  func testNulByteIsAnErrorInsteadOfACrash() {
    let command = SimctlCommand.simctlRename(device: device, to: "before\u{0}after")

    XCTAssertThrowsError(try command.run(executable: recorder)) { error in
      XCTAssertEqual(error as? SimctlCommand.Failure, .nulByte)
    }
  }

  func testFailureReportsStatusAndStandardError() throws {
    let failing = try script("echo 'Invalid device' >&2\nexit 3")

    XCTAssertThrowsError(try SimctlCommand.simctlErase(device: device).run(executable: failing)) { error in
      XCTAssertEqual(error as? SimctlCommand.Failure, .exited(status: 3, message: "Invalid device\n"))
    }
  }

  func testLargeOutputOnBothStreamsDoesNotBlock() throws {
    let noisy = try script("head -c 300000 /dev/zero >&2\nhead -c 300000 /dev/zero")

    XCTAssertEqual(try SimctlCommand.simctlErase(device: device).run(executable: noisy).utf8.count, 300_000)
  }

  // MARK: - Helpers

  /// One of each command that takes a bundle or app group identifier.
  private func commandsTaking(identifier: String) -> [SimctlCommand] {
    [
      .simctlTerminateApp(device: device, appBundleIdentifier: identifier),
      .simctlUninstallApp(device: device, appBundleIdentifier: identifier),
      .simctlPrivacy(.grant, permissionsFor: .photos, on: device, bundleIdentifier: identifier),
      .simctlPush(to: device, pushContent: .jsonPayload(Data()), bundleIdentifier: identifier),
      .simctlGetAppContainer(device: device, appBundleIdentifier: "com.example.app", container: .groupIdentifier(identifier))
    ]
  }

  private func script(_ body: String) throws -> URL {
    let url = directory.appendingPathComponent(UUID().uuidString)
    try writeScript(body, to: url)
    return url
  }

  private func writeScript(_ body: String, to url: URL) throws {
    try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
  }

  private func received(_ command: SimctlCommand) throws -> (arguments: [String], input: String) {
    var parts = try command.run(executable: recorder).components(separatedBy: "\u{0}")
    let input = parts.removeLast()
    return (parts, input)
  }

  private func assertNothingWasExecuted(file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "a shell ran a value", file: file, line: line)
  }
}
