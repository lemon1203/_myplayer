#!/usr/bin/env python3
"""Regression audit for the screenshot viewer (ShotPreview) gesture contract.

This is intentionally a project-specific structural check, not a generic
gesture analyzer. It guards the previously fixed behavior:
  * at 1x the pager receives horizontal swipes; the image only magnifies;
  * when zoomed, a dedicated layer handles drag/pinch/double-tap reset;
  * a single tap toggles only the independently observed chrome overlay.
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

sys.dont_write_bytecode = True

from swift_lex import collapse_whitespace, mask_swift, matching_brace, read_swift


def named_block(masked: str, declaration: str, name: str) -> str | None:
    pattern = re.compile(rf"\b{declaration}\s+{re.escape(name)}\b[^{{]*\{{")
    match = pattern.search(masked)
    if match is None:
        return None
    opening = match.end() - 1
    closing = matching_brace(masked, opening)
    if closing is None:
        return None
    return masked[opening + 1:closing]


def property_block(inner: str, name: str) -> str | None:
    pattern = re.compile(rf"\bvar\s+{re.escape(name)}\s*:\s*some\s+View\s*\{{")
    match = pattern.search(inner)
    if match is None:
        return None
    opening = match.end() - 1
    closing = matching_brace(inner, opening)
    if closing is None:
        return None
    return inner[opening + 1:closing]


def main() -> int:
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")
    default_file = (
        Path(__file__).resolve().parents[2] / "MyPlayer" / "CapturesView.swift"
    )
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--file", type=Path, default=default_file)
    args = parser.parse_args()
    path = args.file.resolve()
    if not path.is_file():
        print(f"[FAIL] audit_gesture_fix: 文件不存在：{path}")
        return 2

    source = read_swift(path)
    masked, lexical_errors = mask_swift(source)
    if lexical_errors:
        print("[FAIL] audit_gesture_fix: 词法未闭合，先运行 braces.py")
        return 1

    state = named_block(masked, "class", "PreviewChromeState")
    chrome = named_block(masked, "struct", "ShotPreviewChrome")
    preview = named_block(masked, "struct", "ShotPreview")
    if state is None or chrome is None or preview is None:
        print("[FAIL] audit_gesture_fix: 找不到 PreviewChromeState / ShotPreviewChrome / ShotPreview")
        return 1

    state_flat = collapse_whitespace(state)
    chrome_flat = collapse_whitespace(chrome)
    preview_flat = collapse_whitespace(preview)
    zoom = property_block(preview, "zoomInteractionLayer")
    zoom_flat = collapse_whitespace(zoom or "")

    checks: list[tuple[str, bool]] = []

    def check(label: str, condition: bool) -> None:
        checks.append((label, bool(condition)))

    check(
        "显隐状态只在 PreviewChromeState 内发布",
        bool(re.search(r"@Published\s+var\s+visible\s*=\s*true", state_flat))
        and "func scheduleToggle()" in state_flat
        and "func cancelPending()" in state_flat,
    )
    check(
        "顶部 chrome 独立观察且隐藏后不拦截触摸",
        bool(re.search(r"@ObservedObject\s+var\s+chrome\s*:\s*PreviewChromeState", chrome_flat))
        and ".opacity(chrome.visible ? 1 : 0)" in chrome_flat
        and ".allowsHitTesting(chrome.visible)" in chrome_flat,
    )
    check(
        "ShotPreview 用 @State 持有 chrome，父 body 不观察它",
        bool(re.search(r"@State\s+private\s+var\s+chrome\s*=\s*PreviewChromeState\s*\(\s*\)", preview_flat))
        and not re.search(r"@(?:StateObject|ObservedObject)\s+(?:private\s+)?var\s+chrome\b", preview_flat),
    )
    check(
        "分页仍由系统 TabView page 样式承担",
        "TabView(selection: $index)" in preview_flat
        and ".tabViewStyle(.page(indexDisplayMode: .never))" in preview_flat,
    )
    check(
        "1x 时只让分页层接收触摸",
        ".allowsHitTesting(scale <= 1)" in preview_flat,
    )
    check(
        "放大态由独立 zoomInteractionLayer 接管",
        bool(re.search(r"if\s+scale\s*>\s*1\s*\{\s*zoomInteractionLayer\s*\}", preview_flat))
        and zoom is not None,
    )

    zoom_marker = re.search(r"if\s+scale\s*>\s*1\s*\{\s*zoomInteractionLayer\s*\}", preview_flat)
    before_zoom = preview_flat[:zoom_marker.start()] if zoom_marker else ""
    check(
        "1x 图片分页区不再挂 DragGesture（横滑交还 TabView）",
        bool(zoom_marker) and "DragGesture" not in before_zoom,
    )
    check(
        "单击显隐挂在分页层而不是整个 ZStack 祖先",
        bool(
            re.search(
                r"\.simultaneousGesture\s*\(\s*TapGesture\s*\(\s*count:\s*1\s*\)"
                r"\s*\.onEnded\s*\{\s*scheduleChromeToggle\s*\(\s*\)\s*\}\s*\)",
                preview_flat,
            )
        ),
    )
    check(
        "放大层支持捏合缩放",
        bool(re.search(r"\.gesture\s*\(\s*MagnificationGesture\s*\(\s*\)", zoom_flat)),
    )
    check(
        "放大层支持拖动查看",
        bool(
            re.search(
                r"\.simultaneousGesture\s*\(\s*DragGesture\s*\(\s*minimumDistance:\s*\d+(?:\.\d+)?\s*\)",
                zoom_flat,
            )
        ),
    )
    check(
        "放大层双击还原 1x 并清空缩放/位移",
        bool(re.search(r"\.onTapGesture\s*\(\s*count:\s*2\s*\)", zoom_flat))
        and all(
            re.search(pattern, zoom_flat)
            for pattern in (
                r"\bscale\s*=\s*1\b",
                r"\boffset\s*=\s*\.zero\b",
                r"\bgestureScale\s*=\s*1\b",
                r"\bgestureOffset\s*=\s*\.zero\b",
            )
        ),
    )
    check(
        "放大层单击仍走延迟显隐，不直接重建图片",
        bool(re.search(r"\.onTapGesture\s*\{\s*scheduleChromeToggle\s*\(\s*\)\s*\}", zoom_flat)),
    )
    chrome_match = re.search(r"ShotPreviewChrome\s*\(\s*chrome:\s*chrome\b", preview_flat)
    check(
        "chrome 是分页/放大层之上的兄弟叠层",
        bool(zoom_marker and chrome_match and chrome_match.start() > zoom_marker.start())
        and ".zIndex(10)" in preview_flat[chrome_match.start():] if chrome_match else False,
    )

    failed = [label for label, ok in checks if not ok]
    if failed:
        print(f"[FAIL] audit_gesture_fix: {len(failed)}/{len(checks)} 项截图查看器手势约束不满足")
        for label in failed:
            print("  - " + label)
        return 1
    print(
        f"[PASS] audit_gesture_fix: {len(checks)}/{len(checks)} 项 "
        "ShotPreview 1x 分页 / 放大拖动捏合 / 双击还原 / 独立 chrome 显隐约束"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
