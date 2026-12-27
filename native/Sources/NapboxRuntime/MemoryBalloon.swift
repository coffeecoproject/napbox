// 虚拟机的内存气球（virtio traditional balloon）：起虚拟机时加上设备，挤的时候设目标（MemorySqueeze）。
// Containerization 0.53.0 自己没接，但留了公开的扩展点（VZInstanceExtension、vzVirtualMachine、vmQueue），不用 fork。
// 协商到的特性只有 MUST_TELL_HOST、DEFLATE_ON_OOM，没有 free page reporting：虚拟机不会自己把空闲页还回来，只能这边设目标去挤
// （2026-12-04 实验，DESIGN.md 第 7 节「内存回收」）。
import Containerization
import ContainerizationExtras
import NapboxProtocol
@preconcurrency import Virtualization

struct MemoryBalloon: VZInstanceExtension {
    func configureVZ(_ config: inout VZVirtualMachineConfiguration, allocator: any AddressAllocator<Character>,
                     storageDeviceCount: Int, mountsByID: [String: [Mount]]) throws {
        config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]
    }

    /// 设虚拟机的内存目标，马上返回（不到 2 毫秒），之后虚拟机自己去胀、瘪
    static func setTarget(_ vm: any VirtualMachineInstance, _ bytes: UInt64) throws(NapboxError) {
        guard let instance = vm as? VZVirtualMachineInstance else {
            throw NapboxError(.internalError, "虚拟机不是 Virtualization.framework 起的，没有内存气球")
        }
        let set: Bool = instance.vmQueue.sync {
            guard let balloon = instance.vzVirtualMachine.memoryBalloonDevices.first as? VZVirtioTraditionalMemoryBalloonDevice else {
                return false
            }
            balloon.targetVirtualMachineMemorySize = bytes
            return true
        }
        guard set else { throw NapboxError(.internalError, "虚拟机上没有内存气球设备") }
    }
}

/// 挤一次的结果（RunningEnvironment.squeeze），napboxd 写进日志
public enum SqueezeOutcome: Sendable {
    public struct Squeezed: Sendable {
        /// 挤之前虚拟机里空闲的
        public var free: UInt64
        /// 要胀到多大、实际胀到多大
        public var balloon: UInt64
        public var reached: UInt64
        /// 从设目标到放开
        public var seconds: TimeInterval
        /// 提前放开的原因
        public var interrupted: String?
    }

    case squeezed(Squeezed)
    case skipped(String)

    public var summary: String {
        switch self {
        case .squeezed(let s):
            let early = s.interrupted.map { "，提前放开：\($0)" } ?? ""
            return "挤了一次内存：虚拟机里空闲 \(MemoryStall.size(s.free))，气球要胀到 \(MemoryStall.size(s.balloon))、"
                + "胀到了 \(MemoryStall.size(s.reached))，\(String(format: "%.1f", s.seconds)) 秒后放开\(early)"
        case .skipped(let reason):
            return "没挤内存：\(reason)"
        }
    }
}
