import SwiftUI
import UIKit

/// Pre-export options + progress sheet + native iOS Share Sheet (`UIActivityViewController`)
/// for a shareable 9:16 Walkies walk video. Remembers the home-privacy toggle across shares.
struct ShareWalkVideoSheet: View {
    let loadInput: () async -> (recap: WalkRecap, others: [City])
    let cloudTheme: String
    let celebrationStyle: String

    private struct ExportedItem: Identifiable {
        let id = UUID()
        let url: URL
    }

    @Environment(\.dismiss) private var dismiss
    @AppStorage("shareVideoHideEndpoints") private var hideStartAndFinish = false
    @State private var started = false
    @State private var progress = WalkVideoExporter.Progress(fraction: 0.02, stage: "Preparing your walk…")
    @State private var exportedItem: ExportedItem?
    @State private var errorMessage: String?
    @State private var exportTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 22) {
            if let errorMessage {
                VStack(spacing: 16) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(Color.burnt)
                    Text("Couldn't make the video")
                        .font(.system(.title3, design: .rounded, weight: .heavy))
                    Text(errorMessage)
                        .font(.subheadline)
                        .foregroundStyle(Color.ink.opacity(0.7))
                        .multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        Button("Close") { dismiss() }
                            .buttonStyle(StickerButtonStyle(fill: .white, foreground: .ink))
                        Button("Try again") { startExport() }
                            .buttonStyle(StickerButtonStyle())
                    }
                }
                .padding(24)
            } else if !started {
                VStack(spacing: 20) {
                    Image("icon-app")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 68, height: 68)
                        .clipShape(RoundedRectangle(cornerRadius: 17))
                        .overlay(RoundedRectangle(cornerRadius: 17).strokeBorder(.white, lineWidth: 3))
                        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)

                    Text("Share walk video")
                        .font(.system(.title2, design: .rounded, weight: .heavy))

                    Toggle(isOn: $hideStartAndFinish) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Hide start & finish")
                                .font(.headline)
                            Text("Hides up to 150 m around your start and finish on walks over 350 m.")
                                .font(.caption)
                                .foregroundStyle(Color.ink.opacity(0.65))
                        }
                    }
                    .tint(Color.walkiesOrange)
                    .padding(16)
                    .background(Color.sand.opacity(0.45), in: RoundedRectangle(cornerRadius: 18))

                    HStack(spacing: 12) {
                        Button("Cancel") { dismiss() }
                            .buttonStyle(StickerButtonStyle(fill: .white, foreground: .ink))
                        Button("Create video") { startExport() }
                            .buttonStyle(StickerButtonStyle())
                    }
                }
                .padding(24)
            } else {
                VStack(spacing: 18) {
                    Image("icon-app")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 72, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.white, lineWidth: 3))
                        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)

                    VStack(spacing: 6) {
                        Text("Making your video")
                            .font(.system(.title2, design: .rounded, weight: .heavy))
                        Text(progress.stage)
                            .font(.subheadline)
                            .foregroundStyle(Color.ink.opacity(0.65))
                    }

                    ProgressBar(value: progress.fraction)
                        .frame(maxWidth: 260)

                    Button("Cancel") {
                        exportTask?.cancel()
                        dismiss()
                    }
                    .buttonStyle(StickerButtonStyle(fill: .white, foreground: .ink))
                    .frame(maxWidth: 200)
                }
                .padding(28)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.cream)
        .foregroundStyle(Color.ink)
        .environment(\.colorScheme, .light)
        .presentationDetents([.height(started ? 310 : 350)])
        .presentationDragIndicator(.visible)
        .sheet(item: $exportedItem, onDismiss: { dismiss() }) { item in
            ActivitySheet(url: item.url) {
                exportedItem = nil
                dismiss()
            }
            .ignoresSafeArea()
        }
        .onDisappear { exportTask?.cancel() }
    }

    private func startExport() {
        exportTask?.cancel()
        started = true
        errorMessage = nil
        exportedItem = nil
        progress = WalkVideoExporter.Progress(fraction: 0.02, stage: "Preparing your walk…")

        let opts = WalkVideoExporter.Options(
            cloudTheme: cloudTheme,
            celebrationStyle: celebrationStyle,
            hideStartAndFinish: hideStartAndFinish
        )
        exportTask = Task {
            let input = await loadInput()
            guard !Task.isCancelled else { return }
            do {
                let url = try await WalkVideoExporter.export(recap: input.recap, others: input.others, options: opts) { update in
                    Task { @MainActor in
                        progress = update
                    }
                }
                guard !Task.isCancelled else { return }
                exportedItem = ExportedItem(url: url)
            } catch is CancellationError {
                return
            } catch WalkVideoExporter.ExportError.cancelled {
                return
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

private struct ActivitySheet: UIViewControllerRepresentable {
    let url: URL
    let onComplete: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            onComplete()
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
