import Foundation
import NapboxCore
import NapboxProtocol
import Testing
@testable import NapboxRuntime

@Suite(.timeLimit(.minutes(1))) struct LineStreamTests {
    /// 一条连接的两头：napboxd 读的这头，和虚拟机写的那头
    private func connection() throws -> (host: FileHandle, guest: FileHandle) {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.EIO) }
        // 对端关了再写时报错，不要用信号结束测试进程
        var on: Int32 = 1
        setsockopt(fds[1], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        // 对端的读最多等 5 秒：napboxd 这头该关没关时算失败，不把整组测试卡住
        var limit = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fds[1], SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        return (FileHandle(fileDescriptor: fds[0]), FileHandle(fileDescriptor: fds[1], closeOnDealloc: true))
    }

    @Test func 别的连接一直没有数据时照样读得到_对端写多少都不堵() async throws {
        let quiet = try connection(), busy = try connection()
        let waiting = Task { for await _ in LineStream.lines(quiet.host) {} }
        // 让没有数据的那条先开始等
        try await Task.sleep(for: .milliseconds(200))

        // 远超过一条连接的缓冲（约 8KB）：没人读的话写不完
        let sent = (0..<400).map { "\($0) " + String(repeating: "x", count: 150) }
        let writer = Task {
            try await Blocking.run { () throws(NapboxError) in
                do { for line in sent { try busy.guest.write(contentsOf: Data((line + "\n").utf8)) } } catch {
                    throw NapboxError(.internalError, "\(error)")
                }
            }
            try busy.guest.close()
        }
        // 有时限：读不到时断开两条连接，两边都结束，算失败，不把整组测试卡住
        let received = Task { await LineStream.lines(busy.host).reduce(into: [String]()) { $0.append($1) } }
        let ends = [quiet.guest.fileDescriptor, busy.guest.fileDescriptor]
        let limit = Task {
            try await Task.sleep(for: .seconds(10))
            for end in ends { shutdown(end, SHUT_RDWR) }
        }
        #expect(await received.value.count == sent.count)
        limit.cancel()
        try await writer.value
        #expect(await received.value == sent)

        waiting.cancel()
        await waiting.value
    }

    @Test func 一行分几次到_拼起来再给_最后没写完的一行不给() async throws {
        let (host, guest) = try connection()
        let received = Task { await LineStream.lines(host).reduce(into: [String]()) { $0.append($1) } }
        for part in ["{\"service\":\"数", "据库\"}\n第二行\n第", "三行"] {
            try guest.write(contentsOf: Data(part.utf8))
            try await Task.sleep(for: .milliseconds(50))
        }
        try guest.close()
        #expect(await received.value == ["{\"service\":\"数据库\"}", "第二行"])
    }

    @Test func 不再读了就关掉连接() async throws {
        let (host, guest) = try connection()
        let reading = Task { for await _ in LineStream.lines(host) {} }
        try await Task.sleep(for: .milliseconds(100))
        reading.cancel()
        await reading.value
        // 这头关了，对端读到结束
        let end = try await Blocking.run { () throws(NapboxError) -> Int in
            var byte: UInt8 = 0
            return read(guest.fileDescriptor, &byte, 1)
        }
        #expect(end == 0)
    }
}
