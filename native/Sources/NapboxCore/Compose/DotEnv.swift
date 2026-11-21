// .env 和 env_file 的格式：KEY=VALUE，可以带 `export `；`#` 开头是注释；单引号原样，双引号支持 \n 等转义和变量替换，
// 不带引号的值去掉行尾 ` #注释` 后也做变量替换。只写 KEY（没有 `=`）表示取调用方环境里的同名变量。
// 分两步：先切成一条条赋值（entries，替换变量之前的写法），再按顺序替换变量（read）。
import Foundation

enum DotEnv {
    /// 文件里的一条赋值，替换变量之前的样子
    struct Entry {
        enum Value {
            /// 只写了 KEY：取调用方环境里的
            case inherited
            /// 单引号里的，原样
            case literal(String)
            /// 双引号里的（转义已经处理）、不带引号的（行尾注释已经去掉）：还要替换变量
            case template(String)
        }

        var key: String
        var line: Int
        var value: Value

        /// 比较写法用（ComposeSource）：行尾注释、引号外的空白不算；不带引号和双引号是同一种写法
        var written: String {
            switch value {
            case .inherited: "inherited"
            case .literal(let s): "'" + s
            case .template(let s): "\"" + s
            }
        }
    }

    struct Parsed {
        /// 按文件顺序的键值
        var values: [(String, String)]
        /// 切出来的赋值
        var entries: [Entry]
        /// 每个键的值替换变量时取过哪些变量（文件里前面定义的、调用方环境里的都算）
        var uses: [String: Set<String>]

        /// names 和它们的值里取过的文件里的变量，一层层算到底：定义用到 A、A=${B} 时 B 也算
        func closure(of names: Set<String>) -> Set<String> {
            var all = names
            var pending = Array(names)
            while let name = pending.popLast() {
                for used in uses[name] ?? [] where all.insert(used).inserted { pending.append(used) }
            }
            return all
        }
    }

    /// 返回按文件顺序的键值。lookup 用来替换值里的变量，它没有的才用文件里前面定义的（和 compose 一样：
    /// shell 里的变量优先于 .env 里的）。
    static func parse(_ text: String, file: String, lookup: @escaping (String) -> String?) throws(ComposeError) -> [(String, String)] {
        try read(text, file: file, lookup: lookup).values
    }

    /// 和 parse 一样，连同切出来的赋值和每个值取过的变量
    static func read(_ text: String, file: String, lookup: @escaping (String) -> String?) throws(ComposeError) -> Parsed {
        let (entries, scanned) = scan(text, file: file)
        var issues = scanned
        var values: [(String, String)] = []
        var defined: [String: String] = [:]
        var uses: [String: Set<String>] = [:]
        var asked: Set<String> = []
        let interpolator = Interpolator { name in
            asked.insert(name)
            return lookup(name) ?? defined[name]
        }
        for entry in entries {
            let value: String
            switch entry.value {
            case .inherited:
                guard let v = lookup(entry.key) else { continue }
                value = v
            case .literal(let s):
                value = s
            case .template(let s):
                asked = []
                do { value = try interpolator.interpolate(s) } catch {
                    issues.append((entry.line, .invalid("\(file) 第 \(entry.line) 行：\(error.message)")))
                    continue
                }
                uses[entry.key, default: []].formUnion(asked)
            }
            values.append((entry.key, value))
            defined[entry.key] = value
        }
        // 切的时候和替换的时候发现的问题，按行号排在一起报
        if !issues.isEmpty { throw ComposeError(issues.sorted { $0.line < $1.line }.map(\.issue)) }
        return Parsed(values: values, entries: entries, uses: uses)
    }

    /// 只切成赋值、不替换变量；有看不懂的行时报错
    static func entries(_ text: String, file: String) throws(ComposeError) -> [Entry] {
        let (entries, issues) = scan(text, file: file)
        if !issues.isEmpty { throw ComposeError(issues.map(\.issue)) }
        return entries
    }

    private static func scan(_ text: String, file: String) -> (entries: [Entry], issues: [(line: Int, issue: ComposeIssue)]) {
        var entries: [Entry] = []
        var issues: [(line: Int, issue: ComposeIssue)] = []
        func isKey(_ text: String) -> Bool {
            !text.isEmpty && text.allSatisfy { $0 == "_" || $0 == "." || $0 == "-" || $0.isLetter || $0.isNumber }
        }
        var chars = Array(text)[...]
        var lineNumber = 1

        func takeLine() -> String {
            var line = ""
            while let c = chars.first {
                chars.removeFirst()
                if c == "\n" || c == "\r\n" { lineNumber += 1; break }
                line.append(c)
            }
            return line
        }

        while !chars.isEmpty {
            let startLine = lineNumber
            var line = takeLine().trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export ") { line = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
            guard let eq = line.firstIndex(of: "=") else {
                guard isKey(line) else {
                    issues.append((startLine, .invalid("\(file) 第 \(startLine) 行：看不懂这一行，要写成 KEY=VALUE：\(line)")))
                    continue
                }
                entries.append(Entry(key: line, line: startLine, value: .inherited))
                continue
            }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            guard isKey(key) else {
                issues.append((startLine, .invalid("\(file) 第 \(startLine) 行：变量名不对：\(key)")))
                continue
            }
            var rest = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if let quote = rest.first, quote == "'" || quote == "\"" {
                // 引号里的值可以跨行
                rest.removeFirst()
                var body = ""
                var closed = false
                while true {
                    var escaped = false
                    var consumed = 0
                    for c in rest {
                        consumed += 1
                        if quote == "\"", escaped {
                            switch c {
                            case "n": body.append("\n")
                            case "t": body.append("\t")
                            case "r": body.append("\r")
                            // 转义出来的 $ 是字面的：写成 $$，后面的变量替换把它还原成一个 $，不当成变量开头
                            case "$": body.append("$$")
                            default: body.append(c)
                            }
                            escaped = false
                        } else if quote == "\"", c == "\\" {
                            escaped = true
                        } else if c == quote {
                            closed = true
                            break
                        } else {
                            body.append(c)
                        }
                    }
                    if closed {
                        let tail = rest.dropFirst(consumed).trimmingCharacters(in: .whitespaces)
                        if !tail.isEmpty, !tail.hasPrefix("#") {
                            issues.append((startLine, .invalid("\(file) 第 \(startLine) 行：引号后面还有内容：\(tail)")))
                        }
                        break
                    }
                    if chars.isEmpty { break }
                    body.append("\n")
                    rest = takeLine()
                }
                if !closed {
                    issues.append((startLine, .invalid("\(file) 第 \(startLine) 行：引号没有闭合")))
                    continue
                }
                entries.append(Entry(key: key, line: startLine, value: quote == "\"" ? .template(body) : .literal(body)))
            } else {
                if let hash = rest.range(of: " #") { rest = String(rest[..<hash.lowerBound]) }
                entries.append(Entry(key: key, line: startLine, value: .template(rest.trimmingCharacters(in: .whitespaces))))
            }
        }
        return (entries, issues)
    }
}
