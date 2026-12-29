// 从一条连接上一行一行地读，每条连接各读各的。
import Foundation

/// 不能用 FileHandle.bytes：它在整个进程共用的一个串行队列里读，一次读到有数据为止。几个环境同时在跑时，一个环境的连接
/// 没有数据，别的环境的连接就都没人读；对端写满约 8KB 后，虚拟机的 vsock 整个堵住，日志、端口转发、执行命令都不走了
/// （DESIGN.md 第 2 节「内存报告没人读」）。这里有数据了才去读，等的时候不占线程。
enum LineStream {
    /// 对端断开、读出错时结束。连接交给它：结束了，或者不再读了（任务取消、跳出循环），由它关掉
    static func lines(_ connection: FileHandle) -> AsyncStream<String> {
        AsyncStream { continuation in
            let descriptor = connection.fileDescriptor
            let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: DispatchQueue(label: "napbox.line-stream"))
            var received = Data()
            source.setEventHandler {
                var buffer = [UInt8](repeating: 0, count: 4096)
                let count = read(descriptor, &buffer, buffer.count)
                if count < 0, errno == EINTR || errno == EAGAIN { return }
                guard count > 0 else {
                    continuation.finish()
                    return
                }
                received.append(contentsOf: buffer[..<count])
                while let end = received.firstIndex(of: 0x0A) {
                    continuation.yield(String(decoding: received[..<end], as: UTF8.self))
                    received = Data(received[(end + 1)...])
                }
            }
            // 停止监听以后才能关：先关的话，这个号可能已经给了别的连接
            source.setCancelHandler { try? connection.close() }
            continuation.onTermination = { _ in source.cancel() }
            source.activate()
        }
    }
}
