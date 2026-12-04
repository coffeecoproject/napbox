// 跨环境的内存预算：按虚拟机上限记账，临时环境一组一组先来先放
import Foundation
import NapboxProtocol
import Testing
@testable import NapboxCore

@Suite struct MemoryBudgetTests {
    static let g: UInt64 = 1024 * 1024 * 1024
    let now = Date(timeIntervalSince1970: 0)

    func group(_ names: [String], each: UInt64 = 8 * g) -> [(name: String, bytes: UInt64)] {
        names.map { (name: $0, bytes: each) }
    }

    @Test func limitIsShareOfPhysicalMemoryUnlessOverridden() {
        #expect(MemoryBudget.limit(physicalMemory: 64 * Self.g, environment: [:]) == UInt64(Double(64 * Self.g) * 0.7))
        #expect(MemoryBudget.limit(physicalMemory: 64 * Self.g, environment: ["NAPBOX_MEMORY_BUDGET_MB": "100"]) == 100 * 1024 * 1024)
        #expect(MemoryBudget.limit(physicalMemory: 64 * Self.g, environment: ["NAPBOX_MEMORY_BUDGET_MB": "x"]) == UInt64(Double(64 * Self.g) * 0.7))
    }

    @Test func vmMemoryIsServiceSharesPlusOverhead() throws {
        let project = try load(["compose.yaml": """
            services:
              db: {image: postgres:16}
              cache: {image: redis:7, mem_limit: 256m}
            """])
        #expect(project.vmMemoryBytes == Self.g + 256 * 1024 * 1024 + 512 * 1024 * 1024)
    }

    @Test func groupLargerThanBudgetFailsAtOnce() {
        var budget = MemoryBudget(limit: 20 * Self.g)
        #expect(throws: NapboxError.self) { _ = try budget.enqueue(group(["a", "b", "c"]), now: now) }
        #expect(budget.waiting.isEmpty)
    }

    @Test func admitsWholeGroupOnlyWhenItFits() throws {
        var budget = MemoryBudget(limit: 40 * Self.g)
        budget.record("dev", bytes: 10 * Self.g)
        let ticket = try budget.enqueue(group(["w0", "w1", "w2", "w3"]), now: now)
        // 开发环境占 10G，这组 32G：放不下，一个也不放
        let admitted1 = budget.admit(ticket, active: ["dev"])
        #expect(!admitted1)
        #expect(budget.used(active: ["dev"]) == 10 * Self.g)
        #expect(budget.waitingReason(ticket, active: ["dev"])?.contains("要 32.0G") == true)
        // 开发环境休眠了：整组放行，放行后在起虚拟机之前就算在已占里
        let admitted2 = budget.admit(ticket, active: [])
        #expect(admitted2)
        #expect(budget.waiting.isEmpty)
        #expect(budget.used(active: []) == 32 * Self.g)
        // 起来以后在 active 里也只算一次；finish 以后只算起来了的
        #expect(budget.used(active: ["w0", "w1"]) == 32 * Self.g)
        budget.finish(["w0", "w1", "w2", "w3"])
        #expect(budget.used(active: ["w0", "w1"]) == 16 * Self.g)
    }

    /// 两个 worktree 同时并行跑测试：先来的一组整组放行，后来的整组等，不会各拿到一半互相等
    @Test func firstComeFirstServedByGroup() throws {
        var budget = MemoryBudget(limit: 40 * Self.g)
        let a = try budget.enqueue(group(["a0", "a1", "a2", "a3"]), now: now)
        let b = try budget.enqueue(group(["b0", "b1", "b2", "b3"]), now: now)
        let admitted3 = budget.admit(b, active: [])
        #expect(!admitted3, "排在后面的不先放")
        let admitted4 = budget.admit(a, active: [])
        #expect(admitted4)
        let admitted5 = budget.admit(b, active: [])
        #expect(!admitted5)
        #expect(budget.position(of: b) == 0)
        budget.finish(["a0", "a1", "a2", "a3"])
        let admitted6 = budget.admit(b, active: ["a0", "a1", "a2", "a3"])
        #expect(!admitted6, "a 那组还在跑")
        let admitted7 = budget.admit(b, active: [])
        #expect(admitted7)
    }

    /// 排在最前的大组放不下时，后面放得下的小组也等着：大的不会一直被插队
    @Test func smallGroupDoesNotJumpTheQueue() throws {
        var budget = MemoryBudget(limit: 40 * Self.g)
        budget.record("dev", bytes: 20 * Self.g)
        let big = try budget.enqueue(group(["w0", "w1", "w2"]), now: now)
        let small = try budget.enqueue(group(["run"], each: 2 * Self.g), now: now)
        let admitted8 = budget.admit(big, active: ["dev"])
        #expect(!admitted8)
        let admitted9 = budget.admit(small, active: ["dev"])
        #expect(!admitted9)
        #expect(budget.waitingReason(small, active: ["dev"])?.contains("前面还有 1 组") == true)
        budget.leave(big)
        let admitted10 = budget.admit(small, active: ["dev"])
        #expect(admitted10)
    }

    @Test func runningMembersAreNotCountedTwice() throws {
        var budget = MemoryBudget(limit: 20 * Self.g)
        budget.record("w0", bytes: 8 * Self.g)
        let ticket = try budget.enqueue(group(["w0", "w1"]), now: now)
        #expect(budget.needed(["w0", "w1"], active: ["w0"]) == 8 * Self.g)
        let admitted11 = budget.admit(ticket, active: ["w0"])
        #expect(admitted11)
        #expect(budget.used(active: ["w0"]) == 16 * Self.g)
    }

    @Test func builderCountsAsExtra() throws {
        var budget = MemoryBudget(limit: 20 * Self.g)
        let ticket = try budget.enqueue(group(["w0", "w1"]), now: now)
        let admitted12 = budget.admit(ticket, active: [], extra: 8 * Self.g)
        #expect(!admitted12)
        let admitted13 = budget.admit(ticket, active: [], extra: 0)
        #expect(admitted13)
    }

    @Test func sameNameAdmittedTwiceStaysUntilBothFinish() throws {
        var budget = MemoryBudget(limit: 40 * Self.g)
        let first = try budget.enqueue(group(["w0"]), now: now)
        let second = try budget.enqueue(group(["w0"]), now: now)
        let admitted14 = budget.admit(first, active: [])
        #expect(admitted14)
        let admitted15 = budget.admit(second, active: [])
        #expect(admitted15)
        budget.finish(["w0"])
        #expect(budget.isReserved("w0"))
        budget.finish(["w0"])
        #expect(!budget.isReserved("w0"))
    }

    @Test func overBudgetNoticeNamesTheBiggest() {
        var budget = MemoryBudget(limit: 10 * Self.g)
        budget.record("big", bytes: 8 * Self.g)
        budget.record("small", bytes: 1 * Self.g)
        #expect(budget.overBudget(active: ["big", "small"]) == nil)
        #expect(budget.overBudget(active: ["big", "small"], extra: 8 * Self.g)?.contains("big 8.0G、small 1.0G") == true)
    }
}
