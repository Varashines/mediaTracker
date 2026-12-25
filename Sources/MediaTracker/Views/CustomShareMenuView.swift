import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct CustomShareMenuView: View {
    let image: NSImage
    let title: String
    let onDismiss: () -> Void

    var themeColor: Color = AppTheme.Colors.accent
    var secondaryColor: Color? = nil
    var mutedColor: Color? = nil

    @Environment(\.colorScheme) private var colorScheme
    @State private var showCopiedToast = false
    @FocusState private var closeButtonFocused: Bool

    var body: some View {
        VStack(spacing: 20) {
            headerRow

            // Card Mini Preview
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxHeight: 260)
                .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.large, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: AppTheme.Radius.large, style: .continuous)
                        .stroke(AppTheme.Colors.strokeDefault(for: colorScheme), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.4), radius: 16, y: 8)

            // Primary Quick Actions Grid
            HStack(spacing: 12) {
                quickActionButton(
                    title: showCopiedToast ? "Copied!" : "Copy Image",
                    icon: showCopiedToast ? "checkmark" : "doc.on.doc",
                    accent: showCopiedToast ? .green : themeColor
                ) {
                    copyToClipboard()
                }

                quickActionButton(
                    title: "Save PNG...",
                    icon: "square.and.arrow.down",
                    accent: secondaryColor ?? .blue
                ) {
                    saveImageToFile()
                }
            }

            Divider()
                .background(AppTheme.Colors.strokeDefault(for: colorScheme))

            // System Sharing Services
            VStack(alignment: .leading, spacing: 10) {
                Text("SHARE VIA")
                    .font(AppTheme.Font.monoBadgeBlack)
                    .kerning(1.5)
                    .foregroundStyle(themeColor.opacity(0.7))

                let services = availableSharingServices
                if services.isEmpty {
                    Text("No sharing services available")
                        .font(AppTheme.Font.settingsSubtitle)
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 14) {
                            ForEach(services, id: \.title) { service in
                                Button {
                                    ShareServiceCoordinator.shared.perform(
                                        service,
                                        items: shareItems(for: service)
                                    )
                                    onDismiss()
                                } label: {
                                    VStack(spacing: 6) {
                                        ZStack {
                                            Circle()
                                                .fill(Color.primary.opacity(0.08))
                                                .frame(width: 44, height: 44)

                                            Image(nsImage: service.image)
                                                .resizable()
                                                .aspectRatio(contentMode: .fit)
                                                .frame(width: 24, height: 24)
                                        }

                                        Text(service.title)
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(.primary.opacity(0.85))
                                            .lineLimit(1)
                                    }
                                    .frame(width: 60)
                                }
                                .buttonStyle(.plain)
                                .contentShape(Rectangle())
                            }
                        }
                        .padding(.vertical, AppTheme.Spacing.micro)
                    }
                }
            }
        }
        .padding(AppTheme.Spacing.large)
        .frame(width: 360)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                    .fill(AppTheme.Colors.background(for: colorScheme))
                if let muted = mutedColor {
                    RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                        .fill(muted.opacity(colorScheme == .dark ? 0.20 : 0.10))
                }
                RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                    .stroke(
                        LinearGradient(
                            colors: [themeColor.opacity(0.4), (secondaryColor ?? themeColor).opacity(0.2), AppTheme.Colors.strokeDefault(for: colorScheme)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            }
            .shadow(color: .black.opacity(0.5), radius: 30, y: 15)
        )
        .onExitCommand {
            onDismiss()
        }
        .onAppear {
            closeButtonFocused = true
        }
    }

    private var availableSharingServices: [NSSharingService] {
        // sharingServices(forItems:) is deprecated in favor of the picker menu item, but the
        // picker cannot enumerate services for this custom icon row; keep the runtime lookup.
        let selector = NSSelectorFromString("sharingServicesForItems:")
        if (NSSharingService.self as AnyObject).responds(to: selector),
           let unmanaged = (NSSharingService.self as AnyObject).perform(selector, with: [image]),
           let services = unmanaged.takeUnretainedValue() as? [NSSharingService] {
            return services.filter { $0.canPerform(withItems: [image]) }
        }
        return []
    }

    private var headerRow: some View {
        HStack {
            HStack(spacing: 8) {
                if let secondary = secondaryColor {
                    RoundedRectangle(cornerRadius: AppTheme.Radius.small, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [themeColor, secondary],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 18, height: 18)
                }
                Text("SHARE CARD")
                    .font(.system(size: 12, weight: .black, design: .monospaced))
                    .kerning(1.8)
                    .foregroundStyle(themeColor)
            }

            Spacer()

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(AppTheme.Font.bodyLarge)
                    .foregroundStyle(.secondary, .quaternary)
            }
            .buttonStyle(.plain)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .padding(.vertical, -AppTheme.Spacing.medium)
            .accessibilityLabel("Close")
            .focused($closeButtonFocused)
        }
    }

    private func quickActionButton(title: String, icon: String, accent: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(AppTheme.Font.bodyBold)
                Text(title)
                    .font(AppTheme.Font.bodyBold)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, AppTheme.Spacing.small)
            .background(Capsule().fill(accent))
            .shadow(color: accent.opacity(0.3), radius: 6, y: 3)
        }
        .buttonStyle(.plain)
        .contentShape(Capsule())
    }

    private func copyToClipboard() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
        AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
            showCopiedToast = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            AppTheme.Animation.with(AppTheme.Animation.springSnappy) {
                showCopiedToast = false
            }
        }
    }

    /// Sharing services hand an `NSImage` over as an unnamed image, so receiving apps
    /// (Pipit, Blip, Files, etc.) fall back to names like "Shared Image.png". Prefer a
    /// PNG file named after the title so the filename survives the handoff.
    private func shareItems(for service: NSSharingService) -> [Any] {
        if let fileURL = makeShareFile(), service.canPerform(withItems: [fileURL]) {
            return [fileURL]
        }
        return [image]
    }

    private var shareFilename: String {
        var name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        name = name.components(separatedBy: CharacterSet(charactersIn: "/\\:\0")).joined(separator: "_")
        name = name.components(separatedBy: .newlines).joined(separator: " ")
        while name.contains("  ") {
            name = name.replacingOccurrences(of: "  ", with: " ")
        }
        name = name.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { name = "Share Card" }
        if name.count > 120 {
            name = String(name.prefix(120)).trimmingCharacters(in: .whitespaces)
        }
        if name.lowercased().hasSuffix(".png") { return name }
        return "\(name).png"
    }

    private func makeShareFile() -> URL? {
        guard let tiffData = image.tiffRepresentation,
              let imageRep = NSBitmapImageRep(data: tiffData),
              let pngData = imageRep.representation(using: .png, properties: [:]) else {
            return nil
        }
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("MediaTrackerShare", isDirectory: true)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            pruneOldShareFiles(in: directory)
            let url = directory.appendingPathComponent(shareFilename)
            try pngData.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    private func pruneOldShareFiles(in directory: URL) {
        let fileManager = FileManager.default
        let cutoff = Date().addingTimeInterval(-3600)
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        for file in files {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate) ?? .distantFuture
            if modified < cutoff {
                try? fileManager.removeItem(at: file)
            }
        }
    }

    private func saveImageToFile() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType.png]
        let sanitized = title.components(separatedBy: .alphanumerics.inverted).joined(separator: "_")
        panel.nameFieldStringValue = "\(sanitized)_Card.png"
        
        if panel.runModal() == .OK, let url = panel.url, let tiffData = image.tiffRepresentation, let imageRep = NSBitmapImageRep(data: tiffData), let pngData = imageRep.representation(using: .png, properties: [:]) {
            try? pngData.write(to: url)
            onDismiss()
        }
    }
}


/// Keeps an `NSSharingService` alive while its sharing window is opening/active.
/// Without this, dismissing the SwiftUI popup releases the service immediately.
@MainActor
final class ShareServiceCoordinator: NSObject, NSSharingServiceDelegate {
    static let shared = ShareServiceCoordinator()
    private var active: [NSSharingService] = []

    func perform(_ service: NSSharingService, items: [Any]) {
        active.append(service)
        service.delegate = self
        DispatchQueue.main.async {
            service.perform(withItems: items)
        }
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        finish(sharingService)
    }

    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error) {
        finish(sharingService)
    }

    private func finish(_ service: NSSharingService) {
        active.removeAll { $0 === service }
    }
}
