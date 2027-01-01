import Foundation

/// The labels a quick forward presses or waits for, in each language WeChat
/// for Mac has: Simplified Chinese, Traditional Chinese, English.
///
/// Read out of 4.2.2's own string tables, matched up by position. Until then
/// only the Simplified ones were looked for, so with WeChat in English the
/// menu came up, 「Select…」 in it, and the run ended with 「微信都没有弹出“多选”」.
public enum WeChatLabel: Sendable {
    case selectMessages, cancelSelection, combineAndForward, selectToHere, selectionLimit
    case otherApps, chooseApp, confirm

    public var texts: [String] {
        switch self {
        case .selectMessages: ["多选", "多選", "Select..."]
        // English has one word for both; only looked for in multi-select.
        case .cancelSelection: ["取消多选", "取消多選", "Cancel"]
        case .combineAndForward: ["合并转发", "合併轉發", "Combine and Forward"]
        case .selectToHere: ["选择到这里", "選擇到這裡", "Select"]
        case .selectionLimit: ["最多选择100条", "最多選擇100則", "Max. selection count: 100"]
        // 转发到其他应用 up to 4.1.13, 其他应用 from 4.1.15.
        case .otherApps: ["其他应用", "转发到其他应用", "其他應用程式", "轉發到其他應用程式", "Another app", "Other apps"]
        case .chooseApp: ["选择电脑中的应用", "選擇電腦中的應用程式", "Select an App on Your Computer"]
        case .confirm: ["确定", "確定", "OK", "Confirm"]
        }
    }

    /// Exact but for spacing, letter case and the way an ellipsis is written.
    public func matches(_ text: String) -> Bool {
        // A label may gain an ellipsis (合并转发…), never lose one: 「Select...」
        // and 「Select」 are two different controls.
        let text = Self.compact(text)
        return texts.map(Self.compact).contains { text == $0 || text == $0 + "..." && self != .selectToHere }
    }

    /// The sheet that comes up before another app is opened. The app calls
    /// itself 微信 or WeChat depending on the account, in every language.
    public static func isLeavingPrompt(_ text: String) -> Bool {
        let text = compact(text)
        return ["即将离开微信", "即将离开WeChat", "即將離開微信", "即將離開WeChat", "LeavingWeixin", "LeavingWeChat"].map(compact).contains(where: text.hasPrefix)
    }

    /// The title of the terms WeChat asks an account to accept, once, before it
    /// hands a forward to another app. The user's to answer, never Dukou's.
    public static func isUsageNotice(_ text: String) -> Bool {
        ["功能使用须知", "功能使用須知", "FeatureUsageGuidelines"].map(compact).contains(compact(text))
    }

    /// The one sentence of the sheet WeChat puts up, once, after the terms:
    /// the chat will go over as a ZIP. It asks nothing and has one button.
    public static func isZipNotice(_ text: String) -> Bool {
        ["转发到其他应用时，聊天记录将会被打包成压缩文件进行发送。", "轉發到其他應用程式時，聊天記錄將會被打包成壓縮檔案進行傳送。",
         "When forwarded to another app, chat history will be sent as a zip file."].map(compact).contains(compact(text))
    }

    public static func compact(_ text: String) -> String {
        text.filter { !$0.isWhitespace }.replacingOccurrences(of: "…", with: "...").lowercased()
    }
}
