import SwiftUI
import AppKit
import HostKit

/// The look of the iPhone app, on a Mac: warm paper, white cards with a
/// hairline, the chestnut accent, the mascot as the only ornament, the
/// system serif for titles.
public enum Theme {
    static func dynamic(_ light: UInt32, _ dark: UInt32, alphaLight: CGFloat = 1, alphaDark: CGFloat = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let v = isDark ? dark : light
            return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255,
                           alpha: isDark ? alphaDark : alphaLight)
        })
    }
    public static let paper = dynamic(0xFBFAF7, 0x141211)
    public static let surface = dynamic(0xFFFFFF, 0x1F1C1A)
    public static let sunken = dynamic(0xF3F0EA, 0x262220)
    public static let line = dynamic(0xE7E2D9, 0x322D2A)
    public static let ink = dynamic(0x211B17, 0xF3EEE8)
    public static let soft = dynamic(0x6F665F, 0xA69D95)
    public static let faint = dynamic(0xA39A92, 0x6E665F)
    public static let chestnut = dynamic(0xA6532A, 0xDD8D58)
    public static let onChestnut = dynamic(0xFFFFFF, 0x1B120C)
    public static let cream = dynamic(0xF3E7D5, 0x3A2C22)
    public static let ok = dynamic(0x4E8A5A, 0x7FBF8C)
    public static let warn = dynamic(0xB7791F, 0xE0A64A)
    public static let warnBackground = dynamic(0xFBF3E2, 0x2E2618)
    public static let warnLine = dynamic(0xEBD9B4, 0x4A3C22)
    /// Under white text.
    public static let danger = dynamic(0xB3261E, 0xC9372C)
    public static let halo = dynamic(0xA6532A, 0xDD8D58, alphaLight: 0.14, alphaDark: 0.18)
    public static let dim = dynamic(0x281E14, 0x000000, alphaLight: 0.28, alphaDark: 0.5)

    public static func title(_ size: CGFloat) -> Font { .system(size: size, weight: .medium, design: .serif) }
    public static func body(_ size: CGFloat = 13, weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight) }

    public static let mainSize = CGSize(width: 380, height: 600)
    public static let setupSize = CGSize(width: 560, height: 640)
    public static let pairingSize = CGSize(width: 460, height: 520)
}

/// Images shipped in the app's Resources folder (a test or the screenshot
/// lab may name another folder).
public enum Resources {
    public static var folder: URL? = folder(environment: ProcessInfo.processInfo.environment, lab: Flavor.isLab, bundle: Bundle.main.resourceURL) {
        didSet { cache.removeAll() }
    }

    /// The bundle's own folder; a test or the screenshot run may name another one, except in a lab or tester
    /// build, which reads only what it carries.
    static func folder(environment: [String: String], lab: Bool, bundle: URL?) -> URL? {
        if !lab, let path = environment["BRIGLIA_UI_RESOURCES"] { return URL(fileURLWithPath: path) }
        return bundle
    }
    static var cache: [String: NSImage] = [:]
    public static func image(_ name: String) -> NSImage? {
        if let hit = cache[name] { return hit }
        guard let url = folder?.appendingPathComponent(name + ".png"), let image = NSImage(contentsOf: url) else { return nil }
        cache[name] = image
        return image
    }
}

public struct Mascot: View {
    var size: CGFloat
    var character = AssistantCharacter.bree
    public init(size: CGFloat) { self.size = size }
    init(size: CGFloat, character: AssistantCharacter) { self.size = size; self.character = character }

    public var body: some View {
        Group {
            if let image = Resources.image(character.head) {
                Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
            } else {
                Circle().fill(Theme.cream)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}
