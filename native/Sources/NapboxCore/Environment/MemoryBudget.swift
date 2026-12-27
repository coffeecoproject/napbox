// 跨环境的内存预算（DESIGN.md 第 7 节「跨环境的内存预算」）：按虚拟机的内存上限记账，不量实际占用：
// 上限事先算得出、不会少算；实际占用在本机上对不到环境，从虚拟机里量又会少算。
// 临时环境（up --temp、run）一组一组排队，加上已占放得下才放行；开发环境的 up、唤醒，按 restart 重启、reset 不排队，
// 超了只提醒（napboxd 做）。
import Foundation
import NapboxProtocol

extension ComposeProject {
    /// 虚拟机本身约 290MB，再加网络小容器
    public static let vmOverheadBytes: UInt64 = 512 * 1024 * 1024

    /// 起这个环境时给虚拟机的内存：各服务那一份（Service.memoryShareBytes）加起来，再加基础开销
    public var vmMemoryBytes: UInt64 { services.reduce(Self.vmOverheadBytes) { $0 + $1.memoryShareBytes } }
}

public struct MemoryBudget: Sendable {
    /// 预算占本机内存的比例：napbox 以外的程序（编辑器、浏览器、agent）也要内存，2026-12-01 那次它们共约 10G
    public static let share = 0.7
    /// 排队最多等多久，到时报错
    public static let maxWaitSeconds: TimeInterval = 3600

    public let limit: UInt64
    /// 每个环境的虚拟机上限：排队、起虚拟机时记下，之后一直按它算
    private var sizes: [String: UInt64] = [:]
    /// 放行了、虚拟机还没起来的临时环境（起来以后在调用方给的 active 里）。同一个名字可能被两组同时放行，按次数记
    private var reserved: [String: Int] = [:]
    /// 排队的组，先来先放：排在最前的放不下时后面的也等着，大的组不会一直被小的插队
    public private(set) var waiting: [Waiting] = []
    private var nextTicket = 1

    public struct Waiting: Sendable, Equatable {
        public let ticket: Int
        /// 这一组的环境名，和请求里的顺序一样
        public let names: [String]
        public let since: Date
    }

    public init(limit: UInt64) {
        self.limit = limit
    }

    /// 预算：本机内存乘 share。napboxd 的环境变量 NAPBOX_MEMORY_BUDGET_MB 直接给 MB 数，测试用它调小
    public static func limit(physicalMemory: UInt64, environment: [String: String]) -> UInt64 {
        if let text = environment["NAPBOX_MEMORY_BUDGET_MB"], let mb = UInt64(text), mb > 0 { return mb * 1024 * 1024 }
        return UInt64(Double(physicalMemory) * share)
    }

    /// 记下这个环境的虚拟机上限（起虚拟机之前）
    public mutating func record(_ name: String, bytes: UInt64) {
        sizes[name] = bytes
    }

    /// 已占：active（开着虚拟机或正在起的环境）和放行了还没起来的，各按上限算一次，再加 extra（在跑的构建虚拟机）
    public func used(active: Set<String>, extra: UInt64 = 0) -> UInt64 {
        holders(active: active).reduce(extra) { $0 + $1.bytes }
    }

    /// 占着预算的环境，从大到小
    public func holders(active: Set<String>) -> [(name: String, bytes: UInt64)] {
        active.union(reserved.keys).map { (name: $0, bytes: sizes[$0] ?? 0) }
            .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.name < $1.name }
    }

    /// 这一组还要多占多少：已经开着虚拟机或已经放行的不再算
    public func needed(_ names: [String], active: Set<String>) -> UInt64 {
        Set(names).subtracting(active).subtracting(reserved.keys).reduce(0) { $0 + (sizes[$1] ?? 0) }
    }

    /// 一组临时环境要起：记下各自的上限，排上队，返回号。这一组单独就超过整个预算时直接报错，等多久都放不下
    public mutating func enqueue(_ members: [(name: String, bytes: UInt64)], now: Date) throws(NapboxError) -> Int {
        let total = members.reduce(0) { $0 + $1.bytes }
        if total > limit {
            let each = members.map { "\($0.name) \(Self.text($0.bytes))" }.joined(separator: "、")
            throw NapboxError(.memoryBudget, "这一组临时环境要 \(Self.text(total))（\(each)），超过了 napbox 的内存预算 \(Self.text(limit))，等多久都起不了："
                + "给没写内存上限的小服务写 mem_limit（没写的每个按 1G 算），或者少起几套")
        }
        for m in members { sizes[m.name] = m.bytes }
        let ticket = nextTicket
        nextTicket += 1
        waiting.append(Waiting(ticket: ticket, names: members.map(\.name), since: now))
        return ticket
    }

    /// 排在最前、加上已占放得下时放行：出队，这一组记成放行了（finish 之前一直算在已占里）。返回放没放行
    public mutating func admit(_ ticket: Int, active: Set<String>, extra: UInt64 = 0) -> Bool {
        guard let first = waiting.first, first.ticket == ticket else { return false }
        guard used(active: active, extra: extra) + needed(first.names, active: active) <= limit else { return false }
        waiting.removeFirst()
        for name in first.names { reserved[name, default: 0] += 1 }
        return true
    }

    /// 不排了（调用方断开、等太久）
    public mutating func leave(_ ticket: Int) {
        waiting.removeAll { $0.ticket == ticket }
    }

    /// 放行的这一组起完了（成功的已经在 active 里，失败的不再占）
    public mutating func finish(_ names: [String]) {
        for name in names {
            guard let count = reserved[name] else { continue }
            reserved[name] = count > 1 ? count - 1 : nil
        }
    }

    /// 排在第几（0 是最前），不在队里是 nil
    public func position(of ticket: Int) -> Int? {
        waiting.firstIndex { $0.ticket == ticket }
    }

    /// 这一组排着的时候放不下的原因，给排队的调用方看
    public func waitingReason(_ ticket: Int, active: Set<String>, extra: UInt64 = 0) -> String? {
        guard let position = position(of: ticket) else { return nil }
        let entry = waiting[position]
        let summary = "要 \(Self.text(needed(entry.names, active: active)))，已占 \(Self.text(used(active: active, extra: extra))) / 预算 \(Self.text(limit))"
        return position == 0 ? "排队等内存：\(summary)" : "排队等内存：前面还有 \(position) 组，\(summary)"
    }

    /// 这个环境是放行了的临时环境（还没 finish）
    public func isReserved(_ name: String) -> Bool { reserved[name] != nil }

    /// 已占超过预算时的提醒（开发环境、唤醒、重启这些不排队的起了以后看）；没超是 nil
    public func overBudget(active: Set<String>, extra: UInt64 = 0) -> String? {
        let used = used(active: active, extra: extra)
        guard used > limit else { return nil }
        let top = holders(active: active).prefix(3).map { "\($0.name) \(Self.text($0.bytes))" }
        return "napbox 的虚拟机已占 \(Self.text(used))，超过了内存预算 \(Self.text(limit))（占得最多的：\(top.joined(separator: "、"))）："
            + "用不着的环境 napbox sleep 或 down，没写内存上限的小服务写 mem_limit"
    }

    /// 给人看的大小：保留一位小数的 GB
    public static func text(_ bytes: UInt64) -> String {
        String(format: "%.1fG", Double(bytes) / 1_073_741_824)
    }
}
