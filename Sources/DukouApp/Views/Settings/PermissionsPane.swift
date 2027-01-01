import DukouCore
import SwiftUI

struct PermissionsPane: View {
    @ObservedObject var authorization: AccessibilityAuthorization

    private var detail: String {
        switch authorization.status {
        case .granted, .notTrusted:
            L10n.text("用于操作微信，以及激活目标应用并粘贴；只暂存或复制不需要。")
        case .partial:
            L10n.text("当前只允许控制个别应用，自动粘贴和快捷转发的鼠标点击会被系统拦截，需要开启「覆盖系统保护」。")
        case .needsRelaunch:
            L10n.text("权限已开启，重新打开 Dukou 后即可生效。")
        }
    }

    private var missingText: String {
        switch authorization.status {
        case .partial: L10n.text("权限不完整")
        case .needsRelaunch: L10n.text("需重新打开")
        case .notTrusted, .granted: L10n.text("未授权")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.section) {
            SettingsSection(title: L10n.text("系统权限"), systemImage: "checkmark.shield") {
                PermissionRow(
                    title: authorization.pageName,
                    detail: detail,
                    granted: authorization.isTrusted,
                    missingText: missingText
                ) {
                    switch authorization.status {
                    case .needsRelaunch:
                        Button(L10n.text("重新打开 Dukou")) { authorization.relaunch() }
                            .buttonStyle(SettingsActionButtonStyle())
                    case .partial:
                        Button(L10n.text("开启完整权限")) { authorization.guideIfNeeded() }
                            .buttonStyle(SettingsActionButtonStyle())
                    case .notTrusted, .granted:
                        Button(L10n.text("引导授权")) { authorization.guideIfNeeded() }
                            .buttonStyle(SettingsActionButtonStyle())
                    }
                }
            }
        }
    }
}
