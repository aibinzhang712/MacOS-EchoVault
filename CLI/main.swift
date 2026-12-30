import Darwin
import Foundation

private let version = "2.10.0"
private let build = 35
private let help = """
echovault-ctl \(version) (\(build))  查询与整理 EchoVault 录音

用法
  echovault-ctl lookup 目标 [通用选项]
  echovault-ctl retitle 目标 --topic <主题> [整理选项] [通用选项]
  echovault-ctl list [--limit <正整数>] [--unlabeled] [通用选项]
  echovault-ctl categories [通用选项]
  echovault-ctl --help | --version [--json]

目标（三选一）
  --id <UUID>               按录音 ID 查询
  --inbox <路径或文件名>     支持已删除的分片。同名多条时需改用 ID
  --vault <原件路径>         支持尚未登记的旧录音

整理选项
  --category <分类>         省略则保留，先用 categories 查看可选分类
  --allow-new-category     确需新建分类时使用
  --customer <客户>         省略则保留，传空字符串等同于清空
  --clear-customer         清空客户，与 --customer 互斥
  --actor <名称>            写入整理历史，默认为 echovault-ctl
  --note <说明>             写入整理历史
  --dry-run                仅校验并显示预计变更，不移动原件或写入台账

常规存档按原录音时间归档，随手存只在原目录改名。list 默认显示最近 20 条，
加 --unlabeled 仅显示仍使用默认标题的录音。

通用选项
  --app-support <目录>      指定台账和投递任务所在目录
  --vault-root <目录>       指定识别旧录音所用的永久库根目录
  --json                   成功和失败均向标准输出写入 JSON，失败退出码非零
"""

private struct Response: Encodable {
    var ok = true
    var entry: RecordingCatalogEntry?
    var entries: [RecordingCatalogEntry]?
    var categories: [String]?
    var previousPath: String?
    var newPath: String?
    var newCategoryCreated: Bool?
    var dryRun: Bool?
    var version: String?
    var build: Int?
    var help: String?
    var error: String?
    var code: String?
    var existingCategories: [String]?
    var candidates: [CatalogCandidate]?
}

private struct UsageError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

private enum Command: String {
    case lookup, retitle, list, categories
    case help = "--help", version = "--version"

    var options: Set<String> {
        let common: Set<String> = ["--app-support", "--vault-root", "--json"]
        let selectors: Set<String> = ["--id", "--inbox", "--vault"]
        switch self {
        case .lookup:
            return common.union(selectors)
        case .retitle:
            return common.union(selectors).union([
                "--topic", "--category", "--allow-new-category", "--customer",
                "--clear-customer", "--actor", "--note", "--dry-run"
            ])
        case .list: return common.union(["--limit", "--unlabeled"])
        case .categories: return common
        case .help, .version: return ["--json"]
        }
    }
}

private struct Arguments {
    let command: Command
    private var values: [String: String] = [:]

    init(_ args: [String]) throws {
        guard let first = args.first, let command = Command(rawValue: first) else {
            throw UsageError("缺少命令或命令无效，请运行 echovault-ctl --help。")
        }
        self.command = command
        let flags: Set<String> = ["--allow-new-category", "--clear-customer", "--dry-run", "--unlabeled", "--json"]
        var items = args.dropFirst().makeIterator()
        while let key = items.next() {
            guard command.options.contains(key) else {
                throw UsageError("当前命令包含无效参数，请运行 echovault-ctl --help。")
            }
            guard values[key] == nil else { throw UsageError("\(key) 不能重复。") }
            if flags.contains(key) {
                values[key] = ""
                continue
            }
            guard let value = items.next(), !value.hasPrefix("--"),
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (key == "--customer" && value.isEmpty)
            else { throw UsageError("\(key) 缺少有效值。") }
            values[key] = value
        }
        if values["--clear-customer"] != nil && values["--customer"] != nil {
            throw UsageError("--customer 与 --clear-customer 不能同时使用。")
        }
    }

    private func selector() throws -> RecordingSelector {
        guard ["--id", "--inbox", "--vault"].filter({ values[$0] != nil }).count == 1 else {
            throw UsageError("请从 --id、--inbox、--vault 中选择一个目标。")
        }
        if let raw = values["--id"] {
            guard let id = UUID(uuidString: raw) else { throw UsageError("--id 需要合法的 UUID。") }
            return .id(id)
        }
        if let name = values["--inbox"] { return .inbox((name as NSString).expandingTildeInPath) }
        guard let path = values["--vault"] else { throw UsageError("缺少原件路径。") }
        return .vault(URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
    }

    private func directory(_ key: String) -> URL? {
        values[key].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
    }

    private func summary(_ entry: RecordingCatalogEntry) -> String {
        let title = [entry.category, entry.customer, entry.topic].filter { !$0.isEmpty }.joined(separator: " / ")
        return "\(entry.id.uuidString)  \(entry.recordingDate.formatted(date: .numeric, time: .shortened))  \(title)\n  \(entry.vaultPath)"
    }

    private var store: RecordingCatalogStore {
        RecordingCatalogStore(appSupport: directory("--app-support") ?? RecordingCatalogStore.defaultRoot,
                              vaultRoot: directory("--vault-root"))
    }

    func run() throws -> (Response, String) {
        switch command {
        case .help:
            return (Response(help: help), help)
        case .version:
            return (Response(version: version, build: build), "echovault-ctl \(version) (\(build))")
        case .categories:
            let categories = try store.categories()
            return (Response(categories: categories), categories.joined(separator: "\n"))
        case .list:
            guard let limit = Int(values["--limit"] ?? "20"), limit > 0 else {
                throw UsageError("--limit 需要正整数。")
            }
            let entries = try store.list(limit: limit, unlabeled: values["--unlabeled"] != nil)
            return (Response(entries: entries), entries.isEmpty ? "没有符合条件的录音。" : entries.map(summary).joined(separator: "\n"))
        case .lookup:
            let entry = try store.lookup(selector())
            return (Response(entry: entry), summary(entry))
        case .retitle:
            guard let topic = values["--topic"] else { throw UsageError("retitle 需要 --topic <主题>。") }
            let result = try store.retitle(selector(), topic: topic, category: values["--category"],
                customer: values["--clear-customer"] != nil ? "" : values["--customer"],
                allowNewCategory: values["--allow-new-category"] != nil, actor: values["--actor"] ?? "echovault-ctl",
                note: values["--note"], dryRun: values["--dry-run"] != nil)
            let response = Response(entry: result.entry, previousPath: result.previousPath, newPath: result.newPath,
                                    newCategoryCreated: result.newCategoryCreated, dryRun: result.dryRun)
            let label = result.dryRun ? "预计整理" : "已整理"
            let category = result.newCategoryCreated ? "\n新分类  \(result.entry.category)" : ""
            return (response, "\(label)  \(result.entry.id.uuidString)\n原路径  \(result.previousPath)\n新路径  \(result.newPath)\(category)")
        }
    }
}

private func output(_ response: Response, text: String, json: Bool) {
    if json {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(response) else {
            print(#"{"ok":false,"code":"encoding_failed","error":"无法编码输出。"}"#)
            exit(EXIT_FAILURE)
        }
        print(String(decoding: data, as: UTF8.self))
    } else if response.ok {
        print(text)
    } else {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }
}

private let arguments = Array(CommandLine.arguments.dropFirst())
private let json = arguments.contains("--json")
do {
    let (response, text) = try Arguments(arguments).run()
    output(response, text: text, json: json)
} catch {
    let catalog = error as? CatalogError
    let usage = error as? UsageError
    let message = catalog?.message ?? usage?.message ?? error.localizedDescription
    let code = catalog?.code ?? (usage == nil ? "operation_failed" : "invalid_arguments")
    let response = Response(ok: false, error: message, code: code,
                            existingCategories: catalog?.existingCategories, candidates: catalog?.candidates)
    var lines = [message]
    if let categories = response.existingCategories { lines.append("可用分类  " + categories.joined(separator: "、")) }
    for candidate in response.candidates ?? [] {
        lines.append("\(candidate.id.uuidString)  \(candidate.recordingDate.ISO8601Format())")
    }
    output(response, text: lines.joined(separator: "\n"), json: json)
    exit(EXIT_FAILURE)
}
