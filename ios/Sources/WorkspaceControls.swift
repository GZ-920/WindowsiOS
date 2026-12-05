// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UniformTypeIdentifiers

/// Persisted command ordering is shared by the compact toolbar and its editor.
enum WorkspaceAction: String, CaseIterable, Identifiable {
    case start, explorer, keyboard, trackpad, touch, nativeTouch, rightClick, taskManager
    case edge, paint, antigravity, oauth, importFiles, memory, power

    var id: String { rawValue }
    var title: String {
        switch self {
        case .start: return "开始"
        case .explorer: return "文件管理器"
        case .keyboard: return "键盘"
        case .trackpad: return "触控板"
        case .touch: return "模拟鼠标"
        case .nativeTouch: return "原生触摸"
        case .rightClick: return "右键"
        case .taskManager: return "任务管理器"
        case .edge: return "Edge"
        case .paint: return "画图"
        case .antigravity: return "Antigravity"
        case .oauth: return "网页登录"
        case .importFiles: return "导入文件"
        case .memory: return "内存设置"
        case .power: return "电源"
        }
    }
    var icon: String {
        switch self {
        case .start: return "square.grid.2x2.fill"
        case .explorer: return "folder"
        case .keyboard: return "keyboard"
        case .trackpad: return "rectangle.and.hand.point.up.left"
        case .touch: return "hand.tap"
        case .nativeTouch: return "hand.draw"
        case .rightClick: return "computermouse"
        case .taskManager: return "chart.bar.xaxis"
        case .edge: return "globe"
        case .paint: return "paintbrush.pointed"
        case .antigravity: return "sparkles"
        case .oauth: return "safari"
        case .importFiles: return "square.and.arrow.down"
        case .memory: return "memorychip"
        case .power: return "power"
        }
    }
}

struct WorkspaceSettingsView: View {
    @ObservedObject var vm: VMViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("JIT 代码缓存") {
                    Picker("缓存大小", selection: $vm.requestedJITMB) {
                        Text("256 MB（推荐）").tag(256)
                        ForEach([384, 512, 640, 768], id: \.self) { amount in
                            Text("\(amount) MB").tag(amount)
                        }
                    }
                    Text("AppleVM 实测 256 MB 最流畅；更大缓存清空次数少，但系统改写代码时的停顿更长。下次启动生效。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("虚拟机内存") {
                    Picker("分配内存", selection: $vm.requestedRAMMB) {
                        Text("自动").tag(0)
                        ForEach([2048, 2560, 3072, 3584, 4096, 4608, 5120, 6144], id: \.self) { amount in
                            Text("\(amount) MB").tag(amount)
                        }
                    }
                    Text("下次启动时生效。可分配内存不足时会自动降低，以避免系统终止应用。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("触摸输入") {
                    Toggle("原生触摸屏", isOn: $vm.nativeTouchEnabled)
                    Text("直接触摸由 Windows HID 触摸屏接收；蓝牙鼠标和触控板仍使用指针。原生触摸需 Windows 完成 USB 设备枚举。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("显示缩放") {
                    HStack {
                        Image(systemName: "minus.magnifyingglass")
                        Slider(value: $vm.displayZoom, in: 1.0...2.0, step: 0.25)
                        Image(systemName: "plus.magnifyingglass")
                        Text(String(format: "%.0f%%", vm.displayZoom * 100))
                            .frame(width: 48, alignment: .trailing)
                    }
                    Button("恢复 100%") { vm.displayZoom = 1.0 }
                }
                Section("顶部快捷方式") {
                    ForEach(vm.toolbarActions, id: \.self) { action in
                        HStack(spacing: 12) {
                            Image(systemName: action.icon).frame(width: 22)
                            Text(action.title)
                            Spacer()
                            Toggle(action.title, isOn: Binding(
                                get: { vm.visibleActions.contains(action) },
                                set: { vm.setToolbarAction(action, visible: $0) }
                            )).labelsHidden()
                        }
                    }
                    .onMove { vm.moveToolbarActions(from: $0, to: $1) }
                }
                Section("导入文件") {
                    Text("文件会保存在“文件”应用的 Windows 11/Shared；重启虚拟机后显示为单独的只读磁盘“iOS IMPORT”。大于 256 MB 的单个文件、总量超过 384 MB 或文件夹暂不支持。磁盘中的 NAMES.TXT 记录原始文件名。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("控制台设置")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { EditButton() }
                ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } }
            }
        }
    }
}
