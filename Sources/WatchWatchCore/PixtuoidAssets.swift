import CoreGraphics
import Foundation

public struct RGBA8: Equatable, Hashable, Sendable {
    public var r: UInt8
    public var g: UInt8
    public var b: UInt8
    public var a: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    public init(hex: UInt32, a: UInt8 = 255) {
        self.r = UInt8((hex >> 16) & 0xFF)
        self.g = UInt8((hex >> 8) & 0xFF)
        self.b = UInt8(hex & 0xFF)
        self.a = a
    }

    public static let clear = RGBA8(r: 0, g: 0, b: 0, a: 0)

    public static func parse(hex string: String) -> RGBA8 {
        if string == "transparent" { return .clear }
        var cleaned = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") { cleaned.removeFirst() }
        guard cleaned.count == 6, let val = UInt32(cleaned, radix: 16) else {
            return RGBA8(r: 255, g: 0, b: 255, a: 255)
        }
        return RGBA8(hex: val)
    }

    /// Lightweight warm-highlight / cool-shadow ramp matching Pixtuoid's `[ramps]` intent
    /// without dragging an external color-space library into watchOS.
    public func ramped(level: Int) -> RGBA8 {
        if level == 0 || a == 0 { return self }
        var rf = Double(r) / 255.0
        var gf = Double(g) / 255.0
        var bf = Double(b) / 255.0
        let steps = abs(level)
        if level > 0 {
            for _ in 0..<steps {
                rf += (1.0 - rf) * 0.11
                gf += (0.97 - gf) * 0.10
                bf += (0.88 - bf) * 0.08
            }
        } else {
            for _ in 0..<steps {
                rf *= 0.87
                gf *= 0.86
                bf *= 0.90
            }
        }
        return RGBA8(
            r: UInt8(max(0, min(255, Int((rf * 255.0).rounded())))),
            g: UInt8(max(0, min(255, Int((gf * 255.0).rounded())))),
            b: UInt8(max(0, min(255, Int((bf * 255.0).rounded())))),
            a: a
        )
    }

    public func blended(over dst: RGBA8) -> RGBA8 {
        if a == 255 { return self }
        if a == 0 { return dst }
        let af = Double(a) / 255.0
        let inv = 1.0 - af
        return RGBA8(
            r: UInt8(Double(r) * af + Double(dst.r) * inv),
            g: UInt8(Double(g) * af + Double(dst.g) * inv),
            b: UInt8(Double(b) * af + Double(dst.b) * inv),
            a: 255
        )
    }
}

/// Colors derived from Pixtuoid's MIT `theme/normal.rs` night coworking palette
/// (deep slate-blue tiles + twilight dusk window + warm desk lamp glow — OLED friendly & cozy).
public enum PixtuoidTheme {
    public static let wall = RGBA8(hex: 0x262838)
    public static let wallTrim = RGBA8(hex: 0x424660)
    public static let windowFrame = RGBA8(hex: 0x13141f)
    public static let bgFallback = RGBA8(hex: 0x1c1e2a)

    // Deep slate-blue tiled office floor (replaces muddy brown carpet; makes wood desks & warm glow pop!)
    public static let floorBase = RGBA8(hex: 0x2a2d3d)
    public static let floorAlt = RGBA8(hex: 0x2f3346)
    public static let floorGrout = RGBA8(hex: 0x20222f)
    public static let floorSpeck = RGBA8(hex: 0x363b50)

    // Subtle plum/indigo aisle runner accent (blends calmly instead of splitting the room in half)
    public static let runnerBase = RGBA8(hex: 0x342942)
    public static let runnerStripe = RGBA8(hex: 0x443556)
    public static let runnerEdge = RGBA8(hex: 0x241c2e)

    // Twilight dusk skyline (deep indigo -> dusty violet -> warm plum horizon)
    public static let nightSkyA = RGBA8(hex: 0x121226)
    public static let nightSkyMid = RGBA8(hex: 0x2a2146)
    public static let nightSkyB = RGBA8(hex: 0x4c3056)
    public static let buildingDark = RGBA8(hex: 0x141522)
    public static let buildingLight = RGBA8(hex: 0x22253a)
    public static let cityWindows: [RGBA8] = [
        RGBA8(hex: 0xffd773),
        RGBA8(hex: 0x9cd0ff),
        RGBA8(hex: 0xffab84),
        RGBA8(hex: 0xd09cff),
    ]
    public static let lampGlowWarm = RGBA8(hex: 0xffbe66)
    public static let lampGlowAlert = RGBA8(hex: 0xffd746)
    public static let lampGlowCool = RGBA8(hex: 0x7b96c8)
    public static let shadow = RGBA8(hex: 0x0e0f18, a: 120)

    public static let rugField = RGBA8(hex: 0x4c293e)
    public static let rugTrim = RGBA8(hex: 0x2a1824)
    public static let rugAccent = RGBA8(hex: 0x7c5064)

    public static let footerBg = RGBA8(hex: 0x151722, a: 238)
    public static let footerLine = RGBA8(hex: 0x353b54)

    public static let labelRunning = RGBA8(hex: 0x56ec76)
    public static let labelRequiresAction = RGBA8(hex: 0xffd746)
    public static let labelIdle = RGBA8(hex: 0xb2b8cc)
    public static let sleepZ = RGBA8(hex: 0xb4bae0)
    public static let tooltipBg = RGBA8(hex: 0x10121c)
    public static let tooltipBorderIdle = RGBA8(hex: 0x3d4460)
    public static let tooltipText = RGBA8(hex: 0xf2f4fa)

    public static func toolGlow(_ tool: ToolKind?) -> RGBA8 {
        switch tool {
        case .edit: return RGBA8(hex: 0x64a0ff)
        case .read: return RGBA8(hex: 0x50dcf0)
        case .bash: return RGBA8(hex: 0x3de6a8) // crisp teal-emerald (keeps red strictly for errors, yellow for waiting!)
        case .task: return RGBA8(hex: 0xc88cff)
        case .search: return RGBA8(hex: 0x6ee088)
        case .other: return RGBA8(hex: 0x56ec76)
        case nil: return RGBA8(hex: 0x5c8ab8)
        }
    }

    public static func sourceHue(_ prefix: String) -> RGBA8 {
        switch prefix {
        case "cc": return RGBA8(hex: 0xc86e12)
        case "cx": return RGBA8(hex: 0x1e80c0)
        case "rx": return RGBA8(hex: 0x9c3cc0)
        case "ag": return RGBA8(hex: 0x2e9e4a)
        case "cw": return RGBA8(hex: 0x14b8b0)
        case "oc": return RGBA8(hex: 0xd83a3a)
        case "cp": return RGBA8(hex: 0xe0609c)
        default: return RGBA8(hex: 0x627ab2)
        }
    }

    public static let hairColors: [RGBA8] = [
        RGBA8(hex: 0x2a1a0e),
        RGBA8(hex: 0x6b3f20),
        RGBA8(hex: 0x9a4424),
        RGBA8(hex: 0xc8a05a),
        RGBA8(hex: 0x3b3d4a),
        RGBA8(hex: 0x8e8e9a),
        RGBA8(hex: 0x1f1924),
    ]

    public static let skinColors: [RGBA8] = [
        RGBA8(hex: 0xf4c79a),
        RGBA8(hex: 0xe8b080),
        RGBA8(hex: 0xd69464),
        RGBA8(hex: 0xb87448),
        RGBA8(hex: 0xf8d5b4),
    ]

    public static let shirtColors: [RGBA8] = [
        RGBA8(hex: 0x3a6ee0),
        RGBA8(hex: 0xc86232),
        RGBA8(hex: 0x348f6c),
        RGBA8(hex: 0x7e4eb8),
        RGBA8(hex: 0xc84e68),
        RGBA8(hex: 0x3d8fa8),
        RGBA8(hex: 0xb89634),
    ]
}

public struct SpriteFrameData: Codable, Sendable {
    public let w: Int
    public let h: Int
    public let rows: [String]
    public let marks: [String: [Int]]
}

public struct SpriteAssetData: Codable, Sendable {
    public let w: Int
    public let h: Int
    public let frames: [SpriteFrameData]
}

public struct PixtuoidSpriteBundle: Codable, Sendable {
    public let source: String
    public let version: Int
    public let palette: [String: String]
    public let ramps: [String: RampDef]
    public let hairstyles: [String]
    public let sprites: [String: SpriteAssetData]

    public struct RampDef: Codable, Sendable {
        public let of: String
        public let level: Int
    }
}

public final class PixtuoidSpritePack: @unchecked Sendable {
    public let bundle: PixtuoidSpriteBundle
    public let basePalette: [Character: RGBA8]
    public let ramps: [Character: (Character, Int)]
    public let hairstyles: [String]

    public init(bundle: PixtuoidSpriteBundle) {
        self.bundle = bundle
        var p: [Character: RGBA8] = [:]
        for (k, v) in bundle.palette {
            if let ch = k.first {
                p[ch] = RGBA8.parse(hex: v)
            }
        }
        self.basePalette = p
        var r: [Character: (Character, Int)] = [:]
        for (k, v) in bundle.ramps {
            if let ch = k.first, let target = v.of.first {
                r[ch] = (target, v.level)
            }
        }
        self.ramps = r
        self.hairstyles = bundle.hairstyles
    }

    public static func load(from url: URL) throws -> PixtuoidSpritePack {
        let data = try Data(contentsOf: url)
        let bundle = try JSONDecoder().decode(PixtuoidSpriteBundle.self, from: data)
        return PixtuoidSpritePack(bundle: bundle)
    }

    public static func loadFromBundle(_ bundle: Bundle = .main) -> PixtuoidSpritePack? {
        guard let url = bundle.url(forResource: "sprites", withExtension: "json") else {
            return nil
        }
        return try? load(from: url)
    }

    public func resolvedColor(for token: Character, overrides: [Character: RGBA8]) -> RGBA8 {
        if token == "." { return .clear }
        if let direct = overrides[token] { return direct }
        if let (baseKey, level) = ramps[token] {
            let base = overrides[baseKey] ?? basePalette[baseKey] ?? .clear
            return base.ramped(level: level)
        }
        return basePalette[token] ?? .clear
    }

    public func frame(_ spriteName: String, index: Int = 0) -> SpriteFrameData? {
        guard let sprite = bundle.sprites[spriteName], !sprite.frames.isEmpty else { return nil }
        return sprite.frames[index % sprite.frames.count]
    }
}
