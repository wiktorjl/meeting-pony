import SwiftUI

/// Chooses, shows and turns off the folder for automatic export. In the File menu and the EXPORT menu.
struct AutomaticExportMenu: View {
    @ObservedObject var export: AutomaticExport

    var body: some View {
        Menu {
            if let folder = export.folderURL {
                Text("Folder: \((folder.path as NSString).abbreviatingWithTildeInPath)")
                if export.problem != nil { Text("The last export failed") }
                Divider()
                Button("Show in Finder") { export.showInFinder() }
                Button("Change Folder…") { export.chooseFolder() }
                Divider()
                Button("Turn Off Automatic Export") { export.turnOff() }
            } else {
                Button("Choose Folder…") { export.chooseFolder() }
            }
        } label: {
            Label("Automatic Export", systemImage: "folder")
        }
    }
}
