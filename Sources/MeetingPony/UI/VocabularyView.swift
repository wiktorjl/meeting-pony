import SwiftUI

struct VocabularyView: View {
    @ObservedObject var controller: MeetingController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        DeckModule(cornerRadius: 0) {
            VStack(spacing: 0) {
                DeckModuleHeader(title: "MEETING VOCABULARY", height: 28) {
                    HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 5)
                } trailing: {
                    WinampTelemetryBadge(text: "NEXT SESSION", tint: AppTheme.ledMint)
                }

                VStack(alignment: .leading, spacing: 12) {
                    Text("Add names and specialized terms for the next recording or import, one per line. Apple’s live captions also use saved speaker names as hints.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(AppTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text("TERMS & REPLACEMENTS")
                                .font(AppTheme.monoLabel(8.5, weight: .bold))
                                .tracking(0.8)
                                .foregroundStyle(AppTheme.inkTertiary)
                            Spacer()
                            Text("EX: fig ma => Figma")
                                .font(AppTheme.monoLabel(8.5, weight: .medium))
                                .foregroundStyle(AppTheme.oledGreen.opacity(0.8))
                        }

                        TextEditor(text: $controller.nextMeetingVocabulary)
                            .font(AppTheme.monoLabel(12, weight: .medium))
                            .foregroundStyle(AppTheme.oledInk)
                            .scrollContentBackground(.hidden)
                            .padding(8)
                            .frame(height: 126)
                            .recessedWell(cornerRadius: 3, fill: AppTheme.oledTop)
                            .accessibilityLabel("Names, terminology and explicit replacements")
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("For automatic replacements, enter the words you hear and the preferred spelling, for example “fig ma => Figma”. Other entries are hints for Apple Speech. The list clears when recording starts.")
                            .font(.caption)
                            .foregroundStyle(AppTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)

                        Text("Parakeet Ultra finalizes speech in supported languages when installed. For unclear words, Meeting Pony can suggest an alternate reading using on-device dictation. You decide whether to use it.")
                            .font(.caption)
                            .foregroundStyle(AppTheme.inkTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(9)
                    .recessedWell(cornerRadius: 3)

                    HStack {
                        Spacer()
                        Button {
                            dismiss()
                        } label: {
                            Text("DONE")
                                .font(AppTheme.monoLabel(9.5, weight: .bold))
                                .tracking(0.6)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .frame(height: 26)
                        }
                        .buttonStyle(HardwareKeyButtonStyle(variant: .orange, cornerRadius: 3))
                        .keyboardShortcut(.defaultAction)
                    }
                }
                .padding(16)
                .background(AppTheme.surfacePrimary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 444, alignment: .leading)
        .preferredColorScheme(.dark)
    }
}
