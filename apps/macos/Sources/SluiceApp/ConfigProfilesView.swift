import SwiftUI

enum ProfileEdit: Identifiable {
    case duplicate(String), rename(String)

    var id: String {
        switch self {
        case .duplicate(let name): "duplicate:\(name)"
        case .rename(let name): "rename:\(name)"
        }
    }

    var title: String {
        switch self {
        case .duplicate: "复制配置"
        case .rename: "重命名配置"
        }
    }

    var initialName: String {
        switch self {
        case .duplicate(let name): "\(name) 副本"
        case .rename(let name): name
        }
    }
}

struct ProfileNameSheet: View {
    let action: ProfileEdit
    let submit: (String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var error: String?
    @State private var busy = false
    @FocusState private var focused: Bool

    init(action: ProfileEdit, submit: @escaping (String) async throws -> Void) {
        self.action = action
        self.submit = submit
        _name = State(initialValue: action.initialName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "doc.text", title: action.title,
                        detail: "配置保存在本地 profiles 文件夹中，文件扩展名 .conf 会自动添加")
            SheetField(label: "配置名称", prompt: "例如 工作、家庭", text: $name)
                .focused($focused).disabled(busy)
                .onSubmit(save)
            SheetFooter(error: error, primary: "保存", enabled: !name.isEmpty && !busy,
                        cancel: { dismiss() }, action: save)
        }
        .padding(28).fittedSheet(width: 460)
        .onAppear { focused = true }
    }

    private func save() {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await submit(name)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
