import SwiftUI
import UIKit

public struct VoiceTypingSetupView: View {
    @Environment(\.colorScheme) private var scheme
    @State private var setup = false
    public init() {}
    public var body: some View {
        VStack(spacing: 0) {
            Spacer()
            VStack(spacing: 26) {
                Image(systemName: "waveform").font(.system(size: 48, weight: .light))
                    .foregroundStyle(OpenNotesStyle.accentText(scheme)).accessibilityHidden(true)
                Text("Meet voice typing").font(OpenNotesStyle.editorial(38))
                Text("Speak in OpenNotes, then insert the transcript at the cursor in another app.")
                    .foregroundStyle(OpenNotesStyle.secondaryText(scheme)).multilineTextAlignment(.center)
                    .frame(maxWidth: 305)
            }
            Spacer()
            NavigationLink("Voice preferences") { VoiceTypingPreferencesView() }.padding(.bottom, 14)
            Button("Set up your keyboard") { setup = true }.buttonStyle(OpenNotesPrimaryButtonStyle())
                .padding(.horizontal, 22).padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity)
        .background(OpenNotesStyle.surface(scheme).ignoresSafeArea())
        .navigationTitle("Voice typing")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $setup) {
            NavigationStack {
                List {
                    Section("Enable voice typing") {
                        Text("1. In iPhone Settings, open General → Keyboard → Keyboards → Add New Keyboard.")
                        Text("2. Choose OpenNotes. Tap its name again and turn on Allow Full Access so the keyboard can read your finished dictation.")
                        Link("Open iOS Settings", destination: URL(string: UIApplication.openSettingsURLString)!)
                    }
                    Section("Dictate into a text field") {
                        Text("Hold the globe key in the other app and choose OpenNotes. Tap Start dictation. If the recorder doesn’t open, switch to OpenNotes.")
                        Text("Stop recording to transcribe with your configured OpenAI gateway. Return to the original app, select a text field, then tap Insert dictation.")
                    }
                }
                .navigationTitle("Keyboard setup")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { setup = false } } }
            }.presentationDetents([.large])
        }
    }
}
