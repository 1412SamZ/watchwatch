#!/usr/bin/env python3
"""
Deterministic native Xcode project generator for WatchWatch (no xcodegen required).
Produces WatchWatch.xcodeproj with:
  - WatchWatchiOS   (iOS thin relay node, embeds WatchWatchWatch)
  - WatchWatchWatch (watchOS primary pixel-office display, zero keys/network)
"""
import argparse
import hashlib
import pathlib
import re
import sys

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
OUT_DIR = REPO_ROOT / "WatchWatch.xcodeproj"


def uid(label: str) -> str:
    return hashlib.md5(f"watchwatch:{label}".encode("utf-8")).hexdigest()[:24].upper()


def q(val: str) -> str:
    if val and (val.isalnum() or all(c.isalnum() or c in "_./" for c in val)):
        return val
    return '"' + val.replace("\\", "\\\\").replace('"', '\\"') + '"'


def validate_bundle_prefix(prefix: str) -> str:
    cleaned = prefix.strip().rstrip(".")
    if not re.fullmatch(r"[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+", cleaned):
        raise SystemExit(f"ERROR: invalid --bundle-prefix '{prefix}' (expected reverse-DNS like com.yourname.watchwatch)")
    return cleaned


def main():
    parser = argparse.ArgumentParser(description="Generate WatchWatch.xcodeproj (iOS relay + watchOS display).")
    parser.add_argument("--team-id", default=None, help="Apple Developer Team ID (switches both targets to Automatic signing for real devices)")
    parser.add_argument("--bundle-prefix", default="com.local.watchwatch", help="Base Bundle ID prefix (Watch uses <prefix>.watchkitapp)")
    parser.add_argument("--version", default="1.0.0", help="Marketing version (CFBundleShortVersionString)")
    parser.add_argument("--build", default="1", help="Build number (CFBundleVersion)")
    parser.add_argument("--app-group", default="", help="Optional App Group ID for live Watch complication snapshot sharing (requires paid developer entitlement)")
    parser.add_argument("--no-widget", action="store_true", help="Skip embedding WatchWatchWidget extension (useful when sideloading without a .widget provisioning profile)")
    args = parser.parse_args()

    bundle_prefix = validate_bundle_prefix(args.bundle_prefix)
    marketing_version = args.version.strip()
    build_number = args.build.strip()
    app_group_id = args.app_group.strip()
    include_widget = not args.no_widget
    if not re.fullmatch(r"\d+(\.\d+){1,2}", marketing_version):
        raise SystemExit(f"ERROR: invalid --version '{marketing_version}' (expected e.g. 1.0.0)")
    if not re.fullmatch(r"\d+", build_number):
        raise SystemExit(f"ERROR: invalid --build '{build_number}' (expected positive integer)")
    ios_bundle_id = bundle_prefix
    watch_bundle_id = f"{bundle_prefix}.watchkitapp"
    widget_bundle_id = f"{watch_bundle_id}.widget"
    team_id = args.team_id.strip() if args.team_id else None
    if args.team_id is not None and not team_id:
        raise SystemExit("ERROR: --team-id cannot be empty")
    if team_id and bundle_prefix == "com.local.watchwatch":
        print("WARN: --team-id is set with default bundle prefix 'com.local.watchwatch'; Apple may reject non-unique IDs. Prefer --bundle-prefix com.<yourname>.watchwatch.", file=sys.stderr)

    core_files = sorted(
        f for f in (REPO_ROOT / "Sources" / "WatchWatchCore").glob("*.swift")
        if f.name != "LocalAgentScanner.swift"
    )
    watch_excluded_core = {"RelayEndpointPlan.swift"}
    widget_included_core = {"Protocol.swift", "WidgetSnapshot.swift"}
    ios_files = sorted((REPO_ROOT / "WatchWatchApp" / "iOS").glob("*.swift"))
    watch_files = sorted((REPO_ROOT / "WatchWatchApp" / "Watch").glob("*.swift"))
    widget_files = sorted((REPO_ROOT / "WatchWatchApp" / "Widget").glob("*.swift"))
    sprite_json = REPO_ROOT / "Assets" / "PixtuoidSprites" / "sprites.json"
    sprite_license = REPO_ROOT / "Assets" / "PixtuoidSprites" / "LICENSE-pixtuoid-MIT"
    chibi_json = REPO_ROOT / "Assets" / "ChibiSprites" / "characters.json"
    modular_json = REPO_ROOT / "Assets" / "ChibiSprites" / "modular_parts.json"
    dlc_dir = REPO_ROOT / "Assets" / "ChibiDLC"
    dlc_showcase = dlc_dir / "ai_girls_showcase.json"
    dlc_jsons = sorted(dlc_dir.glob("*.json")) if dlc_dir.is_dir() else []

    assert core_files, "No core files"
    assert ios_files, "No iOS files"
    assert watch_files, "No watch files"
    assert sprite_json.is_file(), "Run scripts/build-sprites.py first"
    assert chibi_json.is_file(), "Run scripts/build-chibi-sprites.py first"
    assert modular_json.is_file(), "Run scripts/build-modular-parts.py first"
    assert dlc_showcase.is_file(), "Missing Assets/ChibiDLC/ai_girls_showcase.json (unified 16-DLC pack)"

    objects = []

    def add_obj(key: str, body: str):
        objects.append(f"\t\t{uid(key)} = {{{body}}};")

    # File references
    file_refs = {}

    def register_file(key: str, path_from_root: str, file_type: str, name: str = None):
        ref_id = uid(f"fref:{key}")
        file_refs[key] = ref_id
        name_part = f" name = {q(name)};" if name else ""
        add_obj(
            f"fref:{key}",
            f"isa = PBXFileReference; lastKnownFileType = {file_type};{name_part} path = {q(path_from_root)}; sourceTree = \"<group>\";",
        )
        return ref_id

    ios_src_refs = []
    watch_src_refs = []
    widget_src_refs = []
    core_refs = []

    for f in core_files:
        rel = str(f.relative_to(REPO_ROOT))
        r = register_file(f"core:{f.name}", rel, "sourcecode.swift", f.name)
        core_refs.append((f.name, r))
    for f in ios_files:
        rel = str(f.relative_to(REPO_ROOT))
        r = register_file(f"ios:{f.name}", rel, "sourcecode.swift", f.name)
        ios_src_refs.append((f.name, r))
    for f in watch_files:
        rel = str(f.relative_to(REPO_ROOT))
        r = register_file(f"watch:{f.name}", rel, "sourcecode.swift", f.name)
        watch_src_refs.append((f.name, r))
    for f in widget_files:
        rel = str(f.relative_to(REPO_ROOT))
        r = register_file(f"widget:{f.name}", rel, "sourcecode.swift", f.name)
        widget_src_refs.append((f.name, r))

    ios_plist_ref = register_file("ios:Info.plist", "WatchWatchApp/iOS/Info.plist", "text.plist.xml", "Info.plist")
    ios_assets_ref = register_file("ios:Assets.xcassets", "WatchWatchApp/iOS/Assets.xcassets", "folder.assetcatalog", "Assets.xcassets")
    ios_privacy_ref = register_file("ios:PrivacyInfo.xcprivacy", "WatchWatchApp/iOS/PrivacyInfo.xcprivacy", "text.plist.xml", "PrivacyInfo.xcprivacy")
    watch_plist_ref = register_file("watch:Info.plist", "WatchWatchApp/Watch/Info.plist", "text.plist.xml", "Info.plist")
    watch_assets_ref = register_file("watch:Assets.xcassets", "WatchWatchApp/Watch/Assets.xcassets", "folder.assetcatalog", "Assets.xcassets")
    watch_privacy_ref = register_file("watch:PrivacyInfo.xcprivacy", "WatchWatchApp/Watch/PrivacyInfo.xcprivacy", "text.plist.xml", "PrivacyInfo.xcprivacy")
    widget_plist_ref = register_file("widget:Info.plist", "WatchWatchApp/Widget/Info.plist", "text.plist.xml", "Info.plist")
    widget_privacy_ref = register_file("widget:PrivacyInfo.xcprivacy", "WatchWatchApp/Widget/PrivacyInfo.xcprivacy", "text.plist.xml", "PrivacyInfo.xcprivacy")
    sprite_json_ref = register_file("res:sprites.json", "Assets/PixtuoidSprites/sprites.json", "text.json", "sprites.json")
    sprite_lic_ref = register_file("res:LICENSE-pixtuoid-MIT", "Assets/PixtuoidSprites/LICENSE-pixtuoid-MIT", "text", "LICENSE-pixtuoid-MIT")
    chibi_json_ref = register_file("res:characters.json", "Assets/ChibiSprites/characters.json", "text.json", "characters.json")
    modular_json_ref = register_file("res:modular_parts.json", "Assets/ChibiSprites/modular_parts.json", "text.json", "modular_parts.json")
    dlc_refs = [
        (p.name, register_file(f"res:dlc:{p.name}", str(p.relative_to(REPO_ROOT)), "text.json", p.name))
        for p in dlc_jsons
    ]

    # Product references
    ios_prod_ref = uid("prod:WatchWatchiOS.app")
    watch_prod_ref = uid("prod:WatchWatchWatch.app")
    widget_prod_ref = uid("prod:WatchWatchWidget.appex")
    add_obj(
        "prod:WatchWatchiOS.app",
        'isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = WatchWatchiOS.app; sourceTree = BUILT_PRODUCTS_DIR;',
    )
    add_obj(
        "prod:WatchWatchWatch.app",
        'isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = WatchWatchWatch.app; sourceTree = BUILT_PRODUCTS_DIR;',
    )
    add_obj(
        "prod:WatchWatchWidget.appex",
        'isa = PBXFileReference; explicitFileType = "wrapper.app-extension"; includeInIndex = 0; path = WatchWatchWidget.appex; sourceTree = BUILT_PRODUCTS_DIR;',
    )

    # Build files
    def build_file(bf_key: str, ref_id: str, settings: str = "") -> str:
        s = f" settings = {{{settings}}};" if settings else ""
        add_obj(f"bf:{bf_key}", f"isa = PBXBuildFile; fileRef = {ref_id};{s}")
        return uid(f"bf:{bf_key}")

    ios_sources_bf = [build_file(f"ios:core:{n}", r) for n, r in core_refs] + [build_file(f"ios:src:{n}", r) for n, r in ios_src_refs]
    watch_sources_bf = [build_file(f"watch:core:{n}", r) for n, r in core_refs if n not in watch_excluded_core] + [build_file(f"watch:src:{n}", r) for n, r in watch_src_refs]
    widget_sources_bf = [build_file(f"widget:core:{n}", r) for n, r in core_refs if n in widget_included_core] + [build_file(f"widget:src:{n}", r) for n, r in widget_src_refs]
    ios_res_bf = [
        build_file("ios:res:assets", ios_assets_ref),
        build_file("ios:res:privacy", ios_privacy_ref),
    ]
    watch_res_bf = [
        build_file("watch:res:assets", watch_assets_ref),
        build_file("watch:res:privacy", watch_privacy_ref),
        build_file("watch:res:sprites", sprite_json_ref),
        build_file("watch:res:license", sprite_lic_ref),
        build_file("watch:res:chibi", chibi_json_ref),
        build_file("watch:res:modular", modular_json_ref),
    ] + [build_file(f"watch:res:dlc:{n}", r) for n, r in dlc_refs]
    widget_res_bf = [build_file("widget:res:privacy", widget_privacy_ref)]
    embed_watch_bf = build_file("ios:embed:watch", watch_prod_ref, "ATTRIBUTES = (RemoveHeadersOnCopy, );")
    embed_widget_bf = build_file("watch:embed:widget", widget_prod_ref, "ATTRIBUTES = (RemoveHeadersOnCopy, );")

    # Build phases
    add_obj("phase:ios:sources", f"isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({', '.join(ios_sources_bf)}, ); runOnlyForDeploymentPostprocessing = 0;")
    add_obj("phase:ios:frameworks", "isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0;")
    add_obj("phase:ios:resources", f"isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = ({', '.join(ios_res_bf)}, ); runOnlyForDeploymentPostprocessing = 0;")
    add_obj(
        "phase:ios:embedWatch",
        f'isa = PBXCopyFilesBuildPhase; buildActionMask = 2147483647; dstPath = "$(CONTENTS_FOLDER_PATH)/Watch"; dstSubfolderSpec = 16; files = ({embed_watch_bf}, ); name = "Embed Watch Content"; runOnlyForDeploymentPostprocessing = 0;',
    )

    add_obj("phase:watch:sources", f"isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({', '.join(watch_sources_bf)}, ); runOnlyForDeploymentPostprocessing = 0;")
    add_obj("phase:watch:frameworks", "isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0;")
    add_obj("phase:watch:resources", f"isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = ({', '.join(watch_res_bf)}, ); runOnlyForDeploymentPostprocessing = 0;")
    add_obj(
        "phase:watch:embedWidget",
        f'isa = PBXCopyFilesBuildPhase; buildActionMask = 2147483647; dstPath = ""; dstSubfolderSpec = 13; files = ({embed_widget_bf}, ); name = "Embed Foundation Extensions"; runOnlyForDeploymentPostprocessing = 0;',
    )

    add_obj("phase:widget:sources", f"isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({', '.join(widget_sources_bf)}, ); runOnlyForDeploymentPostprocessing = 0;")
    add_obj("phase:widget:frameworks", "isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0;")
    add_obj("phase:widget:resources", f"isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = ({', '.join(widget_res_bf)}, ); runOnlyForDeploymentPostprocessing = 0;")

    # Target dependencies (iOS -> Watch -> Widget)
    add_obj(
        "proxy:watch",
        f'isa = PBXContainerItemProxy; containerPortal = {uid("project")}; proxyType = 1; remoteGlobalIDString = {uid("target:watch")}; remoteInfo = WatchWatchWatch;',
    )
    add_obj(
        "dep:watch",
        f'isa = PBXTargetDependency; target = {uid("target:watch")}; targetProxy = {uid("proxy:watch")};',
    )
    add_obj(
        "proxy:widget",
        f'isa = PBXContainerItemProxy; containerPortal = {uid("project")}; proxyType = 1; remoteGlobalIDString = {uid("target:widget")}; remoteInfo = WatchWatchWidget;',
    )
    add_obj(
        "dep:widget",
        f'isa = PBXTargetDependency; target = {uid("target:widget")}; targetProxy = {uid("proxy:widget")};',
    )

    # Groups
    core_children = ", ".join(r for _, r in core_refs)
    ios_children = ", ".join([r for _, r in ios_src_refs] + [ios_plist_ref, ios_assets_ref, ios_privacy_ref])
    watch_children = ", ".join([r for _, r in watch_src_refs] + [watch_plist_ref, watch_assets_ref, watch_privacy_ref])
    widget_children = ", ".join([r for _, r in widget_src_refs] + [widget_plist_ref, widget_privacy_ref])
    res_children = ", ".join([sprite_json_ref, sprite_lic_ref, chibi_json_ref, modular_json_ref] + [r for _, r in dlc_refs])

    add_obj("grp:core", f"isa = PBXGroup; children = ({core_children}, ); name = WatchWatchCore; sourceTree = \"<group>\";")
    add_obj("grp:ios", f"isa = PBXGroup; children = ({ios_children}, ); name = iOS; sourceTree = \"<group>\";")
    add_obj("grp:watch", f"isa = PBXGroup; children = ({watch_children}, ); name = Watch; sourceTree = \"<group>\";")
    add_obj("grp:widget", f"isa = PBXGroup; children = ({widget_children}, ); name = Widget; sourceTree = \"<group>\";")
    add_obj("grp:res", f"isa = PBXGroup; children = ({res_children}, ); name = PixtuoidSprites; sourceTree = \"<group>\";")
    add_obj("grp:products", f"isa = PBXGroup; children = ({ios_prod_ref}, {watch_prod_ref}, {widget_prod_ref}, ); name = Products; sourceTree = \"<group>\";")
    add_obj(
        "grp:main",
        f"isa = PBXGroup; children = ({uid('grp:core')}, {uid('grp:ios')}, {uid('grp:watch')}, {uid('grp:widget')}, {uid('grp:res')}, {uid('grp:products')}, ); sourceTree = \"<group>\";",
    )

    # Build configurations
    def cfg_block(key: str, name: str, settings: dict):
        items = "\n".join(f"\t\t\t\t{k} = {q(v)};" for k, v in settings.items())
        add_obj(key, f"\n\t\t\tisa = XCBuildConfiguration;\n\t\t\tbuildSettings = {{\n{items}\n\t\t\t}};\n\t\t\tname = {name};\n\t\t")

    proj_common = {
        "ALWAYS_SEARCH_USER_PATHS": "NO",
        "CLANG_ENABLE_MODULES": "YES",
        "ENABLE_STRICT_OBJC_MSGSEND": "YES",
        "GCC_NO_COMMON_BLOCKS": "YES",
        "SWIFT_VERSION": "6.0",
        "SWIFT_STRICT_CONCURRENCY": "targeted",
    }
    cfg_block("cfg:proj:debug", "Debug", {**proj_common, "DEBUG_INFORMATION_FORMAT": "dwarf", "ENABLE_TESTABILITY": "YES", "ONLY_ACTIVE_ARCH": "YES", "SWIFT_OPTIMIZATION_LEVEL": "-Onone", "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG"})
    cfg_block("cfg:proj:release", "Release", {**proj_common, "DEBUG_INFORMATION_FORMAT": "dwarf-with-dsym", "SWIFT_OPTIMIZATION_LEVEL": "-O"})

    if team_id:
        signing_settings = {
            "CODE_SIGN_STYLE": "Automatic",
            "DEVELOPMENT_TEAM": team_id,
        }
        target_attrs = (
            f"{uid('target:ios')} = {{ CreatedOnToolsVersion = 27.2; DevelopmentTeam = {q(team_id)}; ProvisioningStyle = Automatic; }}; "
            f"{uid('target:watch')} = {{ CreatedOnToolsVersion = 27.2; DevelopmentTeam = {q(team_id)}; ProvisioningStyle = Automatic; }}; "
            f"{uid('target:widget')} = {{ CreatedOnToolsVersion = 27.2; DevelopmentTeam = {q(team_id)}; ProvisioningStyle = Automatic; }}; "
        )
    else:
        signing_settings = {
            "CODE_SIGN_IDENTITY": "-",
            "CODE_SIGN_STYLE": "Manual",
        }
        target_attrs = ""

    ios_common = {
        **signing_settings,
        "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon",
        "CURRENT_PROJECT_VERSION": build_number,
        "GENERATE_INFOPLIST_FILE": "NO",
        "INFOPLIST_FILE": "WatchWatchApp/iOS/Info.plist",
        "IPHONEOS_DEPLOYMENT_TARGET": "18.0",
        "LD_RUNPATH_SEARCH_PATHS": "$(inherited) @executable_path/Frameworks",
        "MARKETING_VERSION": marketing_version,
        "PRODUCT_BUNDLE_IDENTIFIER": ios_bundle_id,
        "PRODUCT_NAME": "$(TARGET_NAME)",
        "SDKROOT": "iphoneos",
        "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator",
        "TARGETED_DEVICE_FAMILY": "1",
    }
    cfg_block("cfg:ios:debug", "Debug", ios_common)
    cfg_block("cfg:ios:release", "Release", ios_common)

    watch_ent_path = "WatchWatchApp/Watch/WatchWatchWatch.entitlements"
    widget_ent_path = "WatchWatchApp/Widget/WatchWatchWidget.entitlements"
    if app_group_id:
        import plistlib
        for rel_ent in (watch_ent_path, widget_ent_path):
            ent_file = REPO_ROOT / rel_ent
            existing = plistlib.loads(ent_file.read_bytes()) if ent_file.is_file() else {}
            groups = list(existing.get("com.apple.security.application-groups", []))
            if app_group_id not in groups:
                groups.append(app_group_id)
            existing["com.apple.security.application-groups"] = groups
            ent_file.write_bytes(plistlib.dumps(existing))

    watch_common = {
        **signing_settings,
        "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon",
        "CURRENT_PROJECT_VERSION": build_number,
        "GENERATE_INFOPLIST_FILE": "NO",
        "INFOPLIST_FILE": "WatchWatchApp/Watch/Info.plist",
        "LD_RUNPATH_SEARCH_PATHS": "$(inherited) @executable_path/Frameworks",
        "MARKETING_VERSION": marketing_version,
        "PRODUCT_BUNDLE_IDENTIFIER": watch_bundle_id,
        "PRODUCT_NAME": "$(TARGET_NAME)",
        "SDKROOT": "watchos",
        "SKIP_INSTALL": "YES",
        "SUPPORTED_PLATFORMS": "watchos watchsimulator",
        "TARGETED_DEVICE_FAMILY": "4",
        "WATCHOS_DEPLOYMENT_TARGET": "11.0",
        "WW_APP_GROUP_ID": app_group_id,
        "WW_COMPANION_BUNDLE_ID": ios_bundle_id,
    }
    if app_group_id:
        watch_common["CODE_SIGN_ENTITLEMENTS"] = watch_ent_path
    cfg_block("cfg:watch:debug", "Debug", watch_common)
    cfg_block("cfg:watch:release", "Release", watch_common)

    widget_common = {
        **signing_settings,
        "APPLICATION_EXTENSION_API_ONLY": "YES",
        "CURRENT_PROJECT_VERSION": build_number,
        "GENERATE_INFOPLIST_FILE": "NO",
        "INFOPLIST_FILE": "WatchWatchApp/Widget/Info.plist",
        "LD_RUNPATH_SEARCH_PATHS": "$(inherited) @executable_path/Frameworks @executable_path/../../Frameworks",
        "MARKETING_VERSION": marketing_version,
        "PRODUCT_BUNDLE_IDENTIFIER": widget_bundle_id,
        "PRODUCT_NAME": "$(TARGET_NAME)",
        "SDKROOT": "watchos",
        "SKIP_INSTALL": "YES",
        "SUPPORTED_PLATFORMS": "watchos watchsimulator",
        "TARGETED_DEVICE_FAMILY": "4",
        "WATCHOS_DEPLOYMENT_TARGET": "11.0",
        "WW_APP_GROUP_ID": app_group_id,
    }
    if app_group_id:
        widget_common["CODE_SIGN_ENTITLEMENTS"] = widget_ent_path
    cfg_block("cfg:widget:debug", "Debug", widget_common)
    cfg_block("cfg:widget:release", "Release", widget_common)

    # Config lists
    def cfg_list(key: str, d_key: str, r_key: str):
        add_obj(key, f"isa = XCConfigurationList; buildConfigurations = ({uid(d_key)}, {uid(r_key)}, ); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;")

    cfg_list("cfglist:proj", "cfg:proj:debug", "cfg:proj:release")
    cfg_list("cfglist:ios", "cfg:ios:debug", "cfg:ios:release")
    cfg_list("cfglist:watch", "cfg:watch:debug", "cfg:watch:release")
    cfg_list("cfglist:widget", "cfg:widget:debug", "cfg:widget:release")

    # Targets
    add_obj(
        "target:ios",
        f'isa = PBXNativeTarget; buildConfigurationList = {uid("cfglist:ios")}; buildPhases = ({uid("phase:ios:sources")}, {uid("phase:ios:frameworks")}, {uid("phase:ios:resources")}, {uid("phase:ios:embedWatch")}, ); buildRules = (); dependencies = ({uid("dep:watch")}, ); name = WatchWatchiOS; productName = WatchWatchiOS; productReference = {ios_prod_ref}; productType = "com.apple.product-type.application";',
    )
    watch_embed_phase = f" {uid('phase:watch:embedWidget')}," if include_widget else ""
    watch_deps = f"{uid('dep:widget')}," if include_widget else ""
    add_obj(
        "target:watch",
        f'isa = PBXNativeTarget; buildConfigurationList = {uid("cfglist:watch")}; buildPhases = ({uid("phase:watch:sources")}, {uid("phase:watch:frameworks")}, {uid("phase:watch:resources")},{watch_embed_phase} ); buildRules = (); dependencies = ({watch_deps} ); name = WatchWatchWatch; productName = WatchWatchWatch; productReference = {watch_prod_ref}; productType = "com.apple.product-type.application";',
    )
    add_obj(
        "target:widget",
        f'isa = PBXNativeTarget; buildConfigurationList = {uid("cfglist:widget")}; buildPhases = ({uid("phase:widget:sources")}, {uid("phase:widget:frameworks")}, {uid("phase:widget:resources")}, ); buildRules = (); dependencies = (); name = WatchWatchWidget; productName = WatchWatchWidget; productReference = {widget_prod_ref}; productType = "com.apple.product-type.app-extension";',
    )

    # Project
    proj_attrs = f"BuildIndependentTargetsInParallel = 1; LastUpgradeCheck = 2720;"
    if target_attrs:
        proj_attrs += f" TargetAttributes = {{ {target_attrs}}};"
    all_targets = f"{uid('target:ios')}, {uid('target:watch')}, {uid('target:widget')}," if include_widget else f"{uid('target:ios')}, {uid('target:watch')},"
    add_obj(
        "project",
        f'isa = PBXProject; attributes = {{ {proj_attrs} }}; buildConfigurationList = {uid("cfglist:proj")}; compatibilityVersion = "Xcode 14.0"; developmentRegion = en; hasScannedForEncodings = 0; knownRegions = (en, Base, ); mainGroup = {uid("grp:main")}; productRefGroup = {uid("grp:products")}; projectDirPath = ""; projectRoot = ""; targets = ({all_targets} );',
    )

    pbxproj = f"""// !$*UTF8*$!
{{
\tarchiveVersion = 1;
\tclasses = {{
\t}};
\tobjectVersion = 56;
\tobjects = {{
{chr(10).join(objects)}
\t}};
\trootObject = {uid("project")};
}}
"""
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    (OUT_DIR / "project.pbxproj").write_text(pbxproj, encoding="utf-8")

    # Add shared scheme so xcodebuild -scheme WatchWatchiOS works cleanly
    schemes_dir = OUT_DIR / "xcshareddata" / "xcschemes"
    schemes_dir.mkdir(parents=True, exist_ok=True)
    widget_scheme_entry = f"""         <BuildActionEntry buildForTesting = "YES" buildForRunning = "YES" buildForProfiling = "YES" buildForArchiving = "YES" buildForAnalyzing = "YES">
            <BuildableReference BuildableIdentifier = "primary" BlueprintIdentifier = "{uid('target:widget')}" BuildableName = "WatchWatchWidget.appex" BlueprintName = "WatchWatchWidget" ReferencedContainer = "container:WatchWatch.xcodeproj"/>
         </BuildActionEntry>
""" if include_widget else ""
    scheme_xml = f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion = "2720" version = "1.7">
   <BuildAction parallelizeBuildables = "YES" buildImplicitDependencies = "YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting = "YES" buildForRunning = "YES" buildForProfiling = "YES" buildForArchiving = "YES" buildForAnalyzing = "YES">
            <BuildableReference BuildableIdentifier = "primary" BlueprintIdentifier = "{uid('target:ios')}" BuildableName = "WatchWatchiOS.app" BlueprintName = "WatchWatchiOS" ReferencedContainer = "container:WatchWatch.xcodeproj"/>
         </BuildActionEntry>
         <BuildActionEntry buildForTesting = "YES" buildForRunning = "YES" buildForProfiling = "YES" buildForArchiving = "YES" buildForAnalyzing = "YES">
            <BuildableReference BuildableIdentifier = "primary" BlueprintIdentifier = "{uid('target:watch')}" BuildableName = "WatchWatchWatch.app" BlueprintName = "WatchWatchWatch" ReferencedContainer = "container:WatchWatch.xcodeproj"/>
         </BuildActionEntry>
{widget_scheme_entry}      </BuildActionEntries>
   </BuildAction>
   <LaunchAction buildConfiguration = "Debug" selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle = "0" useCustomWorkingDirectory = "NO" ignoresPersistentStateOnLaunch = "NO" debugDocumentVersioning = "YES" debugServiceExtension = "internal" allowLocationSimulation = "YES">
      <BuildableProductRunnable runnableDebuggingMode = "0">
         <BuildableReference BuildableIdentifier = "primary" BlueprintIdentifier = "{uid('target:ios')}" BuildableName = "WatchWatchiOS.app" BlueprintName = "WatchWatchiOS" ReferencedContainer = "container:WatchWatch.xcodeproj"/>
      </BuildableProductRunnable>
   </LaunchAction>
</Scheme>
"""
    (schemes_dir / "WatchWatchiOS.xcscheme").write_text(scheme_xml, encoding="utf-8")
    watch_scheme_xml = f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion = "2720" version = "1.7">
   <BuildAction parallelizeBuildables = "YES" buildImplicitDependencies = "YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting = "YES" buildForRunning = "YES" buildForProfiling = "YES" buildForArchiving = "YES" buildForAnalyzing = "YES">
            <BuildableReference BuildableIdentifier = "primary" BlueprintIdentifier = "{uid('target:watch')}" BuildableName = "WatchWatchWatch.app" BlueprintName = "WatchWatchWatch" ReferencedContainer = "container:WatchWatch.xcodeproj"/>
         </BuildActionEntry>
{widget_scheme_entry}      </BuildActionEntries>
   </BuildAction>
   <LaunchAction buildConfiguration = "Debug" selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle = "0" useCustomWorkingDirectory = "NO" ignoresPersistentStateOnLaunch = "NO" debugDocumentVersioning = "YES" debugServiceExtension = "internal" allowLocationSimulation = "YES">
      <BuildableProductRunnable runnableDebuggingMode = "0">
         <BuildableReference BuildableIdentifier = "primary" BlueprintIdentifier = "{uid('target:watch')}" BuildableName = "WatchWatchWatch.app" BlueprintName = "WatchWatchWatch" ReferencedContainer = "container:WatchWatch.xcodeproj"/>
      </BuildableProductRunnable>
   </LaunchAction>
</Scheme>
"""
    (schemes_dir / "WatchWatchWatch.xcscheme").write_text(watch_scheme_xml, encoding="utf-8")
    sign_desc = f"Automatic (team={team_id})" if team_id else "Manual ad-hoc ('-')"
    print(f"Generated {OUT_DIR}")
    print(f"  signing: {sign_desc}")
    print(f"  iOS bundle ID:   {ios_bundle_id}")
    print(f"  Watch bundle ID: {watch_bundle_id} (WKCompanion={ios_bundle_id})")
    if team_id:
        print("  next (real device): xcodebuild -project WatchWatch.xcodeproj -scheme WatchWatchiOS -configuration Debug -destination 'generic/platform=iOS' -allowProvisioningUpdates build")


if __name__ == "__main__":
    main()
