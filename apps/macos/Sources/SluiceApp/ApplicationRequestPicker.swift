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
                    if selection == item.id { Label("\(item.id)（\(item.count)）", systemImage: "checkmark") }
                    else { Text("\(item.id)（\(item.count)）") }
                }
            }
        } label: {
            Label(selection ?? "全部应用", systemImage: "app.badge")
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: 160)
        }.help("按发起连接的应用筛选")
    }
}
