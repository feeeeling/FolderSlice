import AppCore
import SwiftUI

@main
struct FolderSliceApp: App {
    @NSApplicationDelegateAdaptor(FolderSliceAppDelegate.self) private var appDelegate

    init() {
        let updater = AppUpdateController()
        appDelegate.updateCoordinatorFactory = { updater }
    }

    var body: some Scene {
        // LSUIElement 常驻菜单栏应用：无默认主窗口，主悬浮面板与按需设置窗体完全由 AppKit 精确管控双焦点策略；
        // 显式接管 ⌘, 菜单命令至 SettingsWindowController，防止 SwiftUI 弹出空白 Settings 窗体。
        Settings {
            EmptyView()
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button(SettingsWindowController.localizedPreferencesCommandTitle) {
                    appDelegate.coordinator?.presentSettingsWindow()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}
