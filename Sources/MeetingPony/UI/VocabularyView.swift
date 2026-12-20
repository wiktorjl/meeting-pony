import SwiftUI

struct VocabularyView: View {
    @ObservedObject var controller: MeetingController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Meeting vocabulary").font(.title2.bold())
            Text("Add names and specialized terms for the next recording or import, one per line. Apple’s live captions also use saved speaker names as hints.")
            TextEditor(text: $controller.nextMeetingVocabulary)
                .font(.body.monospaced())
                .scrollContentBackground(.hidden)
                .padding(7)
                .frame(height: 140)
                .background(.background, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
                .accessibilityLabel("Names, terminology and explicit replacements")
            Text("For automatic replacements, enter the words you hear and the preferred spelling, for example “fig ma => Figma”. Other entries are hints for Apple Speech. The list clears when recording starts.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Text("Parakeet Ultra finalizes speech in supported languages when installed. For unclear words, Meeting Pony can suggest an alternate reading using on-device dictation. You decide whether to use it.")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 426, alignment: .leading)
        .padding(22)
    }
}
