//
//  GnoixMCPHostKit.swift
//  RemoteMCP plugin（自宿主版适配）
//  Summary (EN): Host-side helpers behind the MCP tools: windows, app config, IPA install, screenshots, UI automation, keep-alive, logs.
//
//  Ported from LiveContainer's remote-control layer (AGPL-3.0). Gnoix's own MCP server only exposed
//  app/tweak/log primitives; this adds the rest of what an agent needs to drive the container:
//  window control, IPA install/uninstall, host screenshots, host-side UI automation, keep-alive.
//
//  Everything here runs on the main actor because it touches UIKit and the container manager.
//

import Foundation
import UIKit
import GnoixPluginKit

@MainActor
public final class GnoixMCPHostKit {
    public static let shared = GnoixMCPHostKit()
    private init() {
        // Listen for the guest's one-shot crash dump (guest pushes its log tail right before dying).
        GnoixGuestClient.CrashReceiver.shared.start()
        // Companion dylibs dial in here; without one the tools transparently use the sidecar.
        GnoixGuestClient.AgentBridge.shared.start()
    }

    // 插件版：宿主容器/多任务能力一律经 GnoixMCPRegistry.hostBridge，本地只留客态与文件类工具。

    // MARK: - Jobs (async work: URL installs)

    private var jobs: [String: [String: Any]] = [:]

    private func jobUpdate(_ id: String, _ patch: [String: Any]) {
        var job = jobs[id] ?? ["id": id, "createdAt": Date().timeIntervalSince1970]
        for (key, value) in patch { job[key] = value }
        jobs[id] = job
        if jobs.count > 50 {
            let oldest = jobs.sorted { ($0.value["createdAt"] as? Double ?? 0) < ($1.value["createdAt"] as? Double ?? 0) }
            for entry in oldest.prefix(jobs.count - 50) { jobs.removeValue(forKey: entry.key) }
        }
    }

    public func job(_ id: String) -> [String: Any] {
        jobs[id] ?? ["id": id, "status": "unknown", "message": "没有该任务（进程重启后任务表会清空）"]
    }

    public func installReplayAgent() -> [String: Any] {
        let fm = FileManager.default
        guard let src = Bundle.main.path(forResource: "GnoixReplayAgent", ofType: "dylib") else {
            return ["ok": false, "error": "GnoixReplayAgent.dylib is not bundled in this build"]
        }
        let dir = GnoixGuestClient.sharedDocumentsURL.appendingPathComponent("SharedTweaks", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dst = dir.appendingPathComponent("GnoixReplayAgent.dylib")
        try? fm.removeItem(at: dst)
        do {
            try fm.copyItem(atPath: src, toPath: dst.path)
        } catch {
            return ["ok": false, "error": "copy failed: \(error.localizedDescription)"]
        }
        let size = (try? fm.attributesOfItem(atPath: dst.path)[.size] as? Int) ?? 0
        return ["ok": true, "path": dst.path, "bytes": size,
                "next": "call toggle_tweak {app_id, tweak_id:\"GnoixReplayAgent.dylib\", is_shared:true, enabled:true} then relaunch the app"]
    }

    /// 播放器 UA（直播/点播分开）：与设置页共用同一批 UserDefaults 键
    public func playerUA(_ update: [String: Any]?) -> [String: Any] {
        let d = UserDefaults.standard
        if let update {
            if let v = update["enabled"] as? Bool { d.set(v, forKey: "gnoix.playerUA.enabled") }
            if let v = update["live_ua"] as? String { d.set(v, forKey: "gnoix.playerUA.live") }
            if let v = update["vod_ua"] as? String { d.set(v, forKey: "gnoix.playerUA.vod") }
            if let v = update["mode"] as? String { d.set(v, forKey: "gnoix.playerUA.mode") }
        }
        return ["ok": true,
                "enabled": d.bool(forKey: "gnoix.playerUA.enabled"),
                "live_ua": d.string(forKey: "gnoix.playerUA.live") ?? "",
                "vod_ua": d.string(forKey: "gnoix.playerUA.vod") ?? "",
                "mode": d.string(forKey: "gnoix.playerUA.mode") ?? "auto",
                "note": "生效需重新打开播放页；auto 判定看 /live/、channel、?live 或 m3u8 且无 duration/start/end"]
    }

    /// 读写 dylib 的录制参数（speed / loop / stepDelayMs / matchBy / onError / showOverlay / ripple）
    public func agentParams(_ params: [String: Any]?) async -> [String: Any] {
        guard let pid = GnoixGuestClient.shared.pidHint,
              GnoixGuestClient.AgentBridge.shared.agent(pid: pid) != nil else {
            return ["ok": false, "mode": "sidecar", "reason": "no companion dylib connected"]
        }
        if let params {
            GnoixGuestClient.AgentBridge.shared.send(pid: pid, payload: ["cmd": "params_set", "params": params])
        } else {
            GnoixGuestClient.AgentBridge.shared.send(pid: pid, payload: ["cmd": "params_get"])
        }
        try? await Task.sleep(nanoseconds: 350_000_000)
        let snap = GnoixGuestClient.AgentBridge.shared.status(pid: pid) ?? [:]
        return ["ok": true, "pid": pid, "params": snap["params"] ?? [:]]
    }

    /// 显隐 dylib 的录制悬浮窗
    public func agentUI(show: Bool) -> [String: Any] {
        guard let pid = GnoixGuestClient.shared.pidHint else {
            return ["ok": false, "error": "no target guest"]
        }
        let sent = GnoixGuestClient.AgentBridge.shared.send(pid: pid, payload: ["cmd": show ? "ui_show" : "ui_hide"])
        return ["ok": sent, "pid": pid, "overlay": show ? "shown" : "hidden"]
    }

    /// dylib 主动推上来的数据（录制步骤、日志、统计）
    public func agentEvents(limit: Int) -> [String: Any] {
        guard let pid = GnoixGuestClient.shared.pidHint else {
            return ["ok": false, "error": "no target guest (launch an app or call guest_target first)"]
        }
        let list = GnoixGuestClient.AgentBridge.shared.events(pid: pid, limit: limit)
        return ["ok": true, "pid": pid, "count": list.count, "events": list]
    }

    /// 要一份 agent 的状态/统计（它会异步推回来，这里等 0.4s 取最新快照）
    public func agentStatus() async -> [String: Any] {
        guard let pid = GnoixGuestClient.shared.pidHint,
              GnoixGuestClient.AgentBridge.shared.agent(pid: pid) != nil else {
            return ["ok": false, "mode": "sidecar",
                    "reason": "no companion dylib connected on 127.0.0.1:\(GnoixGuestClient.AgentBridge.port)"]
        }
        GnoixGuestClient.AgentBridge.shared.send(pid: pid, payload: ["cmd": "status"])
        try? await Task.sleep(nanoseconds: 400_000_000)
        let snap = GnoixGuestClient.AgentBridge.shared.status(pid: pid) ?? [:]
        return ["ok": true, "pid": pid, "snapshot": snap]
    }

    /// 透传任意命令给 dylib（tap/swipe/text/key/record_start/record_stop/rules_get/...）
    public func agentCommand(cmd: String, args: [String: Any]) -> [String: Any] {
        guard let pid = GnoixGuestClient.shared.pidHint else {
            return ["ok": false, "error": "no target guest (launch an app or call guest_target first)"]
        }
        var payload = args
        payload["cmd"] = cmd
        let sent = GnoixGuestClient.AgentBridge.shared.send(pid: pid, payload: payload)
        return ["ok": sent, "pid": pid, "cmd": cmd,
                "note": sent ? "delivered; read replies with agent_events / agent_status"
                             : "no companion dylib connected"]
    }

    // MARK: - unified input (works with and without the companion dylib)

    private var scriptsDirectory: URL {
        let dir = GnoixGuestClient.sharedDocumentsURL.appendingPathComponent("GnoixRemoteControl/scripts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Which control path is live for the current target guest.
    public func inputStatus() -> [String: Any] {
        let pid = GnoixGuestClient.shared.pidHint ?? 0
        let agents = GnoixGuestClient.AgentBridge.shared.connected
        let agent = pid > 0 ? GnoixGuestClient.AgentBridge.shared.agent(pid: pid) : nil
        let mode = agent != nil ? "agent" : "sidecar"
        var caps = ["tap", "text", "tree", "screenshot", "ocr"]
        if agent != nil { caps += ["record", "replay", "swipe"] }
        return ["ok": true, "mode": mode, "pid": pid,
                "agentConnected": agent != nil,
                "agents": agents.map { ["pid": $0.pid, "bundle": $0.bundle, "caps": $0.caps] },
                "capabilities": caps,
                "bridgePort": GnoixGuestClient.AgentBridge.port,
                "bridgeError": GnoixGuestClient.AgentBridge.shared.lastError ?? NSNull(),
                "note": agent != nil
                    ? "companion dylib connected: recording/replay available"
                    : "no companion dylib: falling back to the in-process sidecar (tap/text/tree/screenshot/ocr still work)"]
    }

    public func inputTap(x: Double, y: Double) async throws -> [String: Any] {
        if let pid = GnoixGuestClient.shared.pidHint,
           GnoixGuestClient.AgentBridge.shared.send(pid: pid, payload: ["cmd": "tap", "x": x, "y": y]) {
            return ["ok": true, "via": "agent", "x": x, "y": y]
        }
        let r = try await GnoixGuestClient.shared.tap(x: x, y: y)
        return ["ok": true, "via": "sidecar", "result": r]
    }

    public func inputText(_ text: String) async throws -> [String: Any] {
        if let pid = GnoixGuestClient.shared.pidHint,
           GnoixGuestClient.AgentBridge.shared.send(pid: pid, payload: ["cmd": "text", "text": text]) {
            return ["ok": true, "via": "agent", "text": text]
        }
        let r = try await GnoixGuestClient.shared.text(text, replace: false)
        return ["ok": true, "via": "sidecar", "result": r]
    }

    public func inputSwipe(fromX: Double, fromY: Double, toX: Double, toY: Double, ms: Int) async throws -> [String: Any] {
        if let pid = GnoixGuestClient.shared.pidHint,
           GnoixGuestClient.AgentBridge.shared.send(pid: pid, payload: ["cmd": "swipe", "x1": fromX, "y1": fromY, "x2": toX, "y2": toY, "ms": ms]) {
            return ["ok": true, "via": "agent"]
        }
        throw GnoixGuestError("swipe needs the companion dylib (sidecar only exposes discrete taps)")
    }

    public func recordStart() async throws -> [String: Any] {
        guard GnoixGuestClient.shared.pidHint != nil else {
            throw GnoixGuestError("no target guest (launch an app or call guest_target first)")
        }
        if let pid = GnoixGuestClient.shared.pidHint,
           GnoixGuestClient.AgentBridge.shared.send(pid: pid, payload: ["cmd": "record_start"]) {
            return ["ok": true, "via": "agent", "recording": true]
        }
        let r = try await GnoixGuestClient.shared.record(action: "start")
        return ["ok": true, "via": "sidecar", "recording": true, "result": r]
    }

    public func recordStop(saveAs name: String?) async throws -> [String: Any] {
        var steps: [[String: Any]] = []
        var via = "sidecar"
        if let pid = GnoixGuestClient.shared.pidHint,
           GnoixGuestClient.AgentBridge.shared.send(pid: pid, payload: ["cmd": "record_stop"]) {
            via = "agent"
        } else {
            let r = try await GnoixGuestClient.shared.record(action: "stop")
            steps = (r["steps"] as? [[String: Any]]) ?? []
        }
        let stamp = Int(Date().timeIntervalSince1970)
        let scriptName = (name?.isEmpty == false ? name! : "script-\(stamp)") + ".json"
        let url = scriptsDirectory.appendingPathComponent(scriptName)
        var payload: [String: Any] = ["name": scriptName, "createdAt": stamp, "steps": steps]
        if via == "agent" { payload["note"] = "steps are streamed by the dylib; check agent log for the payload" }
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) {
            try? data.write(to: url)
        }
        return ["ok": true, "via": via, "path": url.path, "count": steps.count]
    }

    public func scriptList() -> [[String: Any]] {
        guard let files = try? FileManager.default.contentsOfDirectory(at: scriptsDirectory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [] }
        return files.filter { $0.pathExtension == "json" }.compactMap { url -> [String: Any]? in
            guard let data = try? Data(contentsOf: url),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
            let steps = obj["steps"] as? [[String: Any]] ?? []
            return ["name": url.lastPathComponent, "count": steps.count,
                    "modified": (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.description ?? ""]
        }.sorted { ($0["modified"] as? String ?? "") > ($1["modified"] as? String ?? "") }
    }

    public func scriptReplay(name: String, speed: Double) async throws -> [String: Any] {
        let url = scriptsDirectory.appendingPathComponent(name.hasSuffix(".json") ? name : name + ".json")
        guard let data = try? Data(contentsOf: url),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let steps = obj["steps"] as? [[String: Any]], !steps.isEmpty else {
            throw GnoixGuestError("script not found or empty: \(name)")
        }
        let factor = speed <= 0 ? 1.0 : speed
        var lastT = 0.0
        var performed = 0
        for step in steps {
            let t = (step["t"] as? Double) ?? lastT
            var delay = (t - lastT) / 1000.0 / factor
            if delay < 0 { delay = 0 }
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            lastT = t
            let op = (step["op"] as? String) ?? ""
            let x = (step["x"] as? Double) ?? Double(step["x"] as? Int ?? 0)
            let y = (step["y"] as? Double) ?? Double(step["y"] as? Int ?? 0)
            if op == "ended" || op == "tap" {
                _ = try? await inputTap(x: x, y: y)
                performed += 1
            } else if op == "text", let text = step["text"] as? String {
                _ = try? await inputText(text)
                performed += 1
            }
        }
        return ["ok": true, "script": url.lastPathComponent, "steps": steps.count,
                "performed": performed, "speed": factor]
    }

    /// 立即让 guest 上报一次日志尾部（等价于"崩溃前的快照"，但主动触发）
    public func guestDump(reason: String) async throws -> [String: Any] {
        let sent = try await GnoixGuestClient.shared.dumpLog(reason: reason)
        try? await Task.sleep(nanoseconds: 400_000_000)
        var out: [String: Any] = ["ok": true, "sent": sent]
        if let dump = GnoixGuestClient.CrashReceiver.latest() {
            out["dump"] = ["path": dump.path, "tail": String(dump.text.suffix(4000))]
        } else {
            out["dump"] = NSNull()
            out["hint"] = "接收端没有收到数据；检查 crash_report.receiver.state 是否 listening"
        }
        return out
    }

    /// 轮询式等待（host 侧实现，不常驻）：脚本化操作里"点了之后等结果"比 sleep 靠谱。
    /// mode=text 等控件树里出现某段文字；mode=ocr 等 OCR 出某段文字；mode=change 等界面发生变化。
    public func guestWait(mode: String, text: String?, timeout: Double) async -> [String: Any] {
        let client = GnoixGuestClient.shared
        let deadline = Date().addingTimeInterval(max(0.5, min(timeout, 120)))
        var lastSignature = ""
        var polls = 0
        while Date() < deadline {
            polls += 1
            if mode == "ocr" {
                if let result = try? await client.ocr(), let items = result["items"] as? [[String: Any]] {
                    let texts = items.compactMap { $0["text"] as? String }
                    if let needle = text, !needle.isEmpty {
                        if let hit = texts.first(where: { $0.localizedCaseInsensitiveContains(needle) }) {
                            return ["ok": true, "matched": hit, "polls": polls, "items": texts.count]
                        }
                    } else if !texts.isEmpty {
                        return ["ok": true, "items": texts.count, "texts": Array(texts.prefix(10)), "polls": polls]
                    }
                }
            } else if let tree = try? await client.tree(), let elements = tree["elements"] as? [[String: Any]] {
                let texts = elements.map { ($0["text"] as? String) ?? ($0["label"] as? String) ?? "" }.filter { !$0.isEmpty }
                let signature = texts.joined(separator: "|")
                if mode == "change" {
                    if !lastSignature.isEmpty && signature != lastSignature {
                        return ["ok": true, "changed": true, "polls": polls, "elements": elements.count,
                                "sample": Array(texts.prefix(8))]
                    }
                    lastSignature = signature
                } else if let needle = text, !needle.isEmpty {
                    if let hit = texts.first(where: { $0.localizedCaseInsensitiveContains(needle) }) {
                        return ["ok": true, "matched": hit, "polls": polls, "elements": elements.count]
                    }
                } else if !elements.isEmpty {
                    return ["ok": true, "elements": elements.count, "polls": polls]
                }
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return ["ok": false, "timeout": true, "mode": mode, "polls": polls,
                "hint": "条件没在超时内出现；可加大 timeout 或改用 guest_tree 看当前结构"]
    }

    public func crashReport(kind: String = "all", limit: Int = 200) -> [String: Any] {
        let docs = GnoixGuestClient.sharedDocumentsURL
        var wanted: [(String, URL)] = []
        switch kind {
        case "guest":  wanted = [("GnoixGuestCrash.txt", docs.appendingPathComponent("GnoixGuestCrash.txt"))]
        case "process":wanted = [("GnoixLiveProcessCrash.txt", docs.appendingPathComponent("GnoixLiveProcessCrash.txt"))]
        case "host":   wanted = []
        default:
            wanted = [("GnoixGuestCrash.txt", docs.appendingPathComponent("GnoixGuestCrash.txt")),
                      ("GnoixLiveProcessCrash.txt", docs.appendingPathComponent("GnoixLiveProcessCrash.txt"))]
        }

        var files: [[String: Any]] = []
        for (name, url) in wanted {
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
            let text = String(data: data, encoding: .utf8) ?? ""
            let lines = text.components(separatedBy: "\n")
            files.append([
                "name": name,
                "path": url.path,
                "bytes": data.count,
                "lines": lines.count,
                "tail": lines.suffix(max(1, limit)).joined(separator: "\n")
            ])
        }

        var lastCrash = ""
        if let details = SystemLogManager.shared.lastCrashDetails { lastCrash = details }

        var out: [String: Any] = ["ok": true, "files": files, "found": files.count,
                                  "receiver": ["port": GnoixGuestClient.CrashReceiver.port,
                                               "state": GnoixGuestClient.CrashReceiver.shared.state]]
        if !lastCrash.isEmpty {
            let lines = lastCrash.components(separatedBy: "\n")
            out["lastCrash"] = lines.suffix(max(1, limit)).joined(separator: "\n")
        }

        // The two *.txt black boxes only fire when a child dies within two seconds of launch.
        // Anything that crashes later leaves its stack in container_boot.log instead, which is where
        // a normal "app worked for 20s then died" case ends up - so mine that file too.
        if kind == "all" || kind == "boot" {
            let bootURL = docs.appendingPathComponent("container_boot.log")
            if let data = try? Data(contentsOf: bootURL), !data.isEmpty {
                let all = (String(data: data, encoding: .utf8) ?? "").components(separatedBy: "\n")
                let markers = ["未捕获异常", "Exception", "崩溃", "子进程已退出", "秒退", "SIGSEGV", "SIGABRT"]
                var lastIndex = -1
                for (i, line) in all.enumerated() where markers.contains(where: { line.contains($0) }) {
                    lastIndex = i
                }
                if lastIndex >= 0 {
                    // 往前翻到上一次"子进程已退出"为止，避免把上一轮崩溃的堆栈也带进来
                    var lower = max(0, lastIndex - 80)
                    if lastIndex > 5 {
                        for i in stride(from: lastIndex - 1, through: max(0, lastIndex - 80), by: -1)
                        where all[i].contains("子进程已退出") {
                            lower = i + 1
                            break
                        }
                    }
                    let slice = all[lower...min(all.count - 1, lastIndex + 3)]
                    out["bootCrash"] = slice.joined(separator: "\n")
                    out["bootCrashLine"] = lastIndex + 1
                }
                out["bootLog"] = ["path": bootURL.path, "bytes": data.count, "lines": all.count]
            }
            // 客态崩溃瞬间主动推过来的日志尾部（见 LCGuestCrashDump），比任何事后读盘都可靠
            if let dump = GnoixGuestClient.CrashReceiver.latest() {
                let lines = dump.text.components(separatedBy: "\n")
                out["crashDump"] = ["path": dump.path, "lines": lines.count,
                                    "tail": lines.suffix(max(1, limit)).joined(separator: "\n")]
            }
            // 手动快照：guest 容器会随进程消失，只有 guest_logs{save:true} 存下来的副本能留下
            let snapDir = docs.appendingPathComponent("GnoixRemoteControl")
            if let files = try? FileManager.default.contentsOfDirectory(at: snapDir, includingPropertiesForKeys: [.contentModificationDateKey]) {
                let snaps = files.filter { $0.lastPathComponent.hasPrefix("snapshot-") }
                    .sorted { a, b in
                        let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                        let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                        return da > db
                    }
                if let newest = snaps.first, let text = try? String(contentsOf: newest, encoding: .utf8) {
                    let lines = text.components(separatedBy: "\n")
                    out["snapshotLog"] = ["path": newest.path, "lines": lines.count,
                                          "tail": lines.suffix(max(1, limit)).joined(separator: "\n")]
                }
            }
        }
        return out
    }

    public func logText(limit: Int) -> String {
        let text = SystemLogManager.shared.getExportText()
        let lines = text.components(separatedBy: "\n")
        return lines.suffix(max(1, limit)).joined(separator: "\n")
    }

    // MARK: - Host-side UI automation
    //
    // 客态还没起来时（安装对话框、容器设置页），需要点的是宿主自己的界面，所以单独一套。

    private struct HostNode {
        let view: UIView
        let text: String
        let identifier: String
        let frame: CGRect
        let activatable: Bool
        let className: String
    }

    private func collectHostNodes() -> [HostNode] {
        var out: [HostNode] = []
        var queue: [UIView] = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .filter { !$0.isHidden && $0.alpha > 0.01 }
        var guardCount = 0
        while !queue.isEmpty, guardCount < 4000 {
            guardCount += 1
            let view = queue.removeFirst()
            queue.append(contentsOf: view.subviews)

            // 拆成多条语句：一次性写成 ?? 链会让类型检查器超时（真机 CI 上就是这样挂的）
            var rawLabel: String?
            if let value = (view as? UILabel)?.text {
                rawLabel = value
            } else if let value = (view as? UITextField)?.text {
                rawLabel = value
            } else if let value = (view as? UITextField)?.placeholder {
                rawLabel = value
            } else if let value = (view as? UITextView)?.text {
                rawLabel = value
            } else if let value = (view as? UIButton)?.title(for: .normal) {
                rawLabel = value
            } else {
                rawLabel = view.accessibilityLabel
            }

            let text: String = (rawLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let identifier: String = view.accessibilityIdentifier ?? ""
            guard !text.isEmpty || !identifier.isEmpty else { continue }

            let frame: CGRect = view.convert(view.bounds, to: nil)
            guard frame.width > 2, frame.height > 2 else { continue }

            let isControl: Bool = (view as? UIControl) != nil
            let activatable: Bool = isControl || view.isAccessibilityElement || view.accessibilityTraits.contains(.button)
            let className: String = String(describing: type(of: view))
            out.append(HostNode(view: view, text: text, identifier: identifier, frame: frame,
                                activatable: activatable, className: className))
        }
        return out
    }

    public func uiTree() -> [[String: Any]] {
        collectHostNodes().enumerated().map { index, node in
            ["index": index, "className": node.className, "text": node.text, "identifier": node.identifier,
             "frame": ["x": Double(node.frame.origin.x), "y": Double(node.frame.origin.y),
                       "w": Double(node.frame.width), "h": Double(node.frame.height)],
             "activatable": node.activatable]
        }
    }

    public func uiActivate(_ spec: [String: Any]) -> [String: Any] {
        let nodes = collectHostNodes()
        var target: HostNode?
        if let index = spec["index"] as? Int, index >= 0, index < nodes.count {
            target = nodes[index]
        } else if let identifier = spec["identifier"] as? String, !identifier.isEmpty {
            target = nodes.first { $0.identifier == identifier } ?? nodes.first { $0.identifier.contains(identifier) }
        } else if let label = spec["label"] as? String, !label.isEmpty {
            target = nodes.first { $0.text == label } ?? nodes.first { $0.text.contains(label) }
        } else if let text = spec["text"] as? String, !text.isEmpty {
            target = nodes.first { $0.text.contains(text) }
        }
        guard let node = target else {
            return ["ok": false, "detail": "没有匹配的控件（先调用 ui_tree 看有哪些）"]
        }
        if let control = node.view as? UIControl {
            control.sendActions(for: .touchUpInside)
            return ["ok": true, "detail": "sendActions on \(node.className)", "text": node.text]
        }
        if node.view.accessibilityActivate() {
            return ["ok": true, "detail": "accessibilityActivate on \(node.className)", "text": node.text]
        }
        return ["ok": false, "detail": "该控件不可激活: \(node.className)"]
    }

    public func uiTap(x: Double, y: Double) -> [String: Any] {
        let point = CGPoint(x: x, y: y)
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { !$0.isHidden && $0.frame.contains(point) }) else {
            return ["ok": false, "detail": "坐标不在任何窗口内"]
        }
        let hit = window.hitTest(point, with: nil)
        if let control = hit as? UIControl {
            control.sendActions(for: .touchUpInside)
            return ["ok": true, "detail": "hit \(type(of: control))", "text": control.accessibilityLabel ?? ""]
        }
        return ["ok": false, "detail": "命中的是 \(hit.map { String(describing: type(of: $0)) } ?? "nil")，不是可点控件"]
    }

    public func uiText(_ value: String, replace: Bool) -> [String: Any] {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
        func findIn(_ view: UIView) -> UIView? {
            if view.isFirstResponder { return view }
            for sub in view.subviews {
                if let hit = findIn(sub) { return hit }
            }
            return nil
        }
        var target: UIView?
        for window in windows {
            if let hit = findIn(window) { target = hit; break }
        }
        if target == nil {
            func firstInput(_ view: UIView) -> UIView? {
                if view is UITextField || view is UITextView { return view }
                for sub in view.subviews {
                    if let hit = firstInput(sub) { return hit }
                }
                return nil
            }
            for window in windows {
                if let hit = firstInput(window) { target = hit; break }
            }
        }
        guard let field = target else {
            return ["ok": false, "detail": "宿主界面里没有可输入的控件"]
        }
        if let textField = field as? UITextField {
            textField.text = replace ? value : (textField.text ?? "") + value
            textField.sendActions(for: .editingChanged)
            return ["ok": true, "detail": "UITextField 已写入"]
        }
        if let textView = field as? UITextView {
            textView.text = replace ? value : textView.text + value
            NotificationCenter.default.post(name: UITextView.textDidChangeNotification, object: textView)
            return ["ok": true, "detail": "UITextView 已写入"]
        }
        if let keyInput = field as? UIKeyInput {
            keyInput.insertText(value)
            return ["ok": true, "detail": "insertText 已写入"]
        }
        return ["ok": false, "detail": "不支持的输入控件"]
    }
}
