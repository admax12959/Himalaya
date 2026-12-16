import Foundation
import HimalayaCore

public extension L10n {
    // MARK: - Settings · MCP Server

    var sectionMCPServer: String {
        switch lang {
        case .en: return "MCP Integration"
        case .zhHans: return "MCP 服务接入"
        case .zhHant: return "MCP 服務接入"
        case .ja: return "MCP 連携"
        case .de: return "MCP-Integration"
        }
    }

    var mcpEnableLabel: String {
        switch lang {
        case .en: return "Enable local MCP server"
        case .zhHans: return "启用本机 MCP 服务"
        case .zhHant: return "啟用本機 MCP 服務"
        case .ja: return "ローカル MCP サーバーを有効化"
        case .de: return "Lokalen MCP-Server aktivieren"
        }
    }

    var mcpHelpText: String {
        switch lang {
        case .en:
            return "Exposes Himalaya Colab controls over a local same-user Unix socket bridged via `Himalaya --mcp` (stdio). Supports Antigravity, Claude Code, Codex, and Cursor while keeping Himalaya.app as the single source of truth."
        case .zhHans:
            return "通过本机同用户 Unix Socket 暴露 Himalaya Colab 操控能力，并由 `Himalaya --mcp`（stdio）桥接给 Antigravity、Claude Code、Codex、Cursor 等 AI 客户端，所有状态与桌面端完全同步。"
        case .zhHant:
            return "透過本機同使用者 Unix Socket 暴露 Himalaya Colab 操控能力，並由 `Himalaya --mcp`（stdio）橋接給 Antigravity、Claude Code、Codex、Cursor 等 AI 客戶端，所有狀態與桌面端完全同步。"
        case .ja:
            return "同一ユーザー限定のローカル Unix Socket 経由で Himalaya Colab 操作を公開し、`Himalaya --mcp` (stdio) で Antigravity・Claude Code・Codex・Cursor 等に接続できます。"
        case .de:
            return "Stellt Himalaya-Colab-Steuerungen über einen lokalen Unix-Socket bereit, gebrückt per `Himalaya --mcp` (stdio) für Antigravity, Claude Code, Codex und Cursor."
        }
    }

    var mcpStatusLabel: String {
        switch lang {
        case .en: return "Server status"
        case .zhHans: return "运行状态"
        case .zhHant: return "運行狀態"
        case .ja: return "サーバー状態"
        case .de: return "Serverstatus"
        }
    }

    var mcpStatusRunning: String {
        switch lang {
        case .en: return "Running · Colab (22 tools)"
        case .zhHans: return "运行中 · Colab（22 项工具）"
        case .zhHant: return "運行中 · Colab（22 項工具）"
        case .ja: return "稼働中 · Colab (22 ツール)"
        case .de: return "Aktiv · Colab (22 Tools)"
        }
    }

    var mcpStatusStopped: String {
        switch lang {
        case .en: return "Stopped"
        case .zhHans: return "未启用"
        case .zhHant: return "未啟用"
        case .ja: return "停止中"
        case .de: return "Gestoppt"
        }
    }

    var mcpStatusFailed: String {
        switch lang {
        case .en: return "Start Failed"
        case .zhHans: return "启动失败"
        case .zhHant: return "啟動失敗"
        case .ja: return "起動失敗"
        case .de: return "Start fehlgeschlagen"
        }
    }

    var mcpClientConfigLabel: String {
        switch lang {
        case .en: return "Client configuration"
        case .zhHans: return "客户端配置（stdio）"
        case .zhHant: return "客戶端設定（stdio）"
        case .ja: return "クライアント設定 (stdio)"
        case .de: return "Client-Konfiguration (stdio)"
        }
    }

    var mcpCopyConfigAction: String {
        switch lang {
        case .en: return "Copy MCP JSON"
        case .zhHans: return "复制 MCP 配置"
        case .zhHant: return "複製 MCP 設定"
        case .ja: return "MCP JSON をコピー"
        case .de: return "MCP-JSON kopieren"
        }
    }

    var mcpCopiedConfigToast: String {
        switch lang {
        case .en: return "MCP JSON configuration copied"
        case .zhHans: return "已复制 MCP JSON 配置"
        case .zhHant: return "已複製 MCP JSON 設定"
        case .ja: return "MCP JSON 設定をコピーしました"
        case .de: return "MCP-JSON-Konfiguration kopiert"
        }
    }

    // MARK: - Compute · Multi-Platform Webhook Push (Lark / Discord / WeCom / DingTalk)

    var computeLarkWebhookSectionTitle: String {
        switch lang {
        case .en: return "Webhook Push Notifications"
        case .zhHans: return "云算力 Webhook 推送通知"
        case .zhHant: return "雲算力 Webhook 推播通知"
        case .ja: return "Webhook プッシュ通知"
        case .de: return "Webhook-Push-Benachrichtigungen"
        }
    }

    var computeLarkWebhookHelpText: String {
        switch lang {
        case .en:
            return "Push real-time compute notifications to Feishu/Lark, Discord, WeCom, or DingTalk for GPU grabs, session reclaims/auto-stops, and runtime errors. Webhook URL and optional signing secret are stored locally with 0600 permissions."
        case .zhHans:
            return "支持向飞书 / Lark、Discord、企业微信或钉钉群机器人实时推送云算力事件，可按需自由勾选抢到 GPU、实例回收/自动停机以及异常故障通知。Webhook URL 与可选签名密钥均以 0600 权限本地隔离保存；Discord 若处于受限网络可切换为「跟随应用代理」。"
        case .zhHant:
            return "支援向飛書 / Lark、Discord、企業微信或釘釘群組機器人即時推播雲算力事件，可按需自由勾選搶到 GPU、實例回收/自動停機以及異常故障通知。Webhook URL 與可選簽章金鑰皆以 0600 權限本機隔離保存。"
        case .ja:
            return "Feishu/Lark・Discord・WeCom・DingTalk へ GPU 確保・回収/自動停止・異常エラーのリアルタイム通知を送信します。URL と署名シークレットは 0600 権限でローカル保存されます。"
        case .de:
            return "Sendet Echtzeit-Benachrichtigungen an Feishu/Lark, Discord, WeCom oder DingTalk bei GPU-Zuteilung, Rückgabe/Auto-Stopp und Laufzeitfehlern. URL und Signaturschlüssel werden lokal mit 0600-Rechten gespeichert."
        }
    }

    var computeLarkWebhookEnableLabel: String {
        switch lang {
        case .en: return "Enable webhook push notifications"
        case .zhHans: return "启用 Webhook 推送通知"
        case .zhHant: return "啟用 Webhook 推播通知"
        case .ja: return "Webhook プッシュ通知を有効化"
        case .de: return "Webhook-Benachrichtigungen aktivieren"
        }
    }

    var computeWebhookProviderFieldLabel: String {
        switch lang {
        case .en: return "Platform"
        case .zhHans: return "推送平台"
        case .zhHant: return "推播平台"
        case .ja: return "送信先プラットフォーム"
        case .de: return "Plattform"
        }
    }

    func computeWebhookProviderLabel(_ provider: ColabWebhookProvider) -> String {
        switch provider {
        case .lark:
            switch lang {
            case .en, .ja, .de: return "Lark"
            case .zhHans: return "飞书 / Lark"
            case .zhHant: return "飛書 / Lark"
            }
        case .discord:
            return "Discord"
        case .wecom:
            switch lang {
            case .en, .ja, .de: return "WeCom"
            case .zhHans: return "企业微信"
            case .zhHant: return "企業微信"
            }
        case .dingtalk:
            switch lang {
            case .en, .ja, .de: return "DingTalk"
            case .zhHans: return "钉钉"
            case .zhHant: return "釘釘"
            }
        }
    }

    var computeLarkWebhookURLLabel: String {
        switch lang {
        case .en: return "Webhook URL"
        case .zhHans: return "机器人 Webhook URL"
        case .zhHant: return "機器人 Webhook URL"
        case .ja: return "Webhook URL"
        case .de: return "Webhook-URL"
        }
    }

    func computeWebhookURLGuide(for provider: ColabWebhookProvider) -> String {
        switch provider {
        case .lark:
            return computeLarkWebhookURLGuide
        case .discord:
            switch lang {
            case .en:
                return "Paste a Discord channel webhook URL (https://discord.com/api/webhooks/…). Optional ?thread_id= is supported. Pasting another supported platform URL automatically switches the platform."
            case .zhHans:
                return "粘贴 Discord 频道 Webhook 地址（https://discord.com/api/webhooks/…），支持附带 ?thread_id= 推送至指定子区。粘贴其他受支持平台的官方链接也会自动识别切换。"
            case .zhHant:
                return "貼上 Discord 頻道 Webhook 位址（https://discord.com/api/webhooks/…），支援附帶 ?thread_id= 推播至指定討論串。"
            case .ja:
                return "Discord チャンネルの Webhook URL (https://discord.com/api/webhooks/…) を貼り付けてください。?thread_id= にも対応しています。"
            case .de:
                return "Fügen Sie eine Discord-Webhook-URL (https://discord.com/api/webhooks/…) ein. Optionales ?thread_id= wird unterstützt."
            }
        case .wecom:
            switch lang {
            case .en:
                return "Paste a WeCom group bot webhook URL (https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=…)."
            case .zhHans:
                return "粘贴企业微信群机器人的 Webhook 地址（https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=…）。"
            case .zhHant:
                return "貼上企業微信群組機器人的 Webhook 位址（https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=…）。"
            case .ja:
                return "WeCom グループボットの Webhook URL (https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=…) を貼り付けてください。"
            case .de:
                return "Fügen Sie die WeCom-Bot-Webhook-URL (https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=…) ein."
            }
        case .dingtalk:
            switch lang {
            case .en:
                return "Paste a DingTalk custom robot webhook URL (https://oapi.dingtalk.com/robot/send?access_token=…)."
            case .zhHans:
                return "粘贴钉钉群自定义机器人的 Webhook 地址（https://oapi.dingtalk.com/robot/send?access_token=…）。若安全设置选择「自定义关键词」，建议加入 Himalaya。"
            case .zhHant:
                return "貼上釘釘群組自訂機器人的 Webhook 位址（https://oapi.dingtalk.com/robot/send?access_token=…）。"
            case .ja:
                return "DingTalk カスタムロボットの Webhook URL (https://oapi.dingtalk.com/robot/send?access_token=…) を貼り付けてください。"
            case .de:
                return "Fügen Sie die DingTalk-Bot-Webhook-URL (https://oapi.dingtalk.com/robot/send?access_token=…) ein."
            }
        }
    }

    func computeWebhookURLPlaceholder(for provider: ColabWebhookProvider) -> String {
        switch provider {
        case .lark: return "https://open.feishu.cn/open-apis/bot/v2/hook/..."
        case .discord: return "https://discord.com/api/webhooks/..."
        case .wecom: return "https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=..."
        case .dingtalk: return "https://oapi.dingtalk.com/robot/send?access_token=..."
        }
    }

    func computeWebhookDocsURL(for provider: ColabWebhookProvider) -> URL? {
        switch provider {
        case .lark:
            return URL(string: "https://open.feishu.cn/document/client-docs/bot-v3/add-custom-bot")
        case .discord:
            return URL(string: "https://support.discord.com/hc/en-us/articles/228383668-Intro-to-Webhooks")
        case .wecom:
            return URL(string: "https://developer.work.weixin.qq.com/document/path/91770")
        case .dingtalk:
            return URL(string: "https://open.dingtalk.com/document/robots/custom-robot-access")
        }
    }

    func computeWebhookOpenDocs(for provider: ColabWebhookProvider) -> String {
        switch provider {
        case .lark:
            return computeLarkWebhookOpenDocs
        case .discord:
            switch lang {
            case .en: return "Open Discord Webhook Guide"
            case .zhHans: return "打开 Discord Webhook 文档"
            case .zhHant: return "開啟 Discord Webhook 文件"
            case .ja: return "Discord Webhook ガイドを開く"
            case .de: return "Discord-Webhook-Anleitung öffnen"
            }
        case .wecom:
            switch lang {
            case .en: return "Open WeCom Bot Docs"
            case .zhHans: return "打开企业微信群机器人文档"
            case .zhHant: return "開啟企業微信群組機器人文件"
            case .ja: return "WeCom ボットドキュメントを開く"
            case .de: return "WeCom-Bot-Dokumentation öffnen"
            }
        case .dingtalk:
            switch lang {
            case .en: return "Open DingTalk Bot Docs"
            case .zhHans: return "打开钉钉自定义机器人文档"
            case .zhHant: return "開啟釘釘自訂機器人文件"
            case .ja: return "DingTalk ボットドキュメントを開く"
            case .de: return "DingTalk-Bot-Dokumentation öffnen"
            }
        }
    }

    func computeWebhookSecretGuide(for provider: ColabWebhookProvider) -> String {
        switch provider {
        case .dingtalk:
            switch lang {
            case .en:
                return "Optional. If DingTalk robot security uses Signing (SEC…), paste the signing secret here; Himalaya automatically signs requests with HMAC-SHA256."
            case .zhHans:
                return "可选。若钉钉机器人安全设置勾选了「加签」（SEC 开头密钥），请填在此处，推送时将自动计算毫秒时间戳 HMAC-SHA256 签名。"
            case .zhHant:
                return "可選。若釘釘機器人安全設定勾選了「加簽」（SEC 開頭金鑰），請填在此處。"
            case .ja:
                return "任意。DingTalk ロボットで署名検証 (SEC…) を有効にしている場合はシークレットを入力してください。"
            case .de:
                return "Optional. Falls DingTalk-Signierung (SEC…) aktiviert ist, fügen Sie den Schlüssel hier ein."
            }
        case .lark, .discord, .wecom:
            return computeLarkWebhookSecretGuide
        }
    }

    var computeWebhookNotifyReclaimLabel: String {
        switch lang {
        case .en: return "Notify when instance is reclaimed or auto-stopped"
        case .zhHans: return "实例被回收或自动停机时推送"
        case .zhHant: return "實例被回收或自動停機時推播"
        case .ja: return "インスタンス回収・自動停止時に通知"
        case .de: return "Bei Rückgabe oder Auto-Stopp benachrichtigen"
        }
    }

    var computeWebhookNotifyReclaimHelp: String {
        switch lang {
        case .en:
            return "Fires when Colab reclaims the VM (404), tunnel reconnection is exhausted, or idle/balance/max-run protection stops the instance. Manual stops are excluded."
        case .zhHans:
            return "覆盖 Colab 远端回收（404）、隧道重连耗尽失联，以及闲置超时、余额触底、达到最大时长上限触发的自动停机回收；手动点击停止不会打扰。"
        case .zhHant:
            return "涵蓋 Colab 遠端回收（404）、隧道重連耗盡失聯，以及閒置逾時、餘額觸底、達到最大時長觸發的自動停機回收；手動停止不會打擾。"
        case .ja:
            return "Colab 側の回収 (404)・トンネル切断・アイドル/残高/最大時間による自動停止時に通知します（手動停止は除外）。"
        case .de:
            return "Benachrichtigt bei Colab-Rückgabe (404), Tunnelverlust sowie automatischem Stopp durch Leerlauf-, Guthaben- oder Laufzeitschutz (manuelle Stopps ausgenommen)."
        }
    }

    var computeWebhookNotifyErrorLabel: String {
        switch lang {
        case .en: return "Notify when startup, hot-swap, or runtime fails"
        case .zhHans: return "启动、热切换或运行出现问题时推送"
        case .zhHant: return "啟動、熱切換或運行出現問題時推播"
        case .ja: return "起動・ホットスワップ・実行異常時に通知"
        case .de: return "Bei Start-, Hot-Swap- oder Laufzeitfehlern benachrichtigen"
        }
    }

    var computeWebhookNotifyErrorHelp: String {
        switch lang {
        case .en:
            return "Fires on workload/Drive failures while GPU is billing, model hot-swap failures, channel loss, manual launch failures, or Sniper hard stops. Routine Sniper 503/429 retries are filtered out."
        case .zhHans:
            return "覆盖 GPU 已分配但挂载/启动失败（仍在计费）、模型热切换失败、通道不可用、手动启动失败与 Sniper 异常终止；常规抢卡排队中的 503/429 重试会自动过滤，避免刷屏。"
        case .zhHant:
            return "涵蓋 GPU 已分配但掛載/啟動失敗、模型熱切換失敗、通道不可用、手動啟動失敗與 Sniper 異常終止；常規搶卡排隊重試會自動過濾。"
        case .ja:
            return "GPU 確保後の起動/マウント失敗、ホットスワップ失敗、チャネル不可、Sniper 異常終了時に通知します（通常の 503/429 再試行は除外）。"
        case .de:
            return "Benachrichtigt bei Start-/Mount-Fehlern, Hot-Swap-Fehlern, Kanalverlust oder Sniper-Abbruch. Normale 503/429-Wiederholungen werden gefiltert."
        }
    }

    var computeWebhookURLMismatchBadge: String {
        switch lang {
        case .en: return "Platform Mismatch"
        case .zhHans: return "与所选平台不匹配"
        case .zhHant: return "與所選平台不符"
        case .ja: return "プラットフォーム不一致"
        case .de: return "Plattform stimmt nicht überein"
        }
    }

    var computeLarkWebhookURLGuide: String {
        switch lang {
        case .en:
            return "Paste the Feishu (https://open.feishu.cn/open-apis/bot/v2/hook/…) or Lark (https://open.larksuite.com/open-apis/bot/v2/hook/…) custom bot webhook URL."
        case .zhHans:
            return "粘贴飞书（https://open.feishu.cn/open-apis/bot/v2/hook/…）或 Lark（https://open.larksuite.com/open-apis/bot/v2/hook/…）群自定义机器人的 Webhook 地址。"
        case .zhHant:
            return "貼上飛書（https://open.feishu.cn/open-apis/bot/v2/hook/…）或 Lark（https://open.larksuite.com/open-apis/bot/v2/hook/…）群組自訂機器人的 Webhook 位址。"
        case .ja:
            return "Feishu (https://open.feishu.cn/open-apis/bot/v2/hook/…) または Lark (https://open.larksuite.com/open-apis/bot/v2/hook/…) のカスタムボット Webhook URL を貼り付けてください。"
        case .de:
            return "Fügen Sie die Feishu- (https://open.feishu.cn/open-apis/bot/v2/hook/…) oder Lark-Webhook-URL (https://open.larksuite.com/open-apis/bot/v2/hook/…) ein."
        }
    }

    var computeLarkWebhookURLPlaceholder: String {
        "https://open.feishu.cn/open-apis/bot/v2/hook/..."
    }

    var computeLarkWebhookSecretLabel: String {
        switch lang {
        case .en: return "Signing Secret (Optional)"
        case .zhHans: return "签名密钥（可选）"
        case .zhHant: return "簽章金鑰（可選）"
        case .ja: return "署名シークレット（任意）"
        case .de: return "Signaturschlüssel (Optional)"
        }
    }

    var computeLarkWebhookSecretGuide: String {
        switch lang {
        case .en:
            return "Optional HMAC-SHA256 signing secret configured in the Lark/Feishu custom bot security settings."
        case .zhHans:
            return "可选。若在飞书/Lark 机器人安全设置中开启了「签名校验」，请填入对应密钥（HMAC-SHA256）。"
        case .zhHant:
            return "可選。若在飛書/Lark 機器人安全設定中開啟了「簽章校驗」，請填入對應金鑰（HMAC-SHA256）。"
        case .ja:
            return "任意。Lark/Feishu ボットのセキュリティ設定で署名検証を有効にしている場合はシークレットを入力してください。"
        case .de:
            return "Optionaler HMAC-SHA256-Signaturschlüssel aus den Bot-Sicherheitseinstellungen in Lark/Feishu."
        }
    }

    var computeLarkWebhookSecretPlaceholder: String {
        switch lang {
        case .en: return "Paste signing secret…"
        case .zhHans: return "粘贴签名密钥…"
        case .zhHant: return "貼上簽章金鑰…"
        case .ja: return "署名シークレットを貼り付け…"
        case .de: return "Signaturschlüssel einfügen…"
        }
    }

    var computeLarkWebhookOpenDocs: String {
        switch lang {
        case .en: return "Open Lark Custom Bot Docs"
        case .zhHans: return "打开飞书自定义机器人文档"
        case .zhHant: return "開啟飛書自訂機器人文件"
        case .ja: return "Lark カスタムボットドキュメントを開く"
        case .de: return "Lark Custom-Bot-Dokumentation öffnen"
        }
    }

    var computeLarkWebhookNotifySniperLabel: String {
        switch lang {
        case .en: return "Notify when Sniper grabs a GPU"
        case .zhHans: return "Sniper 抢到 GPU 时立即推送"
        case .zhHant: return "Sniper 搶到 GPU 時立即推播"
        case .ja: return "Sniper が GPU を確保したら即時通知"
        case .de: return "Bei Sniper-GPU-Erfolg sofort benachrichtigen"
        }
    }

    var computeLarkWebhookNotifyManualLabel: String {
        switch lang {
        case .en: return "Also notify on manual launches"
        case .zhHans: return "手动启动分配成功时也推送"
        case .zhHant: return "手動啟動分配成功時也推播"
        case .ja: return "手動起動での確保時も通知"
        case .de: return "Auch bei manuellem Start benachrichtigen"
        }
    }

    var computeLarkWebhookNotifyReadyLabel: String {
        switch lang {
        case .en: return "Send follow-up when service is ready"
        case .zhHans: return "服务就绪（带访问地址）时追加推送"
        case .zhHant: return "服務就緒（帶存取位址）時追加推播"
        case .ja: return "サービス準備完了時にアクセス URL を追加通知"
        case .de: return "Folge-Nachricht mit URLs bei Dienstbereitschaft"
        }
    }

    var computeLarkWebhookRouteLabel: String {
        switch lang {
        case .en: return "Network route"
        case .zhHans: return "推送网络路径"
        case .zhHant: return "推播網路路徑"
        case .ja: return "送信ネットワーク経路"
        case .de: return "Netzwerkroute"
        }
    }

    var computeLarkWebhookRouteDirect: String {
        switch lang {
        case .en: return "System / Direct"
        case .zhHans: return "系统 / 直连"
        case .zhHant: return "系統 / 直連"
        case .ja: return "システム / 直接"
        case .de: return "System / Direkt"
        }
    }

    var computeLarkWebhookRouteProxy: String {
        switch lang {
        case .en: return "App Proxy"
        case .zhHans: return "跟随应用代理"
        case .zhHant: return "跟隨應用代理"
        case .ja: return "アプリプロキシ"
        case .de: return "App-Proxy"
        }
    }

    var computeLarkWebhookTestAction: String {
        switch lang {
        case .en: return "Send Test Notification"
        case .zhHans: return "发送测试推送"
        case .zhHant: return "發送測試推播"
        case .ja: return "テスト通知を送信"
        case .de: return "Testbenachrichtigung senden"
        }
    }

    var computeLarkWebhookTestSuccessBadge: String {
        switch lang {
        case .en: return "Delivered"
        case .zhHans: return "已送达"
        case .zhHant: return "已送達"
        case .ja: return "送信済み"
        case .de: return "Zugestellt"
        }
    }

    var computeLarkWebhookNotConfiguredBadge: String {
        switch lang {
        case .en: return "Not Set"
        case .zhHans: return "未配置"
        case .zhHant: return "未設定"
        case .ja: return "未設定"
        case .de: return "Nicht gesetzt"
        }
    }

    var computeLarkWebhookConfiguredBadge: String {
        switch lang {
        case .en: return "Configured"
        case .zhHans: return "已配置"
        case .zhHant: return "已設定"
        case .ja: return "設定済み"
        case .de: return "Konfiguriert"
        }
    }

    var computeLarkWebhookOptionalBadge: String {
        switch lang {
        case .en: return "Optional"
        case .zhHans: return "可选"
        case .zhHant: return "可選"
        case .ja: return "任意"
        case .de: return "Optional"
        }
    }
}
