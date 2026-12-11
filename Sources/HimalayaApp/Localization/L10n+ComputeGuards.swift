import Foundation

public extension L10n {
    var computeGuardFloorOffShort: String {
        switch lang {
        case .en: return "Off"
        case .zhHans: return "关闭"
        case .zhHant: return "關閉"
        case .ja: return "オフ"
        case .de: return "Aus"
        }
    }

    var computeGuardFloorHelpButtonLabel: String {
        switch lang {
        case .en: return "About balance protection floor"
        case .zhHans: return "了解余额保护底线说明"
        case .zhHant: return "了解餘額保護底線說明"
        case .ja: return "残高保護ラインの説明"
        case .de: return "Info zur Guthaben-Schutzgrenze"
        }
    }

    var computeGuardFloorHelpText: String {
        switch lang {
        case .en:
            return "Guards remaining account balance (not a per-run spend cap). Below this floor, new launches are blocked and active runs only show a reminder without auto-stopping the GPU. Choose Off to disable this check."
        case .zhHans:
            return "监控账号剩余算力余额（不是单次消费上限）。低于此底线时，启动前会拦截，运行中仅弹出提醒且不会自动停机；选择「关闭」可彻底停用此检查。"
        case .zhHant:
            return "監控帳號剩餘算力餘額（不是單次消費上限）。低於此底線時，啟動前會攔截，執行中僅彈出提醒且不會自動停機；選擇「關閉」可徹底停用此檢查。"
        case .ja:
            return "アカウントの残高を保護する下限です（1回あたりの消費上限ではありません）。下回ると新規起動をブロックし、稼働中は自動停止せず警告のみ表示します。「オフ」で無効化できます。"
        case .de:
            return "Schützt das verbleibende Kontoguthaben (kein Verbrauchslimit pro Lauf). Darunter werden neue Starts blockiert; laufende GPUs zeigen nur eine Warnung ohne automatisches Stoppen. Mit „Aus“ deaktivieren."
        }
    }
}
