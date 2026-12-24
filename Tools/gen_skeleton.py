#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""从 CarMode 5.0 的 Mach-O 符号表还原"声明级"接口清单。

做什么：
  1. 读 Mach-O 的 LC_SYMTAB，拿到全部符号名（纯 Python，不依赖 lief）。
  2. 取出属于 CarMode 模块自有顶层类型（69 个，见 tools/types.json 的 own）的符号。
  3. 调用 swift-demangle 反修饰，把函数签名、存储属性（direct field offset）整理成
     每个类型一份 interface 草稿。
  4. 按子系统写到 reconstructed/CarMode/*.swiftinterface。

不做什么：
  - 不还原函数体；SwiftUI 视图体、闭包逻辑都不可能从符号表恢复。
  - 生成的 .swiftinterface 只是线索清单，不可直接编译。

用法：
  python3 tools/gen_skeleton.py path/to/Payload/CarMode.app/CarMode \
      [--swift-demangle /path/to/swift-demangle] [--out reconstructed/CarMode]
"""
import argparse
import json
import os
import re
import struct
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))

GROUPS = {
    "CarLink": ["CarLinkOutput", "CarLinkBluetooth", "CarLinkMusic"],
    "CarLife": ["CarLifeSession", "CarLifeExternalAccessory", "CarLifeMusicConverter"],
    "EasyConn": ["EasyConnOutput", "EasyConnTranscoder", "EasyConnWire"],
    "Projection": ["BrowserProjection", "BrowserJPEGEncoder", "BrowserBackgroundAudio",
                   "ProjectionOutput", "ProjectionRoute", "ProjectionTouchRouter", "SessionGate",
                   "LivePictureIn", "LivePictureInPicture", "Surface", "SurfaceHost", "SurfaceView",
                   "H264AccessUnit", "H264DeliveryBuffer", "H264Sample", "VideoSize",
                   "PreviewTouchGesture", "MotorcycleOutputAdapter", "MotorcycleVideo", "ZeehoVideo"],
    "Bike": ["BikeConfiguration", "BikeEasyConnDiscovery", "BikeEngine", "BikeNetworkView",
             "BikePickerView", "BikePickere11V", "BikeProfile", "InstrumentQRScanner", "Brand"],
    "UI": ["NetworkSettingsView", "LogView", "LogFileExporter", "LogRedactor", "Log", "AppTheme",
           "ColorResource", "ImageResource", "LicenseView", "Panel", "QRPage", "ReleaseList",
           "UpdateSection", "ShareSheet", "TextPage", "DiagnosticArchive", "DiagnosticEvent",
           "CarModeDiagnostics", "CarModeSession", "CarModeUpdates", "WiFiPasswordStore"],
    "Core": ["DisplayFit", "DisplayOrientation", "DisplayResolution", "ResourceBundleClass"],
}

MODULE_STRIP = [
    "Swift.", "Foundation.", "CoreGraphics.", "CoreFoundation.", "SwiftUI.", "Combine.",
    "Network.", "Security.", "UIKit.", "CoreMedia.", "AVFoundation.", "CryptoKit.",
]


def read_macho_symtab(path):
    """返回 Mach-O 符号名列表（64 位小端）。"""
    data = open(path, "rb").read()
    magic = struct.unpack_from("<I", data, 0)[0]
    if magic != 0xFEEDFACF:
        raise SystemExit("不是 64 位小端 Mach-O: %#x" % magic)
    ncmds = struct.unpack_from("<I", data, 16)[0]
    off = 32
    symoff = nsyms = stroff = strsize = None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == 0x2:  # LC_SYMTAB
            symoff, nsyms, stroff, strsize = struct.unpack_from("<IIII", data, off + 8)
        off += cmdsize
    if symoff is None:
        raise SystemExit("没有 LC_SYMTAB")
    names = []
    for i in range(nsyms):
        n_strx = struct.unpack_from("<I", data, symoff + i * 16)[0]
        if n_strx == 0:
            continue
        end = data.find(b"\x00", stroff + n_strx, stroff + strsize)
        if end < 0:
            continue
        names.append(data[stroff + n_strx:end].decode("utf-8", "replace"))
    return names


def load_types():
    with open(os.path.join(HERE, "types.json"), encoding="utf-8") as f:
        return json.load(f)


def top_level_type(name, own_set):
    """符号名里第一个 7CarMode<len><Name> 且 Name 属于 own 的顶层类型。"""
    for m in re.finditer(r"7CarMode(\d+)", name):
        n = int(m.group(1))
        cand = name[m.end():m.end() + n]
        if cand in own_set:
            return cand
    return None


def detect_kinds(raw_symbols, own_set):
    kinds = {}
    for s in raw_symbols:
        for m in re.finditer(r"7CarMode(\d+)", s):
            n = int(m.group(1))
            name = s[m.end():m.end() + n]
            code = s[m.end() + n:m.end() + n + 1]
            if name in own_set and len(code) == 1 and code in "CVOP":
                kinds.setdefault(name, {"C": "class", "V": "struct", "O": "enum", "P": "protocol"}[code])
    return kinds


def clean(sig):
    for p in MODULE_STRIP:
        sig = sig.replace(p, "")
    sig = sig.replace("__C.", "").replace("CarMode.", "")
    sig = re.sub(r"\bfunc init\(", "init(", sig)
    return sig


def parse_type(demangled_lines, tname):
    fields, methods, nested = [], [], []
    for raw in demangled_lines:
        line = re.sub(r"\(([A-Za-z_0-9]+) in _[0-9A-F]+\)", r"\1", raw).strip()
        # ---------- 存储属性 ----------
        m = re.match(r"direct field offset for CarMode\.(.+?) : (.+)$", line)
        if m:
            parts = m.group(1).split(".")
            if parts[0] != tname:
                continue
            typ = clean(m.group(2))
            if len(parts) == 2:
                item = (parts[1], typ)
                if item not in fields:
                    fields.append(item)
            elif len(parts) == 3:
                if parts[1] not in nested:
                    nested.append(parts[1])
                item = (parts[1] + "." + parts[2], typ)
                if item not in fields:
                    fields.append(item)
            continue
        # ---------- 方法 / 计算属性 ----------
        static = False
        l = line
        if l.startswith("static CarMode."):
            static, l = True, l[len("static "):]
        elif l.startswith("class CarMode."):
            static, l = True, l[len("class "):]
        if not l.startswith("CarMode."):
            continue
        rest = l[len("CarMode."):]
        if rest != tname and not rest.startswith(tname + "."):
            continue
        tail = rest[len(tname):].lstrip(".")
        if not tail or " in " in tail:
            continue
        mg = re.match(r"([A-Za-z_0-9]+)\.getter : (.+)$", tail)
        if mg:
            item = (("static " if static else "") + "var " + mg.group(1) + ": " + clean(mg.group(2)))
            if item not in methods:
                methods.append(item)
            continue
        ma = re.match(r"([A-Za-z_0-9]+)\.unsafeMutableAddressor : (.+)$", tail)
        if ma:
            item = (("static " if static else "") + "var " + ma.group(1) + ": " + clean(ma.group(2)))
            if item not in methods:
                methods.append(item)
            continue
        # 纯属性（无 getter 字样）：Type.name : Swift.String
        if "(" not in tail and ":" in tail:
            mm = re.match(r"([A-Za-z_0-9]+) : (.+)$", tail)
            if mm:
                item = (("static " if static else "") + "var " + mm.group(1) + ": " + clean(mm.group(2)))
                if item not in methods:
                    methods.append(item)
            continue
        if "(" not in tail:
            continue
        name_part, _, sig_part = tail.partition("(")
        if "." in name_part or " " in name_part:
            continue
        sig = clean(name_part + "(" + sig_part)
        sig = re.sub(r"\s+", " ", sig).strip()
        item = ("static func " if static else "func ") + sig
        if item not in methods:
            methods.append(item)
    return fields, methods, nested


HEADER = """// ---------------------------------------------------------------------------
// CarMode 源码还原 · 声明级接口草稿：%s 子系统
// 由 tools/gen_skeleton.py 从 CarMode 5.0 二进制符号表自动生成，请勿手改。
// 仅包含类型名 / 存储属性 / 方法签名，没有函数体，不可直接编译。
// ---------------------------------------------------------------------------
"""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("binary")
    ap.add_argument("--swift-demangle", default=None)
    ap.add_argument("--out", default=None)
    args = ap.parse_args()

    out_dir = args.out or os.path.join(os.path.dirname(HERE), "reconstructed", "CarMode")
    os.makedirs(out_dir, exist_ok=True)

    types = load_types()
    own = types["own"]
    own_set = set(own)

    syms = read_macho_symtab(args.binary)
    sel = [s for s in syms if top_level_type(s, own_set)]
    sel = list(dict.fromkeys(sel))
    print("CarMode 自有类型符号（去重后）:", len(sel))

    demangler = args.swift_demangle or "swift-demangle"
    p = subprocess.run([demangler, "--compact"], input="\n".join(sel).encode(),
                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    dem = p.stdout.decode("utf-8", "replace").splitlines()
    kinds = detect_kinds(syms, own_set)

    by_type = {}
    for line in dem:
        norm = re.sub(r"\(([A-Za-z_0-9]+) in _[0-9A-F]+\)", r"\1", line)
        for m in re.finditer(r"CarMode\.([A-Za-z_0-9]+)", norm):
            t = m.group(1)
            if t in own_set:
                by_type.setdefault(t, []).append(line)
                break

    for gname, gt in GROUPS.items():
        chunks = [HEADER % gname]
        for t in gt:
            if t not in own_set:
                continue
            lines = by_type.get(t, [])
            fields, methods, nested = parse_type(lines, t)
            kind = kinds.get(t, "struct")
            chunks.append("\n// MARK: - %s  (%d 条符号)\n%s %s {" % (t, len(lines), kind, t))
            if nested:
                chunks.append("  // 嵌套类型: " + ", ".join(nested))
            for n, ty in fields:
                chunks.append("  var %s: %s" % (n, ty))
            for s in methods:
                chunks.append("  " + s)
            chunks.append("}\n")
        open(os.path.join(out_dir, gname + ".swiftinterface"), "w", encoding="utf-8").write("\n".join(chunks))
        print("写出", gname + ".swiftinterface", len("\n".join(chunks)), "字符")


if __name__ == "__main__":
    main()
