import Foundation

public enum ModularSlot: String, Codable, Sendable, CaseIterable {
    case backHair
    case body
    case outfit
    case blush
    case frontHair
    case eyewear
    case hairAccessory
    case headgear
}

public enum ModularEyeStyle: String, Codable, Sendable, CaseIterable {
    case dot
    case round
    case sleepy
    case smile
    case determined
}

public struct ModularCanvas: Codable, Equatable, Sendable {
    public let w: Int
    public let h: Int
    public let eyeCenterX: Int
    public let eyeCenterY: Int
    public let chinY: Int
    public let crownY: Int
    public let eyeLeftX: Int
    public let eyeRightX: Int
}

public struct ModularRampPalette: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let label: String
    public let dark: String
    public let mid: String
    public let hi: String
}

public struct ModularSkinPalette: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let label: String
    public let shadow: String
    public let base: String
}

public struct ModularPaletteLibrary: Codable, Equatable, Sendable {
    public let hair: [ModularRampPalette]
    public let outfit: [ModularRampPalette]
    public let accent: [ModularRampPalette]
    public let skin: [ModularSkinPalette]
}

public struct ModularPartData: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let label: String
    public let slot: ModularSlot
    public let zIndex: Int
    public let tags: [String]
    public let conflictsWithTags: [String]
    public let forcesEyeStyle: String?
    public let weight: Int
    public let x: Int
    public let y: Int
    public let rows: [String]

    public func isValid(in canvas: ModularCanvas) -> Bool {
        if rows.isEmpty { return true }
        let rowWidth = rows[0].count
        guard rowWidth > 0, x >= 0, y >= 0, x + rowWidth <= canvas.w, y + rows.count <= canvas.h else {
            return false
        }
        return rows.allSatisfy { $0.count == rowWidth }
    }
}

public struct ModularPartBundle: Codable, Sendable {
    public let schemaVersion: Int
    public let packName: String
    public let license: String
    public let canvas: ModularCanvas
    public let fixedTokens: [String: String]
    public let palettes: ModularPaletteLibrary
    public let eyeStyles: [ModularEyeStyle]
    public let parts: [String: [ModularPartData]]
}

/// Serializable blueprint shared by random generation AND future custom character creation ("捏人").
public struct ModularCharacterRecipe: Codable, Equatable, Sendable {
    public var schemaVersion: Int = 1
    public var backHairId: String
    public var outfitId: String
    public var blushId: String
    public var eyeStyle: ModularEyeStyle
    public var frontHairId: String
    public var eyewearId: String
    public var hairAccessoryId: String
    public var headgearId: String
    public var hairPaletteId: String
    public var outfitPaletteId: String
    public var accentPaletteId: String
    public var skinPaletteId: String
    public var displayName: String?

    public init(
        schemaVersion: Int = 1,
        backHairId: String,
        outfitId: String,
        blushId: String,
        eyeStyle: ModularEyeStyle,
        frontHairId: String,
        eyewearId: String,
        hairAccessoryId: String,
        headgearId: String,
        hairPaletteId: String,
        outfitPaletteId: String,
        accentPaletteId: String,
        skinPaletteId: String,
        displayName: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.backHairId = backHairId
        self.outfitId = outfitId
        self.blushId = blushId
        self.eyeStyle = eyeStyle
        self.frontHairId = frontHairId
        self.eyewearId = eyewearId
        self.hairAccessoryId = hairAccessoryId
        self.headgearId = headgearId
        self.hairPaletteId = hairPaletteId
        self.outfitPaletteId = outfitPaletteId
        self.accentPaletteId = accentPaletteId
        self.skinPaletteId = skinPaletteId
        self.displayName = displayName
    }

    public var cacheKey: String {
        [
            backHairId,
            outfitId,
            blushId,
            eyeStyle.rawValue,
            frontHairId,
            eyewearId,
            hairAccessoryId,
            headgearId,
            hairPaletteId,
            outfitPaletteId,
            accentPaletteId,
            skinPaletteId,
        ].joined(separator: "-")
    }

    public var silhouetteKey: String {
        "\(backHairId)|\(frontHairId)|\(headgearId)"
    }

    /// Canonical compatibility sanitizer used by both random generation and manual editing:
    /// resolves unknown IDs, removes hair accessories blocked by headgear, and enforces glasses-safe eyes.
    public func normalized(using pack: ModularPartPack) -> ModularCharacterRecipe {
        var r = self
        r.backHairId = pack.validPartId(in: .backHair, preferred: r.backHairId)
        r.outfitId = pack.validPartId(in: .outfit, preferred: r.outfitId)
        r.blushId = pack.validPartId(in: .blush, preferred: r.blushId)
        r.frontHairId = pack.validPartId(in: .frontHair, preferred: r.frontHairId)
        r.eyewearId = pack.validPartId(in: .eyewear, preferred: r.eyewearId)
        r.headgearId = pack.validPartId(in: .headgear, preferred: r.headgearId)
        r.hairAccessoryId = pack.validPartId(in: .hairAccessory, preferred: r.hairAccessoryId)

        if let gear = pack.part(in: .headgear, id: r.headgearId),
           let acc = pack.part(in: .hairAccessory, id: r.hairAccessoryId),
           !ModularPartPack.isCompatible(part: acc, with: gear) {
            r.hairAccessoryId = pack.validPartId(in: .hairAccessory, preferred: "none")
        }

        if let eyewear = pack.part(in: .eyewear, id: r.eyewearId),
           let forced = eyewear.forcesEyeStyle,
           let forcedStyle = ModularEyeStyle(rawValue: forced) {
            r.eyeStyle = forcedStyle
        } else if !pack.eyeStyles.contains(r.eyeStyle), let fallback = pack.eyeStyles.first {
            r.eyeStyle = fallback
        }

        if !pack.palettes.hair.contains(where: { $0.id == r.hairPaletteId }),
           let first = pack.palettes.hair.first {
            r.hairPaletteId = first.id
        }
        if !pack.palettes.outfit.contains(where: { $0.id == r.outfitPaletteId }),
           let first = pack.palettes.outfit.first {
            r.outfitPaletteId = first.id
        }
        if !pack.palettes.accent.contains(where: { $0.id == r.accentPaletteId }),
           let first = pack.palettes.accent.first {
            r.accentPaletteId = first.id
        }
        if !pack.palettes.skin.contains(where: { $0.id == r.skinPaletteId }),
           let first = pack.palettes.skin.first {
            r.skinPaletteId = first.id
        }
        return r
    }
}

public final class ModularPartPack: @unchecked Sendable {
    public let schemaVersion: Int
    public let packName: String
    public let license: String
    public let canvas: ModularCanvas
    public let fixedTokens: [Character: RGBA8]
    public let palettes: ModularPaletteLibrary
    public let eyeStyles: [ModularEyeStyle]

    private let partsBySlot: [ModularSlot: [ModularPartData]]
    private let partLookup: [ModularSlot: [String: ModularPartData]]
    private let hairLookup: [String: ModularRampPalette]
    private let outfitLookup: [String: ModularRampPalette]
    private let accentLookup: [String: ModularRampPalette]
    private let skinLookup: [String: ModularSkinPalette]

    public init?(bundle: ModularPartBundle) {
        guard bundle.canvas.w > 0, bundle.canvas.h > 0,
              !bundle.palettes.hair.isEmpty,
              !bundle.palettes.outfit.isEmpty,
              !bundle.palettes.accent.isEmpty,
              !bundle.palettes.skin.isEmpty,
              !bundle.eyeStyles.isEmpty else {
            return nil
        }

        var slotLists: [ModularSlot: [ModularPartData]] = [:]
        var slotMaps: [ModularSlot: [String: ModularPartData]] = [:]
        for slot in ModularSlot.allCases {
            let valid = (bundle.parts[slot.rawValue] ?? []).filter { $0.slot == slot && $0.isValid(in: bundle.canvas) }
            slotLists[slot] = valid
            var map: [String: ModularPartData] = [:]
            for item in valid { map[item.id] = item }
            slotMaps[slot] = map
        }
        guard !(slotLists[.body] ?? []).isEmpty,
              !(slotLists[.outfit] ?? []).isEmpty,
              !(slotLists[.frontHair] ?? []).isEmpty else {
            return nil
        }

        var fixed: [Character: RGBA8] = [:]
        for (k, hex) in bundle.fixedTokens {
            if let ch = k.first {
                fixed[ch] = RGBA8.parse(hex: hex)
            }
        }

        self.schemaVersion = bundle.schemaVersion
        self.packName = bundle.packName
        self.license = bundle.license
        self.canvas = bundle.canvas
        self.fixedTokens = fixed
        self.palettes = bundle.palettes
        self.eyeStyles = bundle.eyeStyles
        self.partsBySlot = slotLists
        self.partLookup = slotMaps
        self.hairLookup = Dictionary(uniqueKeysWithValues: bundle.palettes.hair.map { ($0.id, $0) })
        self.outfitLookup = Dictionary(uniqueKeysWithValues: bundle.palettes.outfit.map { ($0.id, $0) })
        self.accentLookup = Dictionary(uniqueKeysWithValues: bundle.palettes.accent.map { ($0.id, $0) })
        self.skinLookup = Dictionary(uniqueKeysWithValues: bundle.palettes.skin.map { ($0.id, $0) })
    }

    public static func load(from url: URL) throws -> ModularPartPack? {
        let data = try Data(contentsOf: url)
        let bundle = try JSONDecoder().decode(ModularPartBundle.self, from: data)
        return ModularPartPack(bundle: bundle)
    }

    public static func loadFromBundle(_ bundle: Bundle = .main) -> ModularPartPack? {
        guard let url = bundle.url(forResource: "modular_parts", withExtension: "json") else {
            return nil
        }
        return try? load(from: url)
    }

    public func parts(in slot: ModularSlot) -> [ModularPartData] {
        partsBySlot[slot] ?? []
    }

    public func randomPool(in slot: ModularSlot) -> [ModularPartData] {
        let all = parts(in: slot)
        let weighted = all.filter { $0.weight > 0 }
        return weighted.isEmpty ? all : weighted
    }

    public func part(in slot: ModularSlot, id: String) -> ModularPartData? {
        partLookup[slot]?[id]
    }

    public func validPartId(in slot: ModularSlot, preferred: String) -> String {
        if partLookup[slot]?[preferred] != nil { return preferred }
        if partLookup[slot]?["none"] != nil { return "none" }
        return partsBySlot[slot]?.first?.id ?? "none"
    }

    public static func isCompatible(part: ModularPartData, with headgear: ModularPartData) -> Bool {
        if headgear.conflictsWithTags.isEmpty || part.tags.isEmpty {
            return true
        }
        let blocked = Set(headgear.conflictsWithTags)
        return part.tags.allSatisfy { !blocked.contains($0) }
    }

    public func tokenColors(for recipe: ModularCharacterRecipe) -> [Character: RGBA8] {
        var map = fixedTokens
        if let hp = hairLookup[recipe.hairPaletteId] ?? palettes.hair.first {
            map["h"] = RGBA8.parse(hex: hp.dark)
            map["H"] = RGBA8.parse(hex: hp.mid)
            map["l"] = RGBA8.parse(hex: hp.hi)
        }
        if let op = outfitLookup[recipe.outfitPaletteId] ?? palettes.outfit.first {
            map["c"] = RGBA8.parse(hex: op.dark)
            map["C"] = RGBA8.parse(hex: op.mid)
            map["k"] = RGBA8.parse(hex: op.hi)
        }
        if let ap = accentLookup[recipe.accentPaletteId] ?? palettes.accent.first {
            map["a"] = RGBA8.parse(hex: ap.dark)
            map["A"] = RGBA8.parse(hex: ap.mid)
            map["b"] = RGBA8.parse(hex: ap.hi)
        }
        if let sp = skinLookup[recipe.skinPaletteId] ?? palettes.skin.first {
            map["s"] = RGBA8.parse(hex: sp.shadow)
            map["S"] = RGBA8.parse(hex: sp.base)
        }
        return map
    }
}

public enum ModularRecipeGenerator {
    /// Generates one recipe using the EXACT same least-used-first picker as DLC assignment.
    /// Every unseen part / palette (`count == 0`) strictly outranks any already-used choice.
    public static func nextRecipe(
        for agentId: UInt64,
        pack: ModularPartPack,
        counts: inout [String: Int]
    ) -> ModularCharacterRecipe {
        let backHair = ChibiCharacterPack.pickLeastUsed(
            from: pack.randomPool(in: .backHair),
            id: { "backHair:\($0.id)" },
            counts: &counts,
            seed: agentId ^ 0xB001_0001
        )?.id ?? "none"

        let frontHair = ChibiCharacterPack.pickLeastUsed(
            from: pack.randomPool(in: .frontHair),
            id: { "frontHair:\($0.id)" },
            counts: &counts,
            seed: agentId ^ 0xB002_0002
        )?.id ?? "straight_bangs"

        // Balance headgear presence 50/50 via least-used bucket so half the office shows hair/accessories,
        // while every worn hat/headphone still strictly exhausts unseen options before repeating.
        let allHeadgears = pack.randomPool(in: .headgear)
        let activeHeadgears = allHeadgears.filter { $0.id != "none" }
        let headgearBucket = ChibiCharacterPack.pickLeastUsed(
            from: ["none", "active"],
            id: { "bucket:headgear:\($0)" },
            counts: &counts,
            seed: agentId ^ 0xB003_1001
        ) ?? "none"
        let headgearPart: ModularPartData?
        if headgearBucket == "active" && !activeHeadgears.isEmpty {
            headgearPart = ChibiCharacterPack.pickLeastUsed(
                from: activeHeadgears,
                id: { "headgear:\($0.id)" },
                counts: &counts,
                seed: agentId ^ 0xB003_0003
            )
        } else {
            headgearPart = pack.part(in: .headgear, id: "none")
            counts["headgear:none", default: 0] += 1
        }
        let headgearId = headgearPart?.id ?? "none"

        let allAccessories = pack.randomPool(in: .hairAccessory)
        let compatibleAccessories: [ModularPartData]
        if let gear = headgearPart {
            let filtered = allAccessories.filter { ModularPartPack.isCompatible(part: $0, with: gear) }
            compatibleAccessories = filtered.isEmpty ? allAccessories.filter { $0.id == "none" } : filtered
        } else {
            compatibleAccessories = allAccessories
        }
        let compatibleActiveAcc = compatibleAccessories.filter { $0.id != "none" }
        let hairAccessoryId: String
        if !compatibleActiveAcc.isEmpty {
            // Prefer showing cute hair accessories when compatible (especially when bare-headed).
            hairAccessoryId = ChibiCharacterPack.pickLeastUsed(
                from: compatibleActiveAcc,
                id: { "hairAccessory:\($0.id)" },
                counts: &counts,
                seed: agentId ^ 0xB004_0004
            )?.id ?? "none"
        } else {
            hairAccessoryId = "none"
            counts["hairAccessory:none", default: 0] += 1
        }

        // Balance eyewear to ~1/3 via least-used bucket so bare-eye expressions (round/smile/sleepy/determined)
        // stay lively across the Watch office, while worn glasses still exhaust unseen frames first.
        let activeEyewears = pack.randomPool(in: .eyewear).filter { $0.id != "none" }
        let eyewearBucket = ChibiCharacterPack.pickLeastUsed(
            from: ["none_a", "none_b", "active"],
            id: { "bucket:eyewear:\($0)" },
            counts: &counts,
            seed: agentId ^ 0xB005_1001
        ) ?? "none_a"
        let eyewearPart: ModularPartData?
        if eyewearBucket == "active" && !activeEyewears.isEmpty {
            eyewearPart = ChibiCharacterPack.pickLeastUsed(
                from: activeEyewears,
                id: { "eyewear:\($0.id)" },
                counts: &counts,
                seed: agentId ^ 0xB005_0005
            )
        } else {
            eyewearPart = pack.part(in: .eyewear, id: "none")
            counts["eyewear:none", default: 0] += 1
        }
        let eyewearId = eyewearPart?.id ?? "none"

        let eyeStyle: ModularEyeStyle
        if let forced = eyewearPart?.forcesEyeStyle, let forcedStyle = ModularEyeStyle(rawValue: forced) {
            eyeStyle = forcedStyle
            counts["eye:\(forcedStyle.rawValue)", default: 0] += 1
        } else {
            eyeStyle = ChibiCharacterPack.pickLeastUsed(
                from: pack.eyeStyles,
                id: { "eye:\($0.rawValue)" },
                counts: &counts,
                seed: agentId ^ 0xB006_0006
            ) ?? .dot
        }

        let outfitId = ChibiCharacterPack.pickLeastUsed(
            from: pack.randomPool(in: .outfit),
            id: { "outfit:\($0.id)" },
            counts: &counts,
            seed: agentId ^ 0xB007_0007
        )?.id ?? "crew_sweater"

        let blushId = ChibiCharacterPack.pickLeastUsed(
            from: pack.randomPool(in: .blush),
            id: { "blush:\($0.id)" },
            counts: &counts,
            seed: agentId ^ 0xB008_0008
        )?.id ?? "none"

        let hairPaletteId = ChibiCharacterPack.pickLeastUsed(
            from: pack.palettes.hair,
            id: { "pal:hair:\($0.id)" },
            counts: &counts,
            seed: agentId ^ 0xC001_0001
        )?.id ?? "chestnut"

        let outfitPaletteId = ChibiCharacterPack.pickLeastUsed(
            from: pack.palettes.outfit,
            id: { "pal:outfit:\($0.id)" },
            counts: &counts,
            seed: agentId ^ 0xC002_0002
        )?.id ?? "mint"

        let accentPaletteId = ChibiCharacterPack.pickLeastUsed(
            from: pack.palettes.accent,
            id: { "pal:accent:\($0.id)" },
            counts: &counts,
            seed: agentId ^ 0xC003_0003
        )?.id ?? "charcoal"

        let skinPaletteId = ChibiCharacterPack.pickLeastUsed(
            from: pack.palettes.skin,
            id: { "pal:skin:\($0.id)" },
            counts: &counts,
            seed: agentId ^ 0xC004_0004
        )?.id ?? "peach"

        return ModularCharacterRecipe(
            backHairId: backHair,
            outfitId: outfitId,
            blushId: blushId,
            eyeStyle: eyeStyle,
            frontHairId: frontHair,
            eyewearId: eyewearId,
            hairAccessoryId: hairAccessoryId,
            headgearId: headgearId,
            hairPaletteId: hairPaletteId,
            outfitPaletteId: outfitPaletteId,
            accentPaletteId: accentPaletteId,
            skinPaletteId: skinPaletteId
        ).normalized(using: pack)
    }

    /// Registers a manually customized recipe's parts and presence buckets into `counts`
    /// so subsequent random agents still prefer unseen choices and keep hat/glasses ratios balanced.
    public static func recordUsage(of recipe: ModularCharacterRecipe, counts: inout [String: Int]) {
        counts["backHair:\(recipe.backHairId)", default: 0] += 1
        counts["frontHair:\(recipe.frontHairId)", default: 0] += 1
        counts["headgear:\(recipe.headgearId)", default: 0] += 1
        let headgearBucketKey = (recipe.headgearId == "none") ? "bucket:headgear:none" : "bucket:headgear:active"
        counts[headgearBucketKey, default: 0] += 1
        counts["hairAccessory:\(recipe.hairAccessoryId)", default: 0] += 1
        counts["eyewear:\(recipe.eyewearId)", default: 0] += 1
        if recipe.eyewearId == "none" {
            let a = counts["bucket:eyewear:none_a", default: 0]
            let b = counts["bucket:eyewear:none_b", default: 0]
            counts[a <= b ? "bucket:eyewear:none_a" : "bucket:eyewear:none_b", default: 0] += 1
        } else {
            counts["bucket:eyewear:active", default: 0] += 1
        }
        counts["eye:\(recipe.eyeStyle.rawValue)", default: 0] += 1
        counts["outfit:\(recipe.outfitId)", default: 0] += 1
        counts["blush:\(recipe.blushId)", default: 0] += 1
        counts["pal:hair:\(recipe.hairPaletteId)", default: 0] += 1
        counts["pal:outfit:\(recipe.outfitPaletteId)", default: 0] += 1
        counts["pal:accent:\(recipe.accentPaletteId)", default: 0] += 1
        counts["pal:skin:\(recipe.skinPaletteId)", default: 0] += 1
    }
}

public enum AssignedAvatar: Sendable {
    case dlc(ChibiCharacterData)
    case modular(ModularCharacterRecipe)
    case legacyBase(ChibiCharacterData)

    public var isDLC: Bool {
        if case .dlc = self { return true }
        return false
    }
}
