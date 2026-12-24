import AppCore
import Darwin
import Foundation
import SwiftUI

@main
enum FolderSliceMain {
    static func main() {
        if CommandLine.arguments.contains("--verify-launch") {
            let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "unknown"
            let build = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "unknown"
            let sparkleReady = AppUpdateController.isSparkleFrameworkLoadedInProcess
            print("FOLDER_SLICE_LAUNCH_OK version=\(version) build=\(build) sparkle=\(sparkleReady)")
            Darwin.exit(sparkleReady ? 0 : 2)
        }
        FolderSliceApp.main()
    }
}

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
