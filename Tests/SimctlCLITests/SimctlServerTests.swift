import Darwin
import SimctlShared
import XCTest

@testable import SimctlCLI

internal final class SimctlServerTests: XCTestCase {
  private let server = SimctlServer()
  private var port: UInt16 = 0

  override func setUpWithError() throws {
    try super.setUpWithError()
    server.onRename { _, _, name in .success(name) }
    port = try freePort()
    try server.listen(on: port)
  }

  override func tearDownWithError() throws {
    server.stop()
    try super.tearDownWithError()
  }

  func testRoutesAreServedOnBothLoopbackAddressesAndLocalhost() throws {
    for host in ["127.0.0.1", "[::1]", "localhost"] {
      let answered = expectation(description: host)
      var request = URLRequest(url: try XCTUnwrap(URL(string: "http://\(host):\(port)\(ServerPath.renameDevice.rawValue)")))
      request.setValue(UUID().uuidString, forHTTPHeaderField: HeaderFieldKey.deviceUdid.rawValue)
      request.setValue("com.example.app", forHTTPHeaderField: HeaderFieldKey.bundleIdentifier.rawValue)
      request.setValue("name $(id)", forHTTPHeaderField: HeaderFieldKey.deviceName.rawValue)

      let task = URLSession.shared.dataTask(with: request) { data, response, error in
        XCTAssertNil(error, host)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, host)
        XCTAssertEqual(data.map { String(decoding: $0, as: UTF8.self) }, "name $(id)", host)
        answered.fulfill()
      }
      task.resume()
    }

    waitForExpectations(timeout: 10)
  }

  func testServerIsNotReachableOnNetworkAddresses() throws {
    XCTAssertTrue(canConnect(to: "127.0.0.1"))
    XCTAssertTrue(canConnect(to: "::1"))

    let addresses = networkAddresses()
    try XCTSkipIf(addresses.isEmpty, "This machine has no network address to try")
    for address in addresses {
      XCTAssertFalse(canConnect(to: address), "reachable on \(address)")
    }
  }

  // MARK: - Helpers

  private func freePort() throws -> UInt16 {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(descriptor) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
      }
    }
    XCTAssertTrue(bound)
    return UInt16(bigEndian: address.sin_port)
  }

  /// The addresses of this machine that other machines can use.
  private func networkAddresses() -> [String] {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else {
      return []
    }
    defer { freeifaddrs(list) }

    let entries = sequence(first: list) { $0?.pointee.ifa_next }
    return entries.compactMap { entry -> String? in
      guard let interface = entry?.pointee,
            interface.ifa_flags & UInt32(IFF_UP) != 0,
            interface.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
            let address = interface.ifa_addr,
            [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family))
      else {
        return nil
      }
      var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      let status = getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
      return status == 0 ? String(cString: host) : nil
    }
  }

  private func canConnect(to host: String) -> Bool {
    var hints = addrinfo()
    hints.ai_flags = AI_NUMERICHOST
    hints.ai_socktype = SOCK_STREAM
    var result: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, String(port), &hints, &result) == 0, let info = result?.pointee else {
      return false
    }
    defer { freeaddrinfo(result) }

    let descriptor = socket(info.ai_family, info.ai_socktype, info.ai_protocol)
    defer { close(descriptor) }
    _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
    if connect(descriptor, info.ai_addr, info.ai_addrlen) == 0 {
      return true
    }
    guard errno == EINPROGRESS else {
      return false
    }
    var event = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
    var failure: Int32 = 0
    var length = socklen_t(MemoryLayout<Int32>.size)
    return poll(&event, 1, 1000) == 1
      && getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &failure, &length) == 0
      && failure == 0
  }
}
