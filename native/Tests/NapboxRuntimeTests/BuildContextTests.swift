// 交给 BuildKit 的 named context：名字要和 dockerui 的 NamedContext 规则对上（ParseNormalizedNamed → FamiliarString → 去掉 :latest），
// 不然 BuildKit 找不到，照旧去 registry 查
@testable import NapboxRuntime
import Testing

struct BuildContextTests {
    private func name(_ written: String) throws -> String {
        try #require(Images.buildContext(written)).name
    }

    @Test func officialImages() throws {
        #expect(try name("node:22") == "node:22")
        #expect(try name("docker.io/library/node:22") == "node:22")
        #expect(try name("library/node:22-alpine") == "node:22-alpine")
        #expect(try name("alpine") == "alpine")
        #expect(try name("alpine:latest") == "alpine")
        #expect(try name("docker.io/library/alpine:latest") == "alpine")
    }

    @Test func otherRepositoriesAndRegistries() throws {
        #expect(try name("docker/dockerfile:1") == "docker/dockerfile:1")
        #expect(try name("bitnami/redis") == "bitnami/redis")
        #expect(try name("docker.io/bitnami/redis:7.4") == "bitnami/redis:7.4")
        #expect(try name("ghcr.io/owner/app:1.2") == "ghcr.io/owner/app:1.2")
        #expect(try name("ghcr.io/owner/app") == "ghcr.io/owner/app")
        #expect(try name("gcr.io/distroless/static:latest") == "gcr.io/distroless/static")
        #expect(try name("localhost:5000/app:dev") == "localhost:5000/app:dev")
        // library 下面还有一层的不是官方镜像，FamiliarString 留着 library/
        #expect(try name("docker.io/library/a/b:1") == "library/a/b:1")
        #expect(try name("index.docker.io/library/node:22") == "node:22")
    }

    @Test func digests() throws {
        let digest = "sha256:" + String(repeating: "a", count: 64)
        #expect(try name("node@\(digest)") == "node@\(digest)")
        #expect(try name("node:latest@\(digest)") == "node:latest@\(digest)")
        // 拉镜像按 digest 拉（补全时 tag 丢了也没关系）
        #expect(Images.buildContext("node:22@\(digest)")?.reference == "docker.io/library/node@\(digest)")
        #expect(Images.buildContext("Not A Name") == nil)
    }

    @Test func buildctlArguments() {
        #expect(ImageBuilder.contextArguments([]).isEmpty)
        let contexts = [ImageBuilder.NamedContext(name: "node:22", digest: "sha256:1"),
                        ImageBuilder.NamedContext(name: "docker/dockerfile:1", digest: "sha256:2")]
        #expect(ImageBuilder.contextArguments(contexts) == [
            "--oci-layout", "napbox=/napbox-images",
            "--opt", "context:node:22=oci-layout://napbox@sha256:1",
            "--opt", "context:docker/dockerfile:1=oci-layout://napbox@sha256:2",
        ])
    }
}
