import Foundation
import NapboxCore
import Testing
@testable import NapboxRuntime

@Suite struct SourceEventForwarderTests {
    /// 假的网络小容器（guard/notify.go）：一行一批通知，每批回一行结果（先按 replies 的顺序，用完了回成功），收到的都记下
    private final class FakeGuard: @unchecked Sendable {
        private let lock = NSLock()
        private var batches: [[SourceNotification]] = []
        private var replies: [String]
        let host: FileHandle

        init(replies first: [String] = []) throws {
            replies = first
            var fds: [Int32] = [0, 0]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.EIO) }
            host = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
            let guardSide = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
            Thread.detachNewThread { [self] in
                var buffer = Data()
                while true {
                    let chunk = guardSide.availableData
                    if chunk.isEmpty { return }
                    buffer.append(chunk)
                    while let end = buffer.firstIndex(of: 0x0A) {
                        let line = buffer[buffer.startIndex..<end]
                        buffer.removeSubrange(buffer.startIndex...end)
                        let items = (try? JSONDecoder().decode([SourceNotification].self, from: line)) ?? []
                        let reply = lock.withLock {
                            batches.append(items)
                            return replies.isEmpty ? "{\"failed\":0}" : replies.removeFirst()
                        }
                        guardSide.write(Data((reply + "\n").utf8))
                    }
                }
            }
        }

        var received: [SourceNotification] { lock.withLock { batches.flatMap { $0 } } }
    }

    private final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String?] = []
        func add(_ value: String?) { lock.withLock { values.append(value) } }
        var all: [String?] { lock.withLock { values } }
    }

    private func directory(_ subdirectories: [String] = []) throws -> String {
        let root = realDirectory(FileManager.default.temporaryDirectory.appendingPathComponent("nbx-forward-\(UUID().uuidString)").path)
        for sub in [""] + subdirectories {
            try FileManager.default.createDirectory(atPath: "\(root)/\(sub)", withIntermediateDirectories: true)
        }
        return root
    }

    private func write(_ path: String, modified: Date? = nil) throws {
        try Data(UUID().uuidString.utf8).write(to: URL(fileURLWithPath: path))
        if let modified { try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: path) }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
    }

    /// FSEvents 说丢了事件：重扫只补发开始听以后改过的（新改的文件，有增删的根目录发信号），早就改好的不发
    @Test func rescanResendsWhatChangedSinceListeningStarted() async throws {
        let root = try directory(["sub"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let longAgo = Date(timeIntervalSince1970: 1_000_000_000)
        try write("\(root)/sub/old.ts", modified: longAgo)
        try FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: "\(root)/sub")

        let fake = try FakeGuard()
        let reports = Reports()
        let forwarder = SourceEventForwarder(
            environment: "test", mounts: [SourceMount(hostRoot: root, guardRoot: "/napbox-src/0")],
            dial: { fake.host }, refresh: {}, report: { reports.add($0) }
        )
        defer { Task { await forwarder.close() } }
        // 开始听以后改的：事件被系统丢了，平常的那一路没收到
        try write("\(root)/new.ts")

        // 隔开 1 秒以上（重扫往前多留 1 秒），第二次重扫的窗口才把这次之前改的排除在外
        try await Task.sleep(for: .milliseconds(1100))
        await forwarder.rescan([root])
        try await waitUntil { !fake.received.isEmpty }
        #expect(fake.received.map(\.path).sorted() == ["/napbox-src/0", "/napbox-src/0/new.ts"])
        #expect(reports.all.last == .some(nil))

        // 扫过全部挂载以后再丢：只找这次以后改的，上一轮发过的不再发（根目录也不再发信号）。
        // 最后平常的一路来一个修改时间很早的文件，重扫找不到它，收到它就说明前面的重扫已经做完
        try write("\(root)/sub/marker.ts", modified: longAgo)
        try FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: "\(root)/sub")
        await forwarder.rescan([root])
        await forwarder.add(["\(root)/sub/marker.ts"])
        try await waitUntil { fake.received.count > 2 }
        #expect(fake.received.dropFirst(2).map(\.path) == ["/napbox-src/0/sub/marker.ts"])
    }

    /// 丢事件只报在一个挂载的子目录上：只扫那里，时间不往后推，之后扫全部时别的挂载在这段时间改的还找得到
    @Test func partialRescanKeepsTheWindowForTheOtherMounts() async throws {
        let a = try directory(["sub"]), b = try directory()
        defer { for root in [a, b] { try? FileManager.default.removeItem(atPath: root) } }
        let fake = try FakeGuard()
        let forwarder = SourceEventForwarder(
            environment: "test",
            mounts: [SourceMount(hostRoot: a, guardRoot: "/napbox-src/0"), SourceMount(hostRoot: b, guardRoot: "/napbox-src/1")],
            dial: { fake.host }, refresh: {}, report: { _ in }
        )
        defer { Task { await forwarder.close() } }
        try write("\(b)/lost.ts", modified: Date())
        try write("\(a)/sub/x.ts")

        // 隔开 1 秒以上：时间要是推到这次扫的时候，lost.ts 就在窗口外了
        try await Task.sleep(for: .milliseconds(1100))
        await forwarder.rescan(["\(a)/sub"])
        try await waitUntil { !fake.received.isEmpty }
        #expect(fake.received.map(\.path) == ["/napbox-src/0/sub", "/napbox-src/0/sub/x.ts"])

        await forwarder.rescan(["/"])
        try await waitUntil { fake.received.contains { $0.path == "/napbox-src/1/lost.ts" } }
        #expect(fake.received.contains { $0.path == "/napbox-src/1/lost.ts" })
    }

    /// 网络小容器报有通知没发成：原因交出去（进 status 的 watchError），下一批发成了就清掉
    @Test func guardFailureIsReportedUntilTheNextBatchGoesThrough() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let fake = try FakeGuard(replies: ["{\"failed\":1,\"first\":\"/napbox-src/0/a.ts: input/output error\"}"])
        let reports = Reports()
        let forwarder = SourceEventForwarder(
            environment: "test", mounts: [SourceMount(hostRoot: root, guardRoot: "/napbox-src/0")],
            dial: { fake.host }, refresh: {}, report: { reports.add($0) }
        )
        defer { Task { await forwarder.close() } }

        try write("\(root)/a.ts")
        await forwarder.add(["\(root)/a.ts"])
        try await waitUntil { !reports.all.isEmpty }
        #expect(reports.all == ["有 1 条没发出去，第一条：/napbox-src/0/a.ts: input/output error"])

        try write("\(root)/b.ts")
        await forwarder.add(["\(root)/b.ts"])
        try await waitUntil { reports.all.count > 1 }
        #expect(reports.all.last == .some(nil))
    }
}

/// 网络小容器要挂的目录和宿主机上要听的路径分开：挂单个文件时共享它所在的目录，但只听这个文件
@Suite struct GuardSourcesTests {
    @Test func singleFileMountIsWatchedAloneNotItsDirectory() throws {
        let fm = FileManager.default
        let dir = realDirectory(fm.temporaryDirectory.appending(path: "nbx-sources-\(UUID().uuidString)").path)
        try fm.createDirectory(atPath: "\(dir)/src", withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: dir) }
        try Data("{}".utf8).write(to: URL(fileURLWithPath: "\(dir)/tsconfig.json"))
        let file = URL(fileURLWithPath: "\(dir)/compose.yaml")
        try Data("""
        services:
          web: {image: alpine, volumes: ["./src:/app/src"]}
          api: {image: alpine, volumes: ["./tsconfig.json:/app/tsconfig.json"]}
        """.utf8).write(to: file)
        let project = try ComposeLoader.load(ComposeInput(files: [file], callerEnvironment: [:], profiles: []))

        let sources = GuardContainer.sources(project)
        #expect(sources.directories == [dir, "\(dir)/src"])
        #expect(sources.watchPaths == ["\(dir)/src", "\(dir)/tsconfig.json"])
    }
}
