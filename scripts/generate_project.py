#!/usr/bin/env python3
"""Generate NotchDesk.xcodeproj from the source tree.

Usage: python3 scripts/generate_project.py
Run after adding/removing source files. Never hand-edit project.pbxproj.

Targets:
  NotchDesk         — macOS app (SwiftUI + AppKit), macOS 26, Swift 6
  NotchDeskCore     — macOS framework, the pure-logic core (same sources as
                      the SwiftPM package in NotchDeskCore/)
  NotchDeskCoreTests — XCTest bundle for the core (macOS)
  NotchDeskTests    — XCTest bundle for the app (@testable import NotchDesk)

The only third-party dependency is Sparkle 2 (updates), via Swift
Package Manager, linked into the app target only. The app also
compiles without it (#if canImport(Sparkle) in UpdateService) and
then simply reports updates as unavailable.

"""
import hashlib
import os
import re
import sys
from typing import Optional

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PROJ_DIR = os.path.join(ROOT, "NotchDesk.xcodeproj")
XCSCHEMES = os.path.join(PROJ_DIR, "xcshareddata", "xcschemes")


def uid(key: str) -> str:
    return hashlib.md5(key.encode()).hexdigest()[:24].upper()


def q(value: str) -> str:
    """Quote a pbxproj string when it contains characters the OpenStep
    plist format does not allow unquoted (spaces, parentheses, @, …)
    or is empty. Unquoted-safe: alphanumerics and _ $ / : . -
    Without this, values like $(TARGET_NAME), @rpath, an empty
    DEVELOPMENT_TEAM, and the main group's empty name/path made the
    generated project.pbxproj unparseable — Xcode refuses to open
    it ("not a valid property list")."""
    if value and all(c.isalnum() or c in "_$/:.-" for c in value):
        return value
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def collect(rel_dir: str) -> list[str]:
    out = []
    base = os.path.join(ROOT, rel_dir)
    for dirpath, _dirs, files in os.walk(base):
        for f in sorted(files):
            if f.endswith(".swift"):
                out.append(os.path.relpath(os.path.join(dirpath, f), ROOT).replace(os.sep, "/"))
    return sorted(out)


APP_SOURCES = collect("NotchDesk/Sources")
CORE_SOURCES = collect("NotchDeskCore/Sources")
CORE_TEST_SOURCES = collect("NotchDeskCore/Tests")
APP_TEST_SOURCES = collect("NotchDesk/Tests")

# Resources the project references by hardcoded path (build
# settings and file references below). If one is missing the
# generated project would only fail later, inside Xcode, with a
# confusing error — so check up front and fail loudly instead.
REQUIRED_RESOURCES = [
    "NotchDesk/Resources/PrivacyInfo.xcprivacy",
    "NotchDesk/Resources/Assets.xcassets",
    "NotchDesk/Resources/Info.plist",
    "NotchDesk/Resources/NotchDesk.entitlements",
    "NotchDesk/Resources/NotchDesk-Debug.entitlements",
]


def check_required_resources() -> list[str]:
    return [p for p in REQUIRED_RESOURCES
            if not os.path.exists(os.path.join(ROOT, p))]


def existing_development_team() -> str:
    """The DEVELOPMENT_TEAM already in the committed project, if any.

    Setting a Personal Team in Xcode writes it into project.pbxproj;
    regenerating used to wipe it back to empty, so the next build
    failed signing until it was set again. Preserve the first
    non-empty value found. A fresh clone has none (""), which is
    also what CI regenerates, so the regenerate-diff check still
    passes on the committed project."""
    pbxproj = os.path.join(PROJ_DIR, "project.pbxproj")
    try:
        with open(pbxproj) as f:
            text = f.read()
    except OSError:
        return ""
    for match in re.finditer(r'DEVELOPMENT_TEAM\s*=\s*"?([A-Za-z0-9]*)"?\s*;', text):
        if match.group(1):
            return match.group(1)
    return ""


# pbxproj

def build_pbxproj() -> str:
    objects: dict[str, list[str]] = {}

    def add(section: str, oid: str, body: str) -> None:
        objects.setdefault(section, []).append(f"\t\t{oid} = {body};")

    # File references -------------------------------------------------
    def fileref(path: str, ftype: str = "sourcecode.swift") -> str:
        oid = uid("fileref:" + path)
        name = os.path.basename(path)
        add("PBXFileReference", oid,
            "{isa = PBXFileReference; lastKnownFileType = %s; name = %s; path = %s; sourceTree = \"<group>\"; }" % (ftype, q(name), q(name)))
        return oid

    app_refs = {p: fileref(p) for p in APP_SOURCES}
    core_refs = {p: fileref(p) for p in CORE_SOURCES}
    coretest_refs = {p: fileref(p) for p in CORE_TEST_SOURCES}
    apptest_refs = {p: fileref(p) for p in APP_TEST_SOURCES}
    privacy_ref = fileref("NotchDesk/Resources/PrivacyInfo.xcprivacy", "text.plist.xml")
    # The app icon: Assets.xcassets joins the Resources phase so
    # actool compiles it (ASSETCATALOG_COMPILER_APPICON_NAME below
    # names the set).
    assets_ref = fileref("NotchDesk/Resources/Assets.xcassets", "folder.assetcatalog")
    # Info.plist and the entitlements are tracked as file references
    # too, not just paths in build settings.
    info_plist_ref = fileref("NotchDesk/Resources/Info.plist", "text.plist.xml")
    entitlements_ref = fileref("NotchDesk/Resources/NotchDesk.entitlements", "text.plist.xml")
    # The Debug entitlements (CODE_SIGN_ENTITLEMENTS in the Debug
    # app config below) get a file reference too, so they are
    # visible and editable in Xcode like the Release ones.
    debug_entitlements_ref = fileref("NotchDesk/Resources/NotchDesk-Debug.entitlements", "text.plist.xml")

    # Product references
    app_product = uid("product:NotchDesk.app")
    add("PBXFileReference", app_product,
        "{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = NotchDesk.app; sourceTree = BUILT_PRODUCTS_DIR; }")
    core_product = uid("product:NotchDeskCore.framework")
    add("PBXFileReference", core_product,
        "{isa = PBXFileReference; explicitFileType = wrapper.framework; includeInIndex = 0; path = NotchDeskCore.framework; sourceTree = BUILT_PRODUCTS_DIR; }")
    coretest_product = uid("product:NotchDeskCoreTests.xctest")
    add("PBXFileReference", coretest_product,
        "{isa = PBXFileReference; explicitFileType = wrapper.cfbundle; includeInIndex = 0; path = NotchDeskCoreTests.xctest; sourceTree = BUILT_PRODUCTS_DIR; }")
    apptest_product = uid("product:NotchDeskTests.xctest")
    add("PBXFileReference", apptest_product,
        "{isa = PBXFileReference; explicitFileType = wrapper.cfbundle; includeInIndex = 0; path = NotchDeskTests.xctest; sourceTree = BUILT_PRODUCTS_DIR; }")

    # Build files ------------------------------------------------------
    def buildfile(ref: str, comment: str) -> str:
        oid = uid("buildfile:" + ref)
        add("PBXBuildFile", oid, "{isa = PBXBuildFile; fileRef = %s; }" % ref)
        return oid

    def sources_phase(files: dict[str, str]) -> str:
        oid = uid("sources:" + ",".join(files))
        entries = ", ".join(buildfile(r, p) for p, r in files.items())
        add("PBXSourcesBuildPhase", oid,
            "{isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = (%s); runOnlyForDeploymentPostprocessing = 0; }" % entries)
        return oid

    app_sources = sources_phase(app_refs)
    core_sources = sources_phase(core_refs)
    coretest_sources = sources_phase(coretest_refs)
    apptest_sources = sources_phase(apptest_refs)

    # Resources phase (PrivacyInfo.xcprivacy + Assets.xcassets)
    res_oid = uid("resources:app")
    res_files = [buildfile(privacy_ref, "PrivacyInfo.xcprivacy"),
                 buildfile(assets_ref, "Assets.xcassets")]
    add("PBXResourcesBuildPhase", res_oid,
        "{isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = (%s); runOnlyForDeploymentPostprocessing = 0; }" % ", ".join(res_files))

    # Frameworks phase (app links the Core framework)
    fw_oid = uid("frameworks:app")
    fw_bf = uid("buildfile:core-framework-link")
    add("PBXBuildFile", fw_bf, "{isa = PBXBuildFile; fileRef = %s; }" % core_product)
    # Sparkle, via Swift Package Manager: a remote package
    # reference, a product dependency, a Frameworks-phase build
    # file with productRef (not fileRef), and
    # packageProductDependencies on the app target (below).
    # No PBXTargetDependency is needed for a package product.
    sparkle_pkg = uid("package:sparkle")
    add("XCRemoteSwiftPackageReference", sparkle_pkg,
        "{isa = XCRemoteSwiftPackageReference; repositoryURL = \"https://github.com/sparkle-project/Sparkle\"; requirement = {kind = upToNextMajorVersion; minimumVersion = 2.0.0; }; }")
    sparkle_prod = uid("package-product:sparkle")
    add("XCSwiftPackageProductDependency", sparkle_prod,
        "{isa = XCSwiftPackageProductDependency; package = %s; productName = Sparkle; }" % sparkle_pkg)
    sparkle_bf = uid("buildfile:sparkle-link")
    add("PBXBuildFile", sparkle_bf, "{isa = PBXBuildFile; productRef = %s; }" % sparkle_prod)
    add("PBXFrameworksBuildPhase", fw_oid,
        "{isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (%s, %s); runOnlyForDeploymentPostprocessing = 0; }" % (fw_bf, sparkle_bf))
    fw_core = uid("frameworks:core")
    add("PBXFrameworksBuildPhase", fw_core,
        "{isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0; }")
    # Both test targets import NotchDeskCore (the core tests
    # @testable-import it, the app tests import it alongside the
    # app), so both link the Core framework. A target dependency
    # alone only orders the build — without these Frameworks-phase
    # entries the link fails with "no such module" / undefined
    # symbols. Distinct build-file IDs per target: the same
    # product linked from two targets needs two PBXBuildFiles.
    fw_coretest = uid("frameworks:coretest")
    coretest_core_bf = uid("buildfile:core-framework-link-coretest")
    add("PBXBuildFile", coretest_core_bf, "{isa = PBXBuildFile; fileRef = %s; }" % core_product)
    add("PBXFrameworksBuildPhase", fw_coretest,
        "{isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (%s); runOnlyForDeploymentPostprocessing = 0; }" % coretest_core_bf)
    fw_apptest = uid("frameworks:apptest")
    apptest_core_bf = uid("buildfile:core-framework-link-apptest")
    add("PBXBuildFile", apptest_core_bf, "{isa = PBXBuildFile; fileRef = %s; }" % core_product)
    add("PBXFrameworksBuildPhase", fw_apptest,
        "{isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (%s); runOnlyForDeploymentPostprocessing = 0; }" % apptest_core_bf)

    # Embed frameworks phase: the app embeds NotchDeskCore.
    # Sparkle needs no explicit embed entry — Xcode embeds dynamic
    # SPM products itself when they're linked via
    # packageProductDependencies (an explicit entry here made
    # xcodebuild fail with "Sparkle-product couldn't be opened").
    embed_oid = uid("embed:app")
    embed_bf = uid("buildfile:core-framework-embed")
    add("PBXBuildFile", embed_bf,
        "{isa = PBXBuildFile; fileRef = %s; settings = {ATTRIBUTES = (CodeSignOnCopy, RemoveHeadersOnCopy, ); }; }" % core_product)
    add("PBXCopyFilesBuildPhase", embed_oid,
        "{isa = PBXCopyFilesBuildPhase; buildActionMask = 2147483647; dstPath = \"\"; dstSubfolderSpec = 10; files = (%s); name = \"Embed Frameworks\"; runOnlyForDeploymentPostprocessing = 0; }" % embed_bf)

    # Groups -----------------------------------------------------------
    def group(name: str, path: str, children: list[str], oid_key: str) -> str:
        oid = uid("group:" + oid_key)
        kids = ", ".join(children)
        # Omit empty name/path entirely (the main group and the
        # Products group): `name =;` is invalid plist syntax, and
        # Xcode's own projects simply leave the keys out.
        name_part = "name = %s; " % q(name) if name else ""
        path_part = "path = %s; " % q(path) if path else ""
        add("PBXGroup", oid,
            "{isa = PBXGroup; children = (%s); %s%ssourceTree = \"<group>\"; }" % (kids, name_part, path_part))
        return oid

    def folder_group(rel_dir: str) -> str:
        """Group for a source folder; children are the files directly inside
        plus subfolder groups, mirroring the disk layout."""
        base = os.path.join(ROOT, rel_dir)
        children: list[str] = []
        for entry in sorted(os.listdir(base)):
            full = os.path.join(base, entry)
            if os.path.isdir(full):
                children.append(folder_group(os.path.join(rel_dir, entry).replace(os.sep, "/")))
            elif entry.endswith(".swift"):
                p = os.path.join(rel_dir, entry).replace(os.sep, "/")
                children.append(app_refs.get(p) or core_refs.get(p) or coretest_refs.get(p) or apptest_refs.get(p))
        return group(os.path.basename(rel_dir), os.path.basename(rel_dir), children, rel_dir)

    app_sources_group = folder_group("NotchDesk/Sources")
    core_sources_group = folder_group("NotchDeskCore/Sources")
    coretest_group = folder_group("NotchDeskCore/Tests")
    apptest_group = folder_group("NotchDesk/Tests")
    resource_children = [privacy_ref, assets_ref, info_plist_ref, entitlements_ref,
                         debug_entitlements_ref]
    resources_group = group("Resources", "Resources", resource_children, "NotchDesk/Resources")

    app_group = group("NotchDesk", "NotchDesk", [app_sources_group, resources_group], "NotchDesk")
    core_group = group("NotchDeskCore", "NotchDeskCore", [core_sources_group, coretest_group], "NotchDeskCore")
    products_group = group("Products", "", [app_product, core_product, coretest_product, apptest_product], "Products")
    main_group = group("", "", [app_group, core_group, products_group], "main")

    # Targets ----------------------------------------------------------
    project_id = uid("project")
    app_target = uid("target:NotchDesk")
    core_target = uid("target:NotchDeskCore")
    coretest_target = uid("target:NotchDeskCoreTests")
    apptest_target = uid("target:NotchDeskTests")

    # Target dependency: app -> core
    proxy_id = uid("proxy:app->core")
    add("PBXContainerItemProxy", proxy_id,
        "{isa = PBXContainerItemProxy; containerPortal = %s; proxyType = 1; remoteGlobalIDString = %s; remoteInfo = NotchDeskCore; }" % (project_id, core_target))
    dep_id = uid("dep:app->core")
    add("PBXTargetDependency", dep_id,
        "{isa = PBXTargetDependency; target = %s; targetProxy = %s; }" % (core_target, proxy_id))
    # Test target -> core
    proxy_ct = uid("proxy:coretest->core")
    add("PBXContainerItemProxy", proxy_ct,
        "{isa = PBXContainerItemProxy; containerPortal = %s; proxyType = 1; remoteGlobalIDString = %s; remoteInfo = NotchDeskCore; }" % (project_id, core_target))
    dep_ct = uid("dep:coretest->core")
    add("PBXTargetDependency", dep_ct,
        "{isa = PBXTargetDependency; target = %s; targetProxy = %s; }" % (core_target, proxy_ct))
    # App test target -> app
    proxy_at = uid("proxy:apptest->app")
    add("PBXContainerItemProxy", proxy_at,
        "{isa = PBXContainerItemProxy; containerPortal = %s; proxyType = 1; remoteGlobalIDString = %s; remoteInfo = NotchDesk; }" % (project_id, app_target))
    dep_at = uid("dep:apptest->app")
    add("PBXTargetDependency", dep_at,
        "{isa = PBXTargetDependency; target = %s; targetProxy = %s; }" % (app_target, proxy_at))
    # App test target -> core (it links the framework directly,
    # so it depends on it directly, not only through the app)
    proxy_atc = uid("proxy:apptest->core")
    add("PBXContainerItemProxy", proxy_atc,
        "{isa = PBXContainerItemProxy; containerPortal = %s; proxyType = 1; remoteGlobalIDString = %s; remoteInfo = NotchDeskCore; }" % (project_id, core_target))
    dep_atc = uid("dep:apptest->core")
    add("PBXTargetDependency", dep_atc,
        "{isa = PBXTargetDependency; target = %s; targetProxy = %s; }" % (core_target, proxy_atc))

    def target(oid: str, name: str, product_type: str, product_ref: str, phases: list[str],
               deps: list[str], config_list: str, package_products: Optional[list[str]] = None) -> None:
        # packageProductDependencies is what Xcode writes for a
        # target that uses a package product; the Frameworks-phase
        # build file alone doesn't link it. Only the app target
        # uses one, so the field is written only for it.
        pkg = ""
        if package_products:
            pkg = "packageProductDependencies = (%s); " % ", ".join(package_products)
        add("PBXNativeTarget", oid,
            "{isa = PBXNativeTarget; buildConfigurationList = %s; buildPhases = (%s); buildRules = (); dependencies = (%s); %sname = %s; productName = %s; productReference = %s; productType = \"%s\"; }" %
            (config_list, ", ".join(phases), ", ".join(deps), pkg, name, name, product_ref, product_type))

    # Config lists (filled below)
    app_configs = uid("configlist:app")
    core_configs = uid("configlist:core")
    coretest_configs = uid("configlist:coretest")
    apptest_configs = uid("configlist:apptest")
    project_configs = uid("configlist:project")

    target(app_target, "NotchDesk", "com.apple.product-type.application", app_product,
           [app_sources, fw_oid, res_oid, embed_oid], [dep_id], app_configs,
           package_products=[sparkle_prod])
    target(core_target, "NotchDeskCore", "com.apple.product-type.framework", core_product,
           [core_sources, fw_core], [], core_configs)
    target(coretest_target, "NotchDeskCoreTests", "com.apple.product-type.bundle.unit-test", coretest_product,
           [coretest_sources, fw_coretest], [dep_ct], coretest_configs)
    target(apptest_target, "NotchDeskTests", "com.apple.product-type.bundle.unit-test", apptest_product,
           [apptest_sources, fw_apptest], [dep_at, dep_atc], apptest_configs)

    # Build configurations --------------------------------------------
    def config(name: str, settings: dict[str, str]) -> str:
        oid = uid("config:%s:%s" % (name, "|".join("%s=%s" % kv for kv in sorted(settings.items()))))
        lines = " ".join("%s = %s;" % (k, q(v)) for k, v in settings.items())
        add("XCBuildConfiguration", oid,
            "{isa = XCBuildConfiguration; buildSettings = {%s}; name = %s; }" % (lines, name))
        return oid

    def config_list(oid: str, debug: str, release: str) -> None:
        add("XCConfigurationList", oid,
            "{isa = XCConfigurationList; buildConfigurations = (%s, %s); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release; }" % (debug, release))

    base_app = {
        "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon",
        "ASSETCATALOG_COMPILER_GENERATE_SWIFT_ASSET_SYMBOL_EXTENSIONS": "YES",
        "CLANG_ENABLE_MODULES": "YES",
        "CODE_SIGN_STYLE": "Automatic",
        "CURRENT_PROJECT_VERSION": "1",
        # Preserved from the existing project.pbxproj so setting
        # a Personal Team in Xcode survives regeneration; "" on
        # a fresh clone / in CI.
        "DEVELOPMENT_TEAM": existing_development_team(),
        "ENABLE_HARDENED_RUNTIME": "YES",  # Developer ID signing + notarisation require Hardened Runtime
        "INFOPLIST_FILE": "NotchDesk/Resources/Info.plist",
        "LD_RUNPATH_SEARCH_PATHS": "$(inherited) @executable_path/../Frameworks",
        "MACOSX_DEPLOYMENT_TARGET": "26.0",
        "MARKETING_VERSION": "1.0",
        "PRODUCT_BUNDLE_IDENTIFIER": "com.notchdesk.mac",
        "PRODUCT_NAME": "$(TARGET_NAME)",
        "SDKROOT": "macosx",
        "SWIFT_VERSION": "6.0",
        "SWIFT_EMBED_LIBRARIES_WITH_INSTALL": "YES",
    }
    # ENABLE_TESTABILITY is Debug-only: the app tests
    # @testable-import the app target, and Release shouldn't ship
    # test hooks.
    app_debug = config("Debug", {**base_app, "ENABLE_TESTABILITY": "YES", "CODE_SIGN_ENTITLEMENTS": "NotchDesk/Resources/NotchDesk-Debug.entitlements"})
    app_release = config("Release", {**base_app, "CODE_SIGN_ENTITLEMENTS": "NotchDesk/Resources/NotchDesk.entitlements"})
    config_list(app_configs, app_debug, app_release)

    base_core = {
        "CLANG_ENABLE_MODULES": "YES",
        "CURRENT_PROJECT_VERSION": "1",
        "DEFINES_MODULE": "YES",
        "DYLIB_COMPATIBILITY_VERSION": "1",
        "DYLIB_CURRENT_VERSION": "1",
        "DYLIB_INSTALL_NAME_BASE": "@rpath",
        # A framework needs an Info.plist to code-sign; without
        # this (and no INFOPLIST_FILE) the build fails with
        # "Cannot code sign because the target does not have an
        # Info.plist file and one is not being generated".
        "GENERATE_INFOPLIST_FILE": "YES",
        "INSTALL_PATH": "$(LOCAL_LIBRARY_DIR)/Frameworks",
        "MACOSX_DEPLOYMENT_TARGET": "26.0",
        "MARKETING_VERSION": "1.0",
        "PRODUCT_BUNDLE_IDENTIFIER": "com.notchdesk.mac.NotchDeskCore",
        "PRODUCT_NAME": "$(TARGET_NAME)",
        "SDKROOT": "macosx",
        "SKIP_INSTALL": "YES",
        "SWIFT_VERSION": "6.0",
    }
    # ENABLE_TESTABILITY is Debug-only, like the app target: the
    # core tests @testable-import NotchDeskCore, and Release
    # shouldn't ship test hooks.
    core_debug = config("Debug", {**base_core, "ENABLE_TESTABILITY": "YES"})
    core_release = config("Release", base_core)
    config_list(core_configs, core_debug, core_release)

    base_test = {
        "CLANG_ENABLE_MODULES": "YES",
        "CODE_SIGN_STYLE": "Automatic",
        "GENERATE_INFOPLIST_FILE": "YES",
        # Both test bundles link NotchDeskCore.framework (see the
        # Frameworks phases above); @executable_path covers the
        # app-hosted tests (the framework is embedded in the
        # app), @loader_path the test bundle itself.
        "LD_RUNPATH_SEARCH_PATHS": "$(inherited) @executable_path/../Frameworks @loader_path/../Frameworks",
        "MACOSX_DEPLOYMENT_TARGET": "26.0",
        "PRODUCT_BUNDLE_IDENTIFIER": "com.notchdesk.mac.$(TARGET_NAME)",
        "PRODUCT_NAME": "$(TARGET_NAME)",
        "SDKROOT": "macosx",
        "SWIFT_VERSION": "6.0",
    }
    ct_debug = config("Debug", {**base_test, "TEST_HOST": ""})
    ct_release = config("Release", {**base_test, "TEST_HOST": ""})
    config_list(coretest_configs, ct_debug, ct_release)
    # App-hosted tests need BUNDLE_LOADER as well as TEST_HOST to
    # link the app's symbols (@testable import). The core tests
    # load the framework instead, so they keep TEST_HOST "".
    at_debug = config("Debug", {**base_test, "TEST_HOST": "$(BUILT_PRODUCTS_DIR)/NotchDesk.app/Contents/MacOS/NotchDesk",
                                 "BUNDLE_LOADER": "$(TEST_HOST)"})
    at_release = config("Release", {**base_test, "TEST_HOST": "$(BUILT_PRODUCTS_DIR)/NotchDesk.app/Contents/MacOS/NotchDesk",
                                    "BUNDLE_LOADER": "$(TEST_HOST)"})
    config_list(apptest_configs, at_debug, at_release)

    proj_debug = config("Debug", {"ALWAYS_SEARCH_USER_PATHS": "NO"})
    proj_release = config("Release", {"ALWAYS_SEARCH_USER_PATHS": "NO"})
    config_list(project_configs, proj_debug, proj_release)

    # Project ----------------------------------------------------------
    add("PBXProject", project_id,
        "{isa = PBXProject; attributes = {LastSwiftUpdateCheck = 2600; LastUpgradeCheck = 2600; TargetAttributes = {%s = {CreatedOnToolsVersion = 26.0; }; %s = {CreatedOnToolsVersion = 26.0; }; %s = {CreatedOnToolsVersion = 26.0; }; %s = {CreatedOnToolsVersion = 26.0; }; }; }; buildConfigurationList = %s; compatibilityVersion = \"Xcode 16.0\"; developmentRegion = en; hasScannedForEncodings = 0; knownRegions = (en, Base, ); mainGroup = %s; packageReferences = (%s); productRefGroup = %s; projectDirPath = \"\"; projectRoot = \"\"; targets = (%s, %s, %s, %s); }" %
        (app_target, core_target, coretest_target, apptest_target, project_configs, main_group, sparkle_pkg, products_group,
         app_target, core_target, coretest_target, apptest_target))

    order = ["PBXBuildFile", "PBXContainerItemProxy", "PBXCopyFilesBuildPhase",
             "PBXFileReference", "PBXFrameworksBuildPhase", "PBXGroup",
             "PBXNativeTarget", "PBXProject", "PBXResourcesBuildPhase",
             "PBXSourcesBuildPhase", "PBXTargetDependency",
             "XCBuildConfiguration", "XCConfigurationList",
             "XCRemoteSwiftPackageReference", "XCSwiftPackageProductDependency"]
    lines = ["// !$*UTF8*$!", "{", "\tarchiveVersion = 1;", "\tclasses = {", "\t};",
             "\tobjectVersion = 56;", "\tobjects = {"]
    for section in order:
        if section not in objects:
            continue
        lines.append("\n/* Begin %s section */" % section)
        lines.extend(objects[section])
        lines.append("/* End %s section */" % section)
    lines += ["\t};", "\trootObject = %s;" % project_id, "}"]
    return "\n".join(lines) + "\n"


SCHEME_TEMPLATE = """<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2600" version="1.3">
   <BuildAction parallelizeBuildables="true" buildImplicitDependencies="true">
      <BuildActionEntries>
%s
      </BuildActionEntries>
   </BuildAction>
%s
   <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES">
      <MacroExpansion>
         <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="%s" BuildableName="%s" BlueprintName="%s" ReferencedContainer="container:NotchDesk.xcodeproj"/>
      </MacroExpansion>
   </LaunchAction>
   <ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES">
      <MacroExpansion>
         <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="%s" BuildableName="%s" BlueprintName="%s" ReferencedContainer="container:NotchDesk.xcodeproj"/>
      </MacroExpansion>
   </ProfileAction>
   <AnalyzeAction buildConfiguration="Debug"/>
   <ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
"""

TEST_ACTION = """   <TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES">
      <MacroExpansion>
         <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="%s" BuildableName="%s" BlueprintName="%s" ReferencedContainer="container:NotchDesk.xcodeproj"/>
      </MacroExpansion>
      <Testables>
         <TestableReference skipped="NO" parallelizable="YES">
            <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="%s" BuildableName="%s" BlueprintName="%s" ReferencedContainer="container:NotchDesk.xcodeproj"/>
         </TestableReference>
      </Testables>
   </TestAction>
"""


def buildable_entry(target_id: str, product_name: str, target_name: str) -> str:
    return (f'         <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" '
            f'buildForArchiving="YES" buildForAnalyzing="YES">\n'
            f'            <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target_id}" '
            f'BuildableName="{product_name}" BlueprintName="{target_name}" '
            f'ReferencedContainer="container:NotchDesk.xcodeproj"/>\n         </BuildActionEntry>')


def write_scheme(name: str, entries: str, test_action: str, launch_target: tuple[str, str, str]) -> None:
    tid, product, tname = launch_target
    content = SCHEME_TEMPLATE % (entries, test_action, tid, product, tname, tid, product, tname)
    with open(os.path.join(XCSCHEMES, name + ".xcscheme"), "w") as f:
        f.write(content)


def main() -> int:
    missing = check_required_resources()
    if missing:
        print("error: required resource(s) missing, refusing to "
              "generate a project that references them:", file=sys.stderr)
        for path in missing:
            print("  missing: %s" % path, file=sys.stderr)
        return 1
    os.makedirs(PROJ_DIR, exist_ok=True)
    os.makedirs(XCSCHEMES, exist_ok=True)
    pbxproj = build_pbxproj()
    with open(os.path.join(PROJ_DIR, "project.pbxproj"), "w") as f:
        f.write(pbxproj)

    app_t, core_t = uid("target:NotchDesk"), uid("target:NotchDeskCore")
    ct_t, at_t = uid("target:NotchDeskCoreTests"), uid("target:NotchDeskTests")

    # NotchDesk scheme: builds app + core (tests have their own
    # schemes).
    write_scheme("NotchDesk",
                 "\n".join([buildable_entry(app_t, "NotchDesk.app", "NotchDesk"),
                            buildable_entry(core_t, "NotchDeskCore.framework", "NotchDeskCore")]),
                 "", (app_t, "NotchDesk.app", "NotchDesk"))
    # Core tests scheme.
    write_scheme("NotchDeskCoreTests",
                 "\n".join([buildable_entry(core_t, "NotchDeskCore.framework", "NotchDeskCore"),
                            buildable_entry(ct_t, "NotchDeskCoreTests.xctest", "NotchDeskCoreTests")]),
                 TEST_ACTION % (ct_t, "NotchDeskCoreTests.xctest", "NotchDeskCoreTests",
                                ct_t, "NotchDeskCoreTests.xctest", "NotchDeskCoreTests"),
                 (ct_t, "NotchDeskCoreTests.xctest", "NotchDeskCoreTests"))
    # App tests scheme.
    write_scheme("NotchDeskTests",
                 "\n".join([buildable_entry(app_t, "NotchDesk.app", "NotchDesk"),
                            buildable_entry(core_t, "NotchDeskCore.framework", "NotchDeskCore"),
                            buildable_entry(at_t, "NotchDeskTests.xctest", "NotchDeskTests")]),
                 TEST_ACTION % (at_t, "NotchDeskTests.xctest", "NotchDeskTests",
                                at_t, "NotchDeskTests.xctest", "NotchDeskTests"),
                 (at_t, "NotchDeskTests.xctest", "NotchDeskTests"))

    print(f"app sources: {len(APP_SOURCES)}, core sources: {len(CORE_SOURCES)}, "
          f"core tests: {len(CORE_TEST_SOURCES)}, app tests: {len(APP_TEST_SOURCES)}")
    print("Wrote NotchDesk.xcodeproj/project.pbxproj + 3 shared schemes.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
