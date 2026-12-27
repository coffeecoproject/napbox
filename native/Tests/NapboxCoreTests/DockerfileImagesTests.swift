// Dockerfile 用到了哪些镜像：和 BuildKit 的 dockerfile 前端（v0.34.2）认的一样，展开不了的不算
import Testing
@testable import NapboxCore

@Suite struct DockerfileImagesTests {
    func scan(_ text: String, args: [String: String] = [:], target: String? = nil,
              platform: ImagePlatform = .arm64) -> DockerfileImages.Scan {
        DockerfileImages.scan(text, args: args, target: target, platform: platform)
    }

    func images(_ text: String, args: [String: String] = [:], target: String? = nil,
                platform: ImagePlatform = .arm64) -> [DockerfileImages.Use] {
        scan(text, args: args, target: target, platform: platform).images
    }

    @Test func singleFrom() {
        #expect(images("FROM node:22-alpine\nRUN npm ci\n") == [.init("node:22-alpine", .arm64)])
        #expect(images("from node:22\n", platform: .amd64) == [.init("node:22", .amd64)])
    }

    @Test func globalArgsWithDefaultsAndBuildArgs() {
        let text = """
        ARG NODE_VERSION=22
        ARG VARIANT="alpine"
        ARG BASE=node:${NODE_VERSION}-${VARIANT}
        FROM ${BASE}
        """
        #expect(images(text) == [.init("node:22-alpine", .arm64)])
        // build.args 覆盖 ARG 的默认值，用 build arg 时不再拿默认值展开
        #expect(images(text, args: ["NODE_VERSION": "20"]) == [.init("node:20-alpine", .arm64)])
        #expect(images(text, args: ["BASE": "nginx"]) == [.init("nginx", .arm64)])
    }

    @Test func argForms() {
        #expect(images("ARG A=1 B=x\nFROM img:$A$B\n") == [.init("img:1x", .arm64)])
        // 没有默认值、也没给 build arg：是空的
        #expect(images("ARG REGISTRY\nFROM ${REGISTRY}node:22\n") == [.init("node:22", .arm64)])
        #expect(images("ARG REGISTRY\nFROM ${REGISTRY:-ghcr.io/}node:22\n") == [.init("ghcr.io/node:22", .arm64)])
        #expect(images("ARG R=x\nFROM ${R:+ghcr.io/}node:22\n") == [.init("ghcr.io/node:22", .arm64)])
        // 没在第一个 FROM 之前用 ARG 声明的 build arg，FROM 里用不了
        #expect(images("FROM node:${V:-22}\n", args: ["V": "20"]) == [.init("node:22", .arm64)])
        // 阶段里的 ARG 不是全局的
        #expect(images("FROM a\nARG V=2\nFROM b:${V:-1}\n") == [.init("b:1", .arm64)])
    }

    @Test func unexpandableIsLeftToBuildKit() {
        #expect(images("ARG V=1.2\nFROM node:${V%.*}\n").isEmpty)
        // 展开不了的 ARG，用到它的 FROM 也不算（不当成空的，拼出来的名字是错的）
        #expect(images("ARG V=${X/a/b}\nFROM node$V\n").isEmpty)
        #expect(images("ARG V=${X/a/b}\nARG V=22\nFROM node:$V\n") == [.init("node:22", .arm64)])
    }

    @Test func platformArgsAndFlag() {
        let text = """
        FROM --platform=$BUILDPLATFORM golang:1.23 AS build
        RUN go build
        FROM gcr.io/distroless/static:${TARGETARCH}
        COPY --from=build /out /app
        """
        #expect(images(text, platform: .amd64) == [.init("gcr.io/distroless/static:amd64", .amd64), .init("golang:1.23", .arm64)])
        #expect(images("FROM --platform=linux/amd64 node:22\n") == [.init("node:22", .amd64)])
        // napbox 拉不了的架构、展开不了的 --platform：不管
        #expect(images("FROM --platform=linux/arm/v7 node:22\n").isEmpty)
        #expect(images("FROM --platform=${P%x} node:22\n").isEmpty)
        // build arg 能覆盖自动带的平台变量
        #expect(images("FROM img:$TARGETARCH\n", args: ["TARGETARCH": "riscv"]) == [.init("img:riscv", .arm64)])
    }

    @Test func stagesAndScratch() {
        let text = """
        FROM node:22 AS deps
        RUN npm ci
        FROM deps AS build
        RUN npm run build
        FROM scratch
        COPY --from=build /app/dist /
        """
        let result = scan(text)
        #expect(result.images == [.init("node:22", .arm64)])
        #expect(result.stages == ["deps", "build"])
        #expect(images("FROM SCRATCH\n").isEmpty)
    }

    @Test func fromNamesOnlyEarlierStages() {
        // FROM 只认它前面的阶段：后面同名的阶段不算，这里的 app 是镜像
        let text = """
        FROM app
        FROM alpine AS app
        """
        #expect(images(text, target: nil) == [.init("alpine", .arm64)])
        #expect(images("FROM app\nRUN x\nFROM alpine AS app\nFROM busybox\nCOPY --from=0 / /\n") == [.init("busybox", .arm64), .init("app", .arm64)])
    }

    @Test func copyFromAndRunMount() {
        let text = """
        FROM golang:1.23 AS build
        FROM alpine
        COPY --from=build /out /app
        COPY --from=nginx:1.27 /etc/nginx/nginx.conf /etc/
        COPY --chown=1000 --from=BUILD /x /y
        RUN --mount=type=bind,from=busybox:1.36,source=/bin,target=/b --mount=type=cache,target=/root/.cache true
        RUN --mount=type=secret,id=npm true
        """
        #expect(images(text, platform: .amd64) == [
            .init("alpine", .amd64), .init("golang:1.23", .amd64), .init("nginx:1.27", .amd64), .init("busybox:1.36", .amd64),
        ])
        // --from 不展开变量：写了 $ 的不管
        #expect(images("FROM alpine\nCOPY --from=$X / /\n") == [.init("alpine", .arm64)])
    }

    @Test func onlyStagesTheTargetNeeds() {
        let text = """
        FROM node:22 AS dev
        RUN npm i
        FROM golang:1.23 AS tools
        FROM nginx:1.27 AS prod
        COPY --from=tools /x /y
        """
        #expect(images(text, target: "dev") == [.init("node:22", .arm64)])
        #expect(images(text, target: "PROD") == [.init("nginx:1.27", .arm64), .init("golang:1.23", .arm64)])
        #expect(images(text) == [.init("nginx:1.27", .arm64), .init("golang:1.23", .arm64)])
        #expect(images(text, target: "missing").isEmpty)
        // TARGETSTAGE 是 target，没写是 default
        #expect(images("FROM img:$TARGETSTAGE AS a\n", target: "a") == [.init("img:a", .arm64)])
        #expect(images("FROM img:$TARGETSTAGE\n") == [.init("img:default", .arm64)])
    }

    @Test func continuationsCommentsAndHeredocs() {
        let text = """
        # 注释
        FROM \\
          # 续行中间的注释
          node:22 \\

          AS base
        RUN <<EOF
        FROM not-an-image
        EOF
        COPY <<-"END" /etc/x
        \tFROM also-not
        \tEND
        FROM base
        """
        #expect(images(text) == [.init("node:22", .arm64)])
    }

    @Test func escapeDirective() {
        let text = """
        # escape=`
        FROM mcr.microsoft.com/windows/servercore `
          AS base
        """
        #expect(images(text) == [.init("mcr.microsoft.com/windows/servercore", .arm64)])
        #expect(scan(text).stages == ["base"])
    }

    @Test func syntaxDirective() {
        #expect(scan("# syntax=docker/dockerfile:1\nFROM alpine\n").syntax == "docker/dockerfile:1")
        #expect(scan("#!/usr/bin/env buildctl\n#  syntax = docker/dockerfile:1.7 --flag\nFROM alpine\n").syntax == "docker/dockerfile:1.7")
        #expect(scan("# escape=\\\n# syntax=docker/dockerfile:1\nFROM alpine\n").syntax == "docker/dockerfile:1")
        // 解析指令只在最前面：前面有别的行就不算
        #expect(scan("FROM alpine\n# syntax=docker/dockerfile:1\n").syntax == nil)
        #expect(scan("\n# syntax=docker/dockerfile:1\nFROM alpine\n").syntax == nil)
        #expect(scan("# hello\n# syntax=docker/dockerfile:1\nFROM alpine\n").syntax == nil)
        // build arg BUILDKIT_SYNTAX 优先
        #expect(scan("# syntax=docker/dockerfile:1\nFROM alpine\n", args: ["BUILDKIT_SYNTAX": "docker/dockerfile:1.9"]).syntax == "docker/dockerfile:1.9")
    }
}
