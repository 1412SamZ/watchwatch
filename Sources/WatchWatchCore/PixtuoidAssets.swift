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

public struct ChibiRoleTokens: Codable, Sendable {
    public let hairDark: [String]
    public let hairMid: [String]
    public let hairHi: [String]
    public let sweater: [String]
    public let skin: [String]
}

public struct ChibiHeadgearAnchor: Codable, Sendable {
    public let enabled: Bool
    public let leftX: Int
    public let rightX: Int
    public let archY: Int
    public let earY: Int
}

public enum ChibiEyeStyle: String, Codable, Sendable, CaseIterable {
    case dot     // 细竖豆豆眼 | |
    case round   // 圆润小豆眼 ▪ ▪
    case sleepy  // 微困半眯眼 ┬ ┬
    case smile   // 极简弯笑眼 ◠ ◠
}

public enum ChibiHeadgearStyle: String, Codable, Sendable, CaseIterable {
    case none
    case studio
    case catEars
}

public struct ChibiPalettePresets: Sendable {
    public static let hairRamps: [(RGBA8, RGBA8, RGBA8)] = [
        (RGBA8(hex: 0x512d31), RGBA8(hex: 0x8c5247), RGBA8(hex: 0xa66758)), // chestnut
        (RGBA8(hex: 0x42283a), RGBA8(hex: 0x674054), RGBA8(hex: 0x815267)), // plum
        (RGBA8(hex: 0x2f2c3a), RGBA8(hex: 0x484556), RGBA8(hex: 0x5e5b6e)), // charcoal
        (RGBA8(hex: 0x5c4338), RGBA8(hex: 0x94705c), RGBA8(hex: 0xb08b72)), // milktea
        (RGBA8(hex: 0x343f56), RGBA8(hex: 0x4d617f), RGBA8(hex: 0x687e9e)), // slate
        (RGBA8(hex: 0x663d49), RGBA8(hex: 0x9e6574), RGBA8(hex: 0xbd8390)), // sakura
    ]

    public static let sweaters: [RGBA8] = [
        RGBA8(hex: 0x9eb59c), // mint
        RGBA8(hex: 0x788ba6), // slate
        RGBA8(hex: 0xe59f7e), // apricot
        RGBA8(hex: 0x9b8db5), // lilac
        RGBA8(hex: 0xc7beb2), // oat
        RGBA8(hex: 0x7ba09c), // sage
    ]

    public static let skins: [RGBA8] = [
        RGBA8(hex: 0xfcd8bf), // peach
        RGBA8(hex: 0xf8e2d0), // cream
        RGBA8(hex: 0xecc3a1), // wheat
    ]

    public static let gearPalettes: [(RGBA8, RGBA8, RGBA8)] = [
        (RGBA8(hex: 0x302b3c), RGBA8(hex: 0x4a445c), RGBA8(hex: 0x6c6480)), // charcoal
        (RGBA8(hex: 0x948a82), RGBA8(hex: 0xc4bcb2), RGBA8(hex: 0xe8e0d6)), // cream
        (RGBA8(hex: 0x6c4252), RGBA8(hex: 0x9c6276), RGBA8(hex: 0xcc94a6)), // sakura
        (RGBA8(hex: 0x364862), RGBA8(hex: 0x546c8c), RGBA8(hex: 0x7e9abc)), // slate
        (RGBA8(hex: 0x385850), RGBA8(hex: 0x588276), RGBA8(hex: 0x84b0a2)), // mint
    ]
}

public struct ChibiLook: Equatable, Sendable {
    public let hairIndex: Int
    public let sweaterIndex: Int
    public let skinIndex: Int
    public let eyeStyle: ChibiEyeStyle
    public let headgear: ChibiHeadgearStyle
    public let gearPaletteIndex: Int

    public var cacheKey: String {
        "\(hairIndex)-\(sweaterIndex)-\(skinIndex)-\(eyeStyle.rawValue)-\(headgear.rawValue)-\(gearPaletteIndex)"
    }

    /// Deterministic per-agent procedural mix-and-match look (same agent stays the same companion!).
    public static func resolve(for agentId: UInt64, character: ChibiCharacterData) -> ChibiLook {
        if character.isDLC {
            return ChibiLook(hairIndex: 0, sweaterIndex: 0, skinIndex: 0, eyeStyle: .dot, headgear: .none, gearPaletteIndex: 0)
        }
        // SplitMix64 hash so sequential IDs still scatter evenly across hair/sweater/eyes/headgear.
        var z = agentId &+ 0x9e3779b97f4a7c15
        z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        z = z ^ (z >> 31)

        let hairIdx = Int(z % UInt64(ChibiPalettePresets.hairRamps.count))
        let sweaterIdx = Int((z >> 8) % UInt64(ChibiPalettePresets.sweaters.count))
        let skinIdx = Int((z >> 16) % UInt64(ChibiPalettePresets.skins.count))
        // Hard rule (art-rubric): glasses interior is 5x5 -> lock strictly to thin 1x3 `.dot` eyes!
        let eyeStyle: ChibiEyeStyle = (character.id == "glasses")
            ? .dot
            : ChibiEyeStyle.allCases[Int((z >> 24) % UInt64(ChibiEyeStyle.allCases.count))]

        let headgear: ChibiHeadgearStyle
        if character.headgear?.enabled == true {
            let roll = Int((z >> 32) % 10)
            if roll < 4 { headgear = .none }
            else if roll < 7 { headgear = .studio }
            else { headgear = .catEars }
        } else {
            headgear = .none
        }
        let gearIdx = Int((z >> 40) % UInt64(ChibiPalettePresets.gearPalettes.count))
        return ChibiLook(
            hairIndex: hairIdx,
            sweaterIndex: sweaterIdx,
            skinIndex: skinIdx,
            eyeStyle: eyeStyle,
            headgear: headgear,
            gearPaletteIndex: gearIdx
        )
    }
}

public struct ChibiCharacterData: Codable, Sendable, Identifiable {
    public let id: String
    public let displayName: String?
    public let tagline: String?
    public let w: Int
    public let h: Int
    public let eyeCenterX: Int
    public let eyeCenterY: Int
    public let chinY: Int
    public let crownY: Int
    public let isDLC: Bool
    public let providerHints: [String]
    public let matchKeywords: [String]
    public let palette: [String: String]
    public let eyeToken: String
    public let leftEyeHex: String?
    public let rightEyeHex: String?
    public let workingEyes: [[Int]]
    public let waitingEyes: [[Int]]
    public let idleEyes: [[Int]]
    public let rows: [String]
    public let roleTokens: ChibiRoleTokens?
    public let headgear: ChibiHeadgearAnchor?
    /// Optional pack/group label populated dynamically from the bundle's `packName` at load time.
    public let packGroup: String?

    public var isValidGrid: Bool {
        w > 0 && h > 0 && rows.count == h && rows.allSatisfy { $0.count == w }
    }

    public var resolvedTitle: String { displayName ?? id }

    public func withPackGroup(_ group: String) -> ChibiCharacterData {
        ChibiCharacterData(
            id: id,
            displayName: displayName,
            tagline: tagline,
            w: w,
            h: h,
            eyeCenterX: eyeCenterX,
            eyeCenterY: eyeCenterY,
            chinY: chinY,
            crownY: crownY,
            isDLC: isDLC,
            providerHints: providerHints,
            matchKeywords: matchKeywords,
            palette: palette,
            eyeToken: eyeToken,
            leftEyeHex: leftEyeHex,
            rightEyeHex: rightEyeHex,
            workingEyes: workingEyes,
            waitingEyes: waitingEyes,
            idleEyes: idleEyes,
            rows: rows,
            roleTokens: roleTokens,
            headgear: headgear,
            packGroup: group
        )
    }

    public init(
        id: String,
        displayName: String? = nil,
        tagline: String? = nil,
        w: Int,
        h: Int,
        eyeCenterX: Int,
        eyeCenterY: Int,
        chinY: Int,
        crownY: Int,
        isDLC: Bool,
        providerHints: [String],
        matchKeywords: [String],
        palette: [String: String],
        eyeToken: String,
        leftEyeHex: String? = nil,
        rightEyeHex: String? = nil,
        workingEyes: [[Int]],
        waitingEyes: [[Int]],
        idleEyes: [[Int]],
        rows: [String],
        roleTokens: ChibiRoleTokens? = nil,
        headgear: ChibiHeadgearAnchor? = nil,
        packGroup: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.tagline = tagline
        self.w = w
        self.h = h
        self.eyeCenterX = eyeCenterX
        self.eyeCenterY = eyeCenterY
        self.chinY = chinY
        self.crownY = crownY
        self.isDLC = isDLC
        self.providerHints = providerHints
        self.matchKeywords = matchKeywords
        self.palette = palette
        self.eyeToken = eyeToken
        self.leftEyeHex = leftEyeHex
        self.rightEyeHex = rightEyeHex
        self.workingEyes = workingEyes
        self.waitingEyes = waitingEyes
        self.idleEyes = idleEyes
        self.rows = rows
        self.roleTokens = roleTokens
        self.headgear = headgear
        self.packGroup = packGroup
    }
}

public struct ChibiCharacterBundle: Codable, Sendable {
    public let schemaVersion: Int
    public let packName: String
    public let license: String
    public let characters: [ChibiCharacterData]
}

public final class ChibiCharacterPack: @unchecked Sendable {
    public let baseCharacters: [ChibiCharacterData]
    public let dlcCharacters: [ChibiCharacterData]

    public var allCharacters: [ChibiCharacterData] {
        baseCharacters + dlcCharacters
    }

    public init(baseCharacters: [ChibiCharacterData], dlcCharacters: [ChibiCharacterData] = []) {
        self.baseCharacters = baseCharacters.filter { !$0.isDLC && $0.isValidGrid }
        self.dlcCharacters = dlcCharacters.filter { $0.isDLC && $0.isValidGrid }
    }

    public static func load(baseURL: URL, dlcURLs: [URL] = []) throws -> ChibiCharacterPack {
        let decoder = JSONDecoder()
        let baseData = try Data(contentsOf: baseURL)
        let baseBundle = try decoder.decode(ChibiCharacterBundle.self, from: baseData)
        var dlcs: [ChibiCharacterData] = []
        var seenDLCIds: Set<String> = []
        for url in dlcURLs {
            if let data = try? Data(contentsOf: url),
               let bundle = try? decoder.decode(ChibiCharacterBundle.self, from: data),
               bundle.schemaVersion == 1 {
                for ch in bundle.characters where ch.isDLC && ch.isValidGrid && seenDLCIds.insert(ch.id).inserted {
                    dlcs.append(ch.packGroup == nil ? ch.withPackGroup(bundle.packName) : ch)
                }
            }
        }
        return ChibiCharacterPack(
            baseCharacters: baseBundle.characters,
            dlcCharacters: dlcs
        )
    }

    public static func loadFromBundle(_ bundle: Bundle = .main) -> ChibiCharacterPack? {
        guard let baseURL = bundle.url(forResource: "characters", withExtension: "json") else {
            return nil
        }
        let extraJSONs = (bundle.urls(forResourcesWithExtension: "json", subdirectory: nil) ?? [])
            .filter { url in
                let name = url.lastPathComponent
                return name != "sprites.json" && name != "characters.json" && name != "modular_parts.json"
            }
            .sorted { a, b in
                // Prefer the unified showcase pack first so ids stay deterministic.
                if a.lastPathComponent == "ai_girls_showcase.json" { return true }
                if b.lastPathComponent == "ai_girls_showcase.json" { return false }
                return a.lastPathComponent < b.lastPathComponent
            }
        return try? load(baseURL: baseURL, dlcURLs: extraJSONs)
    }

    /// Loads the bundled DLC figurine showcase pack (`ai_girls_showcase.json`).
    /// Base/modular original characters NEVER enter the figurine showcase.
    public static func loadShowcaseFromBundle(_ bundle: Bundle = .main) -> [ChibiCharacterData] {
        if let url = bundle.url(forResource: "ai_girls_showcase", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(ChibiCharacterBundle.self, from: data) {
            let valid = decoded.characters
                .filter { $0.isDLC && $0.isValidGrid }
                .map { $0.packGroup == nil ? $0.withPackGroup(decoded.packName) : $0 }
            if !valid.isEmpty {
                return valid
            }
        }
        return loadFromBundle(bundle)?.dlcCharacters ?? []
    }

    public static func splitMix64(_ value: UInt64) -> UInt64 {
        var z = value &+ 0x9e3779b97f4a7c15
        z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        return z ^ (z >> 31)
    }

    /// Unified least-used-first deterministic random picker shared by DLCs, legacy base chars, and modular parts.
    /// Candidates with count 0 (unseen) always outrank seen candidates; ties break uniformly via SplitMix64.
    public static func pickLeastUsed<T>(
        from candidates: [T],
        id: (T) -> String,
        counts: inout [String: Int],
        seed: UInt64
    ) -> T? {
        guard !candidates.isEmpty else { return nil }
        var minCount = Int.max
        for item in candidates {
            let c = counts[id(item), default: 0]
            if c < minCount { minCount = c }
        }
        let tier = candidates.filter { counts[id($0), default: 0] == minCount }
        let pick = tier[Int(splitMix64(seed) % UInt64(tier.count))]
        counts[id(pick), default: 0] += 1
        return pick
    }

    private static func stableIdHash(_ text: String) -> UInt64 {
        var h: UInt64 = 14695981039346656037
        for byte in text.utf8 {
            h ^= UInt64(byte)
            h = h &* 1099511628211
        }
        return splitMix64(h)
    }

    private static func matchesDLC(_ agent: AgentSnapshot, dlc: ChibiCharacterData) -> Bool {
        let prefix = agent.sourcePrefix.lowercased()
        let sourceLower = agent.source.lowercased()
        let sourceTokens = Set(sourceLower.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        let haystack = "\(sourceLower) \(agent.deskTitle) \(agent.cwdBasename ?? "")".lowercased()
        for rawKw in dlc.matchKeywords {
            let kw = rawKw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if kw.isEmpty { continue }
            if kw.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) && kw.count <= 2 {
                // Short provider prefixes (`cc`, `cx`, `ag`) match exact sourcePrefix/tokens only,
                // preventing false positives like "image-generator" matching "ag".
                if prefix == kw || sourceTokens.contains(kw) {
                    return true
                }
            } else if haystack.contains(kw) {
                return true
            }
        }
        return false
    }

    /// Assigns DLC and original base characters to agents.
    /// - Pass 1 (exact model/keyword match): every agent matching an enabled DLC's keywords gets that DLC.
    /// - Pass 2 (`allowDLCForUnmatched == true`): remaining enabled DLCs join the random pool for unmatched
    ///   agents with equal priority among themselves and strictly higher priority than original base characters.
    /// Assigns DLC, modular layered, or legacy base characters to agents.
    /// - Agents are iterated in arrival order (`createdMs` asc, `id` asc) so older agents stay stable within each pass.
    /// - `allowDLCForUnmatched == false`: Pass 1 forces exact provider/keyword matches using `pickLeastUsed`.
    /// - `allowDLCForUnmatched == true`: Pass 1 is skipped; ALL enabled DLCs enter Pass 2's equal-priority random pool
    ///   (`count == 0`, max 1 seat per DLC, ahead of modular/base characters), preventing single-model offices from cloning one DLC.
    /// - Pass 3: honors optional `customRecipes[agent.id]` (future 捏人), else generates a modular layered recipe via `pickLeastUsed`,
    ///   else falls back to legacy `baseCharacters` via `pickLeastUsed`.
    /// - `seedOverrides`: optional per-agent appearance seeds (used when a previously retired agent returns with a fresh identity).
    public static func assignAvatars(
        for agents: [AgentSnapshot],
        baseCharacters: [ChibiCharacterData],
        dlcCharacters: [ChibiCharacterData],
        enabledDLCIds: Set<String> = [],
        allowDLCForUnmatched: Bool = false,
        extraDLCs: [ChibiCharacterData] = [],
        modularPack: ModularPartPack? = nil,
        customRecipes: [UInt64: ModularCharacterRecipe] = [:],
        seedOverrides: [UInt64: UInt64] = [:],
        pinnedDLCId: String? = nil
    ) -> [AssignedAvatar?] {
        guard !agents.isEmpty else { return [] }
        var assigned: [AssignedAvatar?] = Array(repeating: nil, count: agents.count)

        let arrivalOrder = agents.indices.sorted { a, b in
            let ca = agents[a].createdMs
            let cb = agents[b].createdMs
            if ca != cb { return ca < cb }
            if agents[a].id != agents[b].id { return agents[a].id < agents[b].id }
            return a < b
        }

        var seenIds: Set<String> = []
        let allValidDLCs = (dlcCharacters + extraDLCs).filter { ch in
            ch.isDLC && ch.isValidGrid && seenIds.insert(ch.id).inserted
        }
        let enabledDLCs = allValidDLCs.filter { enabledDLCIds.contains($0.id) }

        var dlcCounts: [String: Int] = [:]

        // Pass 0: optional protagonist pin locks Desk 0 (index 0) cleanly ahead of auto-matching.
        if let pinnedDLCId, let pinned = allValidDLCs.first(where: { $0.id == pinnedDLCId }) {
            assigned[0] = .dlc(pinned)
            dlcCounts[pinned.id, default: 0] += 1
        }

        // Pass 1: exact provider/keyword match ONLY in forced-match mode (`allowDLCForUnmatched == false`).
        // When `allowDLCForUnmatched == true`, enabled DLCs act strictly as equal random-pool characters (max 1 seat
        // per DLC via Pass 2) instead of force-cloning onto every matching-model desk.
        if !allowDLCForUnmatched && !enabledDLCs.isEmpty {
            for idx in arrivalOrder where assigned[idx] == nil {
                let agent = agents[idx]
                let seedId = seedOverrides[agent.id] ?? agent.id
                let matches = enabledDLCs.filter { matchesDLC(agent, dlc: $0) }
                if let pick = pickLeastUsed(
                    from: matches,
                    id: { $0.id },
                    counts: &dlcCounts,
                    seed: seedId ^ 0xD1C0_0001
                ) {
                    assigned[idx] = .dlc(pick)
                }
            }
        }

        // Pass 2: optional high-priority equal pool for unused enabled DLCs (`count == 0`) on unmatched agents.
        if allowDLCForUnmatched && !enabledDLCs.isEmpty {
            for idx in arrivalOrder where assigned[idx] == nil {
                let unusedDLCs = enabledDLCs.filter { dlcCounts[$0.id, default: 0] == 0 }
                guard !unusedDLCs.isEmpty else { break }
                let seedId = seedOverrides[agents[idx].id] ?? agents[idx].id
                let seed = seedId ^ stableIdHash("unmatched-dlc-pool")
                if let pick = pickLeastUsed(
                    from: unusedDLCs,
                    id: { $0.id },
                    counts: &dlcCounts,
                    seed: seed
                ) {
                    assigned[idx] = .dlc(pick)
                }
            }
        }

        // Pass 3: future custom recipe hook -> modular layered assembly -> legacy base fallback (all least-used first).
        var modularCounts: [String: Int] = [:]
        if let modPack = modularPack {
            // Seed counts with any manually customized recipes first so random arrivals avoid clashing with them.
            for idx in arrivalOrder where assigned[idx] == nil {
                let agentId = agents[idx].id
                if let custom = customRecipes[agentId] {
                    let normalized = custom.normalized(using: modPack)
                    ModularRecipeGenerator.recordUsage(of: normalized, counts: &modularCounts)
                    assigned[idx] = .modular(normalized)
                }
            }
            for idx in arrivalOrder where assigned[idx] == nil {
                let seedId = seedOverrides[agents[idx].id] ?? agents[idx].id
                let recipe = ModularRecipeGenerator.nextRecipe(
                    for: seedId,
                    pack: modPack,
                    counts: &modularCounts
                )
                assigned[idx] = .modular(recipe)
            }
            return assigned
        }

        guard !baseCharacters.isEmpty else { return assigned }
        var baseCounts: [String: Int] = [:]
        for idx in arrivalOrder where assigned[idx] == nil {
            let seedId = seedOverrides[agents[idx].id] ?? agents[idx].id
            if let pick = pickLeastUsed(
                from: baseCharacters,
                id: { $0.id },
                counts: &baseCounts,
                seed: seedId ^ 0xBA5E_0001
            ) {
                assigned[idx] = .legacyBase(pick)
            }
        }
        return assigned
    }

    public func assignAvatars(
        for agents: [AgentSnapshot],
        enabledDLCIds: Set<String> = [],
        allowDLCForUnmatched: Bool = false,
        extraDLCs: [ChibiCharacterData] = [],
        modularPack: ModularPartPack? = nil,
        customRecipes: [UInt64: ModularCharacterRecipe] = [:],
        seedOverrides: [UInt64: UInt64] = [:]
    ) -> [AssignedAvatar?] {
        Self.assignAvatars(
            for: agents,
            baseCharacters: baseCharacters,
            dlcCharacters: dlcCharacters,
            enabledDLCIds: enabledDLCIds,
            allowDLCForUnmatched: allowDLCForUnmatched,
            extraDLCs: extraDLCs,
            modularPack: modularPack,
            customRecipes: customRecipes,
            seedOverrides: seedOverrides
        )
    }

    /// Backwards-compatible character-only assignment sharing the exact unified least-used-first algorithm.
    public func assignCharacters(
        for agents: [AgentSnapshot],
        enabledDLCIds: Set<String> = [],
        allowDLCForUnmatched: Bool = false,
        extraDLCs: [ChibiCharacterData] = []
    ) -> [ChibiCharacterData?] {
        assignAvatars(
            for: agents,
            enabledDLCIds: enabledDLCIds,
            allowDLCForUnmatched: allowDLCForUnmatched,
            extraDLCs: extraDLCs,
            modularPack: nil
        ).map { avatar in
            switch avatar {
            case .dlc(let ch), .legacyBase(let ch): return ch
            case .modular, .none: return nil
            }
        }
    }
}
