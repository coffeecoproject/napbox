// x-napbox.dev_accounts：项目登记的开发账号清单。每个环境的主机名、端口不同，浏览器和钥匙串存的密码换了分支填不出来，
// 账号由项目固定下来、写在仓库的一个文件里；up、env 的结果带上这个文件，agent 起环境时就知道去哪拿，不问用户。
import Foundation

// 每个项目都要有：没登记的也在结果里提一句，已经接入的项目起环境时就会被提醒补上。
public enum DevAccounts {
    /// 登记的文件（没登记是 nil）现在能不能用：能用是 nil，不能用是给 agent 看的说明。每次现查：文件可能在 up 之后才写、或者被挪走
    public static func problem(_ file: String?) -> String? {
        guard let file else {
            return "compose 没有登记开发账号清单（x-napbox.dev_accounts）：每个项目都要有固定的开发账号。按 napbox 技能「开发账号」一节准备账号和开发登录，清单写进仓库里的一个文件（比如 docs/dev-accounts.md），在 compose 顶层写 x-napbox: {dev_accounts: docs/dev-accounts.md}，再重新 up"
        }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: file, isDirectory: &directory) else {
            return "x-napbox.dev_accounts 登记的开发账号清单 \(file) 不存在：按 napbox 技能「开发账号」一节把清单写进这个文件，或者改 compose 里登记的路径（改完重新 up）"
        }
        if directory.boolValue {
            return "x-napbox.dev_accounts 登记的 \(file) 是目录，要写成清单文件本身（比如 docs/dev-accounts.md）"
        }
        return nil
    }
}
