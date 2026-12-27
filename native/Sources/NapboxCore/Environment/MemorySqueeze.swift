// 挤一下再放开（内存气球，DESIGN.md 第 7 节「内存回收」）：算这次挤多少、什么时候该挤。不碰虚拟机。
// 虚拟机里释放的内存本机收不回；气球胀起来，虚拟机把空闲页交出去，本机就收回了，再调回上限，环境照样能用满。
import Foundation

public enum MemorySqueeze {
    static let mib: UInt64 = 1 << 20
    /// 挤的时候虚拟机里留的空闲。程序这时要的比它多就会卡住，要等放开
    public static let marginBytes: UInt64 = 512 * mib
    /// 收得回的不到这么多就不挤
    public static let minimumBytes: UInt64 = 256 * mib
    /// 闲置多久挤一次（每次闲置只挤一次）。测试里用 napboxd 的环境变量 NAPBOX_SQUEEZE_IDLE_SECONDS 改
    public static let idleSeconds: TimeInterval = 300
    /// 本机内存紧时，同一个环境两次挤至少隔这么久
    public static let pressureIntervalSeconds: TimeInterval = 60
    /// 等气球胀到位最多这么久
    public static let inflateSeconds: TimeInterval = 5
    /// 胀到位后再撑这么久再放开：本机有时要比气球晚几秒才放完（2026-12-04 实验 2–9 秒），放早了只收回一部分。
    /// 测试里用 NAPBOX_SQUEEZE_HOLD_SECONDS 改
    public static let holdSeconds: TimeInterval = 5
    /// 胀到这个比例算到位
    static let inflatedShare = 0.95
    /// 放开后这段时间内网络小容器报来的卡住不结束进程：压力是挤出来的，full avg10 是 10 秒的平均，还没落下来
    public static let stallGraceSeconds: TimeInterval = 15

    /// 虚拟机里 /proc/meminfo 的两项，字节
    public struct GuestMemory: Equatable, Sendable {
        public var free: UInt64
        /// 气球现在多大（没有气球驱动的内核没有这一行，算 0）
        public var balloon: UInt64

        public init(free: UInt64, balloon: UInt64) {
            self.free = free
            self.balloon = balloon
        }
    }

    /// 读 /proc/meminfo（每行 `名字: 数 kB`），没有 MemFree 是 nil
    public static func parse(meminfo: String) -> GuestMemory? {
        var values: [Substring: UInt64] = [:]
        for line in meminfo.split(separator: "\n") {
            let parts = line.split(whereSeparator: { $0 == ":" || $0 == " " })
            guard parts.count >= 2, let kb = UInt64(parts[1]) else { continue }
            values[parts[0]] = kb * 1024
        }
        guard let free = values["MemFree"] else { return nil }
        return GuestMemory(free: free, balloon: values["Balloon"] ?? 0)
    }

    /// 这次气球胀多大：空闲的留下 marginBytes，剩下的收回；收得回的不到 minimumBytes 是 nil。
    /// 按 MemFree 算，只收空闲页，文件缓存不动（按 MemAvailable 算会把缓存一起挤掉，之后要重读磁盘）
    public static func balloonBytes(free: UInt64) -> UInt64? {
        guard free > marginBytes, free - marginBytes >= minimumBytes else { return nil }
        return free - marginBytes
    }

    /// 气球胀到 balloon 时给虚拟机设的内存目标，按 1MiB 取整
    public static func target(limit: UInt64, balloon: UInt64) -> UInt64 {
        alignDown(limit - min(balloon, limit))
    }

    /// 放开时设的目标：虚拟机的上限
    public static func released(limit: UInt64) -> UInt64 { alignDown(limit) }

    static func alignDown(_ bytes: UInt64) -> UInt64 { bytes & ~(mib - 1) }

    /// 气球算不算胀到位了
    public static func inflated(_ current: UInt64, toward balloon: UInt64) -> Bool {
        Double(current) >= Double(balloon) * inflatedShare
    }

    /// 闲置的环境该不该挤：闲置满 idleSeconds，这次闲置里还没挤过（挤过以后有了活动才算新的一次闲置），
    /// 还没到休眠（到了就直接休眠了）。sleepSeconds 是 nil 的不休眠（x-napbox.keep_awake）
    public static func idleDue(now: Date, lastActivity: Date, lastSqueezed: Date?,
                               idleSeconds: TimeInterval, sleepSeconds: TimeInterval?) -> Bool {
        let idle = now.timeIntervalSince(lastActivity)
        guard idle >= idleSeconds else { return false }
        if let sleepSeconds, idle >= sleepSeconds { return false }
        guard let lastSqueezed else { return true }
        return lastSqueezed < lastActivity
    }

    /// 环境变量里给了正数就用它（秒），否则用默认值
    public static func seconds(_ key: String, in environment: [String: String], default value: TimeInterval) -> TimeInterval {
        guard let text = environment[key], let seconds = TimeInterval(text), seconds > 0 else { return value }
        return seconds
    }
}
