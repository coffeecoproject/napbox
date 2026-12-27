// 用 Containerization 起环境：一个环境一个 LinuxPod，每个服务一个容器，外加一个网络小容器。
import Containerization
import ContainerizationError
import ContainerizationExtras
import ContainerizationOCI
import Foundation
import NapboxCore
import NapboxProtocol
import NIOPosix
import Virtualization

let linuxArm64 = Platform(arch: "arm64", os: "linux", variant: "v8")

extension ImagePlatform {
    /// 镜像库和解包用的写法。虚拟机、构建引擎、网络小容器一直是 arm64；只有服务的镜像按 compose 的 platform 来
    var oci: Platform { self == .amd64 ? Platform(arch: "amd64", os: "linux") : linuxArm64 }
}

public actor Runtime {
    let supportDirectory: URL
    let storage: Storage
    /// 网络小容器的程序（Linux 版 napbox-guard）。直接写进一个根文件系统，不用镜像
    let guardBinary: URL
    /// 建数据卷、构建缓存用的 e2fsprogs
    let disk: DataDisk
    let builder: ImageBuilder
    /// 按镜像留着的根文件系统模板，各环境的根文件系统从它克隆
    let templates: RootfsTemplates
    /// 正在做或已经做完的那次准备。同时进来的都等它：各做各的会互相删掉对方刚建的 init.block
    private var preparing: Task<(store: ImageStore, vmm: VZVirtualMachineManager), Error>?

    /// vminit 的版本和 Containerization 一致
    static let vminitReference = "ghcr.io/apple/containerization/vminit:0.53.0"

    /// 虚拟机的内核：框架默认的启动参数，再打开内存压力统计（PSI）。这个内核编进了它，但默认关着；网络小容器靠它看出哪个服务卡在内存上
    static func kernel(_ path: URL) -> Kernel {
        var kernel = Kernel(path: path, platform: .linuxArm)
        kernel.commandLine.kernelArgs.append("psi=1")
        return kernel
    }

    /// - programs：napboxd 所在的目录。scripts/build-native.sh 把 Linux 版 napbox-guard 和 macOS 版 mke2fs、debugfs、
    ///   mke2fs.conf 一起编译好放在那里
    public init(supportDirectory: URL, programs: URL) {
        self.supportDirectory = supportDirectory
        storage = Storage(root: supportDirectory)
        guardBinary = programs.appending(path: "napbox-guard")
        disk = DataDisk(programs: programs)
        builder = ImageBuilder(directory: supportDirectory.appending(path: "builder"), guardBinary: guardBinary, disk: disk,
                               imageContent: Self.imageContent(supportDirectory: supportDirectory))
        templates = RootfsTemplates(root: supportDirectory.appending(path: "rootfs-templates"))
    }

    static func openImageStore(supportDirectory: URL) throws -> ImageStore {
        let images = supportDirectory.appending(path: "images")
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        return try ImageStore(path: images, contentStore: try LocalContentStore(path: imageContent(supportDirectory: supportDirectory)))
    }

    /// 镜像库的内容目录：blobs/sha256/<digest>，和 OCI 镜像布局的 blobs 一样。构建虚拟机只读共享它（ImageBuilder）
    static func imageContent(supportDirectory: URL) -> URL {
        supportDirectory.appending(path: "images/content")
    }

    /// 内核、runc、Rosetta、镜像库、vminit。第一次起环境时准备，之后复用。
    func prepare() async throws(NapboxError) -> (store: ImageStore, vmm: VZVirtualMachineManager) {
        let task = preparing ?? Task { try await self.prepareOnce() }
        preparing = task
        do {
            return try await task.value
        } catch {
            // 没准备成的不留着：下次再试（比如 setup 之后）
            if preparing == task { preparing = nil }
            throw error as? NapboxError ?? NapboxError(.runtimeUnavailable, "准备运行环境失败：\(error)")
        }
    }

    private func prepareOnce() async throws(NapboxError) -> (store: ImageStore, vmm: VZVirtualMachineManager) {
        guard FileManager.default.fileExists(atPath: guardBinary.path) else {
            throw NapboxError(.runtimeUnavailable, "没有网络小容器的程序 \(guardBinary.path)：它和 napboxd 在同一目录，由 scripts/build-native.sh 一起编译。")
        }
        if let missing = disk.missing.first {
            throw NapboxError(.runtimeUnavailable, "没有建数据卷用的 \(missing.path)：它和 napboxd 在同一目录，由 scripts/build-native.sh 一起编译。")
        }
        let kernel = supportDirectory.appending(path: "kernel/vmlinux")
        guard FileManager.default.fileExists(atPath: kernel.path) else {
            throw NapboxError(.runtimeUnavailable, "没有内核 \(kernel.path)，先运行 napbox setup。")
        }
        let runc = RuntimeContainer.runc(in: supportDirectory)
        guard FileManager.default.fileExists(atPath: runc.path) else {
            throw NapboxError(.runtimeUnavailable, "没有 runc \(runc.path)，先运行 napbox setup。")
        }
        // 不在这里查的话，Containerization 会在第一个虚拟机启动前自己去装（弹系统的确认窗口）
        guard VZLinuxRosettaDirectoryShare.availability == .installed else {
            throw NapboxError(.runtimeUnavailable, "没有装 Rosetta（虚拟机里运行 x86 的程序要用它），先运行 napbox setup。")
        }
        do {
            let store = try Self.openImageStore(supportDirectory: supportDirectory)
            let initImage = try await store.getInitImage(reference: Self.vminitReference)
            let initPath = supportDirectory.appending(path: "runtime/init.block")
            try FileManager.default.createDirectory(at: initPath.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: initPath)
            let initfs = try await initImage.initBlock(at: initPath, for: .linuxArm)
            // 所有虚拟机共用一组线程。不给的话每个虚拟机自己建一组（CPU 核数个线程），停的时候才释放；虚拟机崩溃后
            // Containerization 的 stop 发现它不在运行就直接报错，这组线程和文件句柄永远留着（实测每次崩溃留下 18 个线程、18 个句柄）
            // rosetta：镜像是 arm64 的、里面的程序是 x86 的（比如 Dockerfile 里写死 GOARCH=amd64），Docker Desktop 里能跑，
            // 这里也要能跑。虚拟机启动时把 Rosetta 挂进去，登记成 x86 程序的解释器，对虚拟机里所有容器生效
            let vmm = VZVirtualMachineManager(kernel: Self.kernel(kernel),
                                              initialFilesystem: initfs,
                                              rosetta: true,
                                              group: MultiThreadedEventLoopGroup.singleton)
            return (store, vmm)
        } catch {
            throw NapboxError(.runtimeUnavailable, "准备运行环境失败：\(error)")
        }
    }

    /// 挂载的来源在宿主机上成不成立（Service.checkHostMounts）。和准备镜像一样在登记环境之前查：不成立时不留下没用的登记。
    public nonisolated func checkHostMounts(_ project: ComposeProject, access: HostAccess) throws(NapboxError) {
        for s in project.services { try s.checkHostMounts(access) }
    }

    /// 先把要用的镜像都准备好（本地没有就拉；构建出来的 buildImages 已经准备好了），再查每个服务的镜像和 compose
    /// 合起来成不成立（ImageSettings）。在登记环境、分配端口之前调用：镜像拉不到、配置不成立时不留下没用的登记。
    public func prepareImages(_ project: ComposeProject, environment name: String) async throws(NapboxError) {
        let (store, _) = try await prepare()
        let id = EnvironmentRecord.id(of: name)
        for s in project.services {
            let image = if Images.build(of: s, in: project) == nil {
                try await Images.resolve(s, store: store)
            } else {
                try await Images.forStart(s, project: project, environment: id, store: store)
            }
            _ = try await ImageSettings(service: s, image: image)
        }
    }

    /// 构建写了 build 的服务的镜像，规则和 Docker 一样：镜像还没有才构建，pull_policy: build 和 force（up --build）
    /// 每次都构建。build 定义一样的只构建一次。构建时 Dockerfile 用到的镜像本地有就不联网
    /// （ImageBuilder.baseImages）。返回有没有镜像变了（构建了但内容一样不算），在跑的环境要靠它决定重不重启。
    /// - access：怎么碰宿主机上的文件（confine 的：Dockerfile 和忽略文件按它读，构建虚拟机只共享代码目录本身）。
    ///   context 和 Dockerfile 在不在代码目录以内，调用方先查过（checkHostMounts）
    public func buildImages(_ project: ComposeProject, environment name: String, force: Bool,
                            access: HostAccess) async throws(NapboxError) -> Bool {
        let id = EnvironmentRecord.id(of: name)
        var builds: [(reference: String, build: Build, service: String, platform: ImagePlatform, always: Bool)] = []
        for s in project.services {
            guard let build = s.build else { continue }
            let reference = try Images.builtReference(environment: id, build: build, platform: s.imagePlatform)
            if let i = builds.firstIndex(where: { $0.reference == reference }) {
                if s.pullPolicy == .build { builds[i].always = true }
            } else {
                builds.append((reference, build, s.name, s.imagePlatform, s.pullPolicy == .build))
            }
        }
        guard !builds.isEmpty else { return false }
        let (store, vmm) = try await prepare()
        var changed = false
        for b in builds {
            let existing = try? await store.get(reference: b.reference)
            if existing != nil, !force, !b.always { continue }
            var before: String?
            if let existing { before = try? await Images.platformDigest(existing, b.platform) }
            let request = ImageBuilder.Request(reference: b.reference, build: b.build, platform: b.platform, service: b.service,
                                               log: storage.buildLog(environment: id, service: b.service), access: access)
            let image = try await builder.build(request, store: store, vmm: vmm)
            if try await Images.platformDigest(image, b.platform) != before { changed = true }
        }
        // 重新构建后旧版本的层、旧版本的根文件系统模板没人用了。根文件系统是克隆出来的独立文件，在跑的环境不受影响
        if changed {
            _ = try? await store.cleanUpOrphanedBlobs()
            await purgeRootfsTemplates()
        }
        return changed
    }

    /// 镜像库里已经没有的镜像，它的根文件系统模板也删掉（RootfsTemplates）。读不出镜像库有哪些镜像时不删。
    /// 每次重新读镜像库（它的清单每次都从磁盘读）：napboxd 刚启动、运行环境还没准备好时也能清。
    /// 还没有过模板时不碰镜像库：打开它会建目录，还没 setup 的数据目录里不该多出东西
    public func purgeRootfsTemplates() async {
        guard FileManager.default.fileExists(atPath: templates.root.path) else { return }
        guard let images = try? await Self.openImageStore(supportDirectory: supportDirectory).list() else { return }
        var digests: Set<String> = []
        for image in images {
            digests.formUnion(((try? await image.index())?.manifests ?? []).map(\.digest))
        }
        await templates.purge(keeping: digests)
    }

    /// napboxd 退出前调用
    public func stopBuilder() async { await builder.stop() }

    /// 构建虚拟机现在占的内存（内存预算记账用）：在跑时是它的上限，没在跑是 0
    public func builderMemoryBytes() async -> UInt64 { await builder.running ? ImageBuilder.memoryBytes : 0 }

    /// 环境回收时删掉它构建出来的镜像和构建日志。要再用时重新构建，有缓存，不用从头来。
    /// 按环境名找：临时环境第一次起就失败时还没有登记，构建出来的也要删。
    /// - keepLogs：构建失败时留着日志给人看（报错里写了它的位置），napboxd 下次启动时删（removeLeftoverBuilds）
    public func removeBuiltImages(environment name: String, keepLogs: Bool = false) async throws(NapboxError) {
        try await removeBuilds(id: EnvironmentRecord.id(of: name), keepLogs: keepLogs)
    }

    /// napboxd 启动时：登记里没有的环境留下的构建结果和构建日志都删掉（构建到一半 napboxd 被杀、
    /// 第一次起环境没起来）。按构建日志找：每次构建都会先写日志，镜像要构建完才有。返回要记进日志的话。
    public func removeLeftoverBuilds(keeping ids: Set<String>) async -> [String] {
        let logs = storage.root.appending(path: "builder/logs")
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: logs.path) else { return [] }
        var messages: [String] = []
        for id in entries.sorted() where !ids.contains(id) && !id.hasPrefix(".") {
            do {
                try await removeBuilds(id: id)
                messages.append("环境 \(id) 没有登记，删掉它留下的构建结果")
            } catch {
                messages.append("环境 \(id) 没有登记，它留下的构建结果删不掉，下次启动再试：\(error.message)")
            }
        }
        return messages
    }

    /// 镜像删成了才删构建日志：日志是找到这些镜像的线索，镜像删不掉时留着，下次还能再找
    private func removeBuilds(id: String, keepLogs: Bool = false) async throws(NapboxError) {
        let (store, _) = try await prepare()
        let prefix = Images.builtPrefix(environment: id)
        do {
            let built = try await store.list().filter { $0.reference.hasPrefix(prefix) }
            if !built.isEmpty {
                for image in built { try await store.delete(reference: image.reference) }
                try await store.cleanUpOrphanedBlobs()
                await purgeRootfsTemplates()
            }
        } catch {
            throw NapboxError(.internalError, "\(error)")
        }
        if !keepLogs { try? FileManager.default.removeItem(at: storage.buildLogs(environment: id)) }
    }

    /// 起一个环境：准备镜像、根文件系统、数据卷，创建 pod，按依赖顺序启动，等全部就绪。
    /// 失败时虚拟机已经停掉、日志文件已经关上，错误里说明是哪个服务、退出码和最后的日志。
    /// 服务退出的通知由调用方登记好环境后用 deliverExits 接（restart）。
    /// - skipping：唤醒时传已经成功跑完的一次性服务；显式 up 传空，和 Docker 一样一次性服务会再跑一次
    /// - trace：记下每个服务用的镜像、启动和就绪的时间，失败时也留着走到的部分（运行记录用）
    /// - foreground：napbox run 在前台跑的那个服务，接上它的标准输入和输出，不等它就绪
    /// - progress：虚拟机建好了、哪个服务就绪了随时告诉它（唤醒时连接等自己的服务就绪用）
    public func start(_ record: EnvironmentRecord, project composeProject: ComposeProject, skipping: Set<String>,
                      foreground: ForegroundService? = nil, trace: RunTrace,
                      progress: StartProgress) async throws(NapboxError) -> RunningEnvironment {
        let (store, vmm) = try await prepare()
        // 镜像声明了 VOLUME、compose 没在那个路径挂东西的，和 Docker 一样各给一块匿名卷（ImageVolumes.swift）：
        // 先拿到各服务的镜像，把匿名卷加进来，下面都按加好的这份起
        var images: [String: Containerization.Image] = [:]
        var declared: [String: [String]] = [:]
        for s in composeProject.services {
            let image = try await Images.forStart(s, project: composeProject, environment: record.id, store: store)
            images[s.name] = image
            declared[s.name] = try await Images.declaredVolumes(image, s.imagePlatform)
        }
        let project = composeProject.withImageVolumes(declared)
        guard let ip = record.ip else { throw NapboxError(.internalError, "环境 \(record.name) 没有分配 IP") }
        let layout = try EnvironmentLayout(directory: storage.environmentDirectory(record))
        // 这次起的服务不再用的匿名卷（镜像不再声明这个路径，或者 compose 在这个路径挂了别的）：移到 recycled 下保留 7 天
        // （Docker 重建容器时也不再挂它）。
        // 服务删了、换 profile 没启用的不动：和 docker compose 一样，留到 down 时跟着环境回收，服务加回来照样用
        let active = Set(project.services.map(\.name))
        for name in layout.anonymousVolumes() where !project.volumes.contains(name) {
            guard let service = ComposeProject.anonymousVolumeService(name), active.contains(service) else { continue }
            _ = try storage.recycleVolume(record, volume: name, reason: "\(service) 不再用这块匿名卷（镜像不再声明这个路径，或 compose 在这里挂了别的）")
        }
        let addresses = try ServiceNetwork.addresses(project.services.map(\.name))
        let portVariables = PortVariables.variables(record.ports.filter { project.service($0.service)?.ports.contains($0.containerPort) == true },
                                                    hostname: record.hostname)
        let shares = HostShares(record.hostAccess)

        // 每个 ContainerPlan 打开一个日志文件：中途失败时把已经打开的关上（napboxd 常驻，唤醒反复失败时句柄会越积越多）
        var containers: [ContainerPlan] = []
        let pod: LinuxPod
        do throws(NapboxError) {
            for s in project.services {
                guard let image = images[s.name] else { throw NapboxError(.internalError, "\(s.name) 的镜像没有准备") }
                trace.image(s.name, reference: image.reference, digest: image.digest, platformDigest: try await Images.platformDigest(image, s.imagePlatform))
                containers.append(try await ContainerPlan(
                    service: s, image: image, layout: layout, portVariables: portVariables, templates: templates, trace: trace,
                    foreground: s.name == foreground?.service ? foreground : nil, shares: shares
                ))
            }
            pod = try await createPod(record, project: project, ip: ip, addresses: addresses, layout: layout, containers: containers,
                                      shares: shares, vmm: vmm)
        } catch {
            for plan in containers { plan.log.close() }
            throw error
        }
        // 服务起来之前先听好：网络小容器有连接进来时要有人接
        let hostServices: HostServices
        do {
            hostServices = try await HostServices.start(project.hostServices ?? [], pod: pod)
        } catch {
            for plan in containers { plan.log.close() }
            try? await pod.stop()
            throw NapboxError(.runtimeUnavailable, "x-napbox.host_services：在虚拟机上听不了 vsock：\(error)")
        }

        let env = RunningEnvironment(
            pod: pod, logs: Dictionary(uniqueKeysWithValues: containers.map { ($0.name, $0.log) }),
            stopSignals: Dictionary(uniqueKeysWithValues: containers.map { ($0.name, $0.stopSignal) }),
            images: Dictionary(uniqueKeysWithValues: containers.map { ($0.name, ServiceImage(user: $0.imageConfig.user ?? "", created: $0.imageCreated)) }),
            layout: layout, addresses: addresses, hostServices: hostServices
        )
        progress.created(env)
        do {
            try await env.startAll(project, skipping: skipping, foreground: foreground?.service, egress: record.egress,
                                   trace: trace, progress: progress)
        } catch {
            await env.stop()
            throw error
        }
        return env
    }

    /// - ip：虚拟机在宿主机那个网段里的地址
    /// - addresses：每个服务在虚拟机里面那个网段的地址（ServiceNetwork）
    /// - shares：和服务的容器（ContainerPlan）用的同一份。confine 时代码目录那份共享挂在网络小容器上，
    ///   服务和它自己的源码目录都从那里绑定
    private func createPod(_ record: EnvironmentRecord, project: ComposeProject, ip: String, addresses: [String: String],
                           layout: EnvironmentLayout, containers: [ContainerPlan], shares: HostShares,
                           vmm: VZVirtualMachineManager) async throws(NapboxError) -> LinuxPod {
        let guardRootfs = try layout.guardRootfs(binary: guardBinary)
        let runtimeDisk = try layout.runtimeDisk(guardBinary: guardBinary, runc: RuntimeContainer.runc(in: supportDirectory), addresses: addresses)
        // 服务之间用服务名互相找：每个名字指到那个服务自己的地址
        var hosts = Hosts.default
        hosts.entries += addresses.sorted { $0.key < $1.key }.map { .init(ipAddress: $0.value, hostnames: [$0.key]) }
        let hostServicePorts = project.hostServices ?? []
        if !hostServicePorts.isEmpty {
            hosts.entries.append(.init(ipAddress: ServiceNetwork.gateway, hostnames: [GuardContainer.hostServicesName]))
        }
        let volumes = try project.volumes.map { name throws(NapboxError) in
            LinuxPod.PodVolume(name: name, source: .diskImage(path: try layout.volume(name, disk: disk), readOnly: false), format: "ext4")
        }
        // 虚拟机的内存是各服务那一份加起来，用多少才向 macOS 要多少；核数和本机一样，空着的核不占资源
        let resources = VMResources(cpus: ProcessInfo.processInfo.activeProcessorCount, memoryInBytes: project.vmMemoryBytes)
        // 有源码挂载才有要共享的宿主机目录：它们和服务的绑定挂载是同一批（project.sourcePaths）
        let sources = GuardContainer.sources(project)
        let sourceMounts = try sources.directories.enumerated().map { i, directory throws(NapboxError) in
            try shares.mount(directory, destination: "/napbox-src/\(i)")
        } + (project.hasSourceMounts ? shares.root(destination: GuardContainer.confinedRoot).map { [$0] } ?? [] : [])
        do {
            let cidr = try CIDRv4("\(ip)/24")
            let gateway = try IPv4Address(AddressAllocator.gateway)
            let mac = try MACAddress(try AddressAllocator.macAddress(for: ip))
            let finalHosts = hosts
            let pod = try LinuxPod("napbox-\(record.id)", vmm: vmm, vm: resources) { c in
                c.interfaces = [NATInterface(ipv4Address: cidr, ipv4Gateway: gateway, macAddress: mac)]
                c.dns = DNS(nameservers: [AddressAllocator.gateway])
                c.hosts = finalHosts
                c.volumes = volumes
                // 容器都由垫在 runc 前面那一层来启动，服务的容器在这时接上自己的网络
                c.ociRuntimePath = RuntimeContainer.guestProgram
                // 服务都带框架默认的系统调用白名单（和 Docker 默认用的是同一份）。它不让建 vsock：服务够不到网络小容器
                // 和 napboxd 的 vsock 端口，这条路不经过出网规则
                c.seccompProfile = .default
                // 挤一下再放开用（MemorySqueeze）：不设目标时气球是瘪的，和没有一样
                c.extensions = [MemoryBalloon()]
            }
            // 只为了让虚拟机里有那块盘，不启动
            try await pod.addContainer(RuntimeContainer.name, rootfs: runtimeDisk) { c in
                c.process.arguments = [RuntimeContainer.program]
            }
            try await pod.addContainer(GuardContainer.name, rootfs: guardRootfs) { c in
                c.process.arguments = [GuardContainer.program]
                c.process.environmentVariables += GuardContainer.environment(hostServicePorts: hostServicePorts)
                // 它自己要在 vsock 上听 napboxd，重新挂文件时还要进服务的挂载命名空间：不带白名单
                c.seccompProfile = .unconfined
                c.mounts = LinuxContainer.defaultMounts() + sourceMounts + GuardContainer.populateMounts(project) + [GuardContainer.vmProcMount, GuardContainer.vmCgroupMount]
                // 只是上限，用多少才占多少。所有转发的连接都经过它（guard/mux.go），每条空闲连接约 25KB，
                // 忙的连接最多再加额度那么多。超过上限它会被杀，环境转成休眠（watchGuard）
                c.memoryInBytes = 256 * 1024 * 1024
            }
            for plan in containers {
                try await pod.addContainer(plan.name, rootfs: plan.rootfs) { c in plan.configure(&c, cpus: resources.cpus) }
            }
            try await pod.create()
            return pod
        } catch {
            throw NapboxError(.runtimeUnavailable, "创建虚拟机失败：\(error)")
        }
    }

    // MARK: - 数据（Storage，不占着 actor）

    /// develop.watch 记着这个服务同步到哪了的文件
    public nonisolated func watchManifest(_ record: EnvironmentRecord, service: String) throws(NapboxError) -> URL {
        try EnvironmentLayout(directory: storage.environmentDirectory(record)).watchManifest(service)
    }

    /// napbox down、worktree 删掉后回收：整个环境目录移到 recycled 下保留 7 天。
    /// 环境没起过（没有目录）时返回 nil。
    public nonisolated func recycle(_ record: EnvironmentRecord, reason: String) throws(NapboxError) -> URL? {
        try storage.recycleEnvironment(record, reason: reason)
    }

    /// 调用方要求不保留数据的销毁：删掉了返回 nil，删失败时返回数据还留着的地方（7 天后删）。环境要先停掉。
    public nonisolated func discard(_ record: EnvironmentRecord, reason: String) throws(NapboxError) -> URL? {
        try storage.discardEnvironment(record, reason: reason)
    }

    /// 临时环境销毁：整个环境目录直接删掉，不保留。环境要先停掉。
    public nonisolated func delete(_ record: EnvironmentRecord) throws(NapboxError) {
        try storage.deleteEnvironment(record)
    }

    /// napbox reset：换掉数据卷。旧卷移到 recycled 下保留 7 天；seed 是 false 时下次启动建空的，
    /// 是 true 时换成 stageSeed 复制到 incoming/ 的（已经换进去的跳过）。环境要先停掉。
    public nonisolated func replaceVolumes(_ record: EnvironmentRecord, volumes: [String], seed: Bool, reason: String) throws(NapboxError) {
        try storage.replaceVolumes(record, volumes: volumes, seed: seed, reason: reason)
    }

    // MARK: - 数据快照（x-napbox.seed）

    /// 环境刚正常停下：给 project.seed 里的卷拍快照，换掉旧的。返回拍了哪些卷；声明的卷都没建过时是 nil
    public nonisolated func takeSnapshot(_ record: EnvironmentRecord, project: ComposeProject) throws(NapboxError) -> [String]? {
        try storage.takeSnapshot(record, project: project)?.volumes
    }

    /// 把源环境最新快照里的这些卷复制到目标环境（按环境 ID，可以还没登记）的 incoming/，等 replaceVolumes 换进去
    public nonisolated func stageSeed(from source: EnvironmentRecord, to targetID: String, volumes: [String]) throws(NapboxError) -> SeedSource {
        try storage.stageSeed(from: source, to: targetID, volumes: volumes)
    }

    /// 把回收目录里一份的这些卷复制到环境的 incoming/，等 replaceVolumes 换进去。回收目录里的不动
    public nonisolated func stageRecycled(_ spec: String, to record: EnvironmentRecord, volumes: [String]) throws(NapboxError) -> SeedSource {
        try storage.stageRecycled(spec, to: record, volumes: volumes)
    }

    /// napboxd 启动时：删掉没在换卷的环境留下的 incoming/ 和没拍完的快照
    public nonisolated func removeLeftoverSeeds(keepingIncoming ids: Set<String>) -> [String] {
        storage.removeLeftoverSeeds(keepingIncoming: ids)
    }

    /// 删掉 recycled 下保留期满的数据，返回要记进日志的话
    public nonisolated func purgeRecycled(now: Date = Date()) -> [String] { storage.purgeRecycled(now: now) }

    /// 记下一次起环境（运行记录）
    public nonisolated func saveRun(_ record: EnvironmentRecord, _ run: RunRecord) throws(NapboxError) {
        try storage.appendRun(record, run)
    }

    /// 环境的运行记录，从旧到新
    public nonisolated func runs(_ record: EnvironmentRecord) throws(NapboxError) -> [RunRecord] {
        try storage.runs(record)
    }

    /// 服务的日志文件（不一定存在：环境还没起过）
    public nonisolated func logFile(_ record: EnvironmentRecord, service: String) -> URL {
        EnvironmentLayout.logFile(in: storage.environmentDirectory(record), service: service)
    }
}
