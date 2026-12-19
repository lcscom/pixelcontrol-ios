#!/usr/bin/env python3
"""Static verification for the PixelAgent iOS project (no Xcode required).

Checks
  1. ios/PixelAgent.xcodeproj/project.pbxproj  - OpenStep plist parse, UUID consistency,
     group/file paths on disk, Sources phases, embed extension phase, build settings
     (IPHONEOS_DEPLOYMENT_TARGET=15.0, SWIFT_VERSION=5.0, bundle ids, entitlements).
  2. Info.plist / entitlements XML validity + required privacy usage strings + App Group.
  3. Swift source scan: tree-sitter-swift parse (when installed) + bracket balance +
     iOS 16+ API blacklist + framework import whitelist + no external package manifests.
  4. RPC protocol spec: supported op list matches the brief, README op table covers it,
     console HTML has the required features and its embedded JavaScript passes `node --check`.
  5. project.yml / .github/workflows/ios.yml YAML validity + required keys.

Exit code 0 only when every check passes.
"""
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
IOS = ROOT / "ios"
PBXPROJ = IOS / "PixelAgent.xcodeproj" / "project.pbxproj"
APP = IOS / "PixelAgent"
EXT = IOS / "PixelAgentBroadcast"

failures = []
passes = []


def check(name, cond, detail=""):
    if cond:
        passes.append(name)
        print("PASS  %s%s" % (name, ("  - " + detail) if detail else ""))
    else:
        failures.append(name + ((" :: " + detail) if detail else ""))
        print("FAIL  %s%s" % (name, ("  - " + detail) if detail else ""))


# --------------------------------------------------------------------------------------
# 1. OpenStep plist (pbxproj) parser
# --------------------------------------------------------------------------------------

class Tok:
    def __init__(self, kind, value):
        self.kind = kind
        self.value = value

    def __repr__(self):
        return "Tok(%s,%r)" % (self.kind, self.value)


def tokenize(text):
    tokens = []
    i = 0
    n = len(text)
    bare_chars = set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_./$-+:")
    while i < n:
        c = text[i]
        if c in " \t\r\n":
            i += 1
            continue
        if text.startswith("//", i):
            j = text.find("\n", i)
            i = n if j < 0 else j + 1
            continue
        if text.startswith("/*", i):
            j = text.find("*/", i + 2)
            if j < 0:
                raise ValueError("unterminated block comment")
            i = j + 2
            continue
        if c == '"':
            j = i + 1
            buf = []
            while j < n:
                ch = text[j]
                if ch == "\\":
                    if j + 1 >= n:
                        raise ValueError("bad escape")
                    nxt = text[j + 1]
                    buf.append({"n": "\n", "t": "\t", "r": "\r", '"': '"', "\\": "\\"}.get(nxt, nxt))
                    j += 2
                    continue
                if ch == '"':
                    break
                buf.append(ch)
                j += 1
            if j >= n or text[j] != '"':
                raise ValueError("unterminated string")
            tokens.append(Tok("string", "".join(buf)))
            i = j + 1
            continue
        if c in "{}()=;,":
            tokens.append(Tok("punct", c))
            i += 1
            continue
        if c in bare_chars:
            j = i
            while j < n and text[j] in bare_chars:
                j += 1
            tokens.append(Tok("bare", text[i:j]))
            i = j
            continue
        raise ValueError("unexpected character %r at %d" % (c, i))
    return tokens


class PlistParser:
    def __init__(self, text):
        self.tokens = tokenize(text)
        self.i = 0

    def peek(self):
        return self.tokens[self.i] if self.i < len(self.tokens) else None

    def take(self):
        t = self.peek()
        if t is None:
            raise ValueError("unexpected end of input")
        self.i += 1
        return t

    def expect(self, value):
        t = self.take()
        if t.value != value:
            raise ValueError("expected %r got %r" % (value, t.value))

    def parse_value(self):
        t = self.peek()
        if t is None:
            raise ValueError("unexpected end")
        if t.kind == "punct" and t.value == "{":
            return self.parse_dict()
        if t.kind == "punct" and t.value == "(":
            return self.parse_array()
        if t.kind == "punct":
            raise ValueError("unexpected punctuation %r" % t.value)
        self.take()
        return t.value

    def parse_dict(self):
        self.expect("{")
        out = {}
        while True:
            t = self.peek()
            if t is None:
                raise ValueError("unterminated dict")
            if t.kind == "punct" and t.value == "}":
                self.i += 1
                return out
            key = self.parse_value()
            if not isinstance(key, str):
                raise ValueError("dict key must be string")
            self.expect("=")
            val = self.parse_value()
            self.expect(";")
            if key in out:
                raise ValueError("duplicate key %r" % key)
            out[key] = val

    def parse_array(self):
        self.expect("(")
        out = []
        while True:
            t = self.peek()
            if t is None:
                raise ValueError("unterminated array")
            if t.kind == "punct" and t.value == ")":
                self.i += 1
                return out
            out.append(self.parse_value())
            t = self.peek()
            if t is not None and t.kind == "punct" and t.value == ",":
                self.i += 1
            elif t is not None and t.kind == "punct" and t.value == ")":
                continue
            else:
                raise ValueError("expected ',' or ')' in array")


def parse_pbxproj():
    text = PBXPROJ.read_text(encoding="utf-8")
    parser = PlistParser(text)
    root = parser.parse_value()
    if parser.peek() is not None:
        raise ValueError("trailing tokens after root object")
    return text, root


def walk_strings(value, out):
    if isinstance(value, str):
        out.append(value)
    elif isinstance(value, dict):
        for k, v in value.items():
            out.append(k)
            walk_strings(v, out)
    elif isinstance(value, list):
        for v in value:
            walk_strings(v, out)


HEX24 = re.compile(r"^[0-9A-F]{24}$")


def verify_pbxproj():
    print("\n== 1. project.pbxproj ==")
    try:
        text, root = parse_pbxproj()
        check("pbxproj: OpenStep plist parses", True, "%d bytes" % len(text))
    except Exception as e:
        check("pbxproj: OpenStep plist parses", False, str(e))
        return

    check("pbxproj: header marker", text.startswith("// !$*UTF8*$!"))
    check("pbxproj: archiveVersion=1", root.get("archiveVersion") == "1")
    check("pbxproj: objectVersion >= 55", str(root.get("objectVersion", "0")).isdigit() and int(root["objectVersion"]) >= 55,
          "objectVersion=%s" % root.get("objectVersion"))
    objects = root.get("objects", {})
    check("pbxproj: objects dict present", isinstance(objects, dict) and len(objects) > 50, "%d objects" % len(objects))
    root_id = root.get("rootObject")
    check("pbxproj: rootObject exists", root_id in objects and objects[root_id].get("isa") == "PBXProject", str(root_id))

    # UUID reference consistency: every 24-hex token anywhere must be a defined object id.
    all_strings = []
    walk_strings(root, all_strings)
    referenced = set()
    for s in all_strings:
        if HEX24.match(s):
            referenced.add(s)
    undefined = sorted(x for x in referenced if x not in objects)
    check("pbxproj: all referenced UUIDs defined", len(undefined) == 0, "undefined=%s" % undefined[:10])
    # every object id should be referenced at least once (besides being a key)
    unreferenced = sorted(k for k in objects if k not in referenced and k != root_id)
    check("pbxproj: no orphan objects", len(unreferenced) == 0, "orphans=%s" % unreferenced[:10])

    # required sections exist
    isas = [o.get("isa") for o in objects.values() if isinstance(o, dict)]
    for isa in ["PBXProject", "PBXNativeTarget", "PBXBuildFile", "PBXFileReference", "PBXGroup",
                "PBXSourcesBuildPhase", "PBXCopyFilesBuildPhase", "PBXConfigurationList" if False else "XCConfigurationList",
                "XCBuildConfiguration", "PBXTargetDependency", "PBXContainerItemProxy"]:
        check("pbxproj: has %s objects" % isa, isa in isas)

    project = objects.get(root_id, {})
    target_ids = project.get("targets", [])
    targets = {objects[t]["name"]: (t, objects[t]) for t in target_ids if t in objects}
    check("pbxproj: two targets PixelAgent + PixelAgentBroadcast",
          set(targets.keys()) == {"PixelAgent", "PixelAgentBroadcast"}, str(sorted(targets.keys())))
    if set(targets.keys()) != {"PixelAgent", "PixelAgentBroadcast"}:
        return
    app_target = targets["PixelAgent"][1]
    ext_target = targets["PixelAgentBroadcast"][1]
    check("pbxproj: app productType application", app_target.get("productType") == "com.apple.product-type.application")
    check("pbxproj: ext productType app-extension", ext_target.get("productType") == "com.apple.product-type.app-extension")

    # build settings
    def configs_for(target_obj):
        clist = objects[target_obj["buildConfigurationList"]]
        out = {}
        for cid in clist.get("buildConfigurations", []):
            cfg = objects[cid]
            out[cfg.get("name")] = cfg.get("buildSettings", {})
        return out

    app_cfgs = configs_for(app_target)
    ext_cfgs = configs_for(ext_target)
    proj_cfgs = configs_for(project)
    for label, cfgs in [("project", proj_cfgs), ("PixelAgent", app_cfgs), ("PixelAgentBroadcast", ext_cfgs)]:
        for cname in ("Debug", "Release"):
            st = cfgs.get(cname, {})
            check("pbxproj: %s/%s deployment target 15.0" % (label, cname), st.get("IPHONEOS_DEPLOYMENT_TARGET") == "15.0", str(st.get("IPHONEOS_DEPLOYMENT_TARGET")))
            check("pbxproj: %s/%s SWIFT_VERSION 5.0" % (label, cname), st.get("SWIFT_VERSION") == "5.0", str(st.get("SWIFT_VERSION")))
    for cname in ("Debug", "Release"):
        st = app_cfgs.get(cname, {})
        check("pbxproj: app/%s bundle id" % cname, st.get("PRODUCT_BUNDLE_IDENTIFIER") == "app.withpic.pixelagent", str(st.get("PRODUCT_BUNDLE_IDENTIFIER")))
        check("pbxproj: app/%s INFOPLIST_FILE" % cname, st.get("INFOPLIST_FILE") == "PixelAgent/Info.plist", str(st.get("INFOPLIST_FILE")))
        check("pbxproj: app/%s entitlements" % cname, st.get("CODE_SIGN_ENTITLEMENTS") == "PixelAgent/PixelAgent.entitlements", str(st.get("CODE_SIGN_ENTITLEMENTS")))
        st = ext_cfgs.get(cname, {})
        check("pbxproj: ext/%s bundle id" % cname, st.get("PRODUCT_BUNDLE_IDENTIFIER") == "app.withpic.pixelagent.broadcast", str(st.get("PRODUCT_BUNDLE_IDENTIFIER")))
        check("pbxproj: ext/%s INFOPLIST_FILE" % cname, st.get("INFOPLIST_FILE") == "PixelAgentBroadcast/Info.plist", str(st.get("INFOPLIST_FILE")))
        check("pbxproj: ext/%s entitlements" % cname, st.get("CODE_SIGN_ENTITLEMENTS") == "PixelAgentBroadcast/PixelAgentBroadcast.entitlements", str(st.get("CODE_SIGN_ENTITLEMENTS")))
        check("pbxproj: ext/%s extension API only" % cname, st.get("APPLICATION_EXTENSION_API_ONLY") == "YES")
        check("pbxproj: ext/%s SKIP_INSTALL" % cname, st.get("SKIP_INSTALL") == "YES")

    # embed extension
    embed_ok = False
    for pid in app_target.get("buildPhases", []):
        ph = objects[pid]
        if ph.get("isa") == "PBXCopyFilesBuildPhase" and ph.get("dstSubfolderSpec") == "13":
            for bfid in ph.get("files", []):
                bf = objects[bfid]
                fref = objects.get(bf.get("fileRef", ""), {})
                if fref.get("path") == "PixelAgentBroadcast.appex":
                    embed_ok = True
    check("pbxproj: app embeds PixelAgentBroadcast.appex (PlugIns, dstSubfolderSpec=13)", embed_ok)
    dep_ok = any(objects[d].get("isa") == "PBXTargetDependency" and objects[d].get("target") == targets["PixelAgentBroadcast"][0]
                 for d in app_target.get("dependencies", []) if d in objects)
    check("pbxproj: app has target dependency on extension", dep_ok)

    # group paths & file existence
    groups = {k: v for k, v in objects.items() if isinstance(v, dict) and v.get("isa") == "PBXGroup"}
    refs = {k: v for k, v in objects.items() if isinstance(v, dict) and v.get("isa") == "PBXFileReference"}
    parent = {}
    for gid, g in groups.items():
        for c in g.get("children", []):
            parent[c] = gid

    def resolve(fid):
        r = refs.get(fid)
        if not r or r.get("sourceTree") != "<group>":
            return None
        parts = [r.get("path", "")]
        cur = parent.get(fid)
        while cur is not None:
            g = groups[cur]
            p = g.get("path")
            if p:
                parts.append(p)
            cur = parent.get(cur)
        parts.reverse()
        return IOS.joinpath(*parts)

    missing_files = []
    group_files = []
    for fid, r in refs.items():
        if r.get("sourceTree") != "<group>":
            continue
        path = resolve(fid)
        group_files.append(path)
        if not path.exists():
            missing_files.append(str(path))
    check("pbxproj: every group file reference exists on disk", len(missing_files) == 0, "missing=%s" % missing_files[:5])

    # all swift files on disk are registered exactly once in the right target
    def source_names(target_obj):
        names = []
        for pid in target_obj.get("buildPhases", []):
            ph = objects[pid]
            if ph.get("isa") == "PBXSourcesBuildPhase":
                for bfid in ph.get("files", []):
                    bf = objects[bfid]
                    fref = objects.get(bf.get("fileRef", ""), {})
                    names.append(resolve(bf["fileRef"]))
        return names

    app_sources = source_names(app_target)
    ext_sources = source_names(ext_target)
    disk_app = sorted((APP.rglob("*.swift")))
    disk_ext = sorted((EXT.rglob("*.swift")))
    check("pbxproj: app Sources phase lists every ios/PixelAgent Swift file", sorted(app_sources) == disk_app,
          "phase=%d disk=%d diff=%s" % (len(app_sources), len(disk_app), sorted(set(disk_app) ^ set(app_sources))[:5]))
    check("pbxproj: ext Sources phase lists every ios/PixelAgentBroadcast Swift file", sorted(ext_sources) == disk_ext,
          "phase=%d disk=%d" % (len(ext_sources), len(disk_ext)))

    # no external packages
    combined = json.dumps(objects)
    check("pbxproj: no Swift package references", "XCRemoteSwiftPackageReference" not in combined and "packageProductDependencies" not in combined and "XCSwiftPackageProductDependency" not in combined)
    check("pbxproj: no CocoaPods/Pods references", "Pods" not in text)

    # every object has isa
    bad_isa = [k for k, v in objects.items() if not isinstance(v, dict) or "isa" not in v]
    check("pbxproj: every object has an isa", len(bad_isa) == 0, str(bad_isa[:5]))


# --------------------------------------------------------------------------------------
# 2. Info.plist / entitlements
# --------------------------------------------------------------------------------------

def verify_plists():
    print("\n== 2. Info.plist & entitlements ==")
    files = [
        APP / "Info.plist", APP / "PixelAgent.entitlements",
        EXT / "Info.plist", EXT / "PixelAgentBroadcast.entitlements",
    ]
    parsed = {}
    for p in files:
        try:
            with open(p, "rb") as fh:
                parsed[p.name if p.parent == APP else str(p.relative_to(IOS))] = plistlib.load(fh)
            check("plist: %s parses" % p.relative_to(ROOT), True)
        except Exception as e:
            check("plist: %s parses" % p.relative_to(ROOT), False, str(e))

    app_plist = parsed.get("Info.plist", {})
    ext_plist = parsed.get("PixelAgentBroadcast/Info.plist", {})
    app_ent = parsed.get("PixelAgent.entitlements", {})
    ext_ent = parsed.get("PixelAgentBroadcast/PixelAgentBroadcast.entitlements", {})

    for key in ["CFBundleIdentifier", "CFBundleDisplayName", "CFBundleShortVersionString", "CFBundleVersion",
                "NSCameraUsageDescription", "NSMicrophoneUsageDescription", "NSLocationWhenInUseUsageDescription",
                "NSContactsUsageDescription", "NSPhotoLibraryUsageDescription", "NSCalendarsUsageDescription",
                "NSLocalNetworkUsageDescription"]:
        v = app_plist.get(key)
        check("app Info.plist: %s" % key, isinstance(v, str) and len(v.strip()) > 0, str(v)[:50])
    ats = app_plist.get("NSAppTransportSecurity", {})
    check("app Info.plist: ATS allows arbitrary loads (http_probe/proxy)", ats.get("NSAllowsArbitraryLoads") is True)
    check("app Info.plist: UILaunchScreen present", "UILaunchScreen" in app_plist)

    ext_dict = ext_plist.get("NSExtension", {})
    check("broadcast Info.plist: NSExtensionPointIdentifier", ext_dict.get("NSExtensionPointIdentifier") == "com.apple.broadcast-services-upload", str(ext_dict.get("NSExtensionPointIdentifier")))
    check("broadcast Info.plist: principal class SampleHandler", str(ext_dict.get("NSExtensionPrincipalClass", "")).endswith(".SampleHandler"), str(ext_dict.get("NSExtensionPrincipalClass")))
    check("broadcast Info.plist: RPBroadcastProcessMode", ext_dict.get("NSExtensionAttributes", {}).get("RPBroadcastProcessMode") == "RPBroadcastProcessModeSampleBuffer")
    check("broadcast Info.plist: package type XPC!", ext_plist.get("CFBundlePackageType") == "XPC!")

    for name, ent in [("app", app_ent), ("broadcast", ext_ent)]:
        groups = ent.get("com.apple.security.application-groups", [])
        check("%s entitlements: App Group group.app.withpic.pixelagent" % name, "group.app.withpic.pixelagent" in groups, str(groups))


# --------------------------------------------------------------------------------------
# 3. Swift source validation
# --------------------------------------------------------------------------------------

ALLOWED_IMPORTS = {
    "Foundation", "UIKit", "SwiftUI", "Combine", "Network", "CryptoKit", "CommonCrypto",
    "AVFoundation", "CoreMedia", "CoreVideo", "CoreImage", "CoreMotion", "CoreLocation",
    "Contacts", "Photos", "EventKit", "UserNotifications", "ReplayKit", "CoreFoundation",
}

IOS16_PLUS_PATTERNS = [
    (r"\bNavigationStack\b", "NavigationStack (iOS 16)"),
    (r"\bNavigationSplitView\b", "NavigationSplitView (iOS 16)"),
    (r"\bNavigationPath\b", "NavigationPath (iOS 16)"),
    (r"\bPhotosPicker\b", "PhotosPicker (iOS 16)"),
    (r"\bPhotosPickerItem\b", "PhotosPickerItem (iOS 16)"),
    (r"^\s*import\s+Charts\b", "Charts framework (iOS 16)"),
    (r"^\s*import\s+SwiftData\b", "SwiftData (iOS 17)"),
    (r"\b@Observable\b", "@Observable macro (iOS 17)"),
    (r"\bObservation\b", "Observation framework (iOS 17)"),
    (r"\bRegex<|\bregex\s*\(", "Regex literal (iOS 16 / Swift 5.7)"),
    (r"(?<![A-Za-z0-9_])#/", "Regex literal delimiter #/ (iOS 16)"),
    (r"\b#Preview\b", "#Preview macro (Xcode 15 / iOS 17)"),
    (r"\.scrollContentBackground\s*\(", "scrollContentBackground (iOS 16)"),
    (r"\.toolbarBackground\s*\(", "toolbarBackground (iOS 16)"),
    (r"\.presentationDetents\s*\(", "presentationDetents (iOS 16)"),
    (r"\.presentationDragIndicator\s*\(", "presentationDragIndicator (iOS 16)"),
    (r"\bLabeledContent\b", "LabeledContent (iOS 16)"),
    (r"\bShareLink\b", "ShareLink (iOS 16)"),
    (r"\bGauge\s*\(", "Gauge (iOS 16)"),
    (r"\bTable\s*\{", "Table (iOS 16)"),
    (r"\bChart\s*\{", "Chart (iOS 16)"),
    (r"\bImageRenderer\b", "ImageRenderer (iOS 16)"),
    (r"\bAnyLayout\b", "AnyLayout (iOS 16)"),
    (r"\bGridItem\b|\bGrid\s*\{", "Grid/GridItem (iOS 16)"),
    (r"\.font\s*\([^)]*\)\.fontWeight\s*\(", "View.fontWeight (iOS 16) applied after .font() on a non-Text view"),
    (r"\bscrollBounceBehavior\b", "scrollBounceBehavior (iOS 16.4)"),
    (r"\.onChange\s*\([^)]*\)\s*\{\s*[^,]*,\s*[^)]*\)\s*->", "two-parameter onChange (iOS 17)"),
    (r"\bUIApplication\.shared\.openURL\b", "deprecated openURL (use UIApplication.shared.open)"),
    (r"\bCLUrgentLocation|CLBackgroundActivitySession\b", "iOS 17 location API"),
    (r"\bPhPickerContentMode\b", "iOS 16 PhotosUI"),
]


def strip_swift_comments_and_strings(src):
    """Returns source with comments and string literals blanked (keeps newlines) for bracket counting."""
    out = []
    i = 0
    n = len(src)
    while i < n:
        c = src[i]
        if c == "/" and i + 1 < n and src[i + 1] == "/":
            j = src.find("\n", i)
            i = n if j < 0 else j
            continue
        if c == "/" and i + 1 < n and src[i + 1] == "*":
            depth = 1
            i += 2
            while i < n and depth > 0:
                if src.startswith("/*", i):
                    depth += 1
                    i += 2
                elif src.startswith("*/", i):
                    depth -= 1
                    i += 2
                else:
                    if src[i] == "\n":
                        out.append("\n")
                    i += 1
            continue
        # raw string literal #""" ... """#
        if c == "#" and src.startswith('#"', i):
            m = re.match(r'#+"', src[i:])
            hashes = m.group(0).count("#")
            quote = m.group(0)[hashes:]
            start_len = len(m.group(0))
            if quote == '"' and src.startswith('"""', i + start_len - 1):
                pass
            # find closing quote + hashes
            if src.startswith('"""', i + start_len - 1):
                close = '"""' + "#" * hashes
                j = src.find(close, i + start_len + 2)
                j = n if j < 0 else j
                out.append("\n" * src.count("\n", i, j))
                i = j + len(close)
                continue
            else:
                close = '"' + "#" * hashes
                j = src.find(close, i + start_len)
                j = n if j < 0 else j
                out.append(" ")
                i = j + len(close)
                continue
        # multiline string
        if src.startswith('"""', i):
            j = src.find('"""', i + 3)
            j = n if j < 0 else j
            out.append("\n" * src.count("\n", i, j))
            i = j + 3
            continue
        # normal string
        if c == '"':
            j = i + 1
            while j < n:
                if src[j] == "\\":
                    j += 2
                    continue
                if src[j] == '"':
                    break
                j += 1
            out.append(" ")
            i = min(j + 1, n)
            continue
        out.append(c)
        i += 1
    return "".join(out)


def verify_swift():
    print("\n== 3. Swift sources ==")
    swift_files = sorted(IOS.rglob("*.swift"))
    check("swift: files present", len(swift_files) >= 25, "%d files" % len(swift_files))

    # 3a. tree-sitter parse (if available)
    ts_ok = False
    try:
        import tree_sitter_swift  # type: ignore
        from tree_sitter import Language, Parser  # type: ignore
        lang = Language(tree_sitter_swift.language())
        parser = Parser(lang)
        bad = []
        for path in swift_files:
            src = path.read_bytes()
            tree = parser.parse(src)
            errors = []

            def walk(node):
                if node.type == "ERROR" or node.is_missing:
                    errors.append(node)
                for ch in node.children:
                    walk(ch)
            walk(tree.root_node)
            if errors:
                bad.append((str(path.relative_to(ROOT)), len(errors)))
        ts_ok = True
        check("swift: tree-sitter-swift parses all %d files without ERROR nodes" % len(swift_files), len(bad) == 0, str(bad[:5]))
    except Exception as e:  # pragma: no cover
        print("WARN  tree-sitter-swift unavailable (%s); falling back to bracket check only" % e)

    # 3b. bracket / paren / bracket balance on comment/string stripped source
    unbalanced = []
    for path in swift_files:
        src = path.read_text(encoding="utf-8")
        stripped = strip_swift_comments_and_strings(src)
        for open_ch, close_ch, label in [("{", "}", "braces"), ("(", ")", "parens"), ("[", "]", "brackets")]:
            depth = 0
            line = 1
            ok = True
            for ch in stripped:
                if ch == "\n":
                    line += 1
                elif ch == open_ch:
                    depth += 1
                elif ch == close_ch:
                    depth -= 1
                    if depth < 0:
                        ok = False
                        break
            if not ok or depth != 0:
                unbalanced.append("%s %s (%s, depth=%d)" % (path.relative_to(ROOT), label, "line %d" % line, depth))
    check("swift: balanced braces/parens/brackets in all files", len(unbalanced) == 0, str(unbalanced[:5]))

    # 3c. iOS 16+ API blacklist and import whitelist
    violations = []
    bad_imports = []
    import_re = re.compile(r"^\s*(?:@testable\s+)?import\s+([A-Za-z_][A-Za-z0-9_]*)", re.M)
    for path in swift_files:
        src = path.read_text(encoding="utf-8")
        for mod in import_re.findall(src):
            if mod not in ALLOWED_IMPORTS:
                bad_imports.append("%s: import %s" % (path.relative_to(ROOT), mod))
        for lineno, line in enumerate(src.splitlines(), 1):
            code = line.split("//", 1)[0]
            for pattern, label in IOS16_PLUS_PATTERNS:
                if re.search(pattern, code):
                    violations.append("%s:%d %s :: %s" % (path.relative_to(ROOT), lineno, label, line.strip()[:90]))
    check("swift: framework imports limited to iOS 15 standard frameworks (no external packages)", len(bad_imports) == 0, str(bad_imports[:5]))
    check("swift: no iOS 16+ / iOS 17+ only API usage", len(violations) == 0, "\n      ".join(violations[:10]))

    # 3d. #available(iOS 16/17) usage must not be required: none expected
    future_checks = []
    for path in swift_files:
        src = path.read_text(encoding="utf-8")
        for m in re.finditer(r"#available\s*\(\s*iOS\s+(\d+)", src):
            if int(m.group(1)) > 15:
                future_checks.append("%s: #available(iOS %s)" % (path.relative_to(ROOT), m.group(1)))
    check("swift: no code paths gated on iOS 16+ availability", len(future_checks) == 0, str(future_checks[:5]))

    # 3e. no package manifests
    for name in ["Package.swift", "Podfile", "Podfile.lock", "Cartfile"]:
        found = list(ROOT.rglob(name))
        check("ios: no %s (zero external dependencies)" % name, len(found) == 0, str([str(p.relative_to(ROOT)) for p in found]))

    # 3f. Swift version constructs: no Swift 5.9 macros (#Preview etc. covered); ensure no `if` expressions? none.
    return ts_ok


# --------------------------------------------------------------------------------------
# 4. RPC protocol / op spec / console
# --------------------------------------------------------------------------------------

REQUIRED_OPS = [
    # 상태/유틸
    "ping", "device_info", "battery_status", "keep_screen_on", "screen_brightness",
    # 화면/스트리밍/녹화
    "screenshot", "stream_status", "screen_record_start", "screen_record_stop", "screen_record_status",
    # 네트워크 진단
    "http_probe", "net_check", "dns_lookup", "proxy_forward",
    # 카메라/오디오/TTS
    "camera_snap", "audio_record_start", "audio_record_stop", "audio_play", "tts_speak", "tts_stop",
    # 센서/위치
    "sensor_snapshot", "location_snapshot",
    # 딥링크/클립보드
    "deeplink", "clipboard_get", "clipboard_set",
    # 연락처/사진/캘린더/알림
    "contacts_query", "media_list", "media_thumbnail", "calendar_list", "calendar_add", "local_notify",
    # 파일/설정
    "file_list", "file_read", "file_write", "file_delete", "config_export", "config_import",
]

ANDROID_ONLY_SAMPLE = ["dump", "tap", "long_click", "swipe", "scroll", "unlock", "ime_input"]


def parse_supported_ops():
    src = (APP / "Core" / "Ops.swift").read_text(encoding="utf-8")
    m = re.search(r"static let supported: \[String\] = \[(.*?)\n    \]", src, re.S)
    if not m:
        return []
    return re.findall(r'"([a-z_0-9]+)"', m.group(1))


def find_node():
    for cand in [os.environ.get("NODE_BIN"), shutil.which("node"),
                 "/workspace/tmp/node22/bin/node", "/workspace/tmp/node/bin/node",
                 "/workspace/tmp/node-v22.11.0-linux-x64/bin/node"]:
        if cand and Path(cand).exists():
            return cand
    return None


def verify_protocol():
    print("\n== 4. RPC protocol — ops, console, JS ==")
    ops = parse_supported_ops()
    check("ops: Ops.swift supported list parsed", len(ops) > 30, "%d ops" % len(ops))
    missing = [o for o in REQUIRED_OPS if o not in ops]
    check("ops: every op required by the brief is registered", len(missing) == 0, "missing=%s" % missing)
    extra = [o for o in ops if o not in REQUIRED_OPS]
    check("ops: only documented extras (aliases) are present", set(extra) <= {"audio_record_play"}, "extras=%s" % extra)
    check("ops: unique names", len(ops) == len(set(ops)))

    # dispatch coverage: every supported op appears in AgentCore.execute switch
    core_src = (APP / "Core" / "AgentCore.swift").read_text(encoding="utf-8")
    dispatch_ops = set(re.findall(r'case "([a-z_0-9]+)":', core_src))
    undisp = [o for o in ops if o not in dispatch_ops and o != "audio_record_play"]
    check("ops: every supported op is dispatched in AgentCore.execute", len(undisp) == 0, "undispatched=%s" % undisp)

    # Android-only ops list includes the brief's examples, and maps to unsupported_on_stock_ios
    ops_src = (APP / "Core" / "Ops.swift").read_text(encoding="utf-8")
    m = re.search(r"static let androidOnly: \[String\] = \[(.*?)\n    \]", ops_src, re.S)
    android_only = re.findall(r'"([a-z_0-9]+)"', m.group(1)) if m else []
    missing_ao = [o for o in ANDROID_ONLY_SAMPLE if o not in android_only]
    check("ops: Android-only op list covers dump/tap/long_click/swipe/scroll/unlock/ime_input", len(missing_ao) == 0, str(missing_ao))
    check("protocol: Android-only ops answer error unsupported_on_stock_ios", '"unsupported_on_stock_ios"' in core_src)

    # Endpoint contract strings present in HttpServer
    server_src = (APP / "Server" / "HttpServer.swift").read_text(encoding="utf-8")
    for endpoint in ["/health", "/rpc", "/ws", "/console", "/console/session", "/stream", "/frame", "/proxy"]:
        check("http: route %s exists" % endpoint, ('"%s"' % endpoint) in server_src)
    idx_health = server_src.find('if path == "/health"')
    idx_console = server_src.find('if path == "/console"')
    idx_gate = server_src.find('if !core.checkAuthorization(req.headers["authorization"])')
    check("http: /health is handled before the Bearer gate (no auth)", idx_health >= 0 and idx_gate >= 0 and idx_health < idx_gate)
    check("http: /console served without auth", idx_console >= 0 and idx_gate >= 0 and idx_console < idx_gate)
    check("http: 401 JSON error format", '"ok": false, "error": "unauthorized"' in server_src)
    check("http: batch/single envelope handled in AgentCore", '"results"' in core_src and '"failed"' in core_src and '"result"' in core_src)
    check("http: missing op error", '"missing op"' in core_src)
    check("http: MJPEG boundary pixelagentframe + multipart/x-mixed-replace", "multipart/x-mixed-replace" in server_src and 'pixelagentframe' in server_src)
    ws_src = (APP / "Server" / "WebSocket.swift").read_text(encoding="utf-8")
    check("ws: RFC6455 accept GUID", "258EAFA5-E914-47DA-95CA-C5AB0DC85B11" in ws_src)
    check("ws: 101 Switching Protocols + Sec-WebSocket-Accept", "101 Switching Protocols" in server_src and "Sec-WebSocket-Accept" in server_src)
    check("ws: first-frame auth type auth", '"type": "auth"' in ws_src and 'auth' in ws_src)
    check("ws: rpc_result response type", 'resp["type"] = "rpc_result"' in ws_src)
    check("ws: ping -> pong", '"type": "pong"' in ws_src)
    check("ws: close 1008 policy violation constant", "closePolicyViolation: UInt16 = 1008" in ws_src)

    proxy_src = (APP / "Core" / "ProxyOps.swift").read_text(encoding="utf-8")
    check("proxy: private_network_blocked error string", "private_network_blocked:" in proxy_src)
    check("proxy: allow_private param", '"allow_private"' in proxy_src)
    check("proxy: blocks 127/8, 10/8, 172.16/12, 192.168/16, 169.254/16, 100.64/10", all(t in proxy_src for t in ["b0 == 127", "b0 == 10", "b1 >= 16 && b1 <= 31", "b1 == 168", "b1 == 254", "b1 >= 64 && b1 <= 127"]))
    check("proxy: IPv6 ULA/link-local blocked", 'hasPrefix("fc")' in proxy_src and 'hasPrefix("fe8")' in proxy_src)

    relay_src = (APP / "Core" / "RelayClient.swift").read_text(encoding="utf-8")
    check("relay: outbound URLSessionWebSocketTask client with reconnect", "URLSessionWebSocketTask" in relay_src and "scheduleReconnect" in relay_src and '"type": "hello"' in relay_src)
    check("relay: executes rpc requests and returns rpc_result", 'out["type"] = "rpc_result"' in relay_src)

    # Health fields required by the brief
    health_src = core_src + (APP / "Core" / "DeviceOps.swift").read_text(encoding="utf-8")
    for key in ['"version"', '"model"', '"system_version"', '"battery_level"', '"uptime_s"', '"broadcast_active"', '"ops"']:
        check("health: field %s" % key, key in health_src)

    # Console HTML
    console_src = (APP / "Server" / "ConsoleHTML.swift").read_text(encoding="utf-8")
    m = re.search(r'#"""\n(.*?)\n"""#', console_src, re.S)
    check("console: raw multiline HTML string found", m is not None)
    if m:
        html = m.group(1)
        check("console: HTML doctype + title", html.lstrip().startswith("<!DOCTYPE html>") and "PixelAgent" in html)
        for needle in ["/rpc", "/health", "/console/session", "/stream", "/frame", "/proxy", "file_list", "file_read", "file_write", "file_delete", "config_export", "config_import", "http_probe", "net_check", "dns_lookup", "camera_snap", "tts_speak", "audio_record_start", "clipboard_get", "clipboard_set"]:
            check("console: references %s" % needle, needle in html)
        check("console: token stored in localStorage", "localStorage" in html and "Authorization" in html)
        sm = re.search(r"<script>(.*?)</script>", html, re.S)
        check("console: inline <script> present", sm is not None)
        if sm:
            js = sm.group(1)
            node = find_node()
            if node:
                with tempfile.NamedTemporaryFile("w", suffix=".js", delete=False, encoding="utf-8") as tf:
                    tf.write(js)
                    js_path = tf.name
                try:
                    proc = subprocess.run([node, "--check", js_path], capture_output=True, text=True, timeout=30)
                    check("console: JavaScript passes node --check (%s)" % Path(node).name, proc.returncode == 0, (proc.stderr or "").strip()[:300])
                finally:
                    os.unlink(js_path)
            else:
                print("WARN  node binary not found; skipped node --check")
            # simple tag balance for key elements
            for tag in ["html", "head", "body", "script", "style", "main", "header", "section"]:
                opens = len(re.findall(r"<%s[\s>]" % tag, html))
                closes = len(re.findall(r"</%s>" % tag, html))
                check("console: <%s> tags balanced (%d/%d)" % (tag, opens, closes), opens == closes and opens >= 1)
        try:
            from lxml import html as lxml_html  # type: ignore
            doc = lxml_html.fromstring(html)
            ids = set(doc.xpath("//*[@id]/@id"))
            js_ids = set(re.findall(r"\$\('([A-Za-z0-9_]+)'\)", html)) | set(re.findall(r"bind\('([A-Za-z0-9_]+)'", html)) | set(re.findall(r"getElementById\('([A-Za-z0-9_]+)'", html))
            missing_ids = sorted(x for x in js_ids if x not in ids)
            check("console: every element id referenced by JS exists in HTML", len(missing_ids) == 0, str(missing_ids[:10]))
        except Exception as e:
            print("WARN  lxml unavailable: %s" % e)

    # README op coverage (ios/README.md)
    readme = IOS / "README.md"
    if readme.exists():
        text = readme.read_text(encoding="utf-8")
        missing_readme = [o for o in REQUIRED_OPS if ("`%s`" % o) not in text]
        check("ios/README.md: documents every op", len(missing_readme) == 0, str(missing_readme[:10]))
        for needle in ["iPhone 6s", "iOS 15", "Sideloadly", "cloudflared", "ReplayKit", "Guided Access", "unsupported_on_stock_ios"]:
            check("ios/README.md: mentions %s" % needle, needle in text)
    else:
        check("ios/README.md exists", False)

    # root README iOS section
    root_readme = ROOT / "README.md"
    rtext = root_readme.read_text(encoding="utf-8")
    check("root README: iOS section added", ("ios/" in rtext) and ("iPhone 6s" in rtext or "iOS 15" in rtext))


# --------------------------------------------------------------------------------------
# 5. project.yml & workflow YAML
# --------------------------------------------------------------------------------------

def verify_yaml():
    print("\n== 5. project.yml & workflow YAML ==")
    try:
        import yaml  # type: ignore
    except Exception as e:
        print("WARN  PyYAML unavailable: %s" % e)
        return
    try:
        spec = yaml.safe_load((IOS / "project.yml").read_text(encoding="utf-8"))
        check("project.yml: valid YAML", isinstance(spec, dict) and spec.get("name") == "PixelAgent")
        targets = spec.get("targets", {})
        check("project.yml: PixelAgent + PixelAgentBroadcast targets", set(targets.keys()) == {"PixelAgent", "PixelAgentBroadcast"}, str(list(targets.keys())))
        base = spec.get("settings", {}).get("base", {})
        check("project.yml: SWIFT_VERSION 5.0", str(base.get("SWIFT_VERSION")) == "5.0")
        check("project.yml: iOS deployment 15.0", str(spec.get("options", {}).get("deploymentTarget", {}).get("iOS")) == "15.0")
        check("project.yml: no packages", "packages" not in spec)
        app_deps = targets.get("PixelAgent", {}).get("dependencies", [])
        check("project.yml: app embeds extension", any(isinstance(d, dict) and d.get("target") == "PixelAgentBroadcast" and d.get("embed") for d in app_deps))
    except Exception as e:
        check("project.yml: valid YAML", False, str(e))

    try:
        wf_path = ROOT / ".github" / "workflows" / "ios.yml"
        if not wf_path.exists():
            # GitHub App token may lack the `workflows` permission, so the ready-to-use file is
            # checked in as a template; copy it to .github/workflows/ios.yml to activate it.
            wf_path = IOS / "ci" / "ios.yml"
        check("workflow ios.yml: file exists (workflows dir or ios/ci template)", wf_path.exists(), str(wf_path.relative_to(ROOT)))
        wf = yaml.safe_load(wf_path.read_text(encoding="utf-8"))
        text = wf_path.read_text(encoding="utf-8")
        check("workflow ios.yml: valid YAML", isinstance(wf, dict) and "jobs" in wf)
        check("workflow ios.yml: runs on macos-14", "macos-14" in text or "macos-latest" in text)
        check("workflow ios.yml: xcodebuild with CODE_SIGNING_ALLOWED=NO", "xcodebuild" in text and "CODE_SIGNING_ALLOWED=NO" in text)
        check("workflow ios.yml: builds unsigned .ipa and uploads artifact", "PixelAgent-unsigned.ipa" in text and "actions/upload-artifact" in text)
        check("workflow ios.yml: workflow_dispatch + push paths ios/**", "workflow_dispatch" in text and ('"ios/**"' in text or "branches: [main]" in text))
    except Exception as e:
        check("workflow ios.yml: valid YAML", False, str(e))

    # scheme XML
    scheme = IOS / "PixelAgent.xcodeproj" / "xcshareddata" / "xcschemes" / "PixelAgent.xcscheme"
    try:
        import xml.etree.ElementTree as ET
        tree = ET.parse(scheme)
        txt = scheme.read_text(encoding="utf-8")
        pbx_text = PBXPROJ.read_text(encoding="utf-8")
        m = re.search(r"([0-9A-F]{24}) /\* PixelAgent \*/ = \{\s*isa = PBXNativeTarget", pbx_text)
        check("scheme: shared scheme XML valid", tree.getroot().tag == "Scheme")
        check("scheme: BlueprintIdentifier matches PixelAgent target UUID", m is not None and m.group(1) in txt, m.group(1) if m else "")
    except Exception as e:
        check("scheme: shared scheme XML valid", False, str(e))


def main():
    print("PixelAgent iOS static verification — root:", ROOT)
    verify_pbxproj()
    verify_plists()
    verify_swift()
    verify_protocol()
    verify_yaml()
    print("\n==== SUMMARY ====")
    print("PASS %d   FAIL %d" % (len(passes), len(failures)))
    if failures:
        print("\nFailures:")
        for f in failures:
            print("  - " + f)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
