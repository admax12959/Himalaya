import Foundation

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

    // MARK: - Compute · Lark / Feishu Webhook Push

    var computeLarkWebhookSectionTitle: String {
        switch lang {
        case .en: return "Lark / Feishu Webhook Notifications"
        case .zhHans: return "飞书 / Lark 抢卡推送通知"
        case .zhHant: return "飛書 / Lark 搶卡推播通知"
        case .ja: return "Lark / Feishu Webhook 通知"
        case .de: return "Lark / Feishu Webhook-Benachrichtigungen"
        }
    }

    var computeLarkWebhookHelpText: String {
        switch lang {
        case .en:
            return "Push an interactive card to a Feishu (open.feishu.cn) or Lark (open.larksuite.com) custom bot webhook the instant GPU Sniper grabs a GPU, with optional follow-up when the service becomes ready. URL and signing secret are stored locally with 0600 permissions."
        case .zhHans:
            return "当 Sniper 抢到 GPU 时第一时间向飞书（open.feishu.cn）或 Lark（open.larksuite.com）自定义机器人推送交互式卡片，并可在服务就绪带访问地址时追加推送。Webhook URL 与签名密钥均以 0600 权限本地隔离保存。"
        case .zhHant:
            return "當 Sniper 搶到 GPU 時第一時間向飛書（open.feishu.cn）或 Lark（open.larksuite.com）自訂機器人推播互動卡片，並可在服務就緒帶存取位址時追加推播。Webhook URL 與簽章金鑰皆以 0600 權限本機隔離保存。"
        case .ja:
            return "GPU Sniper が GPU を確保した瞬間に Feishu (open.feishu.cn) または Lark (open.larksuite.com) のカスタムボットへカード通知を送信します。URL と署名シークレットは 0600 権限でローカル保存されます。"
        case .de:
            return "Sendet sofort eine interaktive Karte an einen Feishu- (open.feishu.cn) oder Lark-Bot-Webhook (open.larksuite.com), sobald der Sniper eine GPU sichert. URL und Signaturschlüssel werden lokal mit 0600-Rechten gespeichert."
        }
    }

    var computeLarkWebhookEnableLabel: String {
        switch lang {
        case .en: return "Enable Lark push notifications"
        case .zhHans: return "启用飞书 / Lark Webhook 推送"
        case .zhHant: return "啟用飛書 / Lark Webhook 推播"
        case .ja: return "Lark Webhook 通知を有効化"
        case .de: return "Lark-Webhook-Benachrichtigungen aktivieren"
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
        case .en: return "Send Test Card"
        case .zhHans: return "发送测试卡片"
        case .zhHant: return "發送測試卡片"
        case .ja: return "テストカードを送信"
        case .de: return "Testkarte senden"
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
