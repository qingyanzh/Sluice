import SwiftUI

struct ApplicationRequestPicker: View {
    let processes: [String?]
    @Binding var selection: String?
    var body: some View {
        Menu {
            Button("全部应用（\(processes.count)）") { selection = nil }
            Divider()
            ForEach(ApplicationRequestFilter.counts(processes)) { item in
                Button {
                    selection = item.id
                } label: {
                    let name = "\(AppNames.display(item.id))（\(item.count)）"
                    if selection == item.id { Label { Text(verbatim: name) } icon: { Image(systemName: "checkmark") } }
                    else { Text(verbatim: name) }
                }
            }
        } label: {
            Label(selection.map(AppNames.display) ?? L("全部应用"), systemImage: "app.badge")
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: 160)
        }.appHelp("按发起连接的应用筛选")
    }
}
