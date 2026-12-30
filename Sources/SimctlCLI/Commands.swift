//
//  Commands.swift
//
//
//  Created by Christian Treffs on 17.03.20.
//

import Foundation
import SimctlShared

/// One `xcrun simctl` invocation.
///
/// Every element of `arguments` reaches `simctl` as exactly one argument. No shell is involved,
/// so values received in a request are never interpreted as commands.
internal struct SimctlCommand {
  enum Failure: LocalizedError, Equatable {
    case nulByte
    case rejectedIdentifier(String)
    case exited(status: Int32, message: String)

    var errorDescription: String? {
      switch self {
      case .nulByte:
        return "Request values must not contain a NUL byte."
      case let .rejectedIdentifier(identifier):
        return "Rejected identifier: \(identifier)"
      case let .exited(status, message):
        return "simctl exited with status \(status): \(message)"
      }
    }
  }

  static let xcrun = URL(fileURLWithPath: "/usr/bin/xcrun")

  /// The arguments for `xcrun`, starting with `simctl`.
  let arguments: [String]
  /// What `simctl` reads when an argument is `-`.
  let standardInput: Data?
  /// Request values that name an app or an app group.
  let identifiers: [String]

  private init(_ subcommand: String,
               on device: UUID,
               operands: [String] = [],
               identifiers: [String] = [],
               standardInput: Data? = nil) {
    self.arguments = ["simctl"] + Self.deviceSet(for: device) + [subcommand, device.uuidString] + operands
    self.identifiers = identifiers
    self.standardInput = standardInput
  }

  /// Clones made by parallel testing live in their own device set, one folder per UDID.
  ///
  /// The folder is checked instead of `simctl list`: a listing can fail while simulators are being
  /// cloned or shut down, and one failed lookup must never stop the server for the tests that follow.
  /// An unknown UDID is passed to `simctl`, which reports it as an error for that request only.
  private static func deviceSet(for device: UUID) -> [String] {
    let clone = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Developer/XCTestDevices")
      .appendingPathComponent(device.uuidString)
    return FileManager.default.fileExists(atPath: clone.path) ? ["--set", "testing"] : []
  }

  /// An optional operand: left out entirely when there is no value, never passed as an empty argument.
  private static func present(_ value: String?) -> [String] {
    guard let value = value, !value.isEmpty else {
      return []
    }
    return [value]
  }

  /// Whether a request value may be passed to `simctl` as a bundle or app group identifier.
  ///
  /// Refuses only what `simctl` could read as something else: an empty value, and one starting with `-`,
  /// which looks like an option or standard input. Other characters are allowed, so that no app with an
  /// unusual identifier is locked out. The first byte is compared, because that is what `simctl` sees.
  static func isAcceptableIdentifier(_ identifier: String) -> Bool {
    guard let first = identifier.utf8.first else {
      return false
    }
    return first != UInt8(ascii: "-")
  }

  /// Run the command and wait for it to finish.
  /// - Parameter executable: the program receiving `arguments`; tests replace it.
  /// - Returns: standard output without its trailing newline.
  func run(executable: URL = SimctlCommand.xcrun) throws -> String {
    // `Process` raises an Objective-C exception on a NUL byte, which would end the server.
    guard !arguments.contains(where: { $0.utf8.contains(0) }) else {
      throw Failure.nulByte
    }
    if let rejected = identifiers.first(where: { !Self.isAcceptableIdentifier($0) }) {
      throw Failure.rejectedIdentifier(rejected)
    }

    let process = Process()
    process.executableURL = executable
    process.arguments = arguments

    // The payload goes through a file, not a pipe: writing to a pipe after `simctl` has exited
    // raises SIGPIPE, which would end the server.
    let inputFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: inputFile) }
    if let standardInput = standardInput {
      try standardInput.write(to: inputFile)
      process.standardInput = try FileHandle(forReadingFrom: inputFile)
    } else {
      process.standardInput = FileHandle.nullDevice
    }

    let outputPipe = Pipe()
    let errorPipe = Pipe()
    process.standardOutput = outputPipe
    process.standardError = errorPipe
    try process.run()

    // Both pipes are drained at the same time, so that a full one cannot block `simctl`.
    var errorData = Data()
    let errorRead = DispatchGroup()
    DispatchQueue.global().async(group: errorRead) {
      errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
    }
    let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
    errorRead.wait()
    process.waitUntilExit()

    guard process.terminationStatus == 0 else {
      throw Failure.exited(status: process.terminationStatus, message: String(decoding: errorData, as: UTF8.self))
    }

    let output = String(decoding: outputData, as: UTF8.self)
    return output.hasSuffix("\n") ? String(output.dropLast()) : output
  }
}

extension SimctlCommand {
  static func simctlBoot(device: UUID) -> SimctlCommand {
    SimctlCommand("boot", on: device)
  }

  static func simctlShutdown(device: UUID) -> SimctlCommand {
    SimctlCommand("shutdown", on: device)
  }

  static func simctlOpen(url: URL, on device: UUID) -> SimctlCommand {
    SimctlCommand("openurl", on: device, operands: [url.absoluteString])
  }

  /// Usage: simctl ui <device> <option> [<arguments>]
  static func simctlSetUI(appearance: DeviceAppearance, on device: UUID) -> SimctlCommand {
    SimctlCommand("ui", on: device, operands: ["appearance", appearance.rawValue])
  }

  /// Usage: simctl push <device> [<bundle identifier>] (<json file> | -)
  static func simctlPush(to device: UUID, pushContent: PushNotificationContent, bundleIdentifier: String? = nil) -> SimctlCommand {
    let bundle = present(bundleIdentifier)
    switch pushContent {
    case let .file(url):
      return SimctlCommand("push", on: device, operands: bundle + [url.path], identifiers: bundle)

    case let .jsonPayload(data):
      return SimctlCommand("push", on: device, operands: bundle + ["-"], identifiers: bundle, standardInput: data)
    }
  }

  /// Usage: simctl privacy <device> <action> <service> [<bundle identifier>]
  static func simctlPrivacy(_ action: PrivacyAction, permissionsFor service: PrivacyService, on device: UUID, bundleIdentifier: String?) -> SimctlCommand {
    let bundle = present(bundleIdentifier)
    return SimctlCommand("privacy", on: device, operands: [action.rawValue, service.rawValue] + bundle, identifiers: bundle)
  }

  /// Rename a device.
  ///
  /// Usage: simctl rename <device> <name>
  ///
  /// - Parameters:
  ///   - device: The device Udid
  ///   - name: The new name
  static func simctlRename(device: UUID, to name: String) -> SimctlCommand {
    SimctlCommand("rename", on: device, operands: [name])
  }

  /// Terminate an application by identifier on a device.
  ///
  /// Usage: simctl terminate <device> <app bundle identifier>
  ///
  /// - Parameters:
  ///   - device: The device Udid
  ///   - appBundleIdentifier: App bundle identifier of the app to terminate.
  static func simctlTerminateApp(device: UUID, appBundleIdentifier: String) -> SimctlCommand {
    SimctlCommand("terminate", on: device, operands: [appBundleIdentifier], identifiers: [appBundleIdentifier])
  }

  static func simctlErase(device: UUID) -> SimctlCommand {
    SimctlCommand("erase", on: device)
  }

  static func simctlEraseKeychain(device: UUID) -> SimctlCommand {
    SimctlCommand("keychain", on: device, operands: ["reset"])
  }

  /// Trigger iCloud sync on a device.
  ///
  /// Usage: simctl icloud_sync <device>
  ///
  /// - Parameter device: The device Udid
  static func simctlTriggerICloudSync(device: UUID) -> SimctlCommand {
    SimctlCommand("icloud_sync", on: device)
  }

  /// Uninstall an app from a device.
  ///
  /// Usage: simctl uninstall <device> <app bundle identifier>
  ///
  /// - Parameters:
  ///   - device: The device Udid
  ///   - appBundleIdentifier: App bundle identifier of the app to uninstall.
  static func simctlUninstallApp(device: UUID, appBundleIdentifier: String) -> SimctlCommand {
    SimctlCommand("uninstall", on: device, operands: [appBundleIdentifier], identifiers: [appBundleIdentifier])
  }

  /// Install an xcappdata package to a device, replacing the current contents of the container.
  ///
  /// Usage: simctl install_app_data <device> <path to xcappdata package>
  /// This will replace the current contents of the container. If the app is currently running it will be terminated before the container is replaced.
  static func simctlInstallAppData(device: UUID, appData: URL) -> SimctlCommand {
    SimctlCommand("install_app_data", on: device, operands: [appData.path])
  }

  /// Print the path of the installed app's container
  ///
  /// Usage: simctl get_app_container <device> <app bundle identifier> [<container>]
  ///
  /// container   Optionally specify the container. Defaults to app.
  ///     app                 The .app bundle
  ///     data                The application's data container
  ///     groups              The App Group containers
  ///     <group identifier>  A specific App Group container
  static func simctlGetAppContainer(device: UUID, appBundleIdentifier: String, container: AppContainer? = nil) -> SimctlCommand {
    let operands = [appBundleIdentifier] + present(container?.container)
    return SimctlCommand("get_app_container", on: device, operands: operands, identifiers: operands)
  }
}

internal enum ListFilterType: String {
  case devices
  case devicetypes
  case runtimes
  case pairs
  case noFilter = ""
}
