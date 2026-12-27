import Foundation
import NapboxRuntime
import Testing

@Suite struct SourceEventStreamTests {
    private final class Record: @unchecked Sendable {
        private let lock = NSLock()
        private var droppedPaths: [String] = []
        private var changedCount = 0

        func changed(_ paths: [String]) { lock.withLock { changedCount += paths.count } }
        func dropped(_ paths: [String]) { lock.withLock { droppedPaths += paths } }
        var snapshot: (dropped: [String], changed: Int) { lock.withLock { (droppedPaths, changedCount) } }
    }

    /// 真的 FSEvents：这边接得慢（每批停 0.3 秒），一下子写 2000 个文件，系统会丢掉后面的事件，
    /// 并在监听的目录上报一条“丢了事件、自己重扫”。这条要交给 onDropped，不能当成普通的一条变化混过去。
    @Test func slowReceiverIsToldEventsWereDropped() async throws {
        let directory = realDirectory(FileManager.default.temporaryDirectory.appendingPathComponent("nbx-fsevents-\(UUID().uuidString)").path)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }

        let record = Record()
        let stream = try SourceEventStream(
            paths: [directory],
            onChange: { paths in
                record.changed(paths)
                Thread.sleep(forTimeInterval: 0.3)
            },
            onDropped: { record.dropped($0) }
        )
        defer { stream.stop() }
        try await Task.sleep(for: .milliseconds(500))

        for i in 0..<2000 { try Data("\(i)\n".utf8).write(to: URL(fileURLWithPath: "\(directory)/f\(i).txt")) }

        let deadline = Date().addingTimeInterval(30)
        while record.snapshot.dropped.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(200)) }
        let result = record.snapshot
        #expect(result.dropped == [directory], "收到 \(result.changed) 条变化，没有收到“丢了事件”")
    }

    /// 只听单个文件：改名覆盖、删了再建都报得到；同一个目录里别的文件、名字以它开头的文件不报。
    /// 这样同一个目录里装依赖、写构建产物的大量变化根本不投递过来，听的环境多了也不会因此丢事件
    @Test func fileListenerHearsOnlyThatFile() async throws {
        let directory = realDirectory(FileManager.default.temporaryDirectory.appendingPathComponent("nbx-fsevents-\(UUID().uuidString)").path)
        try FileManager.default.createDirectory(atPath: "\(directory)/node_modules", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let file = "\(directory)/package.json"
        try Data("{}".utf8).write(to: URL(fileURLWithPath: file))

        let record = Paths()
        let stream = try SourceEventStream(paths: [file], onChange: { record.add($0) }, onDropped: { _ in })
        defer { stream.stop() }
        try await Task.sleep(for: .milliseconds(500))

        for i in 0..<200 { try Data("\(i)".utf8).write(to: URL(fileURLWithPath: "\(directory)/node_modules/f\(i)")) }
        try Data("x".utf8).write(to: URL(fileURLWithPath: "\(file).bak"))
        try Data("{\"a\":1}".utf8).write(to: URL(fileURLWithPath: "\(directory)/package.tmp"))
        _ = try FileManager.default.replaceItemAt(URL(fileURLWithPath: file), withItemAt: URL(fileURLWithPath: "\(directory)/package.tmp"))
        try await Task.sleep(for: .milliseconds(500))
        let afterReplace = record.count
        #expect(afterReplace > 0 && Set(record.all) == [file], "收到 \(record.all)")

        try FileManager.default.removeItem(atPath: file)
        try await Task.sleep(for: .milliseconds(300))
        try Data("{}".utf8).write(to: URL(fileURLWithPath: file))
        let deadline = Date().addingTimeInterval(5)
        while record.count <= afterReplace, Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
        #expect(record.count > afterReplace && Set(record.all) == [file], "收到 \(record.all)")
    }

    private final class Paths: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []
        func add(_ new: [String]) { lock.withLock { paths += new } }
        var all: [String] { lock.withLock { paths } }
        var count: Int { lock.withLock { paths.count } }
    }
}
