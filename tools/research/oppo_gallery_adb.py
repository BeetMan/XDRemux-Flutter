#!/usr/bin/env python3
"""Drive OPPO Gallery's palette re-edit over ADB for research experiments.

Read/act helpers for the phone experiments in
docs/plans/oppo-color-palette-research-20261217.md §12 item 3. Elements are
found by resource-id / text from `uiautomator dump` (recorded on PKJ110,
ColorOS 17.0.2.300, Gallery 17.31.12). Only the viewer's edit button and the
sliders have no stable id; their recorded raw coordinates are defaults that
can be overridden.

Safety: the tool never deletes files, never clears app data and never chooses
"覆盖原图" (overwrite); saving always takes "存为新图". Work on research copies.

    python3 tools/research/oppo_gallery_adb.py info
    python3 tools/research/oppo_gallery_adb.py push LOCAL.heic --name PaletteResearch_X.heic
    python3 tools/research/oppo_gallery_adb.py copy /sdcard/DCIM/Camera/A.jpg /sdcard/Pictures/PaletteMove/A.jpg
    python3 tools/research/oppo_gallery_adb.py open 1000061832
    python3 tools/research/oppo_gallery_adb.py panel            # viewer -> editor -> 风格 -> selected card
    python3 tools/research/oppo_gallery_adb.py read             # current screen state as JSON
    python3 tools/research/oppo_gallery_adb.py style 琥珀        # pick a style card (in the 风格 tab)
    python3 tools/research/oppo_gallery_adb.py swipe 726 2820 870 2820
    python3 tools/research/oppo_gallery_adb.py save-new          # 完成 -> 保存 -> 存为新图
    python3 tools/research/oppo_gallery_adb.py pull-new --since 1797516900 --dest DIR
    python3 tools/research/oppo_gallery_adb.py screencap DIR/step.png
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import shlex
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable, Optional
from xml.etree import ElementTree

GALLERY_PACKAGE = "com.coloros.gallery3d"
CAMERA_DIR = "/sdcard/DCIM/Camera"
DUMP_PATH = "/sdcard/window_dump.xml"

# Raw coordinates recorded on PKJ110 (1440 px wide). Used only where the UI
# offers no id or text to find.
DEFAULT_EDIT_BUTTON = (719, 2963)

PALETTE_VALUE_IDS = {
    "tone": "color_palette_segment_tone_value",
    "saturation": "color_palette_segment_saturation_value",
    "intensity": "color_palette_segment_filter_value",
    "softLight": "color_palette_segment_soft_light_value",
}
CONFIRM_ID = "photoeditor_action_confirm"  # 保存 / 复原 (top) or 完成 (panel)
SAVE_AS_NEW_ID = "button1"  # "存为新图" in the save dialog
STYLE_NAME_ID = "base_editorMenuItem_item_name"
SELECTED_CARD_DESC = "双击调整色彩风格"  # image of the selected style card


# ---------------------------------------------------------------------------
# UI dump parsing (pure, unit-tested)
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class Node:
    text: str
    desc: str
    resource_id: str
    bounds: tuple[int, int, int, int]
    clickable: bool
    selected: bool

    @property
    def short_id(self) -> str:
        return self.resource_id.rsplit("/", 1)[-1]

    @property
    def center(self) -> tuple[int, int]:
        left, top, right, bottom = self.bounds
        return ((left + right) // 2, (top + bottom) // 2)


_BOUNDS = re.compile(r"\[(-?\d+),(-?\d+)\]\[(-?\d+),(-?\d+)\]")


def parse_nodes(xml_text: str) -> list[Node]:
    """Flatten a `uiautomator dump` hierarchy into nodes."""
    root = ElementTree.fromstring(xml_text)
    nodes = []
    for element in root.iter("node"):
        match = _BOUNDS.fullmatch(element.get("bounds", ""))
        if not match:
            continue
        nodes.append(
            Node(
                text=element.get("text", ""),
                desc=element.get("content-desc", ""),
                resource_id=element.get("resource-id", ""),
                bounds=tuple(int(v) for v in match.groups()),  # type: ignore[arg-type]
                clickable=element.get("clickable") == "true",
                selected=element.get("selected") == "true",
            )
        )
    return nodes


def find(nodes: Iterable[Node], *, short_id: str | None = None, text: str | None = None,
         desc: str | None = None) -> list[Node]:
    out = []
    for node in nodes:
        if short_id is not None and node.short_id != short_id:
            continue
        if text is not None and node.text.strip() != text:
            continue
        if desc is not None and node.desc != desc:
            continue
        out.append(node)
    return out


def _number(text: str) -> Optional[int]:
    text = text.strip()
    return int(text) if re.fullmatch(r"-?\d+", text) else None


def screen_state(nodes: list[Node]) -> dict:
    """Summarize what the experiments need from one screen."""
    state: dict = {"screen": "unknown"}
    values = {}
    for key, rid in PALETTE_VALUE_IDS.items():
        hit = find(nodes, short_id=rid)
        if hit:
            raw = hit[0].text.strip()
            values[key] = raw if key == "softLight" else _number(raw)
    if values:
        state["screen"] = "palette_panel"
        state["palette"] = values
    styles = find(nodes, short_id=STYLE_NAME_ID)
    tabs = {"AI 编辑", "裁剪旋转", "调节", "风格", "水印", "标记", "文字"}
    style_cards = [n for n in styles if n.text not in tabs]
    selected_tab = [n.text for n in styles if n.text in tabs and n.selected]
    if style_cards or selected_tab:
        if state["screen"] == "unknown":
            state["screen"] = "editor"
        state["editorTab"] = selected_tab[0] if selected_tab else None
        state["styles"] = [n.text for n in style_cards]
        selected = [n.text for n in style_cards if n.selected]
        state["selectedStyle"] = selected[0] if selected else None
    confirm = find(nodes, short_id=CONFIRM_ID)
    if confirm:
        # Top bar reads 保存 (unsaved edit) or 复原 (file already has a Gallery
        # project); inside the palette panel it reads 完成.
        state["confirm"] = confirm[0].text
    if find(nodes, short_id=SAVE_AS_NEW_ID, text="存为新图"):
        state["screen"] = "save_dialog"
    return state


def summarize_inspect(report) -> dict:
    """Pick the fields the experiments compare from `oppo_palette.py inspect --json`.

    Leaves out Gallery's license path, cache keys and temp project paths.
    """
    if isinstance(report, list):
        report = report[0] if report else {}
    out: dict = {
        "classification": report.get("classification"),
        "footerTag": (report.get("tail") or {}).get("tag"),
        "tailNames": (report.get("tail") or {}).get("names"),
    }
    filt = report.get("filter") or {}
    if filt:
        out["captureBaseline"] = {k: filt.get(k) for k in (
            "version", "filterType", "intensity", "filterTone", "filterSaturation",
            "softLightEnable", "softLightType", "paletteAlgoUsed", "portraitMaskUsed")}
    configs = (report.get("gallery_edit") or {}).get("edit.project.config")
    if isinstance(configs, list):
        effect = next((c for c in configs if isinstance(c, dict) and "effectName" in c), None)
        if effect:
            args = effect.get("arguments") or {}
            style = args.get("global_key_execute_command")
            out["galleryEdit"] = {
                "effectName": effect.get("effectName"),
                "style": style,
                "styleStrength": args.get(style) if style else None,
                "tone": args.get("tone"),
                "saturation": args.get("filter_saturation"),
                "softLightType": args.get("soft_light_type"),
                "paletteAlgoUsed": args.get("paletteAlgoUsed"),
                "portraitMaskUsed": args.get("portraitMaskUsed"),
                "argumentKeys": sorted(k for k in args if not k.startswith(("meicam_", "global_key_cache"))),
            }
    return out


# ---------------------------------------------------------------------------
# ADB
# ---------------------------------------------------------------------------


class Adb:
    def __init__(self, serial: str | None):
        self.base = ["adb"] + (["-s", serial] if serial else [])

    def run(self, *args: str, check: bool = True) -> str:
        proc = subprocess.run(self.base + list(args), capture_output=True, text=True)
        if check and proc.returncode != 0:
            raise SystemExit(f"adb {' '.join(args)} failed: {proc.stderr.strip() or proc.stdout.strip()}")
        return proc.stdout

    def shell(self, command: str, check: bool = True) -> str:
        return self.run("shell", command, check=check)

    def dump(self) -> list[Node]:
        self.shell(f"uiautomator dump {DUMP_PATH}")
        return parse_nodes(self.shell(f"cat {DUMP_PATH}"))

    def tap(self, x: int, y: int) -> None:
        self.shell(f"input tap {x} {y}")

    def tap_node(self, node: Node) -> None:
        self.tap(*node.center)


def _settle(seconds: float = 1.2) -> None:
    time.sleep(seconds)


def _require(nodes: list[Node], what: str, **query) -> Node:
    hits = find(nodes, **query)
    if not hits:
        raise SystemExit(f"not on the expected screen: no {what} ({query}); run `read` to see the screen")
    return hits[0]


# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------


def cmd_info(adb: Adb, _args) -> dict:
    prop = lambda name: adb.shell(f"getprop {name}").strip()
    gallery = adb.shell(f"dumpsys package {GALLERY_PACKAGE} | grep -m1 versionName", check=False).strip()
    return {
        "model": prop("ro.product.model"),
        "build": prop("ro.build.display.id"),
        "galleryVersion": gallery.split("=", 1)[-1] if gallery else None,
    }


def storage_path(device_path: str) -> str:
    """MediaStore records `/storage/emulated/0/...`, not the `/sdcard` alias."""
    if device_path == "/sdcard" or device_path.startswith("/sdcard/"):
        return "/storage/emulated/0" + device_path[len("/sdcard"):]
    return device_path


def media_id(adb: Adb, device_path: str) -> Optional[str]:
    where = f"_data='{storage_path(device_path)}'"
    out = adb.shell(
        "content query --uri content://media/external/images/media --projection _id "
        f"--where {shlex.quote(where)}",
        check=False,
    )
    match = re.search(r"_id=(\d+)", out)
    return match.group(1) if match else None


def scan(adb: Adb, device_path: str) -> Optional[str]:
    adb.shell(
        "am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE "
        f"-d {shlex.quote('file://' + device_path)}",
        check=False,
    )
    for _ in range(10):
        found = media_id(adb, device_path)
        if found:
            return found
        _settle(0.5)
    return None


def cmd_push(adb: Adb, args) -> dict:
    local = Path(args.local)
    name = args.name or local.name
    device_path = f"{args.dir.rstrip('/')}/{name}"
    if adb.shell(f"ls {shlex.quote(device_path)}", check=False).strip() == device_path:
        raise SystemExit(f"{device_path} exists; pick another --name (this tool never overwrites)")
    adb.run("push", str(local), device_path)
    return {"devicePath": device_path, "sha256": _sha256(local.read_bytes()), "mediaId": scan(adb, device_path)}


def cmd_copy(adb: Adb, args) -> dict:
    src, dst = args.src, args.dst
    if adb.shell(f"ls {shlex.quote(dst)}", check=False).strip() == dst:
        raise SystemExit(f"{dst} exists; this tool never overwrites")
    adb.shell(f"mkdir -p {shlex.quote(dst.rsplit('/', 1)[0])} && cp {shlex.quote(src)} {shlex.quote(dst)}")
    sums = adb.shell(f"sha256sum {shlex.quote(src)} {shlex.quote(dst)}").split()
    return {"devicePath": dst, "sameBytes": sums[0] == sums[2], "mediaId": scan(adb, dst)}


def cmd_open(adb: Adb, args) -> dict:
    target = args.target
    if target.startswith("/"):
        found = media_id(adb, target) or scan(adb, target)
        if not found:
            raise SystemExit(f"no MediaStore id for {target}")
        target = found
    mime = "image/jpeg" if args.mime == "jpeg" else "image/heic"
    adb.shell(
        f"am start -a android.intent.action.VIEW -d content://media/external/images/media/{target} "
        f"-t {mime} -p {GALLERY_PACKAGE}"
    )
    _settle(2.0)
    return {"mediaId": target, **screen_state(adb.dump())}


def cmd_read(adb: Adb, _args) -> dict:
    return screen_state(adb.dump())


def cmd_panel(adb: Adb, args) -> dict:
    """Viewer -> editor -> 风格 tab -> tap the selected style card."""
    nodes = adb.dump()
    if screen_state(nodes)["screen"] == "unknown":
        adb.tap(args.edit_x, args.edit_y)  # viewer's pencil has no id
        _settle(2.0)
        nodes = adb.dump()
    adb.tap_node(_require(nodes, "风格 tab", short_id=STYLE_NAME_ID, text="风格"))
    _settle()
    nodes = adb.dump()
    state = screen_state(nodes)
    if not state.get("selectedStyle"):
        return {"note": "no style card is selected; pick one with `style NAME`", **state}
    # Tapping the style's text label does nothing; the selected card's image
    # (described "双击调整色彩风格") opens the palette panel.
    card = find(nodes, desc=SELECTED_CARD_DESC)
    if card:
        adb.tap_node(card[0])
    else:
        adb.tap_node(_require(nodes, "selected style", short_id=STYLE_NAME_ID, text=state["selectedStyle"]))
    _settle()
    return screen_state(adb.dump())


def cmd_style(adb: Adb, args) -> dict:
    nodes = adb.dump()
    adb.tap_node(_require(nodes, f"style card {args.name}", short_id=STYLE_NAME_ID, text=args.name))
    _settle()
    return screen_state(adb.dump())


def cmd_tap(adb: Adb, args) -> dict:
    nodes = adb.dump()
    query = {"short_id": args.id} if args.id else {"text": args.text}
    adb.tap_node(_require(nodes, "element", **query))
    _settle()
    return screen_state(adb.dump())


def cmd_swipe(adb: Adb, args) -> dict:
    adb.shell(f"input swipe {args.x1} {args.y1} {args.x2} {args.y2} {args.ms}")
    _settle(0.8)
    return screen_state(adb.dump())


def cmd_save_new(adb: Adb, _args) -> dict:
    """完成 (if in the palette panel) -> 保存 -> 存为新图. Never 覆盖原图."""
    started = int(adb.shell("date +%s").strip())
    nodes = adb.dump()
    if screen_state(nodes)["screen"] == "palette_panel":
        adb.tap_node(_require(nodes, "完成", short_id=CONFIRM_ID, text="完成"))
        _settle()
        nodes = adb.dump()
    top = _require(nodes, "保存 button", short_id=CONFIRM_ID)
    if top.text != "保存":
        raise SystemExit(f"top button reads {top.text!r}, not 保存: nothing to save")
    adb.tap_node(top)
    _settle()
    nodes = adb.dump()
    adb.tap_node(_require(nodes, "存为新图", short_id=SAVE_AS_NEW_ID, text="存为新图"))
    _settle(3.0)
    return {"savedAfterEpoch": started, **screen_state(adb.dump())}


def _sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def list_new(adb: Adb, directory: str, since: int) -> list[tuple[str, int, int]]:
    out = adb.shell(f"find {shlex.quote(directory)} -maxdepth 1 -type f -newermt @{since} "
                    "-exec stat -c '%n|%s|%Y' {} +", check=False)
    rows = []
    for line in out.splitlines():
        parts = line.strip().rsplit("|", 2)
        if len(parts) == 3:
            rows.append((parts[0], int(parts[1]), int(parts[2])))
    return rows


def cmd_pull_new(adb: Adb, args) -> dict:
    """Pull files changed since an epoch once their size is stable.

    Camera captures are first written as a quick JPEG and replaced up to
    minutes later; wait for two equal sizes `--stable` seconds apart.
    """
    dest = Path(args.dest)
    dest.mkdir(parents=True, exist_ok=True)
    results = []
    for path, size, _mtime in list_new(adb, args.dir, args.since):
        deadline = time.time() + args.timeout
        while True:
            time.sleep(args.stable)
            now = adb.shell(f"stat -c %s {shlex.quote(path)}").strip()
            if int(now) == size or time.time() > deadline:
                stable = int(now) == size
                break
            size = int(now)
        local = dest / Path(path).name
        if local.exists():
            raise SystemExit(f"{local} exists; this tool never overwrites")
        adb.run("pull", path, str(local))
        data = local.read_bytes()
        entry = {"devicePath": path, "local": str(local), "size": len(data), "sha256": _sha256(data),
                 "sizeStable": stable}
        inspector = Path(__file__).with_name("oppo_palette.py")
        if inspector.exists():
            proc = subprocess.run([sys.executable, "-I", str(inspector), "inspect", str(local), "--json"],
                                  capture_output=True, text=True)
            if proc.returncode == 0:
                entry.update(summarize_inspect(json.loads(proc.stdout)))
        results.append(entry)
    return {"since": args.since, "files": results}


def cmd_screencap(adb: Adb, args) -> dict:
    out = Path(args.path)
    out.parent.mkdir(parents=True, exist_ok=True)
    png = subprocess.run(adb.base + ["exec-out", "screencap", "-p"], capture_output=True, check=True).stdout
    out.write_bytes(png)
    return {"path": str(out), "bytes": len(png)}


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("-s", "--serial", help="adb device serial")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("info")
    p = sub.add_parser("push")
    p.add_argument("local")
    p.add_argument("--name")
    p.add_argument("--dir", default=CAMERA_DIR)
    p = sub.add_parser("copy")
    p.add_argument("src")
    p.add_argument("dst")
    p = sub.add_parser("open")
    p.add_argument("target", help="MediaStore id or absolute device path")
    p.add_argument("--mime", choices=["jpeg", "heic"], default="jpeg")
    sub.add_parser("read")
    p = sub.add_parser("panel")
    p.add_argument("--edit-x", type=int, default=DEFAULT_EDIT_BUTTON[0])
    p.add_argument("--edit-y", type=int, default=DEFAULT_EDIT_BUTTON[1])
    p = sub.add_parser("style")
    p.add_argument("name")
    p = sub.add_parser("tap")
    group = p.add_mutually_exclusive_group(required=True)
    group.add_argument("--id")
    group.add_argument("--text")
    p = sub.add_parser("swipe")
    for name in ("x1", "y1", "x2", "y2"):
        p.add_argument(name, type=int)
    p.add_argument("--ms", type=int, default=800)
    sub.add_parser("save-new")
    p = sub.add_parser("pull-new")
    p.add_argument("--since", type=int, required=True, help="epoch seconds (device clock)")
    p.add_argument("--dest", required=True)
    p.add_argument("--dir", default=CAMERA_DIR)
    p.add_argument("--stable", type=float, default=3.0)
    p.add_argument("--timeout", type=float, default=180.0)
    p = sub.add_parser("screencap")
    p.add_argument("path")
    return parser


COMMANDS = {
    "info": cmd_info, "push": cmd_push, "copy": cmd_copy, "open": cmd_open, "read": cmd_read,
    "panel": cmd_panel, "style": cmd_style, "tap": cmd_tap, "swipe": cmd_swipe,
    "save-new": cmd_save_new, "pull-new": cmd_pull_new, "screencap": cmd_screencap,
}


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    result = COMMANDS[args.command](Adb(args.serial), args)
    print(json.dumps(result, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
