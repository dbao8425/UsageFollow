import Foundation
import Combine
import SQLite3

struct AntigravityModelQuota: Identifiable, Sendable {
    let id: String
    let label: String
    let effort: String
    let usedPercent: Double
    let remainingPercent: Double
    let resetsAt: String?
    let resetDate: Date?
}

struct AntigravityPlanInfo: Sendable {
    let email: String?
    let planName: String?
    let availableCredits: Int?
    let monthlyCredits: Int?
}

struct AntigravityConversationSummary: Identifiable, Sendable {
    let id: String
    let title: String
    let model: String?
}

struct AgyQuotaWindow: Identifiable, Sendable {
    var id: String { label }
    let label: String
    let usedPercent: Double
    let remainingPercent: Double
    let resetsAt: String?
    let resetDate: Date?
}

struct AgyQuotaGroup: Identifiable, Sendable {
    var id: String { name }
    let name: String
    var windows: [AgyQuotaWindow]
}

private final class LoopbackTLSDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.host == "127.0.0.1",
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

@MainActor
final class AntigravityService: ObservableObject {
    @Published var connected = false
    @Published var loading = false
    @Published var loggingInGoogle = false
    @Published var error: String?
    @Published var lastUpdated: Date?
    @Published var plan: AntigravityPlanInfo?
    @Published var models: [AntigravityModelQuota] = []
    @Published var quotaGroups: [AgyQuotaGroup] = []
    @Published var quotaNote: String?
    @Published var recentConversations: [AntigravityConversationSummary] = []
    @Published var savedAccounts: [AccountRecord] = []
    @Published var manualConfigured: Bool = false
    @Published var hookInstalled: Bool = false
    @Published var hookNotice: String?
    @Published var connectionMode: String?
    @Published var turnCount5h: Int = 0
    @Published var turnCount7d: Int = 0

    private let db: UsageDatabase
    private var lastModelPercents: [String: Double] = [:]
    private var runtimeAddr: String?
    private var runtimeToken: String?
    private var lastHookModel: String?
    private var lastHookEffort: String?
    private var lastHookConvId: String?
    private var lastHookTitle: String?
    private var lastHookPrompt: String?
    private var lastHookAt: Date?
    private var lastRecordedPromptSig: String?
    private var lastRecordedPromptAt: Date?
    private var timer: Timer?
    private let tlsDelegate = LoopbackTLSDelegate()
    private lazy var loopbackSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4
        return URLSession(configuration: cfg, delegate: tlsDelegate, delegateQueue: nil)
    }()
    private let cloudSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        return URLSession(configuration: cfg)
    }()

    init(db: UsageDatabase) {
        self.db = db
        self.manualConfigured = !(Keychain.get("agyPort") ?? "").isEmpty && !(Keychain.get("agyToken") ?? "").isEmpty
        self.savedAccounts = db.listAccounts(provider: "Antigravity")
        self.turnCount5h = db.countProviderEvents(provider: "Antigravity", hours: 5)
        self.turnCount7d = db.countProviderEvents(provider: "Antigravity", hours: 168)
        self.hookInstalled = Self.checkHookInstalled()

        let envAddr = ProcessInfo.processInfo.environment["ANTIGRAVITY_LS_ADDRESS"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let envTok = ProcessInfo.processInfo.environment["ANTIGRAVITY_CSRF_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let a = envAddr, !a.isEmpty, let t = envTok, !t.isEmpty {
            self.runtimeAddr = a
            self.runtimeToken = t
        } else {
            self.runtimeAddr = Keychain.get("agyRuntimeAddr")
            self.runtimeToken = Keychain.get("agyRuntimeToken")
        }
        self.backfillConversationTitlesFromDisk()
    }

    func setRuntimeEndpoint(address: String, csrfToken: String) {
        let a = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = csrfToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty, !t.isEmpty else { return }
        runtimeAddr = a
        runtimeToken = t
        Keychain.set(a, for: "agyRuntimeAddr")
        Keychain.set(t, for: "agyRuntimeToken")
    }

    private static func checkHookInstalled() -> Bool {
        let hooksURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/config/hooks.json")
        guard let raw = try? String(contentsOf: hooksURL, encoding: .utf8) else { return false }
        return raw.contains("usage-follow-bridge")
    }

    /// Installs `~/.gemini/config/usage_follow_bridge.sh` and registers `usage-follow-bridge`
    /// (`SessionStart` + `Stop`) in `~/.gemini/config/hooks.json` for Antigravity 2.0 on macOS.
    func installAntigravityHook() {
        let fm = FileManager.default
        let configDir = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("config", isDirectory: true)
        do {
            try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
            let scriptURL = configDir.appendingPathComponent("usage_follow_bridge.sh")
            let scriptBody = """
            #!/bin/zsh
            /usr/bin/python3 - <<'PY' 2>/dev/null || true
            import json, os, re, sys, urllib.request

            raw = sys.stdin.read().strip()
            hook = {}
            if raw:
                try:
                    hook = json.loads(raw)
                except Exception:
                    hook = {}

            event_name = (hook.get("hookEventName") or hook.get("event") or "Stop").strip()
            conv_id = hook.get("conversationId") or hook.get("conversation_id") or os.environ.get("ANTIGRAVITY_CONVERSATION_ID") or None
            conv_title = hook.get("conversationTitle") or hook.get("conversation_title") or hook.get("title") or None
            prompt = hook.get("prompt") or hook.get("user_prompt") or hook.get("message") or hook.get("lastUserInput") or None
            raw_model = hook.get("modelName") or hook.get("model") or hook.get("model_name") or None
            effort = hook.get("effort") or None

            def split_model_effort(m_str, cur_eff):
                if not m_str or not isinstance(m_str, str):
                    return m_str, cur_eff
                s = m_str.strip()
                m = re.match(r"^(.*?)\\s*\\((High|Medium|Low|Extra High|Max|Minimal|Fast|Thinking|Auto|Standard)\\)\\s*$", s, re.I)
                if m:
                    return m.group(1).strip(), (cur_eff or m.group(2).strip())
                return s, cur_eff

            tpath = hook.get("transcript_path") or hook.get("transcriptPath")
            if not (tpath and os.path.isfile(tpath)):
                import glob, time
                cands = sorted(
                    glob.glob(os.path.expanduser("~/.gemini/antigravity/brain/*/.system_generated/logs/transcript.jsonl")),
                    key=os.path.getmtime,
                    reverse=True
                )[:15]
                best_tpath = None
                best_ur_ts = ""
                now_ts = time.time()
                for cand in cands:
                    if now_ts - os.path.getmtime(cand) > 1800:
                        continue
                    try:
                        with open(cand, "r", encoding="utf-8", errors="ignore") as cf:
                            clines = cf.readlines()[-200:]
                        cand_ur_ts = ""
                        for cl in reversed(clines):
                            if "<USER_REQUEST>" in cl:
                                co = json.loads(cl)
                                cc = co.get("content") or ""
                                cm = re.search(r"<USER_REQUEST>\\s*(.*?)\\s*</USER_REQUEST>", cc, re.S)
                                if cm and cm.group(1).strip():
                                    cand_ur_ts = co.get("created_at") or ""
                                    break
                        if cand_ur_ts and cand_ur_ts > best_ur_ts:
                            best_ur_ts = cand_ur_ts
                            best_tpath = cand
                    except Exception:
                        continue
                if best_tpath:
                    tpath = best_tpath
                    if not conv_id:
                        parts = best_tpath.split("/brain/")
                        if len(parts) > 1:
                            conv_id = parts[1].split("/")[0]

            def format_slug(slug, cur_eff):
                if not slug or not isinstance(slug, str):
                    return slug, cur_eff
                s = slug.strip()
                if "(" in s and ")" in s:
                    return split_model_effort(s, cur_eff)
                if "-" not in s:
                    return s, cur_eff
                parts = [p for p in s.split("-") if p]
                eff_map = {"xhigh": "Extra High", "max": "Max", "high": "High", "medium": "Medium", "med": "Medium", "low": "Low", "minimal": "Minimal", "fast": "Fast"}
                eff = cur_eff
                if parts and parts[-1].lower() in eff_map:
                    eff = eff or eff_map[parts[-1].lower()]
                    parts = parts[:-1]
                # Format claude-opus-5-5 -> Claude Opus 5.5, gemini-4-neon -> Gemini 4 Neon
                out = []
                i = 0
                while i < len(parts):
                    p = parts[i]
                    if p.isdigit() and i + 1 < len(parts) and parts[i + 1].isdigit():
                        out.append(f"{p}.{parts[i + 1]}")
                        i += 2
                    else:
                        out.append(p.capitalize())
                        i += 1
                return " ".join(out) if out else s, eff

            def strip_mentions_for_title(text):
                if not text:
                    return ""
                cleaned = re.sub(r"@\\[[^\\]]*\\]", "", text)
                cleaned = " ".join(cleaned.split()).strip()
                return cleaned

            def shorten_path_mentions(text):
                if not text:
                    return text
                def repl(m):
                    inner = m.group(1).strip()
                    if "/" in inner or "\\\\" in inner:
                        base = re.split(r"[/\\\\]", inner.rstrip("/\\\\"))[-1]
                        return f"@{base}" if base else m.group(0)
                    return m.group(0)
                return re.sub(r"@\\[([^\\]]+)\\]", repl, text)

            def lookup_annotation_title(cid):
                if not cid:
                    return None
                p = os.path.expanduser(f"~/.gemini/antigravity/annotations/{cid}.pbtxt")
                if not os.path.isfile(p):
                    return None
                try:
                    with open(p, "r", encoding="utf-8", errors="ignore") as f:
                        txt = f.read(8192)
                    m = re.search(r'(?:^|\\s)title\\s*:\\s*"((?:\\\\.|[^"\\\\])*)"', txt)
                    if m:
                        raw = m.group(1)
                        val = bytes(raw, "utf-8").decode("unicode_escape").encode("latin1").decode("utf-8", errors="ignore") if "\\\\" in raw else raw
                        val = val.strip()
                        if val:
                            return val
                except Exception:
                    pass
                return None

            def lookup_summary_title(cid):
                if not cid:
                    return None
                db_path = os.path.expanduser("~/.gemini/antigravity/conversation_summaries.db")
                if not os.path.isfile(db_path):
                    return None
                try:
                    import sqlite3
                    con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=1.0)
                    row = con.execute("SELECT title FROM conversation_summaries WHERE conversation_id = ? LIMIT 1", (cid,)).fetchone()
                    con.close()
                    if row and isinstance(row[0], str) and row[0].strip():
                        return row[0].strip()
                except Exception:
                    pass
                return None

            if conv_id:
                auth_title = lookup_annotation_title(conv_id) or lookup_summary_title(conv_id)
                if auth_title:
                    conv_title = auth_title

            if tpath and os.path.isfile(tpath):
                try:
                    with open(tpath, "r", encoding="utf-8", errors="ignore") as f:
                        all_lines = f.readlines()
                    lines = all_lines[-200:]
                    first_user_req = None
                    fallback_mention_title = None
                    if not conv_title:
                        for line in all_lines:
                            if "<USER_REQUEST>" in line and not first_user_req:
                                try:
                                    o0 = json.loads(line)
                                    t0 = (o0.get("type") or "").upper()
                                    s0 = (o0.get("source") or o0.get("role") or "").upper()
                                    if t0 and t0 != "USER_INPUT" and s0 not in ("USER", "USER_EXPLICIT", "HUMAN"):
                                        continue
                                    c0 = o0.get("content") or ""
                                    m0 = re.search(r"<USER_REQUEST>\\s*(.*?)\\s*</USER_REQUEST>", c0, re.S)
                                    if m0 and m0.group(1).strip():
                                        raw_req = m0.group(1).strip()
                                        prose = strip_mentions_for_title(raw_req)
                                        if prose:
                                            first_user_req = prose.splitlines()[0][:80]
                                        elif not fallback_mention_title:
                                            mm = re.search(r"@\\[([^\\]]+)\\]", raw_req)
                                            if mm:
                                                inner = mm.group(1).strip()
                                                fallback_mention_title = re.split(r"[/\\\\]", inner.rstrip("/\\\\"))[-1][:80]
                                except Exception:
                                    pass
                                if first_user_req:
                                    break
                    for line in reversed(lines):
                        line = line.strip()
                        if not line.startswith("{"):
                            continue
                        try:
                            obj = json.loads(line)
                        except Exception:
                            continue
                        if not conv_title:
                            t = obj.get("conversationTitle") or obj.get("title") or obj.get("customTitle")
                            if isinstance(t, str) and t.strip():
                                conv_title = t.strip()
                        if not raw_model:
                            for mk in ("model", "modelName", "model_name"):
                                v = obj.get(mk)
                                if isinstance(v, str) and v.strip():
                                    raw_model = v.strip()
                                    break
                            if not raw_model and isinstance(obj.get("settings"), dict):
                                v = obj["settings"].get("model") or obj["settings"].get("modelName")
                                if isinstance(v, str) and v.strip():
                                    raw_model = v.strip()
                            if not raw_model and isinstance(obj.get("message"), dict):
                                v = obj["message"].get("model")
                                if isinstance(v, str) and v.strip():
                                    raw_model = v.strip()
                            if not raw_model and isinstance(obj.get("content"), str) and "Model Selection" in obj["content"]:
                                ms = re.search(r"Model Selection[^:]*:\\s*([^\\n<]+)", obj["content"])
                                if ms:
                                    raw_model = ms.group(1).strip()
                        if not effort:
                            for ek in ("effort", "thinkingEffort", "thinking_effort"):
                                v = obj.get(ek)
                                if isinstance(v, str) and v.strip():
                                    effort = v.strip()
                                    break
                        if not prompt:
                            c = obj.get("content") or obj.get("text") or obj.get("prompt")
                            obj_type = (obj.get("type") or "").upper()
                            obj_src = (obj.get("source") or obj.get("role") or "").upper()
                            is_user_step = (obj_type == "USER_INPUT") or (obj_src in ("USER", "USER_EXPLICIT", "HUMAN"))
                            if is_user_step and isinstance(c, str) and "<USER_REQUEST>" in c:
                                m = re.search(r"<USER_REQUEST>\\s*(.*?)\\s*</USER_REQUEST>", c, re.S)
                                if m and m.group(1).strip():
                                    prompt = shorten_path_mentions(m.group(1).strip())
                            elif is_user_step:
                                if isinstance(c, str) and c.strip() and not c.strip().startswith("The following is a <SYSTEM_MESSAGE>"):
                                    prompt = shorten_path_mentions(c.strip())
                        if raw_model and prompt and (conv_title or first_user_req):
                            break
                    if not conv_title:
                        conv_title = first_user_req or fallback_mention_title
                except Exception:
                    pass

            model_clean, effort_clean = format_slug(raw_model, effort)
            payload = {
                "provider": "Antigravity",
                "model": model_clean or "Antigravity Auto",
                "effort": effort_clean or "Auto",
                "scope": event_name,
                "conversation_id": conv_id,
                "conversation_title": conv_title,
                "prompt_content": prompt,
                "surface": "Desktop App (Antigravity 2.0)",
                "antigravity_ls_address": os.environ.get("ANTIGRAVITY_LS_ADDRESS") or None,
                "antigravity_csrf_token": os.environ.get("ANTIGRAVITY_CSRF_TOKEN") or None,
            }
            req = urllib.request.Request(
                "http://127.0.0.1:47821/api/ingest",
                data=json.dumps(payload).encode("utf-8"),
                headers={"Content-Type": "application/json; charset=utf-8"},
                method="POST",
            )
            try:
                urllib.request.urlopen(req, timeout=2).read()
            except Exception:
                pass
            PY
            echo "{}"
            """
            try scriptBody.write(to: scriptURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

            let hooksURL = configDir.appendingPathComponent("hooks.json")
            var root: [String: Any] = [:]
            if let existing = try? Data(contentsOf: hooksURL),
               let obj = try? JSONSerialization.jsonObject(with: existing) as? [String: Any] {
                root = obj
            }
            let cmd = "/bin/zsh \"\(scriptURL.path)\""
            let hookItem: [String: Any] = ["type": "command", "command": cmd, "timeout": 5]
            root["usage-follow-bridge"] = [
                "SessionStart": [hookItem],
                "UserPromptSubmit": [hookItem],
                "Stop": [hookItem]
            ]
            let pretty = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
            try pretty.write(to: hooksURL, options: .atomic)

            hookInstalled = true
            hookNotice = "Đã cài Hook Antigravity 2.0 (UserPromptSubmit + SessionStart + Stop). Khởi động lại Antigravity để kích hoạt."
            error = nil
        } catch {
            hookNotice = nil
            self.error = "Không cài được Hook Antigravity 2.0: \(error.localizedDescription)"
        }
    }

    func ingestHookEvent(
        model: String?,
        effort: String?,
        scope: String?,
        conversationId: String?,
        conversationTitle: String?,
        promptContent: String?,
        surface: String?,
        lsAddress: String?,
        csrfToken: String?
    ) {
        if let addr = lsAddress?.trimmingCharacters(in: .whitespacesAndNewlines), !addr.isEmpty,
           let tok = csrfToken?.trimmingCharacters(in: .whitespacesAndNewlines), !tok.isEmpty {
            setRuntimeEndpoint(address: addr, csrfToken: tok)
        }

        let rawModel = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let needsBrain = rawModel.isEmpty || rawModel == "Antigravity Auto"
            || (conversationId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || (promptContent?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        Task { [weak self] in
            guard let self else { return }
            let brainFallback = needsBrain
                ? await Task.detached(priority: .utility) { Self.readLatestBrainMetadata() }.value
                : nil
            self.finishIngestHookEvent(
                rawModel: rawModel,
                effort: effort,
                scope: scope,
                conversationId: conversationId,
                conversationTitle: conversationTitle,
                promptContent: promptContent,
                surface: surface,
                brainFallback: brainFallback
            )
        }
    }

    private func finishIngestHookEvent(
        rawModel: String,
        effort: String?,
        scope: String?,
        conversationId: String?,
        conversationTitle: String?,
        promptContent: String?,
        surface: String?,
        brainFallback: (conversationId: String, title: String?, prompt: String?, model: String?, effort: String?)?
    ) {
        let parsedIncoming = Self.formatModelAndEffort(rawModel)
        let modelClean: String
        if !rawModel.isEmpty && rawModel != "Antigravity Auto" {
            modelClean = parsedIncoming.model
        } else if let bm = brainFallback?.model, !bm.isEmpty {
            modelClean = bm
        } else {
            modelClean = lastHookModel ?? "Antigravity"
        }
        let rawEffort = effort?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let effortClean: String
        if !rawEffort.isEmpty && rawEffort != "Auto" {
            effortClean = rawEffort
        } else if let pe = parsedIncoming.effort {
            effortClean = pe
        } else if let be = brainFallback?.effort, !be.isEmpty {
            effortClean = be
        } else {
            effortClean = Self.parseEffort(from: modelClean)
        }
        let scopeClean = scope?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Stop"
        let convId = (conversationId?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? brainFallback?.conversationId
        let authoritativeTitle = convId.flatMap { Self.lookupAuthoritativeTitle(conversationId: $0) }
        if let cid = convId, let authTitle = authoritativeTitle {
            db.syncConversationTitle(conversationId: cid, title: authTitle)
        }
        let convTitle = authoritativeTitle
            ?? (conversationTitle?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? brainFallback?.title
        let prompt = (promptContent?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? brainFallback?.prompt
        let resolvedSurface = (surface?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "Antigravity IDE"

        // Cache latest hook metadata for ~5 minutes so quota delta events get exact model/prompt/title
        if !modelClean.isEmpty && modelClean != "Antigravity" { lastHookModel = modelClean }
        if !effortClean.isEmpty && effortClean != "Auto" { lastHookEffort = effortClean }
        if let c = convId, !c.isEmpty { lastHookConvId = c }
        if let t = convTitle, !t.isEmpty { lastHookTitle = t }
        if let p = prompt, !p.isEmpty { lastHookPrompt = p }
        lastHookAt = Date()

        // Skip noisy empty SessionStart/Stop rows when there is no prompt content
        let hasPrompt = (prompt?.isEmpty == false)
        let isPromptSubmit = scopeClean.caseInsensitiveCompare("UserPromptSubmit") == .orderedSame
        if hasPrompt || isPromptSubmit {
            let sig = "\(convId ?? "")|\(prompt ?? "")"
            let recentlyLogged = (sig == lastRecordedPromptSig)
                && (lastRecordedPromptAt.map { Date().timeIntervalSince($0) < 10 } ?? false)
            if !recentlyLogged {
                lastRecordedPromptSig = sig
                lastRecordedPromptAt = Date()
                let curPct = maxUsedPercent ?? 0.0
                let acctId = plan?.email.map { "agy:\($0.lowercased())" } ?? "agy:hook"
                let acctLabel = plan?.email ?? "Antigravity"
                db.recordEvent(
                    NewUsageEvent(
                        provider: "Antigravity",
                        accountId: acctId,
                        accountLabel: acctLabel,
                        model: modelClean,
                        effort: effortClean,
                        scope: "AGY · \(scopeClean)",
                        conversationId: (convId?.isEmpty == false) ? convId : lastHookConvId,
                        conversationTitle: (convTitle?.isEmpty == false) ? convTitle : lastHookTitle,
                        promptContent: hasPrompt ? prompt : nil,
                        surface: resolvedSurface,
                        oldPercent: curPct,
                        newPercent: curPct,
                        resetsAt: nil
                    ),
                    allowZeroDelta: true
                )
                turnCount5h = db.countProviderEvents(provider: "Antigravity", hours: 5)
                turnCount7d = db.countProviderEvents(provider: "Antigravity", hours: 168)
            }
        }

        // Immediately refresh quota (triggers menu bar pill ticker if % changed)
        refresh()
    }

    var maxUsedPercent: Double? {
        let modelMax = models.map(\.usedPercent).max()
        let groupMax = quotaGroups.flatMap(\.windows).map(\.usedPercent).max()
        return [modelMax, groupMax].compactMap { $0 }.max()
    }

    func start() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func saveManualConfig(port: String, token: String) {
        let p = port.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty, !t.isEmpty else { return }
        Keychain.set(p, for: "agyPort")
        Keychain.set(t, for: "agyToken")
        manualConfigured = true
        error = nil
        refresh()
    }

    func clearManualConfig() {
        Keychain.delete("agyPort")
        Keychain.delete("agyToken")
        manualConfigured = false
        error = nil
        refresh()
    }

    func addCloudAccountToken(label: String, accessToken: String) {
        var cleanToken = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanToken.lowercased().hasPrefix("bearer ") {
            cleanToken = String(cleanToken.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !cleanToken.isEmpty else {
            error = "Vui lòng nhập Google OAuth Access Token hợp lệ."
            return
        }

        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalLabel = cleanLabel.isEmpty ? "Antigravity Cloud" : cleanLabel
        let id = "agy_cloud:\(Int(Date().timeIntervalSince1970))"

        Keychain.set(cleanToken, for: "acct:\(id):secret")
        db.upsertAccount(AccountRecord(
            id: id,
            provider: "Antigravity",
            label: finalLabel,
            email: nil,
            orgId: nil,
            enabled: true,
            createdAt: ISO8601DateFormatter().string(from: Date())
        ))
        savedAccounts = db.listAccounts(provider: "Antigravity")
        error = nil
        refresh()
    }

    func loginWithGoogle(label: String = "") {
        guard !loggingInGoogle else { return }
        loggingInGoogle = true
        error = nil
        let targetLabel = label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Antigravity Google"
            : label.trimmingCharacters(in: .whitespacesAndNewlines)

        Task.detached(priority: .userInitiated) {
            let res = AgyOAuth.loginViaBrowser()
            var resolvedEmail: String?
            if case .success(let tokens) = res {
                resolvedEmail = await Self.fetchGoogleUserinfoEmail(accessToken: tokens.accessToken)
            }
            let fetchedEmail = resolvedEmail
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.loggingInGoogle = false
                switch res {
                case .success(let tokens):
                    let id = fetchedEmail.map { "agy_cloud:\($0.lowercased())" }
                        ?? "agy_cloud:\(Int(Date().timeIntervalSince1970))"
                    let finalLabel = (targetLabel == "Antigravity Google" && fetchedEmail != nil)
                        ? "Cloud (\(fetchedEmail!))"
                        : targetLabel
                    Keychain.set(tokens.accessToken, for: "acct:\(id):secret")
                    if let rt = tokens.refreshToken, !rt.isEmpty {
                        Keychain.set(rt, for: "acct:\(id):refresh")
                    }
                    Keychain.set(String(tokens.expiresAt), for: "acct:\(id):expiry")
                    self.db.upsertAccount(AccountRecord(
                        id: id,
                        provider: "Antigravity",
                        label: finalLabel,
                        email: fetchedEmail,
                        orgId: nil,
                        enabled: true,
                        createdAt: ISO8601DateFormatter().string(from: Date())
                    ))
                    self.savedAccounts = self.db.listAccounts(provider: "Antigravity")
                    self.error = nil
                    self.refresh()
                case .failure(let err):
                    self.error = err.localizedDescription
                }
            }
        }
    }

    func importGcloudToken(label: String = "") {
        error = nil
        let targetLabel = label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Antigravity Cloud (gcloud)"
            : label.trimmingCharacters(in: .whitespacesAndNewlines)

        Task.detached { [weak self] in
            let tokenResult = Self.readGcloudAccessToken()
            await MainActor.run {
                guard let self else { return }
                switch tokenResult {
                case .success(let token):
                    self.addCloudAccountToken(label: targetLabel, accessToken: token)
                case .failure(let err):
                    self.error = err.localizedDescription
                }
            }
        }
    }

    func toggleAccount(id: String, enabled: Bool) {
        db.setAccountEnabled(id: id, enabled: enabled)
        savedAccounts = db.listAccounts(provider: "Antigravity")
        if enabled {
            refresh()
        }
    }

    func removeAccount(id: String) {
        Keychain.delete("acct:\(id):secret")
        Keychain.delete("acct:\(id):refresh")
        Keychain.delete("acct:\(id):expiry")
        db.deleteAccount(id: id)
        savedAccounts = db.listAccounts(provider: "Antigravity")
        refresh()
    }

    func removeSavedAccount(id: String) {
        removeAccount(id: id)
    }

    func refresh() {
        guard !loading else { return }
        loading = true
        error = nil

        turnCount5h = db.countProviderEvents(provider: "Antigravity", hours: 5)
        turnCount7d = db.countProviderEvents(provider: "Antigravity", hours: 168)

        let manualPort = Keychain.get("agyPort")
        let manualToken = Keychain.get("agyToken")
        let rtAddr = runtimeAddr ?? Keychain.get("agyRuntimeAddr")
        let rtTok = runtimeToken ?? Keychain.get("agyRuntimeToken")

        let allAccounts = db.listAccounts(provider: "Antigravity")
        savedAccounts = allAccounts
        let enabledCloudInDB = allAccounts.filter { $0.enabled && $0.id.hasPrefix("agy_cloud:") }
        // Include any enabled agy_cloud account that has either an access token OR a refresh token
        let cloudAccounts: [(AccountRecord, String, String?)] = enabledCloudInDB
            .compactMap { acct in
                let tok = Keychain.get("acct:\(acct.id):secret")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let rt = Keychain.get("acct:\(acct.id):refresh")?.trimmingCharacters(in: .whitespacesAndNewlines)
                if tok.isEmpty && (rt?.isEmpty ?? true) { return nil }
                return (acct, tok, (rt?.isEmpty == false) ? rt : nil)
            }
        let missingCloudTokens = !enabledCloudInDB.isEmpty && cloudAccounts.isEmpty

        Task.detached { [weak self] in
            guard let self else { return }

            let localRes = await self.fetchLocalStatus(
                manualPort: manualPort,
                manualToken: manualToken,
                runtimeAddr: rtAddr,
                runtimeToken: rtTok
            )

            var cloudResults: [(AccountRecord, AntigravityPlanInfo?, [AntigravityModelQuota], [AgyQuotaGroup], String?)] = []
            var cloudLastError: Error?
            for (acct, initialTok, refreshTok) in cloudAccounts {
                var tok = initialTok
                let expiry = Int(Keychain.get("acct:\(acct.id):expiry") ?? "0") ?? 0
                let now = Int(Date().timeIntervalSince1970)
                if (tok.isEmpty || (expiry > 0 && expiry < now + 90)),
                   let rt = refreshTok {
                    if case .success(let refreshed) = AgyOAuth.refreshAccessToken(rt) {
                        tok = refreshed.accessToken
                        Keychain.set(refreshed.accessToken, for: "acct:\(acct.id):secret")
                        Keychain.set(String(refreshed.expiresAt), for: "acct:\(acct.id):expiry")
                        if let newRT = refreshed.refreshToken, !newRT.isEmpty {
                            Keychain.set(newRT, for: "acct:\(acct.id):refresh")
                        }
                    }
                }
                guard !tok.isEmpty else {
                    cloudLastError = NSError(domain: "AntigravityCloud", code: 401, userInfo: [
                        NSLocalizedDescriptionKey: "OAuth token hết hạn và không làm mới được. Hãy đăng nhập Google lại."
                    ])
                    continue
                }

                var didRetryRefresh = false
                while true {
                    var cPlan: AntigravityPlanInfo?
                    var cModels: [AntigravityModelQuota] = []
                    var cProjectId: String?
                    var statusErr: Error?
                    do {
                        let triple = try await self.fetchCloudStatus(
                            accessToken: tok,
                            cachedEmail: acct.email,
                            fallbackLabel: acct.label
                        )
                        cPlan = triple.0
                        cModels = triple.1
                        cProjectId = triple.2
                    } catch {
                        statusErr = error
                    }

                    // Always run fetchQuotaGroups independently so Weekly/5h quota groups still populate
                    let (cGroups, cNote) = await self.fetchQuotaGroups(accessToken: tok, projectId: cProjectId)

                    let is401 = (statusErr as NSError?)?.code == 401
                        || (cGroups.isEmpty && (cNote?.contains("HTTP 401") == true))
                    if is401 && !didRetryRefresh, let rt = refreshTok {
                        didRetryRefresh = true
                        if case .success(let refreshed) = AgyOAuth.refreshAccessToken(rt) {
                            tok = refreshed.accessToken
                            Keychain.set(refreshed.accessToken, for: "acct:\(acct.id):secret")
                            Keychain.set(String(refreshed.expiresAt), for: "acct:\(acct.id):expiry")
                            if let newRT = refreshed.refreshToken, !newRT.isEmpty {
                                Keychain.set(newRT, for: "acct:\(acct.id):refresh")
                            }
                            continue
                        }
                    }

                    if statusErr == nil || !cGroups.isEmpty {
                        if cPlan == nil {
                            var resolvedEmail = acct.email
                            if resolvedEmail == nil {
                                resolvedEmail = await Self.fetchGoogleUserinfoEmail(accessToken: tok)
                            }
                            cPlan = AntigravityPlanInfo(
                                email: resolvedEmail,
                                planName: "Cloud OAuth",
                                availableCredits: nil,
                                monthlyCredits: nil
                            )
                        }
                        cloudResults.append((acct, cPlan, cModels, cGroups, cNote))
                    } else if let err = statusErr {
                        cloudLastError = err
                    }
                    break
                }
            }

            let finalCloudResults = cloudResults
            let finalCloudLastError = cloudLastError

            await MainActor.run {
                self.loading = false

                var mergedPlan: AntigravityPlanInfo?
                var mergedModels: [AntigravityModelQuota] = []
                var mergedQuotaGroups: [AgyQuotaGroup] = []
                var mergedQuotaNote: String?
                var seenLabels = Set<String>()
                var convs: [AntigravityConversationSummary] = []
                var modes: [String] = []
                var primaryAcctId = "agy:local"
                var primaryAcctLabel = "Antigravity"

                if case .success(let local) = localRes {
                    mergedPlan = local.plan
                    convs = local.conversations
                    modes.append(local.mode)
                    if let email = local.plan?.email, !email.isEmpty {
                        primaryAcctId = "agy:\(email)"
                        primaryAcctLabel = email
                    } else if let pn = local.plan?.planName, !pn.isEmpty {
                        primaryAcctLabel = pn
                    }

                    self.db.upsertAccount(AccountRecord(
                        id: primaryAcctId,
                        provider: "Antigravity",
                        label: primaryAcctLabel,
                        email: local.plan?.email,
                        orgId: nil,
                        enabled: true,
                        createdAt: ISO8601DateFormatter().string(from: Date())
                    ))

                    for q in local.quotas where seenLabels.insert(q.label).inserted {
                        mergedModels.append(q)
                    }
                }

                if !finalCloudResults.isEmpty {
                    modes.append("Cloud OAuth")
                    for (acct, cPlan, cModels, cGroups, cNote) in finalCloudResults {
                        if mergedPlan == nil {
                            mergedPlan = cPlan
                            primaryAcctId = acct.id
                            primaryAcctLabel = cPlan?.email ?? acct.label
                        }
                        if let email = cPlan?.email, !email.isEmpty {
                            self.db.updateAccountMeta(id: acct.id, email: email, orgId: nil)
                        }
                        for q in cModels where seenLabels.insert(q.label).inserted {
                            mergedModels.append(q)
                        }
                        if mergedQuotaGroups.isEmpty && !cGroups.isEmpty {
                            mergedQuotaGroups = cGroups
                        }
                        if mergedQuotaNote == nil {
                            mergedQuotaNote = cNote
                        }
                    }
                }

                self.savedAccounts = self.db.listAccounts(provider: "Antigravity")

                if !modes.isEmpty {
                    let changedModels = mergedModels.filter { q in
                        guard let prev = self.lastModelPercents[q.label] else { return false }
                        return abs(round2(q.usedPercent - prev)) >= 0.05
                    }
                    var changedGroupWindows: [(String, AgyQuotaWindow, Double)] = []
                    for g in mergedQuotaGroups {
                        for w in g.windows {
                            let key = "\(g.name) · \(w.label)"
                            if let prev = self.lastModelPercents[key], abs(round2(w.usedPercent - prev)) >= 0.05 {
                                changedGroupWindows.append((key, w, prev))
                            }
                        }
                    }

                    let hasAnyDelta = !changedModels.isEmpty || !changedGroupWindows.isEmpty
                    let surface = hasAnyDelta ? SurfaceDetector.detectSurface(for: "Antigravity") : "Antigravity IDE/App"
                    let brainMeta = hasAnyDelta ? Self.readLatestBrainMetadata() : nil
                    let freshHook = self.lastHookAt.map { Date().timeIntervalSince($0) < 300 } ?? false
                    let resolvedConvId = (freshHook ? self.lastHookConvId : nil) ?? brainMeta?.conversationId
                    let authoritativeTitle = resolvedConvId.flatMap { Self.lookupAuthoritativeTitle(conversationId: $0) }
                    if let cid = resolvedConvId, let authTitle = authoritativeTitle {
                        self.lastHookTitle = authTitle
                        self.db.syncConversationTitle(conversationId: cid, title: authTitle)
                    }
                    let resolvedTitle = authoritativeTitle ?? (freshHook ? self.lastHookTitle : nil) ?? brainMeta?.title
                    let resolvedPrompt = (freshHook ? self.lastHookPrompt : nil) ?? brainMeta?.prompt
                    let resolvedModel = (freshHook ? self.lastHookModel : nil) ?? brainMeta?.model
                    let resolvedEffort = (freshHook ? self.lastHookEffort : nil) ?? brainMeta?.effort

                    if !mergedQuotaGroups.isEmpty {
                        // When real quotaGroups (Gemini Models / Claude and GPT models) are present,
                        // record ONLY 1 clean event per changed quota window (never spam duplicate per-model bucket rows).
                        for g in mergedQuotaGroups {
                            for w in g.windows {
                                let key = "\(g.name) · \(w.label)"
                                if let prev = self.lastModelPercents[key], abs(round2(w.usedPercent - prev)) >= 0.05 {
                                    self.db.recordEvent(NewUsageEvent(
                                        provider: "Antigravity",
                                        accountId: primaryAcctId,
                                        accountLabel: primaryAcctLabel,
                                        model: resolvedModel ?? g.name,
                                        effort: resolvedEffort ?? "Standard",
                                        scope: key,
                                        conversationId: resolvedConvId,
                                        conversationTitle: resolvedTitle,
                                        promptContent: resolvedPrompt,
                                        surface: surface,
                                        oldPercent: prev,
                                        newPercent: w.usedPercent,
                                        resetsAt: w.resetsAt
                                    ))
                                }
                                self.lastModelPercents[key] = w.usedPercent
                            }
                        }
                        // Keep per-model baselines updated without recording duplicate rows
                        for q in mergedModels {
                            self.lastModelPercents[q.label] = q.usedPercent
                        }
                    } else {
                        // Fallback when quotaGroups are unavailable: deduplicate shared-bucket models
                        // that changed by the exact same (delta, newPercent) in this poll cycle.
                        var seenBucketDelta = Set<String>()
                        for q in mergedModels {
                            if let prev = self.lastModelPercents[q.label], abs(round2(q.usedPercent - prev)) >= 0.05 {
                                let delta = round2(q.usedPercent - prev)
                                let bucketKey = "\(fmt2(delta))|\(fmt2(q.usedPercent))"
                                if seenBucketDelta.insert(bucketKey).inserted {
                                    self.db.recordEvent(NewUsageEvent(
                                        provider: "Antigravity",
                                        accountId: primaryAcctId,
                                        accountLabel: primaryAcctLabel,
                                        model: resolvedModel ?? q.label,
                                        effort: resolvedEffort ?? q.effort,
                                        scope: "AGY · \(resolvedModel ?? q.label)",
                                        conversationId: resolvedConvId,
                                        conversationTitle: resolvedTitle,
                                        promptContent: resolvedPrompt,
                                        surface: surface,
                                        oldPercent: prev,
                                        newPercent: q.usedPercent,
                                        resetsAt: q.resetsAt
                                    ))
                                }
                            }
                            self.lastModelPercents[q.label] = q.usedPercent
                        }
                    }

                    self.connected = true
                    self.plan = mergedPlan
                    self.models = mergedModels
                    self.quotaGroups = mergedQuotaGroups
                    self.quotaNote = mergedQuotaNote
                    self.recentConversations = convs
                    self.connectionMode = modes.joined(separator: " + ")
                    self.lastUpdated = Date()
                    self.error = nil
                    self.turnCount5h = self.db.countProviderEvents(provider: "Antigravity", hours: 5)
                    self.turnCount7d = self.db.countProviderEvents(provider: "Antigravity", hours: 168)
                } else {
                    self.connected = false
                    self.connectionMode = nil
                    self.quotaGroups = []
                    if missingCloudTokens {
                        self.error = "Tài khoản Antigravity Cloud chưa có token trong kho bảo mật mới. Vui lòng bấm \"Đăng nhập Google (OAuth)\" lại để cấp token."
                    } else if let cErr = finalCloudLastError {
                        self.error = cErr.localizedDescription
                    } else if case .failure(let lErr) = localRes {
                        self.error = lErr.localizedDescription
                    }
                }
            }
        }
    }

    // MARK: - Cloud Mode (cloudcode-pa.googleapis.com, parity with Windows antigravity_service.rs)

    private nonisolated static func fetchGoogleUserinfoEmail(accessToken: String) async -> String? {
        guard let url = URL(string: "https://www.googleapis.com/oauth2/v2/userinfo") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let email = (json["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              email.contains("@") else {
            return nil
        }
        return email
    }

    private nonisolated static func extractGoogleError(_ data: Data, code: Int) -> String {
        if let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let err = json["error"] as? [String: Any],
           let msg = err["message"] as? String, !msg.isEmpty {
            return "Antigravity Cloud API HTTP \(code): \(msg.prefix(200))"
        }
        return "Antigravity Cloud API HTTP \(code)"
    }

    private nonisolated func fetchCloudStatus(
        accessToken: String,
        cachedEmail: String?,
        fallbackLabel: String
    ) async throws -> (AntigravityPlanInfo?, [AntigravityModelQuota], String?) {
        let sess = await MainActor.run { self.cloudSession }
        // Match Windows priority: cloudcode-pa first, then daily-cloudcode-pa, then sandbox.
        // Try each base URL until we get non-empty model quotas (don't stop early on empty models).
        let baseURLs = [
            "https://cloudcode-pa.googleapis.com",
            "https://daily-cloudcode-pa.googleapis.com",
            "https://daily-cloudcode-pa.sandbox.googleapis.com"
        ]
        let loadBody = #"{"metadata":{"ideType":"ANTIGRAVITY","platform":"PLATFORM_UNSPECIFIED","pluginType":"GEMINI"}}"#.data(using: .utf8)

        var bestPlan: AntigravityPlanInfo?
        var bestProjectId: String?
        var lastErr: Error?

        for base in baseURLs {
            guard let loadURL = URL(string: "\(base)/v1internal:loadCodeAssist") else { continue }
            var req = URLRequest(url: loadURL, timeoutInterval: 15)
            req.httpMethod = "POST"
            req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("antigravity", forHTTPHeaderField: "User-Agent")
            req.httpBody = loadBody

            do {
                let (data, resp) = try await sess.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard (200..<300).contains(code) else {
                    lastErr = NSError(domain: "AntigravityCloud", code: code, userInfo: [
                        NSLocalizedDescriptionKey: Self.extractGoogleError(data, code: code)
                    ])
                    continue
                }

                let loadJson = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
                var projectId: String?
                if let pStr = loadJson["cloudaicompanionProject"] as? String {
                    projectId = pStr
                } else if let pObj = loadJson["cloudaicompanionProject"] as? [String: Any] {
                    projectId = pObj["id"] as? String
                }

                let paidTier = loadJson["paidTier"] as? [String: Any]
                let curTier = loadJson["currentTier"] as? [String: Any]
                let tierName = (paidTier?["name"] as? String)
                    ?? (curTier?["name"] as? String)
                    ?? (paidTier?["id"] as? String)
                    ?? (curTier?["id"] as? String)
                    ?? "Cloud OAuth"

                var email = (loadJson["email"] as? String) ?? (loadJson["userEmail"] as? String)
                if email == nil || !(email!.contains("@")) { email = cachedEmail }
                if email == nil || !(email!.contains("@")) {
                    email = await Self.fetchGoogleUserinfoEmail(accessToken: accessToken)
                }

                let planInfo = AntigravityPlanInfo(
                    email: email ?? (fallbackLabel.contains("@") ? fallbackLabel : nil),
                    planName: tierName,
                    availableCredits: nil,
                    monthlyCredits: nil
                )
                if bestPlan == nil { bestPlan = planInfo }
                if bestProjectId == nil { bestProjectId = projectId }

                var modelsReq = URLRequest(url: URL(string: "\(base)/v1internal:fetchAvailableModels")!, timeoutInterval: 15)
                modelsReq.httpMethod = "POST"
                modelsReq.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
                modelsReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                modelsReq.setValue("antigravity", forHTTPHeaderField: "User-Agent")
                if let projectId, !projectId.isEmpty {
                    modelsReq.httpBody = try? JSONSerialization.data(withJSONObject: ["project": projectId])
                } else {
                    modelsReq.httpBody = "{}".data(using: .utf8)
                }

                let (modelsData, modelsResp) = try await sess.data(for: modelsReq)
                let modelsCode = (modelsResp as? HTTPURLResponse)?.statusCode ?? 0
                guard (200..<300).contains(modelsCode) else {
                    lastErr = NSError(domain: "AntigravityCloud", code: modelsCode, userInfo: [
                        NSLocalizedDescriptionKey: Self.extractGoogleError(modelsData, code: modelsCode)
                    ])
                    continue
                }

                let modelsRoot = (try? JSONSerialization.jsonObject(with: modelsData) as? [String: Any]) ?? [:]
                var rawCandidates: [(quota: AntigravityModelQuota, recommended: Bool)] = []
                var seen = Set<String>()

                let shouldSkipModel: (String, [String: Any]) -> Bool = { modelId, info in
                    if (info["isInternal"] as? Bool) == true { return true }
                    if (info["isHidden"] as? Bool) == true { return true }
                    if (info["deprecated"] as? Bool) == true || (info["isDeprecated"] as? Bool) == true { return true }
                    let lowerId = modelId.lowercased()
                    if lowerId.hasPrefix("tab_") || lowerId.contains("autocomplete") || lowerId.contains("embedding") {
                        return true
                    }
                    let dn = (info["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        ?? (info["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if dn.isEmpty { return true }
                    return false
                }

                if let modelDict = modelsRoot["models"] as? [String: [String: Any]] {
                    for (modelId, info) in modelDict.sorted(by: { $0.key < $1.key }) {
                        if shouldSkipModel(modelId, info) { continue }
                        guard let qi = info["quotaInfo"] as? [String: Any],
                              let rawRem = ((qi["remainingFraction"] ?? qi["remaining_fraction"]) as? NSNumber)?.doubleValue else { continue }
                        let label = (info["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                            ?? (info["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                            ?? modelId
                        let cleanLabel = label.isEmpty ? modelId : label
                        guard seen.insert(cleanLabel.lowercased()).inserted else { continue }
                        let remFrac = min(max(rawRem, 0.0), 1.0)
                        let remPct = remFrac * 100.0
                        let usedPct = max(0.0, min(100.0, 100.0 - remPct))
                        let resetsAt = (qi["resetTime"] as? String) ?? (qi["reset_time"] as? String)
                        let isRec = (info["recommended"] as? Bool) ?? false
                        rawCandidates.append((AntigravityModelQuota(
                            id: modelId,
                            label: cleanLabel,
                            effort: Self.parseEffort(from: cleanLabel),
                            usedPercent: usedPct,
                            remainingPercent: remPct,
                            resetsAt: resetsAt,
                            resetDate: parseISO(resetsAt)
                        ), isRec))
                    }
                } else if let modelArr = modelsRoot["models"] as? [[String: Any]] {
                    for info in modelArr {
                        let modelId = (info["model"] as? String) ?? (info["id"] as? String) ?? UUID().uuidString
                        if shouldSkipModel(modelId, info) { continue }
                        let qi = (info["quotaInfo"] as? [String: Any]) ?? info
                        guard let rawRem = ((qi["remainingFraction"] ?? qi["remaining_fraction"]) as? NSNumber)?.doubleValue else { continue }
                        let label = (info["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                            ?? (info["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                            ?? modelId
                        let cleanLabel = label.isEmpty ? modelId : label
                        guard seen.insert(cleanLabel.lowercased()).inserted else { continue }
                        let remFrac = min(max(rawRem, 0.0), 1.0)
                        let remPct = remFrac * 100.0
                        let usedPct = max(0.0, min(100.0, 100.0 - remPct))
                        let resetsAt = (qi["resetTime"] as? String) ?? (qi["reset_time"] as? String)
                        let isRec = (info["recommended"] as? Bool) ?? false
                        rawCandidates.append((AntigravityModelQuota(
                            id: modelId,
                            label: cleanLabel,
                            effort: Self.parseEffort(from: cleanLabel),
                            usedPercent: usedPct,
                            remainingPercent: remPct,
                            resetsAt: resetsAt,
                            resetDate: parseISO(resetsAt)
                        ), isRec))
                    }
                }

                let hasRecommended = rawCandidates.contains { $0.recommended }
                var quotas = (hasRecommended ? rawCandidates.filter { $0.recommended } : rawCandidates).map(\.quota)
                quotas.sort { $0.label < $1.label }
                if !quotas.isEmpty {
                    return (planInfo, quotas, projectId)
                }
            } catch {
                lastErr = error
            }
        }

        if let bestPlan {
            return (bestPlan, [], bestProjectId)
        }
        throw lastErr ?? NSError(domain: "AntigravityCloud", code: 0, userInfo: [
            NSLocalizedDescriptionKey: "Không kết nối được Antigravity Cloud API."
        ])
    }

    private nonisolated func fetchQuotaGroups(accessToken: String, projectId: String? = nil) async -> ([AgyQuotaGroup], String?) {
        let sess = await MainActor.run { self.cloudSession }
        let bases = [
            "https://cloudcode-pa.googleapis.com",
            "https://daily-cloudcode-pa.googleapis.com",
            "https://daily-cloudcode-pa.sandbox.googleapis.com"
        ]
        let agents = ["antigravity/hub/2.38.0", "antigravity"]
        let bodyData: Data
        if let pid = projectId, !pid.isEmpty,
           let d = try? JSONSerialization.data(withJSONObject: ["project": pid]) {
            bodyData = d
        } else {
            bodyData = "{}".data(using: .utf8)!
        }
        var lastErr: String?
        var lastRaw: String?

        for base in bases {
            for agent in agents {
                for body in ["{}".data(using: .utf8)!, bodyData] {
                    guard let url = URL(string: "\(base)/v1internal:retrieveUserQuotaSummary") else { continue }
                    var req = URLRequest(url: url, timeoutInterval: 15)
                    req.httpMethod = "POST"
                    req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.setValue(agent, forHTTPHeaderField: "User-Agent")
                    req.httpBody = body

                    do {
                        let (data, resp) = try await sess.data(for: req)
                        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                        if (200..<300).contains(code),
                           let obj = try? JSONSerialization.jsonObject(with: data) {
                            let groups = parseQuotaGroups(obj)
                            if !groups.isEmpty {
                                return (groups, nil)
                            }
                            if let rawStr = String(data: data, encoding: .utf8), !rawStr.isEmpty {
                                lastRaw = String(rawStr.prefix(240))
                            }
                        } else {
                            lastErr = Self.extractGoogleError(data, code: code)
                        }
                    } catch {
                        lastErr = error.localizedDescription
                    }
                    if body == bodyData { break }
                }
            }
        }
        if let raw = lastRaw {
            return ([], "API hạn mức trả dữ liệu chưa nhận diện được: \(raw)")
        }
        return ([], lastErr ?? "Đã kết nối Cloud nhưng chưa đọc được nhóm hạn mức 5h/tuần.")
    }

    private nonisolated func collectQuotaEntries(_ value: Any, ctx: String, out: inout [(String, Double, String?)]) {
        if let dict = value as? [String: Any] {
            var here = ctx
            for (k, val) in dict {
                let kl = k.lowercased()
                if let s = val as? String {
                    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty && t.count <= 80
                        && kl != "resettime" && kl != "reset_time"
                        && kl != "resetsat" && kl != "resets_at"
                        && kl != "resetat" && kl != "reset_at"
                        && !t.hasPrefix("http") {
                        let low = t.lowercased()
                        here += " " + low
                        if low == "18000s" { here += " 5h" }
                        else if low == "604800s" { here += " weekly" }
                    }
                } else if let n = val as? NSNumber, !(val is Bool) {
                    if kl.contains("second") || kl.contains("duration") || kl.contains("window") || kl.contains("period") || kl.contains("interval") {
                        let secs = n.int64Value
                        if (17_000...19_000).contains(secs) { here += " 5h" }
                        else if (600_000...610_000).contains(secs) { here += " weekly" }
                    }
                }
            }
            var rem: Double?
            if let rf = ((dict["remainingFraction"] ?? dict["remaining_fraction"]) as? NSNumber)?.doubleValue {
                rem = rf
            } else if let uf = ((dict["usedFraction"] ?? dict["used_fraction"]) as? NSNumber)?.doubleValue {
                rem = 1.0 - uf
            } else if let rp = ((dict["remainingPercent"] ?? dict["remaining_percent"] ?? dict["remainingPercentage"] ?? dict["remaining_percentage"]) as? NSNumber)?.doubleValue {
                rem = rp > 1.0 ? rp / 100.0 : rp
            } else if let up = ((dict["usedPercent"] ?? dict["used_percent"] ?? dict["usedPercentage"] ?? dict["used_percentage"]) as? NSNumber)?.doubleValue {
                let frac = up > 1.0 ? up / 100.0 : up
                rem = 1.0 - frac
            }
            if let rem {
                let reset = (dict["resetTime"] as? String)
                    ?? (dict["reset_time"] as? String)
                    ?? (dict["resetsAt"] as? String)
                    ?? (dict["resets_at"] as? String)
                    ?? (dict["resetAt"] as? String)
                    ?? (dict["reset_at"] as? String)
                out.append((here, min(max(rem, 0.0), 1.0), reset))
            }
            for (k, child) in dict {
                collectQuotaEntries(child, ctx: here + " " + k.lowercased(), out: &out)
            }
        } else if let arr = value as? [Any] {
            for child in arr {
                collectQuotaEntries(child, ctx: ctx, out: &out)
            }
        }
    }

    private nonisolated func parseQuotaGroups(_ root: Any) -> [AgyQuotaGroup] {
        var raw: [(String, Double, String?)] = []
        collectQuotaEntries(root, ctx: "", out: &raw)

        var groups: [AgyQuotaGroup] = []
        for (ctx, rem, reset) in raw {
            let isThird = ctx.contains("claude") || ctx.contains("gpt") || ctx.contains("3p") || ctx.contains("third")
            let groupName: String
            if isThird {
                groupName = "Claude and GPT models"
            } else if ctx.contains("gemini") {
                groupName = "Gemini Models"
            } else {
                continue
            }

            let windowLabel: String
            if ctx.contains("weekly") || ctx.contains("week") || ctx.contains("7d") || ctx.contains("7_day") || ctx.contains("7 day") || ctx.contains("7-day") {
                windowLabel = "Weekly limit"
            } else if ctx.contains("5h") || ctx.contains("5hr") || ctx.contains("5-hr") || ctx.contains("5_hour") || ctx.contains("five") || ctx.contains("5 hour") || ctx.contains("hour") || ctx.contains("short") || ctx.contains("session") || ctx.contains("rolling") {
                windowLabel = "5h limit"
            } else if let rd = parseISO(reset) {
                let secs = rd.timeIntervalSinceNow
                if secs > 0 && secs <= 8 * 3600 {
                    windowLabel = "5h limit"
                } else if secs >= 24 * 3600 {
                    windowLabel = "Weekly limit"
                } else {
                    continue
                }
            } else {
                continue
            }

            let idx: Int
            if let existing = groups.firstIndex(where: { $0.name == groupName }) {
                idx = existing
            } else {
                groups.append(AgyQuotaGroup(name: groupName, windows: []))
                idx = groups.count - 1
            }
            if groups[idx].windows.contains(where: { $0.label == windowLabel }) { continue }

            let remPct = min(max(rem * 100.0, 0.0), 100.0)
            let usedPct = max(0.0, min(100.0, 100.0 - remPct))
            groups[idx].windows.append(AgyQuotaWindow(
                label: windowLabel,
                usedPercent: usedPct,
                remainingPercent: remPct,
                resetsAt: reset,
                resetDate: parseISO(reset)
            ))
        }

        groups.sort { ($0.name.hasPrefix("Gemini") ? 0 : 1) < ($1.name.hasPrefix("Gemini") ? 0 : 1) }
        for i in groups.indices {
            groups[i].windows.sort { ($0.label.hasPrefix("5h") ? 0 : 1) < ($1.label.hasPrefix("5h") ? 0 : 1) }
        }
        return groups
    }

    private nonisolated static func mergeQuotaGroups(_ existing: [AgyQuotaGroup], withModels models: [AntigravityModelQuota]) -> [AgyQuotaGroup] {
        var groups = existing
        let specs: [(String, Bool)] = [
            ("Gemini Models", true),
            ("Claude and GPT models", false)
        ]
        for (groupName, isGemini) in specs {
            let matching = models.filter { m in
                let low = m.label.lowercased()
                if isGemini {
                    return low.contains("gemini") || low.contains("gemma")
                } else {
                    return low.contains("claude") || low.contains("gpt") || low.contains("opus") || low.contains("sonnet") || low.contains("haiku") || low.contains("o1") || low.contains("o3") || low.contains("o4")
                }
            }
            guard let best = matching.max(by: { $0.usedPercent < $1.usedPercent }) else { continue }
            let idx: Int
            if let found = groups.firstIndex(where: { $0.name == groupName }) {
                idx = found
            } else {
                groups.append(AgyQuotaGroup(name: groupName, windows: []))
                idx = groups.count - 1
            }
            if !groups[idx].windows.contains(where: { $0.label == "5h limit" }) {
                groups[idx].windows.append(AgyQuotaWindow(
                    label: "5h limit",
                    usedPercent: best.usedPercent,
                    remainingPercent: best.remainingPercent,
                    resetsAt: best.resetsAt,
                    resetDate: best.resetDate
                ))
            }
        }
        groups.sort { ($0.name.hasPrefix("Gemini") ? 0 : 1) < ($1.name.hasPrefix("Gemini") ? 0 : 1) }
        for i in groups.indices {
            groups[i].windows.sort { ($0.label.hasPrefix("5h") ? 0 : 1) < ($1.label.hasPrefix("5h") ? 0 : 1) }
        }
        return groups
    }

    private nonisolated static func readGcloudAccessToken() -> Result<String, Error> {
        let candidates = [
            "/opt/homebrew/bin/gcloud",
            "/usr/local/bin/gcloud",
            NSHomeDirectory() + "/google-cloud-sdk/bin/gcloud",
            "/usr/bin/gcloud"
        ]
        guard let exe = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return .failure(NSError(domain: "AntigravityCloud", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "Không tìm thấy gcloud CLI. Hãy cài Google Cloud SDK hoặc dán OAuth Bearer token thủ công."
            ]))
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["auth", "print-access-token"]
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        do {
            try p.run()
            p.waitUntilExit()
            let token = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if p.terminationStatus == 0 && !token.isEmpty {
                return .success(token)
            }
            return .failure(NSError(domain: "AntigravityCloud", code: 11, userInfo: [
                NSLocalizedDescriptionKey: "gcloud chưa đăng nhập. Hãy chạy `gcloud auth login` rồi thử lại."
            ]))
        } catch {
            return .failure(error)
        }
    }

    // MARK: - Local IDE Discovery

    private struct LocalStatusResult {
        let plan: AntigravityPlanInfo?
        let quotas: [AntigravityModelQuota]
        let conversations: [AntigravityConversationSummary]
        let mode: String
    }

    private nonisolated static func parsePort(from address: String) -> Int? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if let p = Int(trimmed) { return p }
        if let url = URL(string: trimmed.contains("://") ? trimmed : "http://\(trimmed)"), let p = url.port {
            return p
        }
        if let lastColon = trimmed.lastIndex(of: ":"), let p = Int(trimmed[trimmed.index(after: lastColon)...]) {
            return p
        }
        return nil
    }

    private nonisolated func fetchLocalStatus(
        manualPort: String?,
        manualToken: String?,
        runtimeAddr: String?,
        runtimeToken: String?
    ) async -> Result<LocalStatusResult, Error> {
        if let portStr = manualPort, let port = Int(portStr.trimmingCharacters(in: .whitespacesAndNewlines)),
           let token = manualToken, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let res = await tryEndpoint(port: port, token: token, mode: "Manual Port/Token") {
                return .success(res)
            }
        }

        if let addr = runtimeAddr, let port = Self.parsePort(from: addr),
           let token = runtimeToken, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let res = await tryEndpoint(port: port, token: token, mode: "Antigravity 2.0 Hook") {
                return .success(res)
            }
        }

        let discovered = discoverServers()
        if discovered.isEmpty {
            return .failure(NSError(domain: "Antigravity", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Không phát hiện Antigravity đang chạy (Local IDE). Có thể dùng Cloud Mode OAuth hoặc mở Antigravity."
            ]))
        }

        for srv in discovered {
            for port in srv.ports {
                if let res = await tryEndpoint(port: port, token: srv.csrfToken, mode: "Local IDE") {
                    return .success(res)
                }
            }
        }

        return .failure(NSError(domain: "Antigravity", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "Không kết nối được tới cổng cục bộ của Antigravity."
        ]))
    }

    private nonisolated func tryEndpoint(port: Int, token: String, mode: String) async -> LocalStatusResult? {
        var parsedStatus: (AntigravityPlanInfo?, [AntigravityModelQuota])?
        for scheme in ["https", "http"] {
            if let json = try? await callRPC(
                scheme: scheme,
                port: port,
                path: "/exa.language_server_pb.LanguageServerService/GetUserStatus",
                body: #"{"metadata":{"ideName":"antigravity","extensionName":"antigravity","locale":"en"}}"#,
                token: token
            ), case .success(let pair) = parseStatus(json) {
                parsedStatus = pair
                break
            }
        }

        var convs: [AntigravityConversationSummary] = []
        for scheme in ["http", "https"] {
            if let json = try? await callRPC(
                scheme: scheme,
                port: port,
                path: "/product.v1.ConversationService/ListConversations",
                body: #"{"pageSize":10,"includeArchived":false}"#,
                token: token
            ) {
                convs = parseConversations(json)
                if !convs.isEmpty { break }
            }
        }

        if let (planInfo, quotas) = parsedStatus {
            return LocalStatusResult(plan: planInfo, quotas: quotas, conversations: convs, mode: mode)
        }
        if !convs.isEmpty {
            return LocalStatusResult(plan: nil, quotas: [], conversations: convs, mode: "\(mode) (ConversationService)")
        }
        return nil
    }

    private nonisolated func callRPC(scheme: String, port: Int, path: String, body: String, token: String) async throws -> [String: Any] {
        guard let url = URL(string: "\(scheme)://127.0.0.1:\(port)\(path)") else {
            throw NSError(domain: "Antigravity", code: 3, userInfo: [NSLocalizedDescriptionKey: "URL không hợp lệ"])
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        req.setValue(token, forHTTPHeaderField: "X-Codeium-Csrf-Token")
        req.setValue(token, forHTTPHeaderField: "x-antigravity-csrf-token")
        req.httpBody = body.data(using: .utf8)

        let sess = await MainActor.run { self.loopbackSession }
        let (data, resp) = try await sess.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            throw NSError(domain: "Antigravity", code: code, userInfo: [NSLocalizedDescriptionKey: "Antigravity HTTP \(code)"])
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "Antigravity", code: 4, userInfo: [NSLocalizedDescriptionKey: "JSON không hợp lệ"])
        }
        return obj
    }

    private nonisolated func parseConversations(_ json: [String: Any]) -> [AntigravityConversationSummary] {
        guard let arr = json["conversations"] as? [[String: Any]] else { return [] }
        var out: [AntigravityConversationSummary] = []
        for item in arr {
            let id = (item["id"] as? String) ?? (item["conversationId"] as? String) ?? ""
            let title = (item["title"] as? String)
                ?? ((item["state"] as? [String: Any])?["summary"] as? String)
                ?? "Hội thoại Antigravity"
            let model = (item["model"] as? String)
                ?? ((item["metadata"] as? [String: Any])?["model"] as? String)
            if !id.isEmpty || !title.isEmpty {
                out.append(AntigravityConversationSummary(id: id.isEmpty ? title : id, title: title, model: model))
            }
        }
        return out
    }

    private nonisolated func parseStatus(_ json: [String: Any]) -> Result<(AntigravityPlanInfo?, [AntigravityModelQuota]), Error> {
        let userStatus = (json["userStatus"] as? [String: Any]) ?? json
        let email = userStatus["email"] as? String
        let planStatus = userStatus["planStatus"] as? [String: Any]
        let planInfoDict = planStatus?["planInfo"] as? [String: Any]
        let planName = (planInfoDict?["planName"] as? String) ?? (planInfoDict?["teamsTier"] as? String)
        let availCredits = planStatus?["availablePromptCredits"] as? Int
        let monthlyCredits = (planInfoDict?["monthlyPromptCredits"] as? Int) ?? (planStatus?["monthlyPromptCredits"] as? Int)

        let planInfo: AntigravityPlanInfo? = (email != nil || planName != nil || availCredits != nil)
            ? AntigravityPlanInfo(email: email, planName: planName, availableCredits: availCredits, monthlyCredits: monthlyCredits)
            : nil

        let configs = ((userStatus["cascadeModelConfigData"] as? [String: Any])?["clientModelConfigs"] as? [[String: Any]]) ?? []
        var seen = Set<String>()
        var quotas: [AntigravityModelQuota] = []

        for item in configs {
            guard let label = item["label"] as? String,
                  let qi = item["quotaInfo"] as? [String: Any],
                  seen.insert(label).inserted
            else { continue }

            let remFrac = min(max((qi["remainingFraction"] as? Double) ?? 1.0, 0.0), 1.0)
            let remPct = remFrac * 100.0
            let usedPct = max(0.0, min(100.0, 100.0 - remPct))
            let resetsAt = qi["resetTime"] as? String
            let resetDate = parseISO(resetsAt)
            quotas.append(AntigravityModelQuota(
                id: label,
                label: label,
                effort: Self.parseEffort(from: label),
                usedPercent: usedPct,
                remainingPercent: remPct,
                resetsAt: resetsAt,
                resetDate: resetDate
            ))
        }

        return .success((planInfo, quotas))
    }

    nonisolated static func parseEffort(from label: String) -> String {
        let lower = label.lowercased()
        if lower.contains("(high)") { return "High" }
        if lower.contains("(medium)") { return "Medium" }
        if lower.contains("(low)") { return "Low" }
        if lower.contains("(minimal)") { return "Minimal" }
        return "Auto"
    }

    nonisolated static func formatModelAndEffort(_ raw: String) -> (model: String, effort: String?) {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return ("Antigravity", nil) }

        // Handle "Gemini Neon (Medium)"
        if let open = s.lastIndex(of: "("), let close = s.lastIndex(of: ")"), open < close {
            let inside = String(s[s.index(after: open)..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
            let base = String(s[..<open]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !inside.isEmpty && !base.isEmpty {
                return (base, inside.prefix(1).uppercased() + inside.dropFirst().lowercased())
            }
        }

        // Handle slug like "gemini-4-neon-medium" or "claude-opus-5-5-high"
        if s.contains("-") {
            var parts = s.split(separator: "-").map(String.init)
            let effortMap: [String: String] = [
                "xhigh": "Extra High", "max": "Max", "high": "High",
                "medium": "Medium", "med": "Medium", "low": "Low",
                "minimal": "Minimal", "fast": "Fast"
            ]
            var detectedEffort: String?
            if let last = parts.last?.lowercased(), let mapped = effortMap[last] {
                detectedEffort = mapped
                parts.removeLast()
            }
            var out: [String] = []
            var i = 0
            while i < parts.count {
                let p = parts[i]
                if p.allSatisfy(\.isNumber), i + 1 < parts.count, parts[i + 1].allSatisfy(\.isNumber) {
                    out.append("\(p).\(parts[i + 1])")
                    i += 2
                } else {
                    out.append(p.prefix(1).uppercased() + p.dropFirst())
                    i += 1
                }
            }
            return (out.isEmpty ? s : out.joined(separator: " "), detectedEffort)
        }

        return (s, nil)
    }

    private nonisolated static func extractTag(_ tag: String, from text: String) -> String? {
        guard let startRange = text.range(of: "<\(tag)>"),
              let endRange = text.range(of: "</\(tag)>", range: startRange.upperBound..<text.endIndex) else {
            return nil
        }
        let body = String(text[startRange.upperBound..<endRange.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? nil : body
    }

    private nonisolated static func stripMentionsForTitle(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"@\[[^\]]*\]"#) else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let stripped = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        return stripped
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private nonisolated static func shortenPathMentions(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"@\[([^\]]+)\]"#) else { return text }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var out = text
        for m in matches.reversed() {
            guard m.numberOfRanges >= 2,
                  let fullRange = Range(m.range(at: 0), in: out),
                  let innerRange = Range(m.range(at: 1), in: out) else { continue }
            let inner = String(out[innerRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            if inner.contains("/") || inner.contains("\\") {
                let parts = inner.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
                    .components(separatedBy: CharacterSet(charactersIn: "/\\"))
                if let base = parts.last, !base.isEmpty {
                    out.replaceSubrange(fullRange, with: "@\(base)")
                }
            }
        }
        return out
    }

    private nonisolated static func extractFirstMentionBasename(_ text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"@\[([^\]]+)\]"#),
              let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
              m.numberOfRanges >= 2,
              let innerRange = Range(m.range(at: 1), in: text) else {
            return nil
        }
        let inner = String(text[innerRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        let base = inner.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
            .components(separatedBy: CharacterSet(charactersIn: "/\\"))
            .last ?? inner
        return base.isEmpty ? nil : base
    }

    /// Reads user-edited conversation title from `~/.gemini/antigravity/annotations/<convId>.pbtxt`.
    /// Antigravity writes renamed titles here immediately (before/independently of SQLite WAL checkpoint).
    nonisolated static func lookupAnnotationTitle(conversationId: String) -> String? {
        let cid = conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cid.isEmpty else { return nil }
        let fileURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/annotations/\(cid).pbtxt")
        guard let raw = try? String(contentsOf: fileURL, encoding: .utf8), !raw.isEmpty else { return nil }
        guard let regex = try? NSRegularExpression(pattern: #"(?:^|\s)title\s*:\s*"((?:\\.|[^"\\])*)""#) else { return nil }
        let nsRange = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        guard let match = regex.firstMatch(in: raw, range: nsRange),
              let valRange = Range(match.range(at: 1), in: raw) else { return nil }
        let decoded = unescapeProtoTextString(String(raw[valRange])).trimmingCharacters(in: .whitespacesAndNewlines)
        return decoded.isEmpty ? nil : decoded
    }

    private nonisolated static func unescapeProtoTextString(_ s: String) -> String {
        guard s.contains("\\") else { return s }
        var bytes: [UInt8] = []
        let utf8 = Array(s.utf8)
        var i = 0
        while i < utf8.count {
            if utf8[i] == 0x5C, i + 1 < utf8.count { // '\'
                let next = utf8[i + 1]
                switch next {
                case 0x22: bytes.append(0x22); i += 2 // \"
                case 0x5C: bytes.append(0x5C); i += 2 // \\
                case 0x6E: bytes.append(0x0A); i += 2 // \n
                case 0x72: bytes.append(0x0D); i += 2 // \r
                case 0x74: bytes.append(0x09); i += 2 // \t
                case 0x30...0x37: // octal \ooo
                    var val = 0
                    var k = i + 1
                    var count = 0
                    while k < utf8.count && count < 3 && (0x30...0x37).contains(utf8[k]) {
                        val = (val << 3) + Int(utf8[k] - 0x30)
                        k += 1
                        count += 1
                    }
                    bytes.append(UInt8(val & 0xFF))
                    i = k
                default:
                    bytes.append(next)
                    i += 2
                }
            } else {
                bytes.append(utf8[i])
                i += 1
            }
        }
        return String(bytes: bytes, encoding: .utf8) ?? s
    }

    /// Authoritative title priority: user-renamed annotation -> conversation_summaries.db.
    nonisolated static func lookupAuthoritativeTitle(conversationId: String) -> String? {
        lookupAnnotationTitle(conversationId: conversationId)
            ?? lookupConversationSummaryTitle(conversationId: conversationId)
    }

    /// Backfills outdated/prompt-fallback titles in `usage_events` from Antigravity annotations & summaries DB.
    func backfillConversationTitlesFromDisk() {
        let fm = FileManager.default
        let annDir = fm.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity/annotations", isDirectory: true)
        var map: [String: String] = [:]
        var projects: [String: String] = [:]

        // 1) Read conversation_summaries.db first
        let dbURL = fm.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity/conversation_summaries.db")
        if fm.fileExists(atPath: dbURL.path) {
            var sdb: OpaquePointer?
            if sqlite3_open_v2(dbURL.path, &sdb, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let sdb {
                defer { sqlite3_close(sdb) }
                sqlite3_busy_timeout(sdb, 300)
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(sdb, "SELECT conversation_id, title, workspace_uris FROM conversation_summaries", -1, &stmt, nil) == SQLITE_OK {
                    defer { sqlite3_finalize(stmt) }
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        if let cPtr = sqlite3_column_text(stmt, 0), let tPtr = sqlite3_column_text(stmt, 1) {
                            let cid = String(cString: cPtr).trimmingCharacters(in: .whitespacesAndNewlines)
                            let title = String(cString: tPtr).trimmingCharacters(in: .whitespacesAndNewlines)
                            if !cid.isEmpty && !title.isEmpty { map[cid] = title }
                            // The project is the folder the conversation works in.
                            if let uPtr = sqlite3_column_text(stmt, 2),
                               let uris = try? JSONDecoder().decode([String].self, from: Data(String(cString: uPtr).utf8)),
                               let folder = uris.first.flatMap({ URL(string: $0)?.lastPathComponent }), folder.count > 1 {
                                projects[cid] = folder
                            }
                        }
                    }
                }
            }
        }

        // 2) Overlay user-edited annotations/*.pbtxt (highest priority)
        if let files = try? fm.contentsOfDirectory(at: annDir, includingPropertiesForKeys: nil) {
            for f in files where f.pathExtension == "pbtxt" {
                let cid = f.deletingPathExtension().lastPathComponent
                if let title = Self.lookupAnnotationTitle(conversationId: cid) {
                    map[cid] = title
                }
            }
        }

        for (cid, title) in map {
            db.syncConversationTitle(conversationId: cid, title: title)
        }
        for (cid, project) in projects {
            db.syncConversationProject(conversationId: cid, project: project)
        }
    }

    private nonisolated static func lookupConversationSummaryTitle(conversationId: String) -> String? {
        let dbURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/conversation_summaries.db")
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db else {
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 300)

        let sql = "SELECT title FROM conversation_summaries WHERE conversation_id = ?1 LIMIT 1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }

        conversationId.withCString { cStr in
            _ = sqlite3_bind_text(stmt, 1, cStr, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        if sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) {
            let t = String(cString: ptr).trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { return t }
        }
        return nil
    }

    private nonisolated static func readLatestBrainMetadata() -> (conversationId: String, title: String?, prompt: String?, model: String?, effort: String?)? {
        let fm = FileManager.default
        let brainURL = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/brain", isDirectory: true)
        guard let dirs = try? fm.contentsOfDirectory(
            at: brainURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        // Gather top 15 recently modified transcript.jsonl files (within last 30 minutes)
        let now = Date()
        var candidates: [(dir: URL, transcript: URL, mtime: Date)] = []
        for dir in dirs {
            let tURL = dir.appendingPathComponent(".system_generated/logs/transcript.jsonl")
            guard fm.fileExists(atPath: tURL.path) else { continue }
            let mtime = (try? tURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if now.timeIntervalSince(mtime) < 1800 {
                candidates.append((dir, tURL, mtime))
            }
        }
        candidates.sort { $0.mtime > $1.mtime }

        struct ParsedTranscript {
            let convId: String
            let title: String?
            let prompt: String
            let promptTs: String
            let model: String?
            let effort: String?
        }

        // Pick the conversation with the STRICTLY NEWEST <USER_REQUEST> timestamp
        // (skips swarm worker/subagent transcripts that have no <USER_REQUEST>).
        var best: ParsedTranscript?

        for cand in candidates.prefix(15) {
            // Read only the tail 512 KB since we only inspect the last 250 lines.
            guard let fh = try? FileHandle(forReadingFrom: cand.transcript) else { continue }
            let fileSize = (try? fh.seekToEnd()) ?? 0
            let maxBytes: UInt64 = 512 * 1024
            if fileSize > maxBytes { try? fh.seek(toOffset: fileSize - maxBytes) } else { try? fh.seek(toOffset: 0) }
            let tailData = try? fh.readToEnd()
            try? fh.close()
            guard let tailData, !tailData.isEmpty else { continue }
            let raw = String(decoding: tailData, as: UTF8.self)
            let lines = raw.split(separator: "\n")

            var latestPrompt: String?
            var latestPromptTs: String = ""
            var latestModel: String?
            var latestEffort: String?

            // Scan tail backwards to get the LAST <USER_REQUEST> and LAST PLANNER_RESPONSE.model
            for line in lines.suffix(250).reversed() {
                guard let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }

                if latestModel == nil {
                    if let m = obj["model"] as? String, !m.isEmpty {
                        let formatted = formatModelAndEffort(m)
                        latestModel = formatted.model
                        if latestEffort == nil { latestEffort = formatted.effort }
                    } else if let content = obj["content"] as? String,
                              let r = content.range(of: "Model Selection") {
                        let tail = String(content[r.upperBound...])
                        if let colon = tail.firstIndex(of: ":") {
                            let val = String(tail[tail.index(after: colon)...])
                                .split(whereSeparator: { $0 == "\n" || $0 == "<" })
                                .first
                                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                            if let val, !val.isEmpty {
                                let formatted = formatModelAndEffort(val)
                                latestModel = formatted.model
                                if latestEffort == nil { latestEffort = formatted.effort }
                            }
                        }
                    }
                }

                if latestPrompt == nil {
                    let objType = (obj["type"] as? String ?? "").uppercased()
                    let objSrc = (obj["source"] as? String ?? obj["role"] as? String ?? "").uppercased()
                    let isUserStep = (objType == "USER_INPUT") || (objSrc == "USER" || objSrc == "USER_EXPLICIT" || objSrc == "HUMAN")
                    if isUserStep, let content = obj["content"] as? String, content.contains("<USER_REQUEST>"),
                       let req = extractTag("USER_REQUEST", from: content) {
                        latestPrompt = req
                        latestPromptTs = (obj["created_at"] as? String) ?? ""
                    }
                }

                if latestModel != nil && latestPrompt != nil { break }
            }

            guard let prompt = latestPrompt, !latestPromptTs.isEmpty else { continue }

            // Only parse title if this candidate beats our current best timestamp
            if let currentBest = best, latestPromptTs <= currentBest.promptTs {
                continue
            }

            let convId = cand.dir.lastPathComponent
            var title: String? = lookupAuthoritativeTitle(conversationId: convId)
            if title == nil {
                let taskURL = cand.dir.appendingPathComponent("task.md")
                if let taskText = try? String(contentsOf: taskURL, encoding: .utf8) {
                    if let firstLine = taskText.split(separator: "\n").first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                        let t = firstLine.replacingOccurrences(of: "#", with: "").trimmingCharacters(in: .whitespaces)
                        if !t.isEmpty { title = t }
                    }
                }
            }
            if title == nil, let items = try? fm.contentsOfDirectory(at: cand.dir, includingPropertiesForKeys: nil) {
                for item in items where item.lastPathComponent.hasSuffix(".metadata.json") {
                    if let d = try? Data(contentsOf: item),
                       let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                        let candTitle = (obj["title"] as? String) ?? (obj["summary"] as? String)
                        if let t = candTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                            title = String(t.prefix(80))
                            break
                        }
                    }
                }
            }
            if title == nil {
                var fallbackBasename: String?
                for line in lines {
                    if line.contains("<USER_REQUEST>"),
                       let data = line.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       ({
                           let objType = (obj["type"] as? String ?? "").uppercased()
                           let objSrc = (obj["source"] as? String ?? obj["role"] as? String ?? "").uppercased()
                           return objType == "USER_INPUT" || objSrc == "USER" || objSrc == "USER_EXPLICIT" || objSrc == "HUMAN"
                       })(),
                       let content = obj["content"] as? String,
                       let req = extractTag("USER_REQUEST", from: content) {
                        let prose = stripMentionsForTitle(req)
                        if !prose.isEmpty {
                            title = String(prose.prefix(80))
                            break
                        } else if fallbackBasename == nil {
                            fallbackBasename = extractFirstMentionBasename(req)
                        }
                    }
                }
                if title == nil { title = fallbackBasename }
            }

            best = ParsedTranscript(
                convId: convId,
                title: title,
                prompt: shortenPathMentions(prompt),
                promptTs: latestPromptTs,
                model: latestModel,
                effort: latestEffort
            )
        }

        guard let b = best else { return nil }
        return (b.convId, b.title, b.prompt, b.model, b.effort)
    }

    private nonisolated func parseISO(_ s: String?) -> Date? {
        guard let s else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    private struct Discovered {
        let csrfToken: String
        let ports: [Int]
    }

    private nonisolated func discoverServers() -> [Discovered] {
        guard let psOut = runCmd("/bin/ps", ["-ax", "-o", "pid=,command="]) else { return [] }
        var servers: [Discovered] = []

        for line in psOut.split(separator: "\n") {
            let s = String(line).trimmingCharacters(in: .whitespaces)
            guard s.contains("language_server"), s.contains("csrf_token"), s.lowercased().contains("antigravity") else {
                continue
            }
            guard let firstSpace = s.firstIndex(of: " "),
                  let pid = Int(s[..<firstSpace])
            else { continue }
            let cmd = String(s[firstSpace...])
            guard let token = extractFlag(cmd, "--csrf_token") ?? extractFlag(cmd, "--extension_server_csrf_token") else { continue }

            var ports: [Int] = []
            if let lsofOut = runCmd("/usr/sbin/lsof", ["-nP", "-a", "-p", "\(pid)", "-iTCP", "-sTCP:LISTEN"]) {
                for l in lsofOut.split(separator: "\n") {
                    if let range = l.range(of: "127.0.0.1:") ?? l.range(of: "*:") {
                        let rest = l[range.upperBound...]
                        let digits = rest.prefix { $0.isNumber }
                        if let p = Int(digits), !ports.contains(p) {
                            ports.append(p)
                        }
                    }
                }
            }
            if let ep = extractFlag(cmd, "--extension_server_port").flatMap(Int.init), !ports.contains(ep) {
                ports.append(ep)
            }
            if !ports.isEmpty {
                servers.append(Discovered(csrfToken: token, ports: ports))
            }
        }
        return servers
    }

    private nonisolated func extractFlag(_ cmd: String, _ flag: String) -> String? {
        guard let r = cmd.range(of: flag) else { return nil }
        var rest = cmd[r.upperBound...]
        if rest.first == "=" { rest = rest.dropFirst() }
        let trimmed = rest.trimmingCharacters(in: .whitespaces)
        return trimmed.split(separator: " ").first.map(String.init)
    }

    private nonisolated func runCmd(_ path: String, _ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do {
            try p.run()
            // Watchdog: never let a stuck child block the whole refresh.
            let watchdog = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 8, execute: watchdog)
            // Drain stdout BEFORE waiting: `ps -ax` can exceed the 64 KB pipe buffer,
            // which deadlocks if we waitUntilExit() first.
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            watchdog.cancel()
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }
}
