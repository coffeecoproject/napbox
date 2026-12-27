// 挤一下再放开：挤多少、什么时候挤
import Foundation
import Testing
@testable import NapboxCore

@Suite struct MemorySqueezeTests {
    static let mib: UInt64 = 1 << 20

    @Test func parsesFreeAndBalloonFromMeminfo() {
        let text = """
            MemTotal:        1530112 kB
            MemFree:         1048576 kB
            MemAvailable:    1200000 kB
            Balloon:          524288 kB
            """
        #expect(MemorySqueeze.parse(meminfo: text) == .init(free: 1024 * Self.mib, balloon: 512 * Self.mib))
        // 没有气球驱动的内核没有 Balloon 这一行
        #expect(MemorySqueeze.parse(meminfo: "MemFree: 2048 kB\n") == .init(free: 2 * Self.mib, balloon: 0))
        #expect(MemorySqueeze.parse(meminfo: "超时（2 秒）") == nil)
    }

    @Test func leavesMarginAndSkipsWhenLittleToTake() {
        #expect(MemorySqueeze.balloonBytes(free: 1024 * Self.mib) == 512 * Self.mib)
        // 空闲的减去留下的 512MB 不到 256MB：不挤
        #expect(MemorySqueeze.balloonBytes(free: 700 * Self.mib) == nil)
        #expect(MemorySqueeze.balloonBytes(free: 100 * Self.mib) == nil)
    }

    @Test func targetIsLimitMinusBalloonAlignedToMiB() {
        let limit: UInt64 = 1536 * Self.mib
        #expect(MemorySqueeze.target(limit: limit, balloon: 600 * Self.mib + 1) == 935 * Self.mib)
        #expect(MemorySqueeze.target(limit: limit, balloon: 2 * limit) == 0)
        #expect(MemorySqueeze.released(limit: limit + 5) == limit)
        #expect(MemorySqueeze.inflated(96 * Self.mib, toward: 100 * Self.mib))
        #expect(!MemorySqueeze.inflated(90 * Self.mib, toward: 100 * Self.mib))
    }

    @Test func idleSqueezeOncePerIdlePeriodBeforeSleep() {
        let start = Date(timeIntervalSince1970: 1000)
        func due(_ idle: TimeInterval, squeezed: Date? = nil, sleep: TimeInterval? = 1800) -> Bool {
            MemorySqueeze.idleDue(now: start.addingTimeInterval(idle), lastActivity: start, lastSqueezed: squeezed,
                                  idleSeconds: 300, sleepSeconds: sleep)
        }
        #expect(!due(299))
        #expect(due(300))
        // 这次闲置里挤过了不再挤；挤过以后又有了活动，算新的一次闲置
        #expect(!due(400, squeezed: start.addingTimeInterval(310)))
        #expect(due(400, squeezed: start.addingTimeInterval(-10)))
        // 到了休眠就休眠，不挤；不休眠的（keep_awake）照挤
        #expect(!due(1800))
        #expect(due(1800, sleep: nil))
        // 休眠时间比挤的时间还短：等不到挤
        #expect(!due(300, sleep: 60))
    }

    @Test func secondsFromEnvironmentOnlyWhenPositive() {
        #expect(MemorySqueeze.seconds("K", in: ["K": "15"], default: 300) == 15)
        #expect(MemorySqueeze.seconds("K", in: ["K": "0"], default: 300) == 300)
        #expect(MemorySqueeze.seconds("K", in: ["K": "x"], default: 300) == 300)
        #expect(MemorySqueeze.seconds("K", in: [:], default: 300) == 300)
    }
}
