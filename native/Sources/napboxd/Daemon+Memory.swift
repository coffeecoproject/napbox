// 跨环境的内存预算（MemoryBudget，DESIGN.md 第 7 节）：临时环境（up --temp、run）一组一组排队等内存，
// 开发环境的 up、唤醒，按 restart 重启、reset 不排队，起来后已占超过预算只提醒。
import Foundation
import NapboxCore
import NapboxProtocol

extension Daemon {
    /// 构建虚拟机在 status 里的名字
    static let builderHolder = "napbox-builder"

    /// 记账时算开着虚拟机的环境：在跑的和正在起的
    var memoryActive: Set<String> { Set(running.keys).union(launching) }

    func memoryStatus() async -> MemoryStatus {
        let builder = await runtime.builderMemoryBytes()
        let active = memoryActive
        var holders = memory.holders(active: active).map { MemoryHolder(name: $0.name, bytes: $0.bytes) }
        if builder > 0 {
            holders.append(MemoryHolder(name: Self.builderHolder, bytes: builder))
            holders.sort { $0.bytes > $1.bytes }
        }
        let queue = memory.waiting.map { MemoryQueueEntry(environments: $0.names, bytes: memory.needed($0.names, active: active), since: $0.since) }
        return MemoryStatus(budgetBytes: memory.limit, usedBytes: memory.used(active: active, extra: builder), holders: holders, queue: queue)
    }

    /// 现在已占超过预算时的提醒，没超是 nil
    func memoryNotice() async -> String? {
        let builder = await runtime.builderMemoryBytes()
        return memory.overBudget(active: memoryActive, extra: builder)
    }

    /// 一组临时环境排队等内存，放行后返回排了多少秒。每秒看一次：排在最前、加上已占放得下就放行。
    /// 放行以后这一组一直算在已占里，起完了调用方 finish。调用方断开（任务取消）、等满时限、napboxd 在退出时出队并报错。
    /// - report：排的位置变了时（包括刚排上）发给调用方的说明
    func admitTemporaries(_ members: [(name: String, bytes: UInt64)],
                          report: @escaping @Sendable (String) async -> Void) async throws(NapboxError) -> TimeInterval {
        if shuttingDown { throw Self.exiting }
        let since = Date()
        let ticket = try memory.enqueue(members, now: since)
        let names = members.map(\.name).joined(separator: "、")
        var reported: Int?
        while true {
            let builder = await runtime.builderMemoryBytes()
            if memory.admit(ticket, active: memoryActive, extra: builder) {
                let waited = Date().timeIntervalSince(since)
                if reported != nil { print("临时环境 \(names) 排队等内存 \(Int(waited)) 秒后放行") }
                return waited
            }
            if let position = memory.position(of: ticket), position != reported,
               let reason = memory.waitingReason(ticket, active: memoryActive, extra: builder) {
                if reported == nil { print("临时环境 \(names) \(reason)") }
                reported = position
                await report(reason)
            }
            if shuttingDown {
                memory.leave(ticket)
                throw Self.exiting
            }
            if Date().timeIntervalSince(since) >= MemoryBudget.maxWaitSeconds {
                let reason = memory.waitingReason(ticket, active: memoryActive, extra: builder) ?? ""
                memory.leave(ticket)
                print("临时环境 \(names) 排队等内存超时，不再排")
                throw NapboxError(.memoryBudget, "临时环境 \(names) 排队等内存 \(Int(MemoryBudget.maxWaitSeconds / 60)) 分钟还没轮到（\(reason)）："
                    + "占着的看 napbox status，用不着的环境 napbox sleep 或 down")
            }
            do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch {
                memory.leave(ticket)
                throw NapboxError(.memoryBudget, "调用方断开了，临时环境 \(names) 不再排队")
            }
        }
    }
}
