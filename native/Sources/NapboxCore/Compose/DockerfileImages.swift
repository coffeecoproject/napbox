// Dockerfile 用到了哪些镜像：构建前 napbox 先把它们拉进自己的镜像库，再作为 named context 交给 BuildKit，
// 本地有的镜像构建时就不用再去 registry 查（见 ImageBuilder.baseImages）。
// 只认 BuildKit 的 dockerfile 前端（v0.34.2）也这么认的写法；展开不了、认不出的都不算，照旧由 BuildKit 自己去查。
import Foundation

public enum DockerfileImages {
    /// 一个要用的镜像：Dockerfile 里写的名字（变量已展开，没补全），按哪个架构用
    public struct Use: Equatable, Hashable, Sendable {
        public var reference: String
        public var platform: ImagePlatform

        public init(_ reference: String, _ platform: ImagePlatform) {
            self.reference = reference
            self.platform = platform
        }
    }

    public struct Scan: Equatable, Sendable {
        /// `# syntax=` 或 build arg BUILDKIT_SYNTAX 指定的前端镜像。前端在构建虚拟机里直接跑，按虚拟机的架构用
        public var syntax: String?
        /// 要构建的那个阶段（target，没写是最后一个）实际用到的镜像，FROM、COPY --from、RUN --mount from 都算
        public var images: [Use]
        /// 所有阶段的名字（小写）。BuildKit 会先拿阶段名去找同名的 named context，找到就整个阶段换成它：
        /// 和阶段同名的镜像不能交给它
        public var stages: Set<String>
    }

    /// 构建虚拟机的架构：BUILDPLATFORM，`# syntax=` 的前端也按它跑
    public static let buildPlatform = ImagePlatform.arm64

    /// - args：compose 的 build.args
    /// - target：compose 的 build.target
    public static func scan(_ text: String, args: [String: String], target: String?, platform: ImagePlatform) -> Scan {
        var parser = Parser(text: text)
        let syntax = args["BUILDKIT_SYNTAX"].map(firstWord) ?? parser.directives.syntax
        let instructions = parser.instructions()

        // 第一个 FROM 之前的 ARG 是全局的，FROM 里能用。自动带的平台变量不用声明，build arg 能覆盖
        var global = Shell.Scope(values: platformArgs(build: buildPlatform, target: platform, stage: target ?? "default"))
        for key in global.values.keys { if let value = args[key] { global.values[key] = value } }

        var stages: [Stage] = []
        for instruction in instructions {
            switch instruction.keyword {
            case "ARG" where stages.isEmpty:
                for word in Shell.words(instruction.rest, escape: parser.escape) {
                    let (key, value) = splitAssignment(word)
                    if let given = args[key] {
                        global.set(key, given)
                    } else if let value {
                        global.set(key, Shell.expand(value, env: global, escape: parser.escape))
                    }
                }
            case "FROM":
                stages.append(Stage(instruction, global: global, escape: parser.escape, index: stages.count))
            case "COPY":
                if let from = flag("from", in: instruction.rest, escape: parser.escape) { stages.last?.copies.append(from) }
            case "RUN":
                for mount in flags("mount", in: instruction.rest, escape: parser.escape) {
                    if let from = mountSource(mount) { stages.last?.mounts.append(from) }
                }
            default:
                break
            }
        }
        let names = Set(stages.compactMap(\.name))
        return Scan(syntax: syntax, images: reachableImages(stages, target: target, platform: platform), stages: names)
    }

    // MARK: - 阶段和依赖

    private final class Stage {
        let index: Int
        let name: String?
        /// 展开后的 FROM 镜像名；展开不了时是 nil
        let base: String?
        /// FROM --platform；没写是 nil（用 target 的架构）。写了但展开不了或不是 napbox 支持的架构时也是 nil，
        /// 由 unknownPlatform 标出来
        let platform: ImagePlatform?
        let unknownPlatform: Bool
        var copies: [String] = []
        var mounts: [String] = []

        init(_ instruction: Instruction, global: Shell.Scope, escape: Character, index: Int) {
            self.index = index
            var words = Shell.words(instruction.rest, escape: escape)
            var platformText: String?
            while let first = words.first, first.hasPrefix("--") {
                words.removeFirst()
                if first.hasPrefix("--platform=") { platformText = String(first.dropFirst("--platform=".count)) }
            }
            base = words.first.flatMap { Shell.expand($0, env: global, escape: escape) }.flatMap { $0.isEmpty ? nil : $0 }
            name = words.count >= 3 && words[1].uppercased() == "AS" ? words[2].lowercased() : nil
            if let platformText {
                let expanded = Shell.expand(platformText, env: global, escape: escape).flatMap(ImagePlatform.init(compose:))
                platform = expanded
                unknownPlatform = expanded == nil
            } else {
                platform = nil
                unknownPlatform = false
            }
        }
    }

    /// 从 target 往回找它依赖的阶段，收集路上用到的镜像。没用到的阶段 BuildKit 不解析，它们的镜像也不用拉
    private static func reachableImages(_ stages: [Stage], target: String?, platform: ImagePlatform) -> [Use] {
        let start: Stage?
        if let target {
            start = stages.first { $0.name == target.lowercased() }
        } else {
            start = stages.last
        }
        guard let start else { return [] }
        var images: [Use] = []
        var visited: Set<Int> = []
        func add(_ reference: String, _ platform: ImagePlatform) {
            let use = Use(reference, platform)
            if !images.contains(use) { images.append(use) }
        }
        func visit(_ stage: Stage) {
            guard visited.insert(stage.index).inserted else { return }
            // FROM 只认它前面的阶段名，大小写要一样（阶段名本来就存成小写）
            if let base = stage.base {
                if let earlier = stages[..<stage.index].last(where: { $0.name == base }) {
                    visit(earlier)
                } else if base.lowercased() != "scratch", !stage.unknownPlatform {
                    add(base, stage.platform ?? platform)
                }
            }
            // COPY --from 和 RUN --mount 的 from 不分前后、不分大小写地找阶段名，COPY --from 还可以写阶段的序号。
            // 不是阶段的当镜像，按 target 的架构用。它们都不展开变量（BuildKit 对 COPY --from 直接报错），写了 $ 的不管
            func source(_ from: String) {
                if from.contains("$") { return }
                if let other = stages.first(where: { $0.name == from.lowercased() }) {
                    visit(other)
                } else if from.lowercased() != "scratch" {
                    add(from, platform)
                }
            }
            for from in stage.copies {
                if let i = Int(from) {
                    if stages.indices.contains(i) { visit(stages[i]) }
                } else {
                    source(from)
                }
            }
            stage.mounts.forEach(source)
        }
        visit(start)
        return images
    }

    private static func platformArgs(build: ImagePlatform, target: ImagePlatform, stage: String) -> [String: String] {
        func parts(_ p: ImagePlatform) -> (os: String, arch: String) {
            let split = p.rawValue.split(separator: "/")
            return (String(split[0]), String(split[1]))
        }
        let b = parts(build), t = parts(target)
        return [
            "BUILDPLATFORM": build.rawValue, "BUILDOS": b.os, "BUILDOSVERSION": "", "BUILDARCH": b.arch, "BUILDVARIANT": "",
            "TARGETPLATFORM": target.rawValue, "TARGETOS": t.os, "TARGETOSVERSION": "", "TARGETARCH": t.arch, "TARGETVARIANT": "",
            "TARGETSTAGE": stage,
        ]
    }

    // MARK: - 指令里的参数

    private static func firstWord(_ text: String) -> String {
        String(text.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1).first ?? "")
    }

    private static func splitAssignment(_ word: String) -> (String, String?) {
        guard let eq = word.firstIndex(of: "=") else { return (word, nil) }
        return (String(word[..<eq]), String(word[word.index(after: eq)...]))
    }

    /// 指令开头的 `--name=value`（只认带等号的写法，和 BuildKit 一样）
    private static func flags(_ name: String, in rest: String, escape: Character) -> [String] {
        var values: [String] = []
        for word in Shell.words(rest, escape: escape) {
            guard word.hasPrefix("--") else { break }
            if word.hasPrefix("--\(name)=") { values.append(String(word.dropFirst(name.count + 3))) }
        }
        return values
    }

    private static func flag(_ name: String, in rest: String, escape: Character) -> String? {
        flags(name, in: rest, escape: escape).last
    }

    /// `type=bind,from=builder,source=/x` 里的 from。`type=secret` 之类没有 from 的不算
    private static func mountSource(_ mount: String) -> String? {
        for field in mount.split(separator: ",") {
            let (key, value) = splitAssignment(String(field))
            if key.lowercased() == "from", let value, !value.isEmpty { return value }
        }
        return nil
    }

    // MARK: - 解析

    struct Instruction {
        /// 大写
        var keyword: String
        var rest: String
    }

    struct Directives {
        var syntax: String?
        var escape: Character = "\\"
    }

    /// 和 BuildKit 的 parser 一样把物理行拼成指令：开头的解析指令（# syntax=、# escape=）、续行、注释行、heredoc
    struct Parser {
        private var lines: [Substring]
        private var position = 0
        let directives: Directives
        var escape: Character { directives.escape }

        init(text: String) {
            var body = Substring(text)
            if body.hasPrefix("\u{FEFF}") { body = body.dropFirst() }
            lines = body.split(separator: "\n", omittingEmptySubsequences: false).map { $0.hasSuffix("\r") ? $0.dropLast() : $0 }
            if lines.first?.hasPrefix("#!") == true { position = 1 }
            var directives = Directives()
            var seen: Set<String> = []
            while position < lines.count, let (key, value) = Self.directive(lines[position]), !seen.contains(key) {
                seen.insert(key)
                if key == "syntax" { directives.syntax = Self.firstWord(value) }
                if key == "escape", value == "`" { directives.escape = "`" }
                position += 1
            }
            self.directives = directives
        }

        private static func firstWord(_ text: String) -> String { DockerfileImages.firstWord(text) }

        private static func directive(_ line: Substring) -> (String, String)? {
            guard line.hasPrefix("#") else { return nil }
            let body = line.dropFirst().drop(while: \.isWhitespace)
            guard let eq = body.firstIndex(of: "=") else { return nil }
            let key = body[..<eq].trimmingCharacters(in: .whitespaces)
            let value = body[body.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            guard let first = key.first, first.isASCII, first.isLetter, key.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
                  ["syntax", "escape", "check"].contains(key.lowercased()), !value.isEmpty else { return nil }
            return (key.lowercased(), value)
        }

        mutating func instructions() -> [Instruction] {
            var result: [Instruction] = []
            while let instruction = next() { result.append(instruction) }
            return result
        }

        private mutating func next() -> Instruction? {
            var logical = ""
            while position < lines.count {
                let line = lines[position]
                position += 1
                let trimmed = line.drop(while: \.isWhitespace)
                // 注释行、空行（续行中间的也是）不算
                if trimmed.hasPrefix("#") || trimmed.isEmpty { continue }
                var content = String(trimmed)
                while content.last?.isWhitespace == true { content.removeLast() }
                if content.last == escape {
                    content.removeLast()
                    logical += content
                    continue
                }
                logical += content
                break
            }
            guard !logical.isEmpty else { return nil }
            let keywordEnd = logical.firstIndex(where: \.isWhitespace) ?? logical.endIndex
            let keyword = logical[..<keywordEnd].uppercased()
            let rest = String(logical[keywordEnd...].drop(while: \.isWhitespace))
            if ["RUN", "COPY", "ADD"].contains(keyword) { skipHeredocs(rest) }
            return Instruction(keyword: keyword, rest: rest)
        }

        /// heredoc 的内容不是指令：跳到结束标记那一行。`<<EOF`、`<<-EOF`、`<<"EOF"`、`<<'EOF'`，一行可以有几个
        private mutating func skipHeredocs(_ rest: String) {
            for word in rest.split(whereSeparator: \.isWhitespace) {
                var w = word.drop(while: \.isNumber)
                guard w.hasPrefix("<<") else { continue }
                w = w.dropFirst(2)
                let stripTabs = w.hasPrefix("-")
                if stripTabs { w = w.dropFirst() }
                if let q = w.first, q == "\"" || q == "'", w.count >= 2, w.last == q { w = w.dropFirst().dropLast() }
                guard !w.isEmpty, w.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { continue }
                while position < lines.count {
                    var line = lines[position]
                    position += 1
                    if stripTabs { line = line.drop(while: { $0 == "\t" }) }
                    if line == w { break }
                }
            }
        }
    }

    // MARK: - 变量展开

    /// BuildKit 的 shell.Lex 的一部分：分词、引号、转义字符、$VAR、${VAR}、${VAR:-x}、${VAR-x}、${VAR:+x}、${VAR+x}、${VAR:?x}。
    /// 别的写法（${VAR#x}、${VAR/x/y} 之类）返回 nil
    enum Shell {
        /// 按空白分词，引号和转义里的空白不分开；引号和转义原样留着，展开时再处理
        static func words(_ text: String, escape: Character) -> [String] {
            var words: [String] = []
            var current = ""
            var quote: Character?
            var escaped = false
            var inWord = false
            for c in text {
                if escaped {
                    current.append(c)
                    escaped = false
                    continue
                }
                if let q = quote {
                    current.append(c)
                    if c == q { quote = nil } else if c == escape, q == "\"" { escaped = true }
                    continue
                }
                if c.isWhitespace {
                    if inWord { words.append(current); current = ""; inWord = false }
                    continue
                }
                inWord = true
                current.append(c)
                if c == escape { escaped = true } else if c == "\"" || c == "'" { quote = c }
            }
            if inWord { words.append(current) }
            return words
        }

        /// 变量的值。展开不了的变量记在 unknown 里，用到它的词也展开不了（不当成空的：拼出来的名字是错的）
        struct Scope {
            var values: [String: String]
            var unknown: Set<String> = []

            mutating func set(_ key: String, _ value: String?) {
                values[key] = value
                if value == nil { unknown.insert(key) } else { unknown.remove(key) }
            }
        }

        static func expand(_ word: String, env: Scope, escape: Character) -> String? {
            var lexer = Lexer(chars: Array(word), env: env, escape: escape)
            return lexer.word(until: nil)
        }

        private struct Lexer {
            let chars: [Character]
            var i = 0
            let env: Scope
            let escape: Character

            init(chars: [Character], env: Scope, escape: Character) {
                self.chars = chars
                self.env = env
                self.escape = escape
            }

            /// 读到 stop（`}`，不吃掉它）或结尾
            mutating func word(until stop: Character?) -> String? {
                var out = ""
                while i < chars.count {
                    let c = chars[i]
                    if c == stop { return out }
                    i += 1
                    if c == escape {
                        if i < chars.count { out.append(chars[i]); i += 1 }
                    } else if c == "'" {
                        while i < chars.count, chars[i] != "'" { out.append(chars[i]); i += 1 }
                        i += 1
                    } else if c == "\"" {
                        while i < chars.count, chars[i] != "\"" {
                            let d = chars[i]
                            i += 1
                            if d == escape, i < chars.count, ["\"", "$", escape].contains(chars[i]) {
                                out.append(chars[i]); i += 1
                            } else if d == "$" {
                                guard let value = variable() else { return nil }
                                out += value
                            } else {
                                out.append(d)
                            }
                        }
                        i += 1
                    } else if c == "$" {
                        guard let value = variable() else { return nil }
                        out += value
                    } else {
                        out.append(c)
                    }
                }
                return stop == nil ? out : nil
            }

            /// `$` 已经读过
            private mutating func variable() -> String? {
                guard i < chars.count else { return "$" }
                if chars[i] == "{" {
                    i += 1
                    let name = readName()
                    guard !name.isEmpty, i < chars.count, !env.unknown.contains(name) else { return nil }
                    let value = env.values[name]
                    if chars[i] == "}" { i += 1; return value ?? "" }
                    var colon = false
                    if chars[i] == ":" { colon = true; i += 1 }
                    guard i < chars.count else { return nil }
                    let op = chars[i]
                    guard ["-", "+", "?"].contains(op) else { return nil }
                    i += 1
                    guard let alternative = word(until: "}") else { return nil }
                    i += 1
                    let set = colon ? !(value ?? "").isEmpty : value != nil
                    switch op {
                    case "-": return set ? value : alternative
                    case "+": return set ? alternative : ""
                    default: return set ? value : nil // ? 没设置时 BuildKit 报错，交给它
                    }
                }
                let name = readName()
                if name.isEmpty { return "$" }
                return env.unknown.contains(name) ? nil : (env.values[name] ?? "")
            }

            private mutating func readName() -> String {
                var name = ""
                while i < chars.count, chars[i].isASCII, chars[i].isLetter || chars[i].isNumber || chars[i] == "_" {
                    if name.isEmpty, chars[i].isNumber { break }
                    name.append(chars[i]); i += 1
                }
                return name
            }
        }
    }
}
