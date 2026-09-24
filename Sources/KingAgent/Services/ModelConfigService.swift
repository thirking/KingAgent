import Foundation

struct ModelConfigService {
    let ssh: SSHClient
    let profile: AgentKind
    /// `grok models` 拉官方模型目录要用的代理；官方端点在部分网络必须代理才可达，
    /// 缺了它发现会静默失败、面板只剩内置目录。python 脚本不需要它。
    var grokProxyURL: String? = nil

    /// Built-in catalogs + remote discovery.
    static func knownModels(for kind: AgentKind) -> [String] {
        switch kind {
        case .claude:
            return [
                "claude-opus-4-8",
                "claude-sonnet-4-6",
                "claude-haiku-4-5",
                "opus",
                "sonnet",
                "haiku",
            ]
        case .grok:
            return ["grok-4.6", "grok-4.5"]
        case .codex:
            return ["gpt-5.1-codex", "gpt-5-codex", "o4-mini"]
        }
    }

    func loadSnapshot() async throws -> RemoteModelSnapshot {
        switch profile {
        case .claude:
            return try await loadClaude()
        case .grok:
            return try await loadGrok()
        case .codex:
            return try await loadCodex()
        }
    }

    func applyModel(_ model: String) async throws {
        switch profile {
        case .claude:
            try await applyClaude(model)
        case .grok:
            try await applyGrok(model)
        case .codex:
            try await applyCodex(model)
        }
    }

    // MARK: - Claude

    private func loadClaude() async throws -> RemoteModelSnapshot {
        let path = "~/.claude/settings.json"
        var raw = ""
        var current = ""
        do {
            raw = try await readText(path)
            current = extractJSONString(raw, key: "model") ?? ""
        } catch {
            raw = "{}"
        }
        var models = Self.knownModels(for: .claude)
        if !current.isEmpty && !models.contains(current) {
            models.insert(current, at: 0)
        }
        return RemoteModelSnapshot(
            agentKind: .claude,
            currentModel: current,
            availableModels: models,
            configPath: path,
            rawConfig: raw
        )
    }

    private func applyClaude(_ model: String) async throws {
        let py = """
        import json, os, sys
        model = sys.argv[1]
        path = os.path.expanduser('~/.claude/settings.json')
        os.makedirs(os.path.dirname(path), exist_ok=True)
        data = {}
        if os.path.exists(path):
            try:
                with open(path) as f:
                    data = json.load(f) or {}
            except Exception:
                data = {}
        if not isinstance(data, dict):
            data = {}
        data['model'] = model
        with open(path, 'w') as f:
            json.dump(data, f, indent=2, ensure_ascii=False)
            f.write('\\n')
        print(path)
        """
        _ = try await runPython(py, args: [model])
    }

    // MARK: - Grok

    private func loadGrok() async throws -> RemoteModelSnapshot {
        let path = "~/.grok/config.toml"
        var raw = ""
        var current = ""
        do {
            raw = try await readText(path)
            current = extractTomlModelsDefault(raw) ?? ""
        } catch {
            raw = ""
        }
        // Prefer remote catalog if available
        var models = Self.knownModels(for: .grok)
        if let remoteList = try? await discoverGrokModels(), !remoteList.isEmpty {
            models = remoteList
        }
        if !current.isEmpty && !models.contains(current) {
            models.insert(current, at: 0)
        }
        return RemoteModelSnapshot(
            agentKind: .grok,
            currentModel: current,
            availableModels: models,
            configPath: path,
            rawConfig: raw
        )
    }

    private func discoverGrokModels() async throws -> [String]? {
        let kind = await ssh.shellKind
        // 代理前缀放整条命令最前：ssh.run 会把一切包进同一条登录 shell，export 对后面的 grok 生效。
        let proxy = ShellQuoting.proxyPrefix(grokProxyURL, kind: kind)
        let out = try await ssh.run(
            kind == .powershell
                ? proxy + "if (Get-Command grok -ErrorAction SilentlyContinue) { grok models 2>$null }"
                : proxy + "command -v grok >/dev/null && grok models 2>/dev/null || true"
        )
        var names: [String] = []
        for line in out.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("* ") || t.hasPrefix("- ") {
                var name = t.dropFirst(2).trimmingCharacters(in: .whitespaces)
                if let idx = name.firstIndex(of: " ") {
                    name = String(name[..<idx])
                }
                if !name.isEmpty { names.append(name) }
            }
        }
        return names.isEmpty ? nil : names
    }

    /// 读远端 `~/.grok/auth.json` 判定官方登录态。
    ///
    /// 判定口径必须与 `scripts/probe_grok_auth.py` 的 `classify` 保持一致：access token
    /// 过期不等于需要重新登录——有 refresh_token 时 CLI 下次运行会自行续期，这时催用户
    /// 去登录是错的。改这里时两边一起改。
    func loadGrokAuthStatus() async throws -> GrokAuthStatus {
        let py = """
        import json, os
        from datetime import datetime, timezone

        path = os.path.expanduser('~/.grok/auth.json')
        fields = ('key', 'refresh_token', 'expires_at')

        def parse_ts(raw):
            if not isinstance(raw, str) or not raw.strip():
                return None
            try:
                dt = datetime.fromisoformat(raw.strip().replace('Z', '+00:00'))
            except ValueError:
                return None
            return dt if dt.tzinfo else dt.replace(tzinfo=timezone.utc)

        state = 'login_required'
        detail = 'auth.json 不存在'
        email = None
        expires = None
        if os.path.exists(path):
            try:
                with open(path, encoding='utf-8') as f:
                    data = json.load(f)
            except Exception:
                data = None
            if isinstance(data, dict):
                usable = [v for v in data.values()
                          if isinstance(v, dict) and any(k in v for k in fields)]
                if not usable:
                    detail = 'auth.json 里没有凭据条目'
                else:
                    now = datetime.now(timezone.utc)
                    live = 0
                    unknown = 0
                    has_refresh = False
                    for v in usable:
                        exp = parse_ts(v.get('expires_at'))
                        if exp is None:
                            unknown += 1
                        elif exp > now:
                            live += 1
                        if v.get('refresh_token'):
                            has_refresh = True
                        if email is None and v.get('email'):
                            email = v['email']
                        if expires is None and exp is not None:
                            expires = exp.timestamp()
                    if live or unknown:
                        state = 'valid'
                        detail = '凭据有效' if live else '凭据存在，但过期时间无法解析'
                    elif has_refresh:
                        state = 'refreshable'
                        detail = '凭据已过期，但有 refresh_token，下次运行会自行续期'
                    else:
                        detail = '凭据已过期且没有 refresh_token，需要重新登录'
        print(json.dumps({'state': state, 'detail': detail, 'email': email,
                          'expiresAt': expires}))
        """
        let out = try await runPython(py)
        guard let status = Self.parseGrokAuthStatus(out) else {
            throw SSHError.processFailed("无法解析 grok 登录态")
        }
        return status
    }

    static func parseGrokAuthStatus(_ raw: String) -> GrokAuthStatus? {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawState = obj["state"] as? String,
              let state = GrokAuthState(rawValue: rawState) else { return nil }
        return GrokAuthStatus(
            state: state,
            email: (obj["email"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            expiresAt: (obj["expiresAt"] as? Double).map { Date(timeIntervalSince1970: $0) },
            detail: obj["detail"] as? String ?? ""
        )
    }

    /// 官方账号额度。与 TUI `/usage` 的 Usage limit 页同源：
    /// `GET https://cli-chat-proxy.grok.com/v1/billing?format=credits`。
    ///
    /// 与 `loadGrokAuthStatus` 不同，这一步要出网到 cli-chat-proxy，所以**必须**带官方
    /// 代理（`grokProxyURL`），和登录流程一个道理。token 只在远端进程内使用，不回传。
    func loadGrokBillingCredits() async throws -> GrokBillingUsage {
        let py = """
        import json, os, sys, urllib.error, urllib.request
        from datetime import datetime, timezone

        proxy = (sys.argv[1] if len(sys.argv) > 1 else '').strip()
        if proxy:
            os.environ['HTTP_PROXY'] = proxy
            os.environ['HTTPS_PROXY'] = proxy
            os.environ['ALL_PROXY'] = proxy

        def parse_ts(raw):
            if not isinstance(raw, str) or not raw.strip():
                return None
            try:
                dt = datetime.fromisoformat(raw.strip().replace('Z', '+00:00'))
            except ValueError:
                return None
            return dt if dt.tzinfo else dt.replace(tzinfo=timezone.utc)

        def fail(detail):
            print(json.dumps({'ok': False, 'detail': detail}))

        path = os.path.expanduser('~/.grok/auth.json')
        if not os.path.exists(path):
            fail('未登录（auth.json 不存在）')
            raise SystemExit
        try:
            with open(path, encoding='utf-8') as f:
                data = json.load(f)
        except Exception:
            fail('auth.json 无法解析')
            raise SystemExit
        token = None
        if isinstance(data, dict):
            for v in data.values():
                if isinstance(v, dict) and (v.get('key') or v.get('access_token')):
                    token = v.get('key') or v.get('access_token')
                    break
        if not token:
            fail('auth.json 里没有可用凭据')
            raise SystemExit

        url = 'https://cli-chat-proxy.grok.com/v1/billing?format=credits'
        req = urllib.request.Request(url, headers={
            'Authorization': 'Bearer ' + token,
            'Accept': 'application/json',
        })
        try:
            with urllib.request.urlopen(req, timeout=20) as resp:
                payload = json.loads(resp.read().decode('utf-8', 'replace'))
        except urllib.error.HTTPError as e:
            if e.code in (401, 403):
                fail('官方接口拒绝了凭据（HTTP %s），可能需要重新登录' % e.code)
            else:
                fail('官方接口返回 HTTP %s' % e.code)
            raise SystemExit
        except Exception as e:
            fail('请求失败：%s' % e)
            raise SystemExit

        cfg = payload.get('config') if isinstance(payload, dict) else None
        if not isinstance(cfg, dict):
            fail('官方接口返回了无法识别的结构')
            raise SystemExit
        period = cfg.get('currentPeriod') if isinstance(cfg.get('currentPeriod'), dict) else {}
        start = parse_ts(period.get('start') or cfg.get('billingPeriodStart'))
        end = parse_ts(period.get('end') or cfg.get('billingPeriodEnd'))
        pct = cfg.get('creditUsagePercent')
        out = {
            'ok': True,
            'detail': '',
            'creditUsagePercent': float(pct) if isinstance(pct, (int, float)) else None,
            'periodStart': start.timestamp() if start else None,
            'periodEnd': end.timestamp() if end else None,
        }
        print(json.dumps(out))
        """
        let out = try await runPython(py, args: [grokProxyURL ?? ""])
        guard let usage = Self.parseGrokBillingUsage(out) else {
            throw SSHError.processFailed("无法解析 grok 账号额度")
        }
        return usage
    }

    static func parseGrokBillingUsage(_ raw: String) -> GrokBillingUsage? {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let detail = obj["detail"] as? String ?? ""
        let ok = (obj["ok"] as? Bool) ?? false
        return GrokBillingUsage(
            creditUsagePercent: (obj["creditUsagePercent"] as? Double)
                ?? (obj["creditUsagePercent"] as? Int).map(Double.init),
            periodStart: (obj["periodStart"] as? Double).map { Date(timeIntervalSince1970: $0) },
            periodEnd: (obj["periodEnd"] as? Double).map { Date(timeIntervalSince1970: $0) },
            detail: ok ? "" : (detail.isEmpty ? "查询失败" : detail)
        )
    }

    /// 登出：删掉远端 `~/.grok/auth.json`，返回是否真的删了东西。
    ///
    /// 实测确认这是官方凭据的唯一载体——该文件缺失时 grok 会要求重新授权，登录成功后又
    /// 会重新创建它，所以在隔离配置目录里删掉它就等于未登录。比跑 `grok logout` 更可预测：
    /// 不依赖 grok 在 PATH 上，也不会挂在交互确认上。
    ///
    /// 它**不**动 `config.toml` 里的渠道段：登出后若 `[models].default` 仍指向渠道，
    /// grok 照样能用渠道跑（模型级 api_key 优先于 session token）。
    func logoutGrok() async throws -> Bool {
        let py = """
        import os
        path = os.path.expanduser('~/.grok/auth.json')
        if not os.path.exists(path):
            raise SystemExit
        os.remove(path)
        print(path)
        """
        let out = try await runPython(py)
        return !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func applyGrok(_ model: String) async throws {
        let py = """
        import os, re, sys
        model = sys.argv[1]
        path = os.path.expanduser('~/.grok/config.toml')
        os.makedirs(os.path.dirname(path), exist_ok=True)
        text = open(path).read() if os.path.exists(path) else ''
        if re.search(r'(?m)^\\[models\\]', text):
            # replace default inside [models] section
            def repl_section(m):
                body = m.group(0)
                if re.search(r'(?m)^default\\s*=', body):
                    body = re.sub(r'(?m)^default\\s*=.*$', f'default = "{model}"', body, count=1)
                else:
                    body = body.rstrip() + f'\\ndefault = "{model}"\\n'
                return body
            text = re.sub(r'(?ms)^\\[models\\].*?(?=^\\[|\\Z)', repl_section, text)
        else:
            if text and not text.endswith('\\n'):
                text += '\\n'
            text += f'\\n[models]\\ndefault = "{model}"\\n'
        tmp = path + '.kingagent.tmp'
        open(tmp, 'w').write(text)
        os.replace(tmp, path)
        print(path)
        """
        _ = try await runPython(py, args: [model])
    }

    // MARK: - Codex

    private func loadCodex() async throws -> RemoteModelSnapshot {
        let path = "~/.codex/config.toml"
        var raw = ""
        var current = ""
        do {
            raw = try await readText(path)
            current = extractTomlKey(raw, key: "model") ?? ""
        } catch {
            raw = ""
        }
        var models = Self.knownModels(for: .codex)
        if !current.isEmpty && !models.contains(current) {
            models.insert(current, at: 0)
        }
        return RemoteModelSnapshot(
            agentKind: .codex,
            currentModel: current,
            availableModels: models,
            configPath: path,
            rawConfig: raw
        )
    }

    private func applyCodex(_ model: String) async throws {
        let py = """
        import os, re, sys
        model = sys.argv[1]
        path = os.path.expanduser('~/.codex/config.toml')
        os.makedirs(os.path.dirname(path), exist_ok=True)
        text = open(path).read() if os.path.exists(path) else ''
        if re.search(r'(?m)^model\\s*=', text):
            text = re.sub(r'(?m)^model\\s*=.*$', f'model = "{model}"', text, count=1)
        else:
            if text and not text.endswith('\\n'):
                text += '\\n'
            text += f'\\nmodel = "{model}"\\n'
        tmp = path + '.kingagent.tmp'
        open(tmp, 'w').write(text)
        os.replace(tmp, path)
        print(path)
        """
        _ = try await runPython(py, args: [model])
    }

    // MARK: - 渠道写入

    /// 把「渠道 + 该 Agent 的映射」落到远端配置文件，返回写入的路径。
    func applyChannelPlan(_ plan: ChannelPlan) async throws -> [String] {
        let out: String
        switch plan {
        case .claude(let p): out = try await applyClaudeChannel(p)
        case .grok(let p): out = try await applyGrokChannel(p)
        case .codex(let p): out = try await applyCodexChannel(p)
        }
        return pathList(out)
    }

    /// 恢复官方渠道：只删本面板写进去的键 / 段，用户的其它字段保持不动。
    /// grok 被覆盖的 `[models].default` 会用写入前记下的快照还原（见 `applyGrokChannel`）；
    /// claude / codex 被覆盖的原值仍然不还原——它们已经被改掉了。
    func restoreOfficialConfiguration() async throws -> [String] {
        let out: String
        switch profile {
        case .claude: out = try await restoreClaude()
        case .grok: out = try await restoreGrok()
        case .codex: out = try await restoreCodex()
        }
        return pathList(out)
    }

    private func pathList(_ out: String) -> [String] {
        out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private func applyClaudeChannel(_ plan: ClaudeChannelPlan) async throws -> String {
        let payload: [String: Any] = [
            "baseURL": plan.baseURL,
            "apiKey": plan.apiKey,
            // 别名集合来自身份源，别在这里硬编码；否则新增别名会被当"非本面板管理"删掉。
            "slots": ClaudeSlot.allCases.map(\.envSuffix),
            "mappings": plan.mappings.map {
                ["suffix": $0.slot.envSuffix, "model": $0.modelID, "name": $0.displayName]
            },
        ]
        let py = """
        import json, os, sys
        payload = json.loads(sys.argv[1])
        path = os.path.expanduser('~/.claude/settings.json')
        os.makedirs(os.path.dirname(path), exist_ok=True)
        data = {}
        if os.path.exists(path):
            try:
                with open(path, encoding='utf-8') as f:
                    data = json.load(f) or {}
            except Exception:
                data = {}
        if not isinstance(data, dict):
            data = {}
        env = data.get('env')
        if not isinstance(env, dict):
            env = {}
        if payload.get('baseURL'):
            env['ANTHROPIC_BASE_URL'] = payload['baseURL']
        if payload.get('apiKey'):
            env['ANTHROPIC_AUTH_TOKEN'] = payload['apiKey']
        # 这些键会盖过别名映射：ANTHROPIC_MODEL 是主模型覆盖，small-fast / subagent 是
        # 另两处模型指定，都指向别的渠道时会让映射看起来"没生效"，甚至请求上游没有的模型。
        for key in ['ANTHROPIC_MODEL', 'ANTHROPIC_SMALL_FAST_MODEL', 'CLAUDE_CODE_SUBAGENT_MODEL',
                    'ANTHROPIC_CUSTOM_MODEL_OPTION', 'ANTHROPIC_CUSTOM_MODEL_OPTION_NAME',
                    'ANTHROPIC_CUSTOM_MODEL_OPTION_DESCRIPTION']:
            env.pop(key, None)
        # 别名默认值只保留本面板管的别名：其余别名整组清掉，
        # 本面板管的槽位只保留 _MODEL / _MODEL_NAME，描述类键是上一个模型的残留，一并清掉。
        keep = tuple(payload.get('slots') or [])
        for key in list(env.keys()):
            if not key.startswith('ANTHROPIC_DEFAULT_'):
                continue
            rest = key[len('ANTHROPIC_DEFAULT_'):]
            alias = rest.split('_')[0]
            if alias not in keep or rest not in (alias + '_MODEL', alias + '_MODEL_NAME'):
                del env[key]
        for m in payload.get('mappings') or []:
            env['ANTHROPIC_DEFAULT_%s_MODEL' % m['suffix']] = m['model']
            name_key = 'ANTHROPIC_DEFAULT_%s_MODEL_NAME' % m['suffix']
            if m.get('name'):
                env[name_key] = m['name']
            elif name_key in env:
                del env[name_key]
        data['env'] = env
        tmp = path + '.kingagent.tmp'
        with open(tmp, 'w', encoding='utf-8') as f:
            json.dump(data, f, indent=2, ensure_ascii=False)
            f.write('\\n')
        os.replace(tmp, path)
        print(path)
        """
        return try await runPython(py, args: [try jsonString(payload)])
    }

    private func applyCodexChannel(_ plan: CodexChannelPlan) async throws -> String {
        let payload: [String: Any] = [
            "providerKey": ModelChannel.codexProviderKey,
            "catalogFile": ModelChannel.codexCatalogFile,
            "channelName": plan.channelName,
            "baseURL": plan.baseURL,
            "apiKey": plan.apiKey,
            "wireAPI": plan.wireAPI,
            "defaultModel": plan.defaultModelID,
            "defaultEffort": plan.defaultEffort ?? "",
            "models": plan.models.map {
                [
                    "modelID": $0.modelID,
                    "displayName": $0.displayName,
                    "contextWindow": $0.contextWindow ?? 0,
                    "reasoningLevels": $0.reasoningLevels,
                ]
            },
        ]
        let py = Self.tomlHelpers + """
        payload = json.loads(sys.argv[1])
        path = os.path.expanduser('~/.codex/config.toml')
        os.makedirs(os.path.dirname(path), exist_ok=True)
        text = ''
        if os.path.exists(path):
            with open(path, encoding='utf-8') as f:
                text = f.read()
        provider = payload['providerKey']
        table = 'model_providers.' + provider
        text = set_top(text, 'model_provider', toml_str(provider))
        text = set_top(text, 'model', toml_str(payload['defaultModel']))
        text = set_top(text, 'model_catalog_json', toml_str(payload['catalogFile']))
        # 思考强度：catalog 里的 default_reasoning_level 是「模型是什么」，这里写的是
        # 「本次选择」；没选（空串）就把键删掉，回到 catalog 的默认。
        if payload.get('defaultEffort'):
            text = set_top(text, 'model_reasoning_effort', toml_str(payload['defaultEffort']))
        else:
            text = del_top_key(text, 'model_reasoning_effort')
        text = set_table(text, table, [
            ('name', toml_str(payload['channelName'])),
            ('wire_api', toml_str(payload['wireAPI'])),
            ('requires_openai_auth', 'true'),
            ('base_url', toml_str(payload['baseURL'])),
            ('experimental_bearer_token', toml_str(payload['apiKey']) if payload.get('apiKey') else None),
        ])
        tmp = path + '.kingagent.tmp'
        with open(tmp, 'w', encoding='utf-8') as f:
            f.write(text)
        os.replace(tmp, path)

        level_desc = {
            'low': 'Fast responses with lighter reasoning',
            'medium': 'Balances speed and reasoning depth for everyday tasks',
            'high': 'Greater reasoning depth for complex problems',
            'xhigh': 'Extra high reasoning depth for complex problems',
            'max': 'Maximum reasoning depth for the hardest problems',
        }
        models = []
        for i, m in enumerate(payload['models']):
            levels = m.get('reasoningLevels') or []
            ctx = m.get('contextWindow') or 128000
            label = m.get('displayName') or m['modelID']
            models.append({
                'slug': m['modelID'],
                'display_name': label,
                'description': label,
                'base_instructions': 'You are Codex, a coding agent. You and the user share the same workspace and collaborate to achieve the user goals.',
                'context_window': ctx,
                'max_context_window': ctx,
                'effective_context_window_percent': 95,
                'default_reasoning_level': 'high' if 'high' in levels else (levels[0] if levels else None),
                'default_reasoning_summary': 'none',
                'supported_reasoning_levels': [
                    {'effort': e, 'description': level_desc.get(e, e)} for e in levels
                ],
                'supports_reasoning_summaries': True,
                'supports_search_tool': False,
                'supports_parallel_tool_calls': False,
                'supports_image_detail_original': False,
                'support_verbosity': False,
                'input_modalities': ['text'],
                'experimental_supported_tools': [],
                'service_tiers': [],
                'additional_speed_tiers': [],
                'availability_nux': None,
                'priority': 1000 + i,
                'shell_type': 'shell_command',
                'supported_in_api': True,
                'truncation_policy': {'limit': 10000, 'mode': 'bytes'},
                'upgrade': None,
                'visibility': 'list',
            })
        catalog = os.path.join(os.path.dirname(path), payload['catalogFile'])
        tmp2 = catalog + '.kingagent.tmp'
        with open(tmp2, 'w', encoding='utf-8') as f:
            json.dump({'models': models}, f, indent=2, ensure_ascii=False)
            f.write('\\n')
        os.replace(tmp2, catalog)
        print(path)
        print(catalog)
        """
        return try await runPython(py, args: [try jsonString(payload)])
    }

    private func applyGrokChannel(_ plan: GrokChannelPlan) async throws -> String {
        let payload: [String: Any] = [
            "sectionKey": ModelChannel.grokSectionKey,
            "stateFile": ModelChannel.grokStateFile,
            "channelName": plan.channelName,
            "baseURL": plan.baseURL,
            "apiKey": plan.apiKey,
            "apiBackend": plan.apiBackend,
            "modelID": plan.modelID,
            "displayName": plan.displayName,
            "contextWindow": plan.contextWindow ?? 0,
        ]
        let py = Self.tomlHelpers + """
        payload = json.loads(sys.argv[1])
        path = os.path.expanduser('~/.grok/config.toml')
        os.makedirs(os.path.dirname(path), exist_ok=True)
        text = ''
        if os.path.exists(path):
            with open(path, encoding='utf-8') as f:
                text = f.read()
        key = payload['sectionKey']
        state_path = os.path.expanduser('~/.grok/' + payload['stateFile'])
        # 覆盖 default 之前先记下原值，恢复官方渠道时还原。重复「应用」时 default 已经是
        # 自己写下去的那个值，这时候不能把快照冲掉。
        previous = get_table_key(text, 'models', 'default')
        if previous is not None and previous != key:
            tmp_state = state_path + '.kingagent.tmp'
            with open(tmp_state, 'w', encoding='utf-8') as f:
                json.dump({'modelsDefault': previous}, f, ensure_ascii=False)
            os.replace(tmp_state, state_path)
        pairs = [
            ('model', toml_str(payload['modelID'])),
            ('name', toml_str(payload['displayName'])),
            ('base_url', toml_str(payload['baseURL']) if payload.get('baseURL') else None),
            ('api_key', toml_str(payload['apiKey']) if payload.get('apiKey') else None),
            ('api_backend', toml_str(payload['apiBackend'])),
            ('context_window', str(payload['contextWindow']) if payload.get('contextWindow') else None),
        ]
        text = set_table(text, 'model.' + key, pairs)
        text = set_table(text, 'models', [('default', toml_str(key))])
        tmp = path + '.kingagent.tmp'
        with open(tmp, 'w', encoding='utf-8') as f:
            f.write(text)
        os.replace(tmp, path)
        print(path)
        """
        return try await runPython(py, args: [try jsonString(payload)])
    }

    // MARK: - 恢复官方渠道

    /// 清掉 `~/.claude/settings.json` 的 `model` 键，回到不指定模型（Claude Code 用它自己的默认）。
    func clearClaudeModelPin() async throws -> [String] {
        let py = """
        import json, os
        path = os.path.expanduser('~/.claude/settings.json')
        if not os.path.exists(path):
            raise SystemExit
        with open(path, encoding='utf-8') as f:
            data = json.load(f) or {}
        if not isinstance(data, dict) or 'model' not in data:
            raise SystemExit
        data.pop('model')
        tmp = path + '.kingagent.tmp'
        with open(tmp, 'w', encoding='utf-8') as f:
            json.dump(data, f, indent=2, ensure_ascii=False)
            f.write('\\n')
        os.replace(tmp, path)
        print(path)
        """
        return pathList(try await runPython(py))
    }

    private func restoreClaude() async throws -> String {
        let py = """
        import json, os
        path = os.path.expanduser('~/.claude/settings.json')
        if not os.path.exists(path):
            raise SystemExit
        try:
            with open(path, encoding='utf-8') as f:
                data = json.load(f) or {}
        except Exception:
            raise SystemExit
        if not isinstance(data, dict):
            raise SystemExit
        env = data.get('env')
        if not isinstance(env, dict):
            raise SystemExit
        keys = ['ANTHROPIC_BASE_URL', 'ANTHROPIC_AUTH_TOKEN', 'ANTHROPIC_MODEL',
                'ANTHROPIC_SMALL_FAST_MODEL', 'CLAUDE_CODE_SUBAGENT_MODEL',
                'ANTHROPIC_CUSTOM_MODEL_OPTION', 'ANTHROPIC_CUSTOM_MODEL_OPTION_NAME',
                'ANTHROPIC_CUSTOM_MODEL_OPTION_DESCRIPTION']
        # 别名默认值整组清掉（官方 Claude Code 不需要它们），不只是本面板写的那六个键。
        keys += [k for k in env if k.startswith('ANTHROPIC_DEFAULT_')]
        removed = False
        for key in keys:
            if key in env:
                removed = True
                env.pop(key)
        if not removed:
            raise SystemExit
        if env:
            data['env'] = env
        else:
            data.pop('env', None)
        tmp = path + '.kingagent.tmp'
        with open(tmp, 'w', encoding='utf-8') as f:
            json.dump(data, f, indent=2, ensure_ascii=False)
            f.write('\\n')
        os.replace(tmp, path)
        print(path)
        """
        return try await runPython(py)
    }

    private func restoreCodex() async throws -> String {
        let py = Self.tomlHelpers + """
        provider = sys.argv[1]
        catalog_file = sys.argv[2]
        path = os.path.expanduser('~/.codex/config.toml')
        if os.path.exists(path):
            with open(path, encoding='utf-8') as f:
                text = f.read()
            edited = text
            edited = del_top_key(edited, 'model_provider')
            edited = del_top_key(edited, 'model')
            edited = del_top_key(edited, 'model_catalog_json')
            edited = drop_table(edited, 'model_providers.' + provider)
            if edited != text:
                tmp = path + '.kingagent.tmp'
                with open(tmp, 'w', encoding='utf-8') as f:
                    f.write(edited)
                os.replace(tmp, path)
                print(path)
        catalog = os.path.expanduser('~/.codex/' + catalog_file)
        if os.path.exists(catalog):
            os.remove(catalog)
            print(catalog)
        """
        return try await runPython(py, args: [ModelChannel.codexProviderKey, ModelChannel.codexCatalogFile])
    }

    private func restoreGrok() async throws -> String {
        let py = Self.tomlHelpers + """
        key = sys.argv[1]
        state_file = sys.argv[2]
        path = os.path.expanduser('~/.grok/config.toml')
        state_path = os.path.expanduser('~/.grok/' + state_file)
        if not os.path.exists(path):
            raise SystemExit
        with open(path, encoding='utf-8') as f:
            text = f.read()
        edited = drop_table(text, 'model.' + key)

        # 把被本面板覆盖掉的 default 还原回去；用户在渠道期间自己改过就尊重用户的，不动它。
        previous = None
        if os.path.exists(state_path):
            try:
                with open(state_path, encoding='utf-8') as f:
                    previous = (json.load(f) or {}).get('modelsDefault')
            except Exception:
                previous = None
        current = get_table_key(edited, 'models', 'default')
        if current is not None and current != key:
            pass
        elif previous:
            edited = set_table(edited, 'models', [('default', toml_str(previous))])
        else:
            edited = del_table_key(edited, 'models', 'default')

        if edited == text and not os.path.exists(state_path):
            raise SystemExit
        tmp = path + '.kingagent.tmp'
        with open(tmp, 'w', encoding='utf-8') as f:
            f.write(edited)
        os.replace(tmp, path)
        if os.path.exists(state_path):
            os.remove(state_path)
        print(path)
        """
        return try await runPython(py, args: [ModelChannel.grokSectionKey, ModelChannel.grokStateFile])
    }

    /// 两个 TOML 写入脚本共用的前置：`None` 表示删除该键。
    private static let tomlHelpers = """
    import json, os, re, sys

    def toml_str(v):
        return json.dumps(v, ensure_ascii=False)

    def split_head(text):
        # 顶层区 = 第一个表头之前的部分。TOML 段里的同名键不算顶层键。
        m = re.search(r'(?m)^\\[', text)
        if m:
            return text[:m.start()], text[m.start():]
        return text, ''

    def set_top(text, key, value):
        head, tail = split_head(text)
        pat = re.compile(r'(?m)^%s\\s*=.*$' % re.escape(key))
        line = '%s = %s' % (key, value)
        if pat.search(head):
            head = pat.sub(lambda m: line, head, count=1)
        else:
            if head and not head.endswith('\\n'):
                head += '\\n'
            head += line + '\\n'
        return head + tail

    def set_table(text, table, pairs):
        pat = re.compile(r'(?ms)^\\[%s\\]\\s*\\n(.*?)(?=^\\[|\\Z)' % re.escape(table))
        m = pat.search(text)
        if m is None:
            if text and not text.endswith('\\n'):
                text += '\\n'
            block = '[%s]\\n' % table + ''.join(
                '%s = %s\\n' % (k, v) for k, v in pairs if v is not None
            )
            return text + ('\\n' if text else '') + block
        body = m.group(1)
        for k, v in pairs:
            kp = re.compile(r'(?m)^%s\\s*=.*$' % re.escape(k))
            if v is None:
                body = kp.sub('', body, count=1)
                continue
            line = '%s = %s' % (k, v)
            if kp.search(body):
                body = kp.sub(lambda mm, ln=line: ln, body, count=1)
            else:
                body = body.rstrip('\\n') + '\\n' + line + '\\n'
        return text[:m.start(1)] + body + text[m.end(1):]

    def del_top_key(text, key):
        # 只动第一个表头之前的顶层区，避免删到某个 [profile] 段里的同名键。
        head, tail = split_head(text)
        return re.sub(r'(?m)^%s\\s*=.*$\\n?' % re.escape(key), '', head, count=1) + tail

    def drop_table(text, table):
        pat = re.compile(r'(?ms)^\\[%s\\]\\s*\\n(.*?)(?=^\\[|\\Z)' % re.escape(table))
        return pat.sub('', text, count=1)

    def get_table_key(text, table, key):
        # 只认本面板写下去的那种形式：简单双引号字符串（见 toml_str）。
        pat = re.compile(r'(?ms)^\\[%s\\]\\s*\\n(.*?)(?=^\\[|\\Z)' % re.escape(table))
        m = pat.search(text)
        if m is None:
            return None
        km = re.search(r'(?m)^%s\\s*=\\s*(.+)$' % re.escape(key), m.group(1))
        if km is None:
            return None
        raw = km.group(1).strip()
        if len(raw) >= 2 and raw[0] == '"' and raw[-1] == '"':
            raw = raw[1:-1]
        return raw or None

    def del_table_key(text, table, key):
        pat = re.compile(r'(?ms)^\\[%s\\]\\s*\\n(.*?)(?=^\\[|\\Z)' % re.escape(table))
        m = pat.search(text)
        if m is None:
            return text
        body = re.sub(r'(?m)^%s\\s*=.*$\\n?' % re.escape(key), '', m.group(1), count=1)
        return text[:m.start(1)] + body + text[m.end(1):]

    """

    private func jsonString(_ object: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - helpers

    private func readText(_ path: String) async throws -> String {
        let kind = await ssh.shellKind
        switch kind {
        case .powershell:
            return try await ssh.run(
                "if (Test-Path -LiteralPath \(ShellQuoting.psQuote(path))) { Get-Content -LiteralPath \(ShellQuoting.psQuote(path)) -Raw }"
            )
        case .unix:
            let py = """
            import os,sys
            p=os.path.expanduser(sys.argv[1])
            if not os.path.exists(p):
                print('', end='')
                raise SystemExit
            with open(p,'rb') as f:
                print(f.read().decode('utf-8', errors='replace'), end='')
            """
            let remote = "python3 -c \(ShellQuoting.quote(py)) \(ShellQuoting.quote(path))"
            return try await ssh.run(remote)
        }
    }

    /// Prefer python3 on unix; try python/py on PowerShell hosts.
    private func runPython(_ py: String, args: [String] = []) async throws -> String {
        let kind = await ssh.shellKind
        let source = Self.dedent(py)
        let argStr = args.map { kind == .powershell ? ShellQuoting.psQuote($0) : ShellQuoting.quote($0) }.joined(separator: " ")
        let pyArg = kind == .powershell ? ShellQuoting.psQuote(source) : ShellQuoting.quote(source)
        if kind == .powershell {
            // Windows OpenSSH → PowerShell。
            //
            // 不能用 `Get-Command python` 判断解释器可用：Windows 自带的
            // `WindowsApps\python.exe` 是应用商店别名的 0 字节占位程序，`Get-Command`
            // 找得到、执行也返回 0，但**什么都不做也不输出**。若照旧优先选它，读配置会
            // 得到空串、写配置会静默不落盘，而调用方只看退出码根本发现不了。
            // 所以先真的跑一次并核对哨兵输出，选出第一个能用真解释器。
            //
            // 语句之间用换行分隔，不要用 `\`：那是 POSIX 的续行符，PowerShell 会把行尾的
            // `\` 当成一条待执行的命令而直接报错。正确的续行符是反引号，但没必要——
            // 换行本身就是语句分隔符。
            let script = """
            $ErrorActionPreference='Continue'
            $kgPython = $null
            foreach ($kgCand in @(@('python'), @('python3'), @('py','-3'))) {
              $kgExe = $kgCand[0]
              if (-not (Get-Command $kgExe -ErrorAction SilentlyContinue)) { continue }
              $kgRest = @()
              if ($kgCand.Length -gt 1) { $kgRest = $kgCand[1..($kgCand.Length-1)] }
              $kgOut = & $kgExe @kgRest -c "print('\(Self.pythonProbeSentinel)')" 2>$null
              if ($kgOut -contains '\(Self.pythonProbeSentinel)') { $kgPython = @($kgExe) + $kgRest; break }
            }
            if ($null -eq $kgPython) { Write-Error 'remote host has no working python interpreter'; exit 1 }
            & $kgPython[0] $kgPython[1..($kgPython.Length-1)] -c \(pyArg) \(argStr)
            """
            return try await ssh.run(script)
        }
        return try await ssh.run("python3 -c \(pyArg) \(argStr)")
    }

    /// 探测远端 python 是否真的执行的哨兵，见 `runPython` 的 PowerShell 分支。
    private static let pythonProbeSentinel = "__KINGAGENT_PY_PROBE__"

    /// 多行字面量在源码里是缩进的。`python3 -c` 接受整体缩进的脚本，于是 `def` 之后的
    /// 语句会被算进函数体、静默不执行——送出去之前先按最小缩进对齐到第 0 列。
    private static func dedent(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        let indents = lines.compactMap { line -> Int? in
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return line.prefix { $0 == " " }.count
        }
        guard let base = indents.min(), base > 0 else { return text }
        return lines.map { line -> String in
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return line }
            return String(line.dropFirst(min(base, line.prefix { $0 == " " }.count)))
        }
        .joined(separator: "\n")
    }

    private func extractJSONString(_ json: String, key: String) -> String? {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = obj[key] as? String else { return nil }
        return value
    }

    private func extractTomlModelsDefault(_ toml: String) -> String? {
        // Find [models] section then default = "..."
        let lines = toml.components(separatedBy: .newlines)
        var inModels = false
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("[") {
                inModels = (t == "[models]" || t.hasPrefix("[models]"))
                continue
            }
            guard inModels else { continue }
            if t.hasPrefix("default") {
                if let range = t.range(of: #"default\s*=\s*"([^"]+)""#, options: .regularExpression) {
                    let s = String(t[range])
                    if let q1 = s.firstIndex(of: "\""), let q2 = s.lastIndex(of: "\""), q1 < q2 {
                        return String(s[s.index(after: q1)..<q2])
                    }
                }
            }
        }
        return nil
    }

    private func extractTomlKey(_ toml: String, key: String) -> String? {
        for line in toml.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("\(key)") else { continue }
            if let range = t.range(of: #"\#(key)\s*=\s*"([^"]+)""#, options: .regularExpression) {
                let s = String(t[range])
                if let q1 = s.firstIndex(of: "\""), let q2 = s.lastIndex(of: "\""), q1 < q2 {
                    return String(s[s.index(after: q1)..<q2])
                }
            }
        }
        return nil
    }
}
