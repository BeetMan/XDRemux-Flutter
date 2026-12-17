"""Offline tests for oppo_gallery_adb: UI-dump parsing and report summaries.

Run: python3 -m unittest discover -s tools/research -p test_oppo_gallery_adb.py
"""

import unittest

import oppo_gallery_adb as g

PKG = "com.coloros.gallery3d:id/"


def node(text="", desc="", rid="", bounds="[0,0][10,10]", clickable=False, selected=False):
    return (
        f'<node text="{text}" content-desc="{desc}" resource-id="{PKG + rid if rid else ""}" '
        f'bounds="{bounds}" clickable="{str(clickable).lower()}" selected="{str(selected).lower()}" />'
    )


def dump(*nodes):
    return '<?xml version="1.0"?><hierarchy rotation="0"><node bounds="[0,0][1440,3168]" text="" ' \
           'content-desc="" resource-id="" clickable="false" selected="false">' + "".join(nodes) + \
           "</node></hierarchy>"


PANEL = dump(
    node("影调", rid="color_palette_segment_tone_label"),
    node(" 100", rid="color_palette_segment_tone_value"),
    node(" -20", rid="color_palette_segment_saturation_value"),
    node(" 97", rid="color_palette_segment_filter_value"),
    node("无", rid="color_palette_segment_soft_light_value"),
    node("完成", rid="photoeditor_action_confirm", bounds="[1216,2915][1344,3029]", clickable=True),
)

STYLE_TAB = dump(
    node("复原", rid="photoeditor_action_confirm", bounds="[1136,164][1344,276]", clickable=True),
    node("标准", rid="base_editorMenuItem_item_name", bounds="[360,2500][568,2680]"),
    node("清透", rid="base_editorMenuItem_item_name", bounds="[616,2500][824,2680]", selected=True),
    node("琥珀", rid="base_editorMenuItem_item_name", bounds="[872,2500][1080,2680]"),
    node("调节", rid="base_editorMenuItem_item_name", bounds="[540,2992][736,3035]"),
    node("风格", rid="base_editorMenuItem_item_name", bounds="[744,2992][940,3035]", selected=True),
)

SAVE_DIALOG = dump(
    node("覆盖原图", rid="button3", clickable=True),
    node("存为新图", rid="button1", bounds="[128,2592][1312,2768]", clickable=True),
    node("取消", rid="button2", clickable=True),
)


class ScreenStateTests(unittest.TestCase):
    def test_palette_panel_values_are_numbers_and_soft_light_text(self):
        state = g.screen_state(g.parse_nodes(PANEL))
        self.assertEqual(state["screen"], "palette_panel")
        self.assertEqual(state["palette"], {"tone": 100, "saturation": -20, "intensity": 97, "softLight": "无"})
        self.assertEqual(state["confirm"], "完成")

    def test_style_tab_separates_cards_from_tabs(self):
        state = g.screen_state(g.parse_nodes(STYLE_TAB))
        self.assertEqual(state["screen"], "editor")
        self.assertEqual(state["editorTab"], "风格")
        self.assertEqual(state["styles"], ["标准", "清透", "琥珀"])
        self.assertEqual(state["selectedStyle"], "清透")
        # 复原 means Gallery already holds a project for this file.
        self.assertEqual(state["confirm"], "复原")

    def test_save_dialog_is_recognised_and_save_as_new_is_findable(self):
        nodes = g.parse_nodes(SAVE_DIALOG)
        self.assertEqual(g.screen_state(nodes)["screen"], "save_dialog")
        hit = g.find(nodes, short_id=g.SAVE_AS_NEW_ID, text="存为新图")
        self.assertEqual(hit[0].center, (720, 2680))

    def test_unknown_screen(self):
        self.assertEqual(g.screen_state(g.parse_nodes(dump(node("照片")))), {"screen": "unknown"})


class StoragePathTests(unittest.TestCase):
    def test_sdcard_alias_maps_to_mediastore_path(self):
        self.assertEqual(g.storage_path("/sdcard/DCIM/Camera/a.jpg"), "/storage/emulated/0/DCIM/Camera/a.jpg")
        self.assertEqual(g.storage_path("/storage/emulated/0/x.jpg"), "/storage/emulated/0/x.jpg")
        self.assertEqual(g.storage_path("/sdcardx/a.jpg"), "/sdcardx/a.jpg")


class SummaryTests(unittest.TestCase):
    def test_gallery_project_fields_without_private_paths(self):
        report = [{
            "classification": "palette_active",
            "tail": {"tag": "wtmk", "names": ["edit.project.config", "filter.info"]},
            "filter": {"version": 5.1, "filterType": "qing_tou.bin", "intensity": 52},
            "gallery_edit": {"edit.project.config": [{
                "effectName": "FilterEffect",
                "arguments": {
                    "global_key_execute_command": "hu_po.bin", "hu_po.bin": 0.4, "tone": -30,
                    "meicam_licence_file_path": "assets:/x.lic", "global_key_cache_keyword": "k",
                },
            }]},
        }]
        out = g.summarize_inspect(report)
        self.assertEqual(out["footerTag"], "wtmk")
        self.assertEqual(out["captureBaseline"]["intensity"], 52)
        self.assertEqual(out["galleryEdit"]["style"], "hu_po.bin")
        self.assertEqual(out["galleryEdit"]["styleStrength"], 0.4)
        self.assertEqual(out["galleryEdit"]["tone"], -30)
        self.assertNotIn("meicam_licence_file_path", out["galleryEdit"]["argumentKeys"])
        self.assertNotIn("global_key_cache_keyword", out["galleryEdit"]["argumentKeys"])

    def test_camera_file_without_gallery_project(self):
        out = g.summarize_inspect([{"classification": "palette_active", "tail": {"tag": "jxrs"},
                                    "filter": {"intensity": 100}}])
        self.assertEqual(out["footerTag"], "jxrs")
        self.assertNotIn("galleryEdit", out)


if __name__ == "__main__":
    unittest.main()
