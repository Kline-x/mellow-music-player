import Foundation
import JavaScriptCore
import os

#if os(iOS)
import Flutter
#elseif os(macOS)
import FlutterMacOS
#endif

// MARK: - 线程安全单次 FlutterResult 包装（彻底防止 double-reply 崩溃）

private final class OnceFlutterResult {
    private let lock: UnsafeMutablePointer<os_unfair_lock_s> = {
        let ptr = UnsafeMutablePointer<os_unfair_lock_s>.allocate(capacity: 1)
        ptr.initialize(to: os_unfair_lock_s())
        return ptr
    }()
    private var completed: Bool = false
    private let rawResult: FlutterResult

    init(_ result: @escaping FlutterResult) {
        self.rawResult = result
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    func complete(_ value: Any?) {
        os_unfair_lock_lock(lock)
        let shouldSend = !completed
        if shouldSend {
            completed = true
        }
        os_unfair_lock_unlock(lock)

        guard shouldSend else { return }
        if Thread.isMainThread {
            rawResult(value)
        } else {
            DispatchQueue.main.async { [rawResult] in
                rawResult(value)
            }
        }
    }
}

// MARK: - JSExport 原生桥接协议

@objc private protocol MellowJsBridgeExport: JSExport {
    @objc(onInited:)
    func onInited(_ payload: JSValue)

    @objc(onActionResult::)
    func onActionResult(_ callId: JSValue, _ result: JSValue)

    @objc(postHttpRequest:)
    func postHttpRequest(_ req: JSValue)
}

private final class MellowJsBridgeTarget: NSObject, MellowJsBridgeExport {
    weak var owner: MellowJsSandboxInstance?

    init(owner: MellowJsSandboxInstance) {
        self.owner = owner
    }

    func onInited(_ payload: JSValue) {
        owner?.handleOnInited(payload)
    }

    func onActionResult(_ callId: JSValue, _ result: JSValue) {
        owner?.handleOnActionResult(callId: callId, resultValue: result)
    }

    func postHttpRequest(_ req: JSValue) {
        owner?.handlePostHttpRequest(req)
    }
}

// MARK: - 单个音源隔离 JSContext 实例

private final class MellowJsSandboxInstance {
    private struct TimerEntry {
        let workItem: DispatchWorkItem
        let callback: JSValue
        let extraArgs: [JSValue]
    }

    private struct IntervalEntry {
        var workItem: DispatchWorkItem?
        let delaySeconds: TimeInterval
        let callback: JSValue
        let extraArgs: [JSValue]
    }

    private struct PendingAction {
        let result: OnceFlutterResult
        let timeoutWork: DispatchWorkItem
    }

    let sourceId: String
    private let serialQueue: DispatchQueue
    private let vm: JSVirtualMachine
    private let context: JSContext
    private var bridgeTarget: MellowJsBridgeTarget?

    private let onHttpRequestCallback: (_ sourceId: String, _ requestId: String, _ payload: [String: Any]) -> Void
    private let onDisposeCleanupCallback: (_ sourceId: String) -> Void

    private var isDisposed: Bool = false
    private var lastSyncError: String?

    private var nextTimerId: Int = 1
    private var timers: [Int: TimerEntry] = [:]
    private var intervals: [Int: IntervalEntry] = [:]

    private var pendingLoadResult: OnceFlutterResult?
    private var loadTimeoutWork: DispatchWorkItem?
    private var pendingActions: [String: PendingAction] = [:]

    init?(
        sourceId: String,
        onHttpRequest: @escaping (_ sourceId: String, _ requestId: String, _ payload: [String: Any]) -> Void,
        onDisposeCleanup: @escaping (_ sourceId: String) -> Void
    ) {
        guard let vm = JSVirtualMachine(), let ctx = JSContext(virtualMachine: vm) else {
            return nil
        }
        self.sourceId = sourceId
        let instanceToken = UUID().uuidString.prefix(8)
        self.serialQueue = DispatchQueue(label: "com.kline.mellow_music.lx_js_sandbox.\(sourceId).\(instanceToken)")
        self.vm = vm
        self.context = ctx
        self.onHttpRequestCallback = onHttpRequest
        self.onDisposeCleanupCallback = onDisposeCleanup
        self.context.name = "MellowLxSandbox[\(sourceId)]"
    }

    deinit {
        loadTimeoutWork?.cancel()
        loadTimeoutWork = nil
        if let loadResult = pendingLoadResult {
            pendingLoadResult = nil
            loadResult.complete(["ok": false, "error": "沙箱实例已析构"])
        }
        for (_, pending) in pendingActions {
            pending.timeoutWork.cancel()
            pending.result.complete(["ok": false, "error": "沙箱实例已析构"])
        }
        pendingActions.removeAll()
        for (_, entry) in timers {
            entry.workItem.cancel()
        }
        timers.removeAll()
        for (_, entry) in intervals {
            entry.workItem?.cancel()
        }
        intervals.removeAll()
    }

    func loadScript(
        bootstrapJs: String,
        scriptJs: String,
        scriptInfo: Any?,
        result: OnceFlutterResult
    ) {
        serialQueue.async { [weak self] in
            guard let self = self, !self.isDisposed else {
                result.complete(["ok": false, "error": "沙箱实例已销毁"])
                return
            }

            self.pendingLoadResult = result
            let timeout = DispatchWorkItem { [weak self] in
                guard let self = self, !self.isDisposed else { return }
                self.finishLoad(ok: false, sources: nil, error: "loadScript 超时 (3s): 未收到脚本 inited 回调")
            }
            self.loadTimeoutWork = timeout
            self.serialQueue.asyncAfter(deadline: .now() + 3.0, execute: timeout)

            self.setupEnvironment(scriptInfo: scriptInfo)

            self.lastSyncError = nil
            self.context.evaluateScript(bootstrapJs, withSourceURL: URL(string: "mellow://lx_bootstrap.js"))
            if let err = self.lastSyncError {
                self.finishLoad(ok: false, sources: nil, error: "引导脚本异常: \(err)")
                return
            }

            self.lastSyncError = nil
            let safeSourceTag = self.sourceId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "custom"
            self.context.evaluateScript(scriptJs, withSourceURL: URL(string: "mellow://script_\(safeSourceTag).js"))
            if let err = self.lastSyncError {
                self.finishLoad(ok: false, sources: nil, error: "音源脚本异常: \(err)")
                return
            }
        }
    }

    func invokeAction(
        source: String,
        action: String,
        infoJson: String,
        result: OnceFlutterResult
    ) {
        serialQueue.async { [weak self] in
            guard let self = self, !self.isDisposed else {
                result.complete(["ok": false, "error": "脚本沙箱未加载或已释放"])
                return
            }

            let callId = UUID().uuidString
            let timeout = DispatchWorkItem { [weak self] in
                guard let self = self, !self.isDisposed else { return }
                guard let pending = self.pendingActions.removeValue(forKey: callId) else { return }
                pending.result.complete(["ok": false, "error": "invokeAction 超时 (10s)"])
            }
            self.pendingActions[callId] = PendingAction(result: result, timeoutWork: timeout)
            self.serialQueue.asyncAfter(deadline: .now() + 10.0, execute: timeout)

            guard let invokeFn = self.context.objectForKeyedSubscript("__mellowInvokeAction"),
                  !invokeFn.isUndefined,
                  !invokeFn.isNull else {
                if let pending = self.pendingActions.removeValue(forKey: callId) {
                    pending.timeoutWork.cancel()
                    pending.result.complete(["ok": false, "error": "__mellowInvokeAction 未定义"])
                }
                return
            }

            self.lastSyncError = nil
            let retVal = invokeFn.call(withArguments: [source, action, infoJson, callId])

            if let err = self.lastSyncError {
                if let pending = self.pendingActions.removeValue(forKey: callId) {
                    pending.timeoutWork.cancel()
                    pending.result.complete(["ok": false, "error": err])
                }
                return
            }

            // 兼容极少数直接返回同步非 Promise 结果的调用
            if let ret = retVal,
               self.pendingActions[callId] != nil,
               ret.isObject,
               let thenVal = ret.objectForKeyedSubscript("then"),
               thenVal.isUndefined,
               ret.hasProperty("ok"),
               let obj = Self.sanitizeForFlutter(ret.toObject()) as? [String: Any],
               let pending = self.pendingActions.removeValue(forKey: callId) {
                pending.timeoutWork.cancel()
                pending.result.complete(Self.normalizeActionResultDict(obj))
            }
        }
    }

    func deliverHttpResponse(_ responseDict: [String: Any]) {
        serialQueue.async { [weak self] in
            guard let self = self, !self.isDisposed else { return }
            guard let jsonStr = Self.encodeJsonString(responseDict) else { return }

            if let deliverFn = self.context.objectForKeyedSubscript("__mellowDeliverHttpResponse"),
               !deliverFn.isUndefined,
               !deliverFn.isNull {
                deliverFn.call(withArguments: [jsonStr])
                return
            }
            if let aliasFn = self.context.objectForKeyedSubscript("__mellowOnHttpResponse"),
               !aliasFn.isUndefined,
               !aliasFn.isNull {
                aliasFn.call(withArguments: [jsonStr])
            }
        }
    }

    func dispose(reason: String = "沙箱已释放") {
        // 强捕获 self 确保即使管理器已从字典移除该实例，清理与待决回调仍会完整执行后再释放
        serialQueue.async {
            guard !self.isDisposed else { return }
            self.isDisposed = true

            self.loadTimeoutWork?.cancel()
            self.loadTimeoutWork = nil
            if let loadResult = self.pendingLoadResult {
                self.pendingLoadResult = nil
                loadResult.complete(["ok": false, "error": reason])
            }

            for (_, pending) in self.pendingActions {
                pending.timeoutWork.cancel()
                pending.result.complete(["ok": false, "error": reason])
            }
            self.pendingActions.removeAll()

            for (_, entry) in self.timers {
                entry.workItem.cancel()
            }
            self.timers.removeAll()

            for (_, entry) in self.intervals {
                entry.workItem?.cancel()
            }
            self.intervals.removeAll()

            self.bridgeTarget?.owner = nil
            self.bridgeTarget = nil
            self.context.setObject(nil, forKeyedSubscript: "__mellowBridge" as NSString)
            self.context.exceptionHandler = nil
            self.onDisposeCleanupCallback(self.sourceId)
        }
    }

    // MARK: - JS 运行时环境注入

    private func setupEnvironment(scriptInfo: Any?) {
        context.exceptionHandler = { [weak self] _, exception in
            guard let self = self else { return }
            let message = exception?.toString() ?? "Unknown JavaScript error"
            self.lastSyncError = message
        }

        // 确保 globalThis 可用
        context.evaluateScript("if (typeof globalThis === 'undefined') { this.globalThis = this; }")

        // 注入 __mellowSourceId 与 __mellowScriptInfo
        context.setObject(sourceId as NSString, forKeyedSubscript: "__mellowSourceId" as NSString)
        injectScriptInfo(scriptInfo)

        // 注入 console 桥
        setupConsolePolyfill()

        // 注入定时器 polyfill (setTimeout / clearTimeout / setInterval / clearInterval)
        setupTimerPolyfills()

        // 注入原生回调桥 __mellowBridge
        let target = MellowJsBridgeTarget(owner: self)
        self.bridgeTarget = target
        context.setObject(target, forKeyedSubscript: "__mellowBridge" as NSString)
    }

    private func injectScriptInfo(_ scriptInfo: Any?) {
        if let dict = scriptInfo as? [String: Any], let jsonStr = Self.encodeJsonString(dict) {
            let escaped = Self.escapeForJsLiteral(jsonStr)
            context.evaluateScript("globalThis.__mellowScriptInfo = JSON.parse(\(escaped));")
            return
        }
        if let str = scriptInfo as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let escaped = Self.escapeForJsLiteral(str)
            context.evaluateScript("""
            (function() {
              try {
                globalThis.__mellowScriptInfo = JSON.parse(\(escaped));
              } catch (_) {
                globalThis.__mellowScriptInfo = {};
              }
            })();
            """)
            return
        }
        context.evaluateScript("globalThis.__mellowScriptInfo = {};")
    }

    private func setupConsolePolyfill() {
        let logBlock: @convention(block) () -> Void = {
            #if DEBUG
            let args = JSContext.currentArguments() as? [JSValue] ?? []
            let msg = args.map { $0.toString() ?? "undefined" }.joined(separator: " ")
            NSLog("[MellowLxJs] %@", msg)
            #endif
        }
        if let consoleObj = JSValue(newObjectIn: context) {
            consoleObj.setObject(logBlock, forKeyedSubscript: "log" as NSString)
            consoleObj.setObject(logBlock, forKeyedSubscript: "info" as NSString)
            consoleObj.setObject(logBlock, forKeyedSubscript: "warn" as NSString)
            consoleObj.setObject(logBlock, forKeyedSubscript: "error" as NSString)
            consoleObj.setObject(logBlock, forKeyedSubscript: "debug" as NSString)
            context.setObject(consoleObj, forKeyedSubscript: "console" as NSString)
        }
    }

    private func setupTimerPolyfills() {
        let setTimeoutBlock: @convention(block) () -> Int = { [weak self] in
            guard let self = self, !self.isDisposed else { return 0 }
            let args = JSContext.currentArguments() as? [JSValue] ?? []
            guard let first = args.first, !first.isUndefined, !first.isNull else { return 0 }
            let delayMs = args.count > 1 ? max(0.0, args[1].toDouble()) : 0.0
            let extraArgs = args.count > 2 ? Array(args.dropFirst(2)) : []
            return self.scheduleTimeout(callback: first, delaySeconds: delayMs / 1000.0, extraArgs: extraArgs)
        }

        let clearTimeoutBlock: @convention(block) (JSValue) -> Void = { [weak self] idVal in
            guard let self = self, !self.isDisposed else { return }
            guard idVal.isNumber else { return }
            let timerId = Int(idVal.toInt32())
            if let entry = self.timers.removeValue(forKey: timerId) {
                entry.workItem.cancel()
            }
            if let interval = self.intervals.removeValue(forKey: timerId) {
                interval.workItem?.cancel()
            }
        }

        let setIntervalBlock: @convention(block) () -> Int = { [weak self] in
            guard let self = self, !self.isDisposed else { return 0 }
            let args = JSContext.currentArguments() as? [JSValue] ?? []
            guard let first = args.first, !first.isUndefined, !first.isNull else { return 0 }
            let delayMs = args.count > 1 ? max(10.0, args[1].toDouble()) : 10.0
            let extraArgs = args.count > 2 ? Array(args.dropFirst(2)) : []
            return self.scheduleInterval(callback: first, delaySeconds: delayMs / 1000.0, extraArgs: extraArgs)
        }

        context.setObject(setTimeoutBlock, forKeyedSubscript: "setTimeout" as NSString)
        context.setObject(clearTimeoutBlock, forKeyedSubscript: "clearTimeout" as NSString)
        context.setObject(setIntervalBlock, forKeyedSubscript: "setInterval" as NSString)
        context.setObject(clearTimeoutBlock, forKeyedSubscript: "clearInterval" as NSString)
    }

    private func scheduleTimeout(callback: JSValue, delaySeconds: TimeInterval, extraArgs: [JSValue]) -> Int {
        let timerId = nextTimerId
        nextTimerId += 1

        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self, !self.isDisposed else { return }
            guard let entry = self.timers.removeValue(forKey: timerId) else { return }
            self.invokeTimerCallback(entry.callback, args: entry.extraArgs)
        }
        timers[timerId] = TimerEntry(workItem: workItem, callback: callback, extraArgs: extraArgs)
        serialQueue.asyncAfter(deadline: .now() + delaySeconds, execute: workItem)
        return timerId
    }

    private func scheduleInterval(callback: JSValue, delaySeconds: TimeInterval, extraArgs: [JSValue]) -> Int {
        let timerId = nextTimerId
        nextTimerId += 1

        var entry = IntervalEntry(
            workItem: nil,
            delaySeconds: delaySeconds,
            callback: callback,
            extraArgs: extraArgs
        )
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self, !self.isDisposed else { return }
            guard self.intervals[timerId] != nil else { return }
            self.invokeTimerCallback(callback, args: extraArgs)
            if !self.isDisposed, self.intervals[timerId] != nil {
                self.requeueInterval(timerId: timerId)
            }
        }
        entry.workItem = workItem
        intervals[timerId] = entry
        serialQueue.asyncAfter(deadline: .now() + delaySeconds, execute: workItem)
        return timerId
    }

    private func requeueInterval(timerId: Int) {
        guard var existing = intervals[timerId] else { return }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self, !self.isDisposed else { return }
            guard self.intervals[timerId] != nil else { return }
            self.invokeTimerCallback(existing.callback, args: existing.extraArgs)
            if !self.isDisposed, self.intervals[timerId] != nil {
                self.requeueInterval(timerId: timerId)
            }
        }
        existing.workItem = workItem
        intervals[timerId] = existing
        serialQueue.asyncAfter(deadline: .now() + existing.delaySeconds, execute: workItem)
    }

    private func invokeTimerCallback(_ callback: JSValue, args: [JSValue]) {
        if callback.isString, let code = callback.toString() {
            context.evaluateScript(code)
            return
        }
        callback.call(withArguments: args)
    }

    // MARK: - 桥接回调处理

    fileprivate func handleOnInited(_ payload: JSValue) {
        guard !isDisposed else { return }
        guard let dict = Self.parseJsValueToDict(payload) else {
            finishLoad(ok: false, sources: nil, error: "inited 回调载荷格式无效")
            return
        }

        let okFlag = (dict["ok"] as? Bool) ?? (dict["status"] as? Bool) ?? true
        let sources = Self.sanitizeForFlutter(dict["sources"]) as? [String: Any]
        let errorMsg = (dict["error"] as? String) ?? (dict["message"] as? String)
        finishLoad(ok: okFlag, sources: sources, error: okFlag ? nil : (errorMsg ?? "脚本初始化失败"))
    }

    private func finishLoad(ok: Bool, sources: [String: Any]?, error: String?) {
        loadTimeoutWork?.cancel()
        loadTimeoutWork = nil
        guard let result = pendingLoadResult else { return }
        pendingLoadResult = nil

        var payload: [String: Any] = ["ok": ok]
        if let sources = sources {
            payload["sources"] = sources
        }
        if let error = error, !error.isEmpty {
            payload["error"] = error
        }
        result.complete(payload)
    }

    fileprivate func handleOnActionResult(callId: JSValue, resultValue: JSValue) {
        guard !isDisposed else { return }
        let id = callId.isString ? (callId.toString() ?? "") : ""
        guard !id.isEmpty, let pending = pendingActions.removeValue(forKey: id) else {
            return
        }
        pending.timeoutWork.cancel()

        if let dict = Self.parseJsValueToDict(resultValue) {
            pending.result.complete(Self.normalizeActionResultDict(dict))
        } else {
            pending.result.complete([
                "ok": false,
                "error": "onActionResult 返回结果解析失败"
            ])
        }
    }

    fileprivate func handlePostHttpRequest(_ req: JSValue) {
        guard !isDisposed else { return }
        guard var dict = Self.parseJsValueToDict(req) else { return }

        let reqIdRaw = (dict["requestId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let requestId = reqIdRaw.isEmpty ? UUID().uuidString : reqIdRaw
        dict["requestId"] = requestId

        let existingSourceId = (dict["sourceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if existingSourceId.isEmpty {
            dict["sourceId"] = sourceId
        }

        let sanitized = (Self.sanitizeForFlutter(dict) as? [String: Any]) ?? [
            "requestId": requestId,
            "sourceId": sourceId
        ]
        onHttpRequestCallback(sourceId, requestId, sanitized)
    }

    // MARK: - 数据与 JSON 辅助工具

    private static func normalizeActionResultDict(_ dict: [String: Any]) -> [String: Any] {
        let ok = (dict["ok"] as? Bool) ?? false
        var out: [String: Any] = ["ok": ok]
        if let data = sanitizeForFlutter(dict["data"]) {
            out["data"] = data
        }
        if let error = dict["error"] as? String, !error.isEmpty {
            out["error"] = error
        } else if !ok && out["error"] == nil {
            out["error"] = "action failed"
        }
        return out
    }

    private static func parseJsValueToDict(_ value: JSValue) -> [String: Any]? {
        if value.isString, let str = value.toString() {
            guard let data = str.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
                return nil
            }
            return parsed
        }
        if value.isObject, let obj = value.toObject() as? [String: Any] {
            return obj
        }
        return nil
    }

    private static func encodeJsonString(_ dict: [String: Any]) -> String? {
        let clean = sanitizeForJson(dict)
        guard JSONSerialization.isValidJSONObject(clean),
              let data = try? JSONSerialization.data(withJSONObject: clean, options: []),
              let str = String(data: data, encoding: .utf8) else {
            return nil
        }
        return str
    }

    private static func escapeForJsLiteral(_ string: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [string], options: []),
              let arrStr = String(data: data, encoding: .utf8),
              arrStr.count >= 2 else {
            return "\"\""
        }
        return String(arrStr.dropFirst().dropLast())
    }

    private static func sanitizeForJson(_ value: Any?) -> Any {
        guard let val = value, !(val is NSNull) else { return NSNull() }
        if let num = val as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue
            }
            let d = num.doubleValue
            return (d.isNaN || d.isInfinite) ? NSNull() : num
        }
        if let b = val as? Bool { return b }
        if let s = val as? String { return s }
        if let arr = val as? [Any] {
            return arr.map { sanitizeForJson($0) }
        }
        if let dict = val as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict {
                let sv = sanitizeForJson(v)
                if !(sv is NSNull) {
                    out[k] = sv
                }
            }
            return out
        }
        return "\(val)"
    }

    private static func sanitizeForFlutter(_ value: Any?) -> Any? {
        guard let val = value, !(val is NSNull) else { return nil }
        if let num = val as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue
            }
            let d = num.doubleValue
            return (d.isNaN || d.isInfinite) ? nil : num
        }
        if let b = val as? Bool { return b }
        if let s = val as? String { return s }
        if let arr = val as? [Any] {
            return arr.map { sanitizeForFlutter($0) ?? NSNull() }
        }
        if let dict = val as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict {
                if let sv = sanitizeForFlutter(v) {
                    out[k] = sv
                }
            }
            return out
        }
        return "\(val)"
    }
}

// MARK: - Apple 原生零体积膨胀 JavaScriptCore 落雪沙箱管理器

final class MellowLxJsSandbox {
    static let shared = MellowLxJsSandbox()

    private let stateQueue = DispatchQueue(label: "com.kline.mellow_music.lx_js_sandbox.manager")
    private var channel: FlutterMethodChannel?
    private var instances: [String: MellowJsSandboxInstance] = [:]
    private var httpRequestToSource: [String: String] = [:]

    private init() {}

    func register(with messenger: FlutterBinaryMessenger) {
        let ch = FlutterMethodChannel(
            name: "com.kline.mellow_music/lx_js_sandbox",
            binaryMessenger: messenger
        )
        self.channel = ch
        ch.setMethodCallHandler { [weak self] call, result in
            self?.handleMethodCall(call, result: result)
        }
    }

    private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let onceResult = OnceFlutterResult(result)
        let args = call.arguments as? [String: Any]

        switch call.method {
        case "isAvailable":
            onceResult.complete(true)

        case "loadScript":
            let sourceId = (args?["sourceId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let bootstrapJs = args?["bootstrapJs"] as? String ?? ""
            let scriptJs = args?["scriptJs"] as? String ?? ""
            let scriptInfo = args?["scriptInfo"]

            guard !sourceId.isEmpty, !bootstrapJs.isEmpty, !scriptJs.isEmpty else {
                onceResult.complete([
                    "ok": false,
                    "error": "loadScript 缺少必要参数 (sourceId / bootstrapJs / scriptJs)"
                ])
                return
            }

            loadScript(
                sourceId: sourceId,
                bootstrapJs: bootstrapJs,
                scriptJs: scriptJs,
                scriptInfo: scriptInfo,
                result: onceResult
            )

        case "invokeAction":
            let sourceId = (args?["sourceId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let source = args?["source"] as? String ?? ""
            let action = args?["action"] as? String ?? ""
            let infoJson = resolveInfoJsonString(args?["infoJson"])

            guard !sourceId.isEmpty, !action.isEmpty else {
                onceResult.complete([
                    "ok": false,
                    "error": "invokeAction 缺少必要参数 (sourceId / action)"
                ])
                return
            }

            invokeAction(
                sourceId: sourceId,
                source: source,
                action: action,
                infoJson: infoJson,
                result: onceResult
            )

        case "deliverHttpResponse":
            guard let payload = args else {
                onceResult.complete(false)
                return
            }
            deliverHttpResponse(payload, result: onceResult)

        case "disposeScript":
            let sourceId = (args?["sourceId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !sourceId.isEmpty {
                disposeScript(sourceId: sourceId)
            }
            onceResult.complete(true)

        case "disposeAll":
            disposeAll()
            onceResult.complete(true)

        default:
            onceResult.complete(FlutterMethodNotImplemented)
        }
    }

    private func loadScript(
        sourceId: String,
        bootstrapJs: String,
        scriptJs: String,
        scriptInfo: Any?,
        result: OnceFlutterResult
    ) {
        stateQueue.async { [weak self] in
            guard let self = self else {
                result.complete(["ok": false, "error": "沙箱管理器已释放"])
                return
            }

            if let old = self.instances.removeValue(forKey: sourceId) {
                self.removeRequestMappings(for: sourceId)
                old.dispose(reason: "音源脚本重新加载")
            }

            guard let instance = MellowJsSandboxInstance(
                sourceId: sourceId,
                onHttpRequest: { [weak self] srcId, requestId, payload in
                    self?.dispatchHttpRequestToDart(sourceId: srcId, requestId: requestId, payload: payload)
                },
                onDisposeCleanup: { [weak self] srcId in
                    self?.stateQueue.async {
                        self?.removeRequestMappings(for: srcId)
                    }
                }
            ) else {
                result.complete(["ok": false, "error": "无法创建 JavaScriptCore 隔离虚拟机"])
                return
            }

            self.instances[sourceId] = instance
            instance.loadScript(
                bootstrapJs: bootstrapJs,
                scriptJs: scriptJs,
                scriptInfo: scriptInfo,
                result: result
            )
        }
    }

    private func invokeAction(
        sourceId: String,
        source: String,
        action: String,
        infoJson: String,
        result: OnceFlutterResult
    ) {
        stateQueue.async { [weak self] in
            guard let self = self, let instance = self.instances[sourceId] else {
                result.complete([
                    "ok": false,
                    "error": "未找到已加载的沙箱实例: \(sourceId)"
                ])
                return
            }
            instance.invokeAction(source: source, action: action, infoJson: infoJson, result: result)
        }
    }

    private func deliverHttpResponse(_ args: [String: Any], result: OnceFlutterResult) {
        let requestId = (args["requestId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !requestId.isEmpty else {
            result.complete(false)
            return
        }

        stateQueue.async { [weak self] in
            guard let self = self else {
                result.complete(false)
                return
            }

            var targetInstance: MellowJsSandboxInstance?
            if let sourceId = self.httpRequestToSource.removeValue(forKey: requestId) {
                targetInstance = self.instances[sourceId]
            } else if let explicitSourceId = args["sourceId"] as? String {
                targetInstance = self.instances[explicitSourceId]
            }

            var payload: [String: Any] = ["requestId": requestId]
            if let statusCode = args["statusCode"], !(statusCode is NSNull) {
                payload["statusCode"] = statusCode
            }
            if let headers = args["headers"], !(headers is NSNull) {
                payload["headers"] = headers
            }
            if let body = args["body"], !(body is NSNull) {
                payload["body"] = body
            }
            if let error = args["error"], !(error is NSNull) {
                payload["error"] = error
            }

            targetInstance?.deliverHttpResponse(payload)
            result.complete(targetInstance != nil)
        }
    }

    private func disposeScript(sourceId: String) {
        stateQueue.async { [weak self] in
            guard let self = self else { return }
            self.removeRequestMappings(for: sourceId)
            if let instance = self.instances.removeValue(forKey: sourceId) {
                instance.dispose(reason: "音源脚本已卸载")
            }
        }
    }

    func disposeAll() {
        stateQueue.async { [weak self] in
            guard let self = self else { return }
            self.httpRequestToSource.removeAll()
            let all = self.instances.values
            self.instances.removeAll()
            for instance in all {
                instance.dispose(reason: "全部沙箱已释放")
            }
        }
    }

    private func dispatchHttpRequestToDart(sourceId: String, requestId: String, payload: [String: Any]) {
        stateQueue.async { [weak self] in
            guard let self = self, self.instances[sourceId] != nil else { return }
            self.httpRequestToSource[requestId] = sourceId
            DispatchQueue.main.async { [weak self] in
                self?.channel?.invokeMethod("onHttpRequest", arguments: payload)
            }
        }
    }

    private func removeRequestMappings(for sourceId: String) {
        httpRequestToSource = httpRequestToSource.filter { $0.value != sourceId }
    }

    private func resolveInfoJsonString(_ raw: Any?) -> String {
        if let str = raw as? String {
            return str
        }
        if let obj = raw,
           JSONSerialization.isValidJSONObject(obj),
           let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
           let json = String(data: data, encoding: .utf8) {
            return json
        }
        return "{}"
    }
}
