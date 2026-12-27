// 镜像：补全镜像名、按 pull_policy 拉取、构建出来的镜像叫什么。
import Containerization
import ContainerizationOCI
import CryptoKit
import Foundation
import NapboxCore
import NapboxProtocol

enum Images {
    /// `postgres:17-alpine` → `docker.io/library/postgres:17-alpine`。Containerization 不会自己补 docker.io。
    static func normalize(_ reference: String) throws(NapboxError) -> String {
        do {
            var parsed = try Reference.parse(reference)
            if parsed.domain == nil { parsed = try Reference.parse("docker.io/\(reference)") }
            parsed.normalize()
            return parsed.description
        } catch {
            throw NapboxError(.composeInvalid, "镜像名写法不对：\(reference)")
        }
    }

    /// Dockerfile 里写的镜像名补全后是什么（拉镜像用）、交给 BuildKit 时叫什么（contextName）。补全不了的返回 nil，照旧由 BuildKit 自己查
    static func buildContext(_ written: String) -> (reference: String, name: String)? {
        guard let reference = try? normalize(written) else { return nil }
        return (reference, contextName(written))
    }

    /// 镜像在 BuildKit 的 named context 里叫什么：和 dockerui 的 NamedContext 一样，ParseNormalizedNamed 再 FamiliarString，
    /// 最后去掉结尾的 :latest。FamiliarString 只是去掉补全时加上的 docker.io/ 和官方镜像的 library/，所以直接从写法算：
    /// 补全会改掉写法（Containerization 同时有 tag 和 digest 时只留 digest，没写 tag 时补 :latest），从补全后的算对不上。
    /// `docker.io/library/node:22` → `node:22`，`alpine:latest` → `alpine`，`node:22@sha256:…` 不变，`ghcr.io/a/b:1` 不变
    static func contextName(_ written: String) -> String {
        var name = Substring(written)
        // 第一段像域名（有 . 或 :、是 localhost）才是 registry，别的都在 docker.io 上
        let first = name.prefix { $0 != "/" }
        let hasDomain = first.count < name.count && (first.contains(".") || first.contains(":") || first == "localhost")
        if !hasDomain || first == "docker.io" || first == "index.docker.io" {
            if hasDomain { name = name.dropFirst(first.count + 1) }
            let path = name.prefix { $0 != ":" && $0 != "@" }
            if path.hasPrefix("library/"), !path.dropFirst("library/".count).contains("/") { name = name.dropFirst("library/".count) }
        }
        if name.hasSuffix(":latest") { name = name.dropLast(":latest".count) }
        return String(name)
    }

    /// 服务的镜像是构建出来的话，是哪一份 build：自己写了 build，或者 image 和同一份 compose 里一个写了 build 的
    /// 服务相同（Docker 里它们用的是同一个构建结果）。
    static func build(of service: Service, in project: ComposeProject) -> Build? {
        buildOwner(of: service, in: project)?.build
    }

    /// 写了那份 build 的服务：自己，或者 image 相同的那个
    static func buildOwner(of service: Service, in project: ComposeProject) -> Service? {
        if service.build != nil { return service }
        guard let image = service.image else { return nil }
        return project.services.first { $0.image == image && $0.build != nil }
    }

    /// 镜像声明的 VOLUME 路径（镜像配置里的 config.Volumes）。Containerization 的 ImageConfig 不读这一项，直接读配置原文
    static func declaredVolumes(_ image: Containerization.Image, _ platform: ImagePlatform) async throws(NapboxError) -> [String] {
        struct Config: Decodable {
            struct Settings: Decodable {
                struct Empty: Decodable {}
                let Volumes: [String: Empty]?
            }
            let config: Settings?
        }
        do {
            let manifest = try await image.manifest(for: platform.oci)
            let config: Config = try await image.getContent(digest: manifest.config.digest).decode()
            return (config.config?.Volumes ?? [:]).keys.sorted()
        } catch {
            throw NapboxError(.imageUnavailable, "\(image.reference) 的镜像配置读不了：\(error)")
        }
    }

    /// 环境构建出来的镜像都在这个名字下面，回收时一起删
    static func builtPrefix(environment id: String) -> String { "napbox.local/\(id)/" }

    /// 构建结果的镜像名：每个环境、每份 build 定义、每个架构一个。不用 compose 里的 image：两个 worktree 的代码不一样，
    /// 同名就会用到对方构建的镜像。build 定义和架构都一样的服务共用一个，只构建一次。
    static func builtReference(environment id: String, build: Build, platform: ImagePlatform) throws(NapboxError) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data: Data
        do {
            data = try encoder.encode(build)
        } catch {
            throw NapboxError(.internalError, "build 定义编码失败：\(error)")
        }
        // arm64 不加：加这个架构之前构建出来的镜像名字不变，不用重新构建
        if platform != .arm64 { data.append(Data(platform.rawValue.utf8)) }
        let digest = SHA256.hash(data: data).prefix(6).map { String(format: "%02x", $0) }.joined()
        return try normalize("\(builtPrefix(environment: id))build-\(digest):latest")
    }

    /// 按 pull_policy 准备镜像：只在 up、create 的准备阶段用（Runtime.prepareImages）。不用于构建出来的镜像
    static func resolve(_ service: Service, store: ImageStore) async throws(NapboxError) -> Containerization.Image {
        try await fetch(service, policy: service.pullPolicy, store: store)
    }

    /// 起环境时用的镜像：always 也不重新拉，和 Docker 重启容器一样。不然唤醒、重启时没网就起不来，
    /// 镜像更新了还会换版本、重建根文件系统，容器里写的内容就丢了。同样，构建出来的镜像也只用现成的
    static func forStart(_ service: Service, project: ComposeProject, environment id: String, store: ImageStore) async throws(NapboxError) -> Containerization.Image {
        if let owner = buildOwner(of: service, in: project), let build = owner.build {
            // 用的是别的服务构建出来的镜像：架构由构建它的那个服务定，两边写得不一样就对不上
            guard owner.imagePlatform == service.imagePlatform else {
                throw NapboxError(.composeInvalid, "\(service.name) 用的是 \(owner.name) 构建的镜像，platform 要和它一样（\(owner.imagePlatform.rawValue)）")
            }
            let reference = try builtReference(environment: id, build: build, platform: service.imagePlatform)
            guard let image = try? await store.get(reference: reference) else {
                throw NapboxError(.imageUnavailable, "\(service.name) 构建出来的镜像 \(reference) 没有了，再运行一次 napbox up 会重新构建")
            }
            return image
        }
        return try await fetch(service, policy: service.pullPolicy == .always ? .missing : service.pullPolicy, store: store)
    }

    private static func fetch(_ service: Service, policy: PullPolicy?, store: ImageStore) async throws(NapboxError) -> Containerization.Image {
        guard let reference = service.image else {
            throw NapboxError(.internalError, "\(service.name) 既没有 image 也没有 build")
        }
        return try await fetch(try normalize(reference), policy: policy, store: store, service: service.name, platform: service.imagePlatform)
    }

    /// 实际用的那个架构的 manifest 的 digest
    static func platformDigest(_ image: Containerization.Image, _ platform: ImagePlatform) async throws(NapboxError) -> String {
        do {
            return try await image.descriptor(for: platform.oci).digest
        } catch {
            throw NapboxError(.imageUnavailable, "镜像 \(image.reference) 没有 \(platform.rawValue) 版本：\(error)")
        }
    }

    /// pull_policy：always 每次拉；never 只用本地的；其余（默认 missing）本地没有才拉。
    /// 本地这一版的 index 里有这个架构、只是当初没下载（拉的是别的架构）时，按这一版的 digest 补齐，不按标签拉：
    /// 按标签拉，上游更新过就换成另一版，标签被挪走，用它的其他环境下次唤醒也跟着换了镜像（DESIGN「唤醒跟着标签换镜像」）。
    /// 本地这一版根本没有这个架构（只拉过单架构的镜像，index 是拉的时候合成的），才按标签拉。
    static func fetch(_ reference: String, policy: PullPolicy?, store: ImageStore, service: String,
                      platform: ImagePlatform) async throws(NapboxError) -> Containerization.Image {
        var local: Containerization.Image?
        if policy != .always, let found = try? await store.get(reference: reference) {
            if (try? await found.manifest(for: platform.oci)) != nil { return found }
            if let index = try? await found.index(), index.manifests.contains(where: { $0.platform == platform.oci }) { local = found }
        }
        if policy == .never {
            throw NapboxError(.imageUnavailable, "\(service) 的镜像 \(reference) 本地没有 \(platform.rawValue) 版本，pull_policy 是 never")
        }
        do {
            guard let local else { return try await store.pull(reference: reference, platform: platform.oci) }
            let pinned = try "\(Reference.parse(reference).name)@\(local.digest)"
            _ = try await store.pull(reference: pinned, platform: platform.oci)
            // 内容进了镜像库，按 digest 拉时多出来的名字不留：原来的名字指的就是这一版，现在这个架构也有了
            if pinned != reference { try await store.delete(reference: pinned) }
            return try await store.get(reference: reference)
        } catch {
            let version = local.map { "（本地那一版 \($0.digest)）" } ?? ""
            throw NapboxError(.imageUnavailable, "\(service) 的镜像 \(reference)\(version) 拉不下来：\(error)")
        }
    }
}
