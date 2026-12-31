"""Read-only verification of already built Ichor application bundles."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import struct
import subprocess
import sys

from resources import check_canonical, check_resources, check_site, png_size, require


PRODUCTS = Path(".build/xcode/Build/Products")
MAC = "org.ichor.browser"
STANDARD = "org.ichor.ios"
EXPERIMENTAL = STANDARD + ".experimental"
GROUPS = "com.apple.security.application-groups"
FFI = {"_ichor_reader_create", "_ichor_reader_request", "_ichor_reader_copy", "_ichor_reader_destroy",
       "_blood_thread_enter", "_blood_thread_leave", "_blood_last_trap_code"}
MODULES = {"IchorMetal", "IchorCore", "IchorReader", "IchorUI"}
ENGINES = {"WebKitWeb", "BloodletterWeb"}


def command(*args, data=None):
    run = subprocess.run(args, input=data, capture_output=True, text=True)
    require(run.returncode == 0, f"{args[0]} failed for {args[-1]}: {run.stderr.strip()}")
    return run.stdout


def plist(path):
    return plistlib.loads((path / "Info.plist").read_bytes())


def version(text):
    return tuple(map(int, text.split(".")))


def simulator_entitlements(exe):
    # The Simulator's ad hoc code signature has an empty entitlement dictionary.
    # CoreSimulator uses a separate Mach-O section for the application identity.
    commands = command("xcrun", "otool", "-l", exe)
    match = re.search(r"sectname __entitlements\s+segname __TEXT\s+addr \S+\s+size (\S+)\s+offset (\d+)", commands)
    require(match, f"{exe} has no simulator entitlements")
    with exe.open("rb") as file:
        file.seek(int(match[2]))
        return plistlib.loads(file.read(int(match[1], 0)))


def signature(bundle, exe, platform, *, hardened=False, require_signed=False):
    run = subprocess.run(["codesign", "-dvv", bundle], capture_output=True, text=True)
    if platform == "IOS" and "not signed at all" in run.stderr:
        require(not require_signed, f"Device signature required for {bundle}")
        require(not (bundle / "_CodeSignature").exists() and not (bundle / "embedded.mobileprovision").exists(),
                f"{bundle} has incomplete signing data")
        return None
    require(run.returncode == 0, run.stderr)
    if platform == "IOS" and require_signed:
        require("Signature=adhoc" not in run.stderr, f"Ad hoc signature on device product {bundle}")
    command("codesign", "--verify", "--deep", "--strict", bundle)
    if hardened:
        require(re.search(r"flags=.*\bruntime\b", run.stderr), f"No hardened runtime in {bundle}")
    if platform == "IOSSIMULATOR":
        return simulator_entitlements(exe)
    raw = command("codesign", "-d", "--entitlements", "-", "--xml", bundle)
    return plistlib.loads(raw.encode()) if raw.strip() else {}


def binary(exe, platform, minimum, frameworks, webkit=False):
    require(exe.is_file() and os.access(exe, os.X_OK), f"Missing executable {exe}")
    arches = command("xcrun", "lipo", "-archs", exe).split()
    require(arches == ["arm64"], f"{exe}: expected arm64, found {arches}")
    build = command("xcrun", "vtool", "-show-build", exe)
    actual = re.search(r"\bplatform\s+(\S+)\s+minos\s+(\S+)", build)
    require(actual and actual[1] == platform, f"{exe} does not target {platform}")
    # The command-line Mac build and the Blood helpers target older runtimes.
    # None may require a newer OS than Finder advertises for the application.
    compatible = version(actual[2]) <= version(minimum) if platform == "MACOS" else version(actual[2]) == version(minimum)
    require(compatible, f"{exe}: binary minimum {actual[2]} conflicts with plist minimum {minimum}")
    linked = command("xcrun", "otool", "-L", exe).splitlines()[1:]
    for name in frameworks:
        require(any(f"/{name}.framework/" in line for line in linked), f"{exe} does not link {name}")
    forbidden = ["SwiftUI", "WebCore", "JavaScriptCore", "libBloodletter"]
    if not webkit:
        forbidden.append("WebKit")
    for line in linked:
        require(not any(name in line for name in forbidden), f"{exe}: forbidden dependency {line.strip()}")
    return actual[2]


def main_symbols(bundle, exe, *, mobile=False, webkit=False):
    imported = command("xcrun", "nm", "-j", "-u", exe).splitlines()
    require(("_OBJC_CLASS_$_WKWebView" in imported) == webkit, f"Wrong WKWebView import in {exe}")
    require(not FFI.intersection(imported), f"{exe} requires a dynamic Blood runtime")
    if mobile:
        require(not any("___ulock_" in name for name in imported), f"{exe} imports private synchronization APIs")

    definitions = command("xcrun", "nm", "-j", "-U", exe)
    # Installed Release builds may have been stripped. Only accept a companion
    # symbol file when its architecture and Mach-O UUID identify this exact image.
    directory = bundle.parent
    archive = directory.parent.parent
    if archive.suffix == ".xcarchive" and directory == archive / "Products/Applications":
        directory = archive / "dSYMs"
    dsym = directory / (bundle.name + ".dSYM") / "Contents/Resources/DWARF" / exe.name
    expected = "WebKitWeb" if webkit else "BloodletterWeb"
    required = MODULES | {expected} | (FFI if mobile else set())
    if dsym.exists() and any(name not in definitions for name in required):
        def uuid(path):
            value = command("xcrun", "dwarfdump", "--uuid", path).split()
            require(len(value) >= 3 and value[0] == "UUID:", f"No build UUID in {path}")
            return value[1:3]
        require(uuid(exe) == uuid(dsym), f"Stale dSYM for {exe}")
        definitions += "\n" + command("xcrun", "nm", "-j", "-U", dsym)
    symbols = command("xcrun", "swift-demangle", "--compact", data=definitions)
    modules = set(re.findall(r"^(\w+)\.", symbols, re.MULTILINE))
    require(MODULES <= modules, f"{exe}: missing module definitions {MODULES - modules}. Supply an unstripped app or matching dSYM.")
    page = "WebKitWeb.WebKitPage" if webkit else "BloodletterWeb.WebPage"
    require(expected in modules and page in symbols, f"{exe} has no {page} implementation")
    for component in ("IchorMetal.MetalRenderer", "IchorReader.DocumentRenderer"):
        require(component in symbols, f"{exe} has no {component} implementation")
    for other in ENGINES - {expected}:
        require(other not in definitions and other.encode() + b"\0" not in exe.read_bytes(),
                f"{exe} embeds the other live engine {other}")
    static = FFI.intersection(definitions.splitlines())
    require(static == (FFI if mobile else set()), f"{exe}: wrong static Blood symbols {sorted(static)}")
    require(("IchorReader.NativeSession" in symbols) == mobile, f"Wrong Reader transport in {exe}")
    return expected


def check_shaders(resources, platform):
    library = resources / "Ichor.metallib"
    if not library.exists():
        print(f"INFO {resources} uses the embedded Metal source")
        return
    data = library.read_bytes()
    require(data.startswith(b"MTLB"), f"Invalid Metal library in {resources}")
    for kind in ("rect", "glyph", "image"):
        for stage in ("vs", "fs"):
            name = f"ichor_{kind}_{stage}"
            require(name.encode() in data, f"{library} has no {name} function")
    # A simulator and a device both use arm64 but cannot share an AIR target.
    if subprocess.run(["xcrun", "--find", "metal-objdump"], capture_output=True).returncode == 0:
        header = command("xcrun", "metal-objdump", "--metallib", "-p", library).splitlines()
        target = "IOS (SIMULATOR)" if platform == "IOSSIMULATOR" else platform
        require(f"Platform: {target}" in header, f"{library} does not target {target}")


def check_macos(app, info):
    root = app / "Contents"
    resources = root / "Resources"
    exe = root / "MacOS/Ichor"
    minimum = info["LSMinimumSystemVersion"]
    require(minimum == "27.0" and info["CFBundleExecutable"] == "Ichor", f"Wrong Mac metadata in {app}")
    require(info["CFBundleIconFile"] == "Ichor" and info["ATSApplicationFontsPath"] == "Fonts/GrenzeGotisch.ttf",
            f"Wrong Mac font or icon in {app}")
    check_resources(resources)
    check_shaders(resources, "MACOS")
    icon = (resources / "Ichor.icns").read_bytes()
    require(icon[:4] == b"icns" and struct.unpack_from(">I", icon, 4)[0] == len(icon) and b"ic10" in icon,
            f"{app} lacks a full resolution Mac icon")
    actual = binary(exe, "MACOS", minimum, ["AppKit", "Metal"])
    distribution = "CFBundleSupportedPlatforms" not in info
    signed = signature(app, exe, "MACOS", hardened=distribution)
    for key in plistlib.loads(Path("apps/macos/Ichor.entitlements").read_bytes()):
        require(signed.get(key) is True, f"Missing Mac capability {key}")
    if distribution:
        require(not signed.get("com.apple.security.get-task-allow"), f"Debug entitlement in {app}")
    engine = main_symbols(app, exe)
    binaries = {exe}
    for name, role in (("Bloodletter", b"apps/desktop-helper/"), ("BloodletterReader", b"packages/reader-session/")):
        helper = exe.parent / name
        binary(helper, "MACOS", minimum, [])
        require(role in helper.read_bytes(), f"Wrong helper at {helper}")
        signature(helper, helper, "MACOS", hardened=True)
        binaries.add(helper)
    return binaries, f"arm64 MACOS {minimum} (binary {actual}), AppKit, Metal, {engine}, both signed helpers and resources"


def mobile_metadata(bundle, info, identifier, platform, *, extension=False, capture=False):
    manifest = plistlib.loads((bundle / "PrivacyInfo.xcprivacy").read_bytes())
    require(not manifest["NSPrivacyTracking"] and not manifest["NSPrivacyCollectedDataTypes"],
            f"Unexpected tracking or collection declaration in {bundle}")
    require(any(reason["NSPrivacyAccessedAPIType"] == "NSPrivacyAccessedAPICategoryFileTimestamp" and
                "C617.1" in reason["NSPrivacyAccessedAPITypeReasons"] for reason in manifest["NSPrivacyAccessedAPITypes"]),
            f"Missing file metadata reason in {bundle}")
    for permission in ("NSCameraUsageDescription", "NSMicrophoneUsageDescription"):
        require(bool(info.get(permission)) == capture, f"Wrong {permission} declaration in {bundle}")
    require(info["CFBundleIdentifier"] == identifier, f"Expected {identifier} in {bundle}, found {info['CFBundleIdentifier']}")
    require(info["CFBundleSupportedPlatforms"] == [platform] and sorted(info["UIDeviceFamily"]) == [1, 2],
            f"Wrong platform or device families in {bundle}")
    require(info["MinimumOSVersion"] == "17.0", f"Wrong minimum iOS version in {bundle}")
    require(info["CFBundleExecutable"] == bundle.stem and info["CFBundlePackageType"] == ("XPC!" if extension else "APPL"),
            f"Wrong executable or package type in {bundle}")
    return bundle / info["CFBundleExecutable"]


def check_ios(app, info, args):
    standard = app.stem == "Ichor"
    identifier = args.standard_id if standard else args.experimental_id
    ats = info["NSAppTransportSecurity"]
    require(ats.get("NSAllowsLocalNetworking") and not ats.get("NSAllowsArbitraryLoads"),
            f"Unexpected transport security policy in {app}")
    require(ats.get("NSAllowsArbitraryLoadsInWebContent", False) == standard,
            f"Web content transport exception must belong only to the standard app: {app}")
    name = "Ichor" if standard else "Ichor Experimental"
    module = "IchorIOS" if standard else "IchorExperimental"
    require(app.stem == name, f"Wrong product name for {identifier}: {app.name}")
    scenes = info["UIApplicationSceneManifest"]["UISceneConfigurations"]["UIWindowSceneSessionRoleApplication"]
    require(scenes[0]["UISceneDelegateClassName"] == module + ".SceneDelegate", f"Wrong scene delegate in {app}")
    sdk = info["CFBundleSupportedPlatforms"][0]
    platform = {"iPhoneOS": "IOS", "iPhoneSimulator": "IOSSIMULATOR"}[sdk]
    for directory, target in (("-iphoneos", "IOS"), ("-iphonesimulator", "IOSSIMULATOR")):
        if app.parent.name.endswith(directory):
            require(target == platform, f"Wrong platform for {app}")
    exe = mobile_metadata(app, info, identifier, sdk, capture=standard)
    binary(exe, platform, info["MinimumOSVersion"], ["Metal", "UIKit"] + (["WebKit"] if standard else []), standard)
    engine = main_symbols(app, exe, mobile=True, webkit=standard)
    check_resources(app)
    check_shaders(app, platform)
    for font in ("GrenzeGotisch", "JetBrainsMono-Regular", "Literata-Regular"):
        require(f"Fonts/{font}.ttf" in info["UIAppFonts"], f"{app} does not register {font}")
    for key, image, size in (("CFBundleIcons", "Ichor60x60@2x.png", 120),
                             ("CFBundleIcons~ipad", "Ichor76x76@2x~ipad.png", 152)):
        require(info[key]["CFBundlePrimaryIcon"]["CFBundleIconName"] == "Ichor" and png_size(app / image) == (size, size),
                f"Missing or incorrect {key} in {app}")
    catalog = json.loads(command("xcrun", "assetutil", "--info", app / "Assets.car"))
    require(any(item.get("Name") == "Ichor" and item.get("AssetType") == "Icon Image" and
                item.get("PixelWidth") == 1024 for item in catalog), f"{app} lacks a compiled 1024px icon")

    extension = app / "PlugIns" / (name + " Share.appex")
    metadata = plist(extension)
    share = mobile_metadata(extension, metadata, identifier + ".share", sdk, extension=True)
    binary(share, platform, metadata["MinimumOSVersion"], ["UIKit"])
    config = metadata["NSExtension"]
    rule = config["NSExtensionAttributes"]["NSExtensionActivationRule"]
    require(config["NSExtensionPointIdentifier"] == "com.apple.share-services" and
            config["NSExtensionPrincipalClass"] == module + "Share.ShareViewController" and
            rule == {"NSExtensionActivationSupportsWebURLWithMaxCount": 1}, f"Wrong share configuration in {extension}")
    for key in ("CFBundleVersion", "CFBundleShortVersionString"):
        require(info[key] == metadata[key], f"Different {key} in {app} and its extension")
    extension_data = share.read_bytes()
    require(b"ShareViewController" in extension_data and
            not any(m.encode() + b"\0" in extension_data for m in ENGINES | {"IchorReader", "_ichor_reader_request"}),
            f"Unexpected code in {share}")
    host = signature(app, exe, platform, require_signed=args.require_signed)
    plugin = signature(extension, share, platform, require_signed=args.require_signed)
    require((host is None) == (plugin is None), f"{app} and its extension have different signing states")
    signing = "unsigned, installed entitlements unverified"
    if host is not None:
        identity = host["application-identifier"]
        require(identity.endswith("." + identifier) and plugin["application-identifier"] == identity + ".share",
                f"Host and extension application identities disagree in {app}")
        require(host[GROUPS] == plugin[GROUPS] == ["group." + identifier], f"Wrong or shared cross-product App Group in {app}")
        signing = f"verified {host[GROUPS][0]}"
    return {exe, share}, f"arm64 {platform} 17.0, UIKit, Metal, {engine}, static Bloodletter, assets, share extension ({signing})"


def check_product(app, args):
    require(app.suffix == ".app" and app.is_dir(), f"Missing application {app}")
    info = plist(app / "Contents" if (app / "Contents").exists() else app)
    require(info["CFBundlePackageType"] == "APPL", f"Not an application: {app}")
    mac = info["CFBundleIdentifier"] == MAC
    if mac:
        executables, details = check_macos(app, info)
        if args.site and not args.published:
            image = args.site / f"Ichor-{info['CFBundleShortVersionString']}-macos-arm64.dmg"
            require(image.is_file(), f"Missing disk image for the Mac app version: {image}")
    else:
        executables, details = check_ios(app, info, args)
    # Reject additional Mach-O images, even ones absent from the main load commands.
    for path in app.rglob("*"):
        require(not path.is_symlink(), f"Unexpected symlink in application: {path}")
        if path.is_file() and path not in executables:
            with path.open("rb") as file:
                header = file.read(8)
            require(header[:4] not in (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf") and
                    header != b"!<arch>\n", f"Unexpected embedded executable or archive: {path}")
    print(f"PASS {app} {details}")
    return not mac and info["CFBundleSupportedPlatforms"] == ["iPhoneOS"]


def defaults():
    def built_at(app):
        executable = app / app.stem
        return (executable if executable.is_file() else app).stat().st_mtime_ns

    yield Path(".build/Ichor.app")
    for sdk in ("iphonesimulator", "iphoneos"):
        pairs = []
        for configuration in ("Release", "Debug"):
            folder = PRODUCTS / f"{configuration}-{sdk}"
            apps = (folder / "Ichor.app", folder / "Ichor Experimental.app")
            if all(app.is_dir() for app in apps):
                pairs.append(apps)
        require(pairs, f"No {sdk} configuration contains both Ichor apps in {PRODUCTS}. "
                       "Build both schemes in one configuration or supply explicit .app paths.")

        # The older executable dates the pair. A single rebuild should not
        # promote a stale counterpart. Leave all validation to check_product.
        selected = max(pairs, key=lambda pair: min(map(built_at, pair)))
        print(f"Checking both mobile apps in {selected[0].parent}")
        yield from selected


def main():
    parser = argparse.ArgumentParser(prog="tools/check-products.sh", description=__doc__)
    parser.add_argument("apps", metavar="APP", type=Path, nargs="*",
                        help="Explicit .app paths. Defaults to the distribution Mac app and the most recently built "
                             "pair of mobile apps for each SDK, keeping Debug and Release separate.")
    parser.add_argument("--assets-only", action="store_true", help="Check source assets and local links without app bundles.")
    parser.add_argument("--site", type=Path, help="Also verify assets and disk image in this staged site.")
    parser.add_argument("--published", action="store_true", help="Require the --site disk image to match the committed checksum.")
    parser.add_argument("--standard-id", default=STANDARD, help="Expected Ichor iOS bundle ID (default: %(default)s).")
    parser.add_argument("--experimental-id", default=EXPERIMENTAL, help="Expected experimental bundle ID (default: %(default)s).")
    parser.add_argument("--require-signed", action="store_true",
                        help="Require at least one iOS device app and verify signatures on every device app and extension.")
    args = parser.parse_args()
    if args.assets_only and (args.apps or args.require_signed):
        parser.error("Use --assets-only without APP paths or --require-signed.")
    if args.published and not args.site:
        parser.error("Use --published only with --site.")
    identifiers = (args.standard_id, args.experimental_id)
    if any(not re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*", value) for value in identifiers):
        parser.error("Use explicit bundle IDs with letters, digits, dots and hyphens.")
    products = [MAC, *identifiers, *(value + ".share" for value in identifiers)]
    if len(set(map(str.lower, products))) != len(products):
        parser.error("Use distinct app and extension identifiers for each product.")
    try:
        check_canonical()
        check_site(args.site, args.published)
        if not args.assets_only:
            devices = sum(check_product(app, args) for app in args.apps or defaults())
            require(not args.require_signed or devices, "--require-signed needs at least one iPhoneOS application.")
    except (ValueError, KeyError, TypeError, OSError, IndexError, struct.error, plistlib.InvalidFileException) as error:
        sys.exit(f"FAIL product verification: {error}")


if __name__ == "__main__":
    main()
