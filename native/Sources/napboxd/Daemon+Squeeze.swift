// 挤一下再放开（内存气球，MemorySqueeze，DESIGN.md 第 7 节「内存回收」）：什么时候挤哪个环境。
// 闲置满 5 分钟的环境挤一次；本机内存紧时在跑的环境按上限从大到小挤。一次只挤一台：挤的过程在 RunningEnvironment 里，
// 不占着 napboxd，也不占着这个环境的操作队列。挤只减少本机的实际占用，内存预算照旧按上限记账。
import Foundation
import NapboxCore
import NapboxRuntime

enum SqueezeReason: String {
    case idle = "闲置"
    case pressure = "本机内存紧"
}

extension Daemon {
    /// 定时看：闲置满 squeezeIdleSeconds、这次闲置里还没挤过、还没到休眠的环境，挤一次。
    /// x-napbox.keep_awake 的环境不休眠，闲置了也挤
    func squeezeIdleEnvironments() {
        lastSqueezed = lastSqueezed.filter { running[$0.key] != nil }
        let now = Date()
        var due: [String] = []
        for name in running.keys.sorted() {
            guard let project = store.state.environment(name)?.definition, !activity.isHeld(name),
                  let last = activity.lastActivity(name) else { continue }
            let sleepAfter = project.services.contains(where: \.keepAwake)
                ? nil : TimeInterval(project.idleMinutes ?? Self.defaultIdleMinutes) * 60
            if MemorySqueeze.idleDue(now: now, lastActivity: last, lastSqueezed: lastSqueezed[name],
                                     idleSeconds: squeezeIdleSeconds, sleepSeconds: sleepAfter) {
                due.append(name)
            }
        }
        enqueueSqueeze(due, .idle)
    }

    /// 本机内存压力到 warning 或 critical：在跑的环境一台一台挤，上限大的先挤；pressureIntervalSeconds 内挤过的跳过
    func memoryPressure(_ level: String) {
        let now = Date()
        let names = running.keys
            .filter { lastSqueezed[$0].map { now.timeIntervalSince($0) >= MemorySqueeze.pressureIntervalSeconds } ?? true }
            .sorted { size($0) > size($1) }
        print("本机内存紧（\(level)），挤 \(names.count) 个在跑的环境")
        enqueueSqueeze(names, .pressure)
    }

    func watchMemoryPressure() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global())
        source.setEventHandler { [weak self, weak source] in
            guard let self, let event = source?.data, !event.isDisjoint(with: [.warning, .critical]) else { return }
            let level = event.contains(.critical) ? "critical" : "warning"
            Task { await self.memoryPressure(level) }
        }
        source.resume()
        pressureSource = source
    }

    private func size(_ name: String) -> UInt64 {
        store.state.environment(name)?.definition?.vmMemoryBytes ?? 0
    }

    private func enqueueSqueeze(_ names: [String], _ reason: SqueezeReason) {
        let pending = Set(squeezeQueue.map(\.name))
        squeezeQueue += names.filter { !pending.contains($0) }.map { (name: $0, reason: reason) }
        guard squeezeWorker == nil, !squeezeQueue.isEmpty else { return }
        squeezeWorker = Task { await self.runSqueezes() }
    }

    private func runSqueezes() async {
        while !shuttingDown, !squeezeQueue.isEmpty {
            let next = squeezeQueue.removeFirst()
            guard let env = running[next.name] else { continue }
            let hold = squeezeHoldSeconds
            let outcome = await env.squeeze(hold: hold) { size in
                print("环境 \(next.name) \(next.reason.rawValue)，挤内存：气球胀到 \(MemoryBudget.text(size))，再撑 \(Int(hold)) 秒放开")
            }
            // 看过不用挤的也记上：这次闲置里不再看
            lastSqueezed[next.name] = Date()
            print("环境 \(next.name) \(next.reason.rawValue)，\(outcome.summary)")
        }
        squeezeWorker = nil
    }
}
