package com.mellow.music.app

import android.annotation.SuppressLint
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.webkit.ConsoleMessage
import android.webkit.JavascriptInterface
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * Android 零体积膨胀落雪自定义源 JS 沙箱
 *
 * 架构与安全设计：
 * 1. 直接复用系统内置离屏 WebView 执行隔离 JS，0 KB 安装包体积增量；
 * 2. 严格封锁网络、文件与内容访问（blockNetworkLoads=true, allowFileAccess=false,
 *    allowContentAccess=false），所有外部网络请求强制通过 __mellowBridge.postHttpRequest
 *    经 Dart 层 SSRF 防火墙代理后由 deliverHttpResponse 回灌；
 * 3. 每个 sourceId 拥有独立隔离的 WebView 实例，所有 MethodChannel.Result 均由
 *    AtomicBoolean 保护在主线程单次响应，彻底杜绝 double-reply 崩溃与内存泄漏。
 */
class MellowLxJsSandbox(
    private val context: Context,
    messenger: BinaryMessenger
) : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL_NAME = "com.kline.mellow_music/lx_js_sandbox"
        private const val INIT_TIMEOUT_MS = 3_000L
        private const val ACTION_TIMEOUT_MS = 10_000L
        private const val SANDBOX_HTML =
            "<!DOCTYPE html><html><head><meta charset=\"utf-8\"></head><body></body></html>"
    }

    private val channel = MethodChannel(messenger, CHANNEL_NAME).apply {
        setMethodCallHandler(this@MellowLxJsSandbox)
    }
    private val mainHandler = Handler(Looper.getMainLooper())
    private val sessions = ConcurrentHashMap<String, SandboxSession>()
    private val pendingActions = ConcurrentHashMap<String, PendingAction>()
    private val requestToSourceId = ConcurrentHashMap<String, String>()
    private val callSeq = AtomicLong(0L)

    private class PendingAction(
        val callId: String,
        val sourceId: String,
        val result: MethodChannel.Result,
        val completed: AtomicBoolean = AtomicBoolean(false)
    ) {
        var timeoutRunnable: Runnable? = null
    }

    private inner class SandboxSession(
        val sourceId: String,
        val webView: WebView,
        val initResult: MethodChannel.Result
    ) {
        val disposed = AtomicBoolean(false)
        val initCompleted = AtomicBoolean(false)
        val pageLoaded = AtomicBoolean(false)
        var initTimeoutRunnable: Runnable? = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isAvailable" -> {
                result.success(true)
            }
            "loadScript" -> {
                handleLoadScript(call, result)
            }
            "invokeAction" -> {
                handleInvokeAction(call, result)
            }
            "deliverHttpResponse" -> {
                handleDeliverHttpResponse(call, result)
            }
            "disposeScript" -> {
                val sourceId = call.argument<String>("sourceId")?.trim().orEmpty()
                if (sourceId.isNotEmpty()) {
                    disposeSession(sourceId)
                }
                result.success(true)
            }
            "disposeAll" -> {
                disposeAll()
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    fun disposeAll() {
        val keys = sessions.keys().toList()
        for (sourceId in keys) {
            disposeSession(sourceId)
        }
        requestToSourceId.clear()
        val actionKeys = pendingActions.keys().toList()
        for (callId in actionKeys) {
            val action = pendingActions.remove(callId) ?: continue
            completePendingAction(
                action,
                mapOf("ok" to false, "error" to "沙箱已全部销毁")
            )
        }
    }

    @SuppressLint("SetJavaScriptEnabled", "AddJavascriptInterface")
    private fun handleLoadScript(call: MethodCall, result: MethodChannel.Result) {
        val sourceId = call.argument<String>("sourceId")?.trim().orEmpty()
        val bootstrapJs = call.argument<String>("bootstrapJs") ?: ""
        val scriptJs = call.argument<String>("scriptJs") ?: ""
        val scriptInfoRaw = call.argument<Any>("scriptInfo")

        if (sourceId.isEmpty() || bootstrapJs.isBlank() || scriptJs.isBlank()) {
            result.success(
                mapOf(
                    "ok" to false,
                    "error" to "loadScript 缺少必要参数 (sourceId/bootstrapJs/scriptJs)"
                )
            )
            return
        }

        mainHandler.post {
            disposeSession(sourceId)

            val webView: WebView
            try {
                webView = WebView(context.applicationContext)
            } catch (t: Throwable) {
                result.success(
                    mapOf(
                        "ok" to false,
                        "error" to "初始化 WebView 沙箱失败: ${t.message ?: "不可用"}"
                    )
                )
                return@post
            }

            // 严格禁用网络直连、文件访问、内容提供器与存储权限
            webView.settings.apply {
                javaScriptEnabled = true
                allowFileAccess = false
                allowContentAccess = false
                blockNetworkLoads = true
                blockNetworkImage = true
                domStorageEnabled = false
                @Suppress("DEPRECATION")
                run {
                    databaseEnabled = false
                    allowFileAccessFromFileURLs = false
                    allowUniversalAccessFromFileURLs = false
                }
                cacheMode = WebSettings.LOAD_NO_CACHE
            }

            val session = SandboxSession(
                sourceId = sourceId,
                webView = webView,
                initResult = result
            )
            val timeoutRunnable = Runnable {
                finishLoadSession(
                    session,
                    mapOf("ok" to false, "error" to "落雪脚本初始化超时 (3s)"),
                    disposeOnFailure = true
                )
            }
            session.initTimeoutRunnable = timeoutRunnable
            sessions[sourceId] = session
            mainHandler.postDelayed(timeoutRunnable, INIT_TIMEOUT_MS)

            val jsBridge = SandboxJsBridge(session)
            webView.addJavascriptInterface(jsBridge, "__mellowBridge")

            webView.webChromeClient = object : WebChromeClient() {
                override fun onConsoleMessage(consoleMessage: ConsoleMessage?): Boolean = true
            }

            webView.webViewClient = object : WebViewClient() {
                override fun shouldOverrideUrlLoading(
                    view: WebView?,
                    request: WebResourceRequest?
                ): Boolean = true

                override fun shouldInterceptRequest(
                    view: WebView?,
                    request: WebResourceRequest?
                ): WebResourceResponse {
                    return WebResourceResponse(
                        "text/plain",
                        "utf-8",
                        ByteArrayInputStream(ByteArray(0))
                    )
                }

                override fun onPageFinished(view: WebView?, url: String?) {
                    if (session.disposed.get() || !session.pageLoaded.compareAndSet(false, true)) {
                        return
                    }
                    injectAndRunScripts(session, bootstrapJs, scriptJs, scriptInfoRaw)
                }
            }

            webView.loadDataWithBaseURL(
                "about:blank",
                SANDBOX_HTML,
                "text/html",
                "utf-8",
                null
            )
        }
    }

    private fun injectAndRunScripts(
        session: SandboxSession,
        bootstrapJs: String,
        scriptJs: String,
        scriptInfoRaw: Any?
    ) {
        if (session.disposed.get()) return
        val scriptInfoJson = toScriptInfoJsonObject(scriptInfoRaw)
        val preambleJs = buildString {
            append("(function(){")
            append("var g=(typeof globalThis!=='undefined')?globalThis:window;")
            append("if(typeof globalThis==='undefined'){window.globalThis=window;}")
            append("g.__mellowSourceId=").append(jsQuote(session.sourceId)).append(";")
            append("g.__mellowScriptInfo=").append(scriptInfoJson).append(";")
            append("if(!g.console){g.console={log:function(){},warn:function(){},error:function(){},info:function(){},debug:function(){}};}")
            append("g.addEventListener&&g.addEventListener('error',function(ev){")
            append("try{g.__mellowBridge&&g.__mellowBridge.onScriptError(String(ev&&ev.message?ev.message:'脚本运行时异常'));}catch(_){}")
            append("});")
            append("})();")
        }

        // 依次执行预注入上下文、落雪引导脚本与用户脚本
        session.webView.evaluateJavascript(preambleJs) {
            if (session.disposed.get()) return@evaluateJavascript
            session.webView.evaluateJavascript(bootstrapJs) {
                if (session.disposed.get()) return@evaluateJavascript
                val wrappedScript = buildString {
                    append(scriptJs)
                    append("\n;")
                }
                session.webView.evaluateJavascript(wrappedScript, null)
            }
        }
    }

    private fun handleInvokeAction(call: MethodCall, result: MethodChannel.Result) {
        val sourceId = call.argument<String>("sourceId")?.trim().orEmpty()
        val source = call.argument<String>("source") ?: ""
        val action = call.argument<String>("action") ?: ""
        val infoJson = call.argument<String>("infoJson") ?: "{}"

        if (sourceId.isEmpty()) {
            result.success(mapOf("ok" to false, "error" to "sourceId 不能为空"))
            return
        }

        mainHandler.post {
            val session = sessions[sourceId]
            if (session == null || session.disposed.get()) {
                result.success(mapOf("ok" to false, "error" to "落雪脚本沙箱未就绪: $sourceId"))
                return@post
            }

            val callId = "act_${callSeq.incrementAndGet()}"
            val pending = PendingAction(
                callId = callId,
                sourceId = sourceId,
                result = result
            )
            val timeoutRunnable = Runnable {
                pendingActions.remove(callId)
                completePendingAction(
                    pending,
                    mapOf("ok" to false, "error" to "落雪脚本调用超时 (10s)")
                )
            }
            pending.timeoutRunnable = timeoutRunnable
            pendingActions[callId] = pending
            mainHandler.postDelayed(timeoutRunnable, ACTION_TIMEOUT_MS)

            val jsCode = buildString {
                append("(function(){try{")
                append("var g=(typeof globalThis!=='undefined')?globalThis:window;")
                append("if(typeof g.__mellowInvokeAction!=='function'){")
                append("g.__mellowBridge&&g.__mellowBridge.onActionResult(")
                append(jsQuote(callId))
                append(",JSON.stringify({ok:false,error:'__mellowInvokeAction 未注册'}));return;}")
                append("var ret=g.__mellowInvokeAction(")
                append(jsQuote(source)).append(",")
                append(jsQuote(action)).append(",")
                append(jsQuote(infoJson)).append(",")
                append(jsQuote(callId)).append(");")
                append("if(ret&&typeof ret.then==='function'){")
                append("ret.catch(function(err){")
                append("g.__mellowBridge&&g.__mellowBridge.onActionResult(")
                append(jsQuote(callId))
                append(",JSON.stringify({ok:false,error:String(err&&err.message?err.message:err)}));")
                append("});}")
                append("}catch(e){")
                append("var g2=(typeof globalThis!=='undefined')?globalThis:window;")
                append("g2.__mellowBridge&&g2.__mellowBridge.onActionResult(")
                append(jsQuote(callId))
                append(",JSON.stringify({ok:false,error:String(e&&e.message?e.message:e)}));")
                append("}})();")
            }

            try {
                session.webView.evaluateJavascript(jsCode, null)
            } catch (t: Throwable) {
                pendingActions.remove(callId)
                completePendingAction(
                    pending,
                    mapOf("ok" to false, "error" to "执行脚本动作失败: ${t.message}")
                )
            }
        }
    }

    private fun handleDeliverHttpResponse(call: MethodCall, result: MethodChannel.Result) {
        val requestId = call.argument<String>("requestId")?.trim().orEmpty()
        if (requestId.isEmpty()) {
            result.success(false)
            return
        }

        val statusCode = call.argument<Number>("statusCode")?.toInt() ?: 0
        val headersArg = call.argument<Any>("headers")
        val bodyArg = call.argument<Any>("body")
        val errorArg = call.argument<String>("error")

        val respObj = JSONObject().apply {
            put("requestId", requestId)
            put("statusCode", statusCode)
            put("headers", dartToJsonValue(headersArg) ?: JSONObject())
            if (bodyArg != null) {
                put("body", dartToJsonValue(bodyArg))
            } else {
                put("body", JSONObject.NULL)
            }
            if (errorArg != null) {
                put("error", errorArg)
            } else {
                put("error", JSONObject.NULL)
            }
        }
        val respJson = respObj.toString()

        mainHandler.post {
            val sourceId = requestToSourceId.remove(requestId)
            val session = if (!sourceId.isNullOrEmpty()) sessions[sourceId] else null
            if (session != null && !session.disposed.get()) {
                val jsCode = buildString {
                    append("(function(){try{")
                    append("var g=(typeof globalThis!=='undefined')?globalThis:window;")
                    append("var fn=g.__mellowDeliverHttpResponse||g.__mellowOnHttpResponse;")
                    append("if(typeof fn==='function'){fn(")
                    append(jsQuote(respJson))
                    append(");}}catch(_){}})();")
                }
                try {
                    session.webView.evaluateJavascript(jsCode, null)
                } catch (_: Throwable) {}
            }
            result.success(true)
        }
    }

    private fun finishLoadSession(
        session: SandboxSession,
        responseMap: Map<String, Any?>,
        disposeOnFailure: Boolean
    ) {
        if (!session.initCompleted.compareAndSet(false, true)) return
        session.initTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
        val ok = responseMap["ok"] as? Boolean ?: false
        try {
            session.initResult.success(responseMap)
        } catch (_: Throwable) {}
        if (!ok && disposeOnFailure) {
            disposeSession(session.sourceId)
        }
    }

    private fun completePendingAction(
        action: PendingAction,
        responseMap: Map<String, Any?>
    ) {
        if (!action.completed.compareAndSet(false, true)) return
        action.timeoutRunnable?.let { mainHandler.removeCallbacks(it) }
        try {
            action.result.success(responseMap)
        } catch (_: Throwable) {}
    }

    private fun disposeSession(sourceId: String) {
        val session = sessions.remove(sourceId)
        if (session != null && session.disposed.compareAndSet(false, true)) {
            finishLoadSession(
                session,
                mapOf("ok" to false, "error" to "沙箱已销毁"),
                disposeOnFailure = false
            )
            destroyWebViewSafely(session.webView)
        }

        val iter = requestToSourceId.entries.iterator()
        while (iter.hasNext()) {
            if (iter.next().value == sourceId) {
                iter.remove()
            }
        }

        val actionKeys = pendingActions.keys().toList()
        for (callId in actionKeys) {
            val pending = pendingActions[callId]
            if (pending != null && pending.sourceId == sourceId) {
                pendingActions.remove(callId)
                completePendingAction(
                    pending,
                    mapOf("ok" to false, "error" to "脚本实例已被销毁")
                )
            }
        }
    }

    private fun destroyWebViewSafely(webView: WebView) {
        val destroyTask = Runnable {
            try {
                webView.stopLoading()
            } catch (_: Throwable) {}
            try {
                webView.removeJavascriptInterface("__mellowBridge")
            } catch (_: Throwable) {}
            try {
                webView.webChromeClient = null
                webView.webViewClient = WebViewClient()
                webView.loadUrl("about:blank")
                webView.clearHistory()
                webView.removeAllViews()
                webView.destroy()
            } catch (_: Throwable) {}
        }
        if (Looper.myLooper() == Looper.getMainLooper()) {
            destroyTask.run()
        } else {
            mainHandler.post(destroyTask)
        }
    }

    private inner class SandboxJsBridge(
        private val session: SandboxSession
    ) {
        @JavascriptInterface
        fun onInited(payloadJson: String?) {
            mainHandler.post {
                if (session.disposed.get()) return@post
                val parsed = parseJsonObjectSafe(payloadJson)
                if (parsed == null) {
                    finishLoadSession(
                        session,
                        mapOf("ok" to false, "error" to "脚本初始化返回无效载荷"),
                        disposeOnFailure = true
                    )
                    return@post
                }

                val ok = when {
                    parsed.has("ok") -> parsed.optBoolean("ok", false)
                    parsed.has("status") -> parsed.optBoolean("status", false)
                    parsed.has("error") && !parsed.isNull("error") -> false
                    else -> parsed.has("sources")
                }
                val sourcesObj = parsed.optJSONObject("sources")
                val sourcesMap = if (sourcesObj != null) jsonObjectToMap(sourcesObj) else null
                val errorStr = if (parsed.has("error") && !parsed.isNull("error")) {
                    parsed.optString("error")
                } else {
                    null
                }

                val res = hashMapOf<String, Any?>(
                    "ok" to ok,
                    "sources" to sourcesMap,
                    "error" to errorStr
                )
                finishLoadSession(session, res, disposeOnFailure = !ok)
            }
        }

        @JavascriptInterface
        fun onActionResult(callId: String?, resultJson: String?) {
            val id = callId?.trim().orEmpty()
            if (id.isEmpty()) return
            mainHandler.post {
                val pending = pendingActions.remove(id) ?: return@post
                val parsed = parseJsonObjectSafe(resultJson)
                if (parsed == null) {
                    completePendingAction(
                        pending,
                        mapOf("ok" to false, "error" to "动作结果 JSON 解析失败")
                    )
                    return@post
                }
                val ok = parsed.optBoolean("ok", false)
                val data = if (parsed.has("data") && !parsed.isNull("data")) {
                    jsonValueToDart(parsed.opt("data"))
                } else {
                    null
                }
                val error = if (parsed.has("error") && !parsed.isNull("error")) {
                    parsed.optString("error")
                } else {
                    null
                }
                completePendingAction(
                    pending,
                    mapOf("ok" to ok, "data" to data, "error" to error)
                )
            }
        }

        @JavascriptInterface
        fun postHttpRequest(reqJson: String?) {
            mainHandler.post {
                if (session.disposed.get()) return@post
                val parsed = parseJsonObjectSafe(reqJson) ?: return@post
                val requestId = parsed.optString("requestId").trim()
                if (requestId.isEmpty()) return@post

                requestToSourceId[requestId] = session.sourceId

                val headersObj = parsed.optJSONObject("headers")
                val headersMap = if (headersObj != null) jsonObjectToMap(headersObj) else emptyMap<String, Any?>()
                val bodyVal = if (parsed.has("body") && !parsed.isNull("body")) {
                    jsonValueToDart(parsed.opt("body"))
                } else {
                    null
                }
                val timeoutMs = if (parsed.has("timeoutMs") && !parsed.isNull("timeoutMs")) {
                    parsed.optLong("timeoutMs", 10_000L)
                } else {
                    10_000L
                }

                val payload = hashMapOf<String, Any?>(
                    "requestId" to requestId,
                    "sourceId" to session.sourceId,
                    "url" to parsed.optString("url"),
                    "method" to parsed.optString("method", "GET"),
                    "headers" to headersMap,
                    "body" to bodyVal,
                    "timeoutMs" to timeoutMs
                )
                try {
                    channel.invokeMethod("onHttpRequest", payload)
                } catch (_: Throwable) {}
            }
        }

        @JavascriptInterface
        fun onScriptError(errorMsg: String?) {
            mainHandler.post {
                if (session.disposed.get() || session.initCompleted.get()) return@post
                val msg = errorMsg?.takeIf { it.isNotBlank() } ?: "落雪脚本执行异常"
                finishLoadSession(
                    session,
                    mapOf("ok" to false, "error" to msg),
                    disposeOnFailure = true
                )
            }
        }
    }

    private fun jsQuote(str: String): String {
        return JSONObject.quote(str)
            .replace("\u2028", "\\u2028")
            .replace("\u2029", "\\u2029")
    }

    private fun toScriptInfoJsonObject(raw: Any?): String {
        return when (raw) {
            is Map<*, *> -> {
                val obj = dartToJsonValue(raw) as? JSONObject ?: JSONObject()
                obj.toString()
            }
            is String -> {
                val trimmed = raw.trim()
                if (trimmed.startsWith("{")) {
                    parseJsonObjectSafe(trimmed)?.toString() ?: "{}"
                } else {
                    "{}"
                }
            }
            else -> "{}"
        }
    }

    private fun parseJsonObjectSafe(raw: String?): JSONObject? {
        val text = raw?.trim() ?: return null
        if (text.isEmpty()) return null
        return try {
            JSONObject(text)
        } catch (_: Throwable) {
            null
        }
    }

    private fun jsonObjectToMap(obj: JSONObject): Map<String, Any?> {
        val map = LinkedHashMap<String, Any?>()
        val keys = obj.keys()
        while (keys.hasNext()) {
            val key = keys.next()
            map[key] = jsonValueToDart(obj.opt(key))
        }
        return map
    }

    private fun jsonArrayToList(arr: JSONArray): List<Any?> {
        val list = ArrayList<Any?>(arr.length())
        for (i in 0 until arr.length()) {
            list.add(jsonValueToDart(arr.opt(i)))
        }
        return list
    }

    private fun jsonValueToDart(value: Any?): Any? {
        return when (value) {
            null, JSONObject.NULL -> null
            is JSONObject -> jsonObjectToMap(value)
            is JSONArray -> jsonArrayToList(value)
            else -> value
        }
    }

    private fun dartToJsonValue(value: Any?): Any? {
        return when (value) {
            null -> JSONObject.NULL
            is Map<*, *> -> {
                val obj = JSONObject()
                for ((k, v) in value) {
                    val key = k?.toString() ?: continue
                    obj.put(key, dartToJsonValue(v))
                }
                obj
            }
            is Iterable<*> -> {
                val arr = JSONArray()
                for (item in value) {
                    arr.put(dartToJsonValue(item))
                }
                arr
            }
            else -> value
        }
    }
}
