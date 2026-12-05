// SPDX-License-Identifier: GPL-2.0-or-later
import UIKit

/// The row above the iOS software keyboard: keys the system keyboard lacks.
final class WindowsKeyAccessoryBar: UIInputView {
    private weak var owner: MetalCanvasUIView?
    private var selectedModifiers: Set<UInt8> = []
    private var buttonsByUsage: [UInt8: UIButton] = [:]

    private struct Key {
        let label: String
        let usage: UInt8
        let modifier: Bool
    }

    private static let keys: [Key] = [
        Key(label: "Esc", usage: 0x29, modifier: false),
        Key(label: "Tab", usage: 0x2b, modifier: false),
        Key(label: "Ctrl", usage: 0xe0, modifier: true),
        Key(label: "Alt", usage: 0xe2, modifier: true),
        Key(label: "Win", usage: 0xe3, modifier: true),
        Key(label: "Shift", usage: 0xe1, modifier: true),
        Key(label: "←", usage: 0x50, modifier: false),
        Key(label: "↓", usage: 0x51, modifier: false),
        Key(label: "↑", usage: 0x52, modifier: false),
        Key(label: "→", usage: 0x4f, modifier: false),
        Key(label: "Del", usage: 0x4c, modifier: false),
        Key(label: "Home", usage: 0x4a, modifier: false),
        Key(label: "End", usage: 0x4d, modifier: false),
        Key(label: "PgUp", usage: 0x4b, modifier: false),
        Key(label: "PgDn", usage: 0x4e, modifier: false),
        Key(label: "F1", usage: 0x3a, modifier: false),
        Key(label: "F2", usage: 0x3b, modifier: false),
        Key(label: "F3", usage: 0x3c, modifier: false),
        Key(label: "F4", usage: 0x3d, modifier: false),
        Key(label: "F5", usage: 0x3e, modifier: false),
        Key(label: "F6", usage: 0x3f, modifier: false),
        Key(label: "F7", usage: 0x40, modifier: false),
        Key(label: "F8", usage: 0x41, modifier: false),
        Key(label: "F9", usage: 0x42, modifier: false),
        Key(label: "F10", usage: 0x43, modifier: false),
        Key(label: "F11", usage: 0x44, modifier: false),
        Key(label: "F12", usage: 0x45, modifier: false),
    ]

    init(owner: MetalCanvasUIView) {
        self.owner = owner
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 44), inputViewStyle: .keyboard)
        allowsSelfSizing = false
        backgroundColor = UIColor.secondarySystemBackground

        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = 5
        row.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(row)
        addSubview(scroll)

        for (index, key) in Self.keys.enumerated() {
            let button = UIButton(type: .system)
            button.setTitle(key.label, for: .normal)
            button.titleLabel?.font = .systemFont(ofSize: 13, weight: .medium)
            button.backgroundColor = UIColor.tertiarySystemFill
            button.layer.cornerRadius = 5
            button.contentEdgeInsets = UIEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
            button.tag = index
            button.addTarget(self, action: #selector(keyPressed(_:)), for: .touchUpInside)
            buttonsByUsage[key.usage] = button
            row.addArrangedSubview(button)
        }

        let hide = UIButton(type: .system)
        hide.setImage(UIImage(systemName: "keyboard.chevron.compact.down"), for: .normal)
        hide.accessibilityLabel = "收起键盘"
        hide.translatesAutoresizingMaskIntoConstraints = false
        hide.addTarget(self, action: #selector(hideKeyboard), for: .touchUpInside)
        addSubview(hide)

        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: hide.leadingAnchor, constant: -4),
            scroll.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            row.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            row.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            row.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            row.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
            hide.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -6),
            hide.centerYAnchor.constraint(equalTo: centerYAnchor),
            hide.widthAnchor.constraint(equalToConstant: 38),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func keyPressed(_ button: UIButton) {
        let key = Self.keys[button.tag]
        if key.modifier {
            if selectedModifiers.contains(key.usage) { selectedModifiers.remove(key.usage) }
            else { selectedModifiers.insert(key.usage) }
            button.backgroundColor = selectedModifiers.contains(key.usage)
                ? UIColor.systemTeal : UIColor.tertiarySystemFill
        } else {
            owner?.sendAccessoryKey(key.usage, modifiers: selectedModifiers.sorted())
            selectedModifiers.removeAll()
            for item in Self.keys where item.modifier {
                buttonsByUsage[item.usage]?.backgroundColor = UIColor.tertiarySystemFill
            }
        }
    }

    @objc private func hideKeyboard() { owner?.dismissSoftKeyboard() }
}
