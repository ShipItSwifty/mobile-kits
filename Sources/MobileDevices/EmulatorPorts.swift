import Foundation
import MobileCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// A console port held for one emulator, so no other start on this host picks it.
///
/// `adb devices` does not list an emulator that is still starting, so two starts moments apart would
/// otherwise choose the same port. The kernel drops the lock when the holding process ends.
final class EmulatorPortReservation: Sendable {
    let port: Int
    private let descriptor: Int32

    /// `nil` when another start holds the port.
    init?(port: Int, directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = open(directory.appendingPathComponent("\(port).lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard file >= 0 else { return nil }
        guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
            close(file)
            return nil
        }
        self.port = port
        self.descriptor = file
    }

    deinit {
        // Unlocked explicitly: a child process being spawned right now can still hold a copy of the descriptor.
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}

/// The console ports emulators may use on this host.
struct EmulatorPorts: Sendable {
    /// Even ports the emulator accepts (`emulator -help-port`); adb uses the odd port above each.
    static let range = stride(from: 5554, through: 5584, by: 2)

    /// Where reservations live. It is per user and separate from the device claims.
    var directory: URL
    /// Whether something already listens on a console port or its adb port.
    var isInUse: @Sendable (Int) -> Bool

    static let system = EmulatorPorts(
        directory: FileManager.default.temporaryDirectory.appendingPathComponent("mobile-kits-emulator-ports", isDirectory: true),
        isInUse: { isListening($0) || isListening($0 + 1) })

    /// Reserves the first port that is not in `used`, not listening, and not held by another start.
    func reserve(excluding used: Set<Int>) throws -> EmulatorPortReservation {
        for port in Self.range where !used.contains(port) && !isInUse(port) {
            if let reservation = EmulatorPortReservation(port: port, directory: directory) { return reservation }
        }
        throw MobileKitError.invalidRequest("No free emulator console port between 5554 and 5584")
    }

    /// Whether a TCP connection to `port` on the loopback interface is accepted.
    static func isListening(_ port: Int) -> Bool {
        guard let number = in_port_t(exactly: port) else { return false }
        #if canImport(Darwin)
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = number.bigEndian
        address.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }
}
