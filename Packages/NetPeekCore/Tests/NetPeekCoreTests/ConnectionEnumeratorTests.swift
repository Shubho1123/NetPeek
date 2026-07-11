import Testing
import Darwin
@testable import NetPeekCore

@Suite("ConnectionEnumerator (libproc)")
struct ConnectionEnumeratorTests {

    @Test("finds our own live loopback TCP connection")
    func findsOwnLoopbackConnection() throws {
        let connection = try LoopbackConnection()
        defer { connection.close() }

        let connections = try ConnectionEnumerator.connections(for: getpid())
        #expect(!connections.isEmpty)

        // Client side: remote endpoint is 127.0.0.1:<serverPort>.
        let clientSide = connections.first {
            $0.transport == .tcp
                && $0.remoteAddress == "127.0.0.1"
                && $0.remotePort == connection.serverPort
        }
        #expect(clientSide != nil, "client connection to :\(connection.serverPort) not found")

        // Accepted side: local endpoint is 127.0.0.1:<serverPort>.
        let serverSide = connections.first {
            $0.transport == .tcp
                && $0.localAddress == "127.0.0.1"
                && $0.localPort == connection.serverPort
                && $0.remotePort != 0
        }
        #expect(serverSide != nil, "accepted connection on :\(connection.serverPort) not found")
    }
}
