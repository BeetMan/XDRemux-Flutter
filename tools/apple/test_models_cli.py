"""Run after swift build -c release --product xdremux in XDRemuxKit."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
CLI = ROOT / "apps/apple/Packages/XDRemuxKit/.build/release/xdremux"
MODELS = os.environ.get("XDREMUX_PORTABLE_MODELS_DIR")


@unittest.skipUnless(CLI.is_file(), "requires the macOS release CLI")
class ModelCommands(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(prefix="models cli ")
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        self.env = os.environ.copy()
        self.env.pop("XDREMUX_MODELS_DIR", None)
        self.env.pop("XDREMUX_PORTABLE_MODELS_DIR", None)
        self.env["ORT_DYLIB_PATH"] = str(self.folder / "absent.dylib")

    def profile(self, spec):
        manifest = {"schema_version": 1, "profiles": {"standard": spec}}
        (self.folder / "models.json").write_text(json.dumps(manifest))

    def invoke(self, *args, code=0):
        p = subprocess.run([CLI, *args], text=True, capture_output=True, env=self.env)
        self.assertEqual(p.returncode, code, (p.stdout, p.stderr))
        return p.stdout

    def report(self, *args, code=0):
        data = json.loads(self.invoke("models", *args, "--json", code=code))
        self.assertEqual(data["success"], code == 0)
        return data

    def test_configuration_and_explicit_folder(self):
        self.assertIn("--models-dir", self.report("list", code=1)["errorMessage"])
        self.env["XDREMUX_PORTABLE_MODELS_DIR"] = str(self.folder)
        self.assertIn("models.json", self.report("verify", code=1)["errorMessage"])
        self.profile({})
        self.assertIn("no recognized", self.report("verify", code=1)["errorMessage"])
        self.env["XDREMUX_MODELS_DIR"] = str(self.folder / "missing")
        self.assertIn("models.json", self.report("list", code=1)["errorMessage"])
        self.assertEqual(self.report("list", "--models-dir", self.folder)["profiles"][0]["name"],
                         "standard")

    def test_list_needs_neither_weights_nor_runtime(self):
        self.profile({"depth": {"kind": "depth_pro_2", "license": "custom",
                                "path": "missing.onnx", "sha256": "0" * 64}})
        self.env["XDREMUX_MODELS_DIR"] = str(self.folder)
        role = self.report("list")["profiles"][0]["roles"][0]
        self.assertTrue(role["researchOnly"])
        self.assertIn("research only", self.invoke("models", "list"))
        self.assertIn("research-only", self.report("verify", code=1)["errorMessage"])
        failure = self.report("verify", "--allow-research-models", code=1)
        self.assertIn("model file missing", failure["errorMessage"])
        missing = self.report("verify", "--model-profile", "high-quality", code=1)
        self.assertIn("high-quality", missing["errorMessage"])

    def test_unrelated_commands_ignore_model_configuration(self):
        self.env["XDREMUX_MODELS_DIR"] = str(self.folder)
        self.assertIn("hevcEncoders", json.loads(self.invoke("capabilities")))
        self.assertTrue(self.invoke("--version").strip())

    def fixture_role(self, role):
        root = Path(MODELS)
        spec = json.loads((root / "models.json").read_text())["profiles"]["standard"][role]
        name = Path(spec["path"])
        shutil.copyfile(root / name, self.folder / name.name)
        spec["path"] = name.name
        self.env["XDREMUX_MODELS_DIR"] = str(self.folder)
        return spec

    @unittest.skipUnless(MODELS, "requires a verified standard model profile")
    def test_rejects_bad_shape_before_loading_ort(self):
        detector = self.fixture_role("face_detect")
        self.profile({"face_detect": dict(detector, input_width=321)})
        self.assertIn("width mismatch", self.report("verify", code=1)["errorMessage"])
        self.profile({"face_detect": detector})
        self.assertIn("absent.dylib", self.report("verify", code=1)["errorMessage"])

    @unittest.skipUnless(MODELS, "requires a verified standard model profile")
    def test_texture_adapter_requirements_before_loading_ort(self):
        person = self.fixture_role("person")
        selfie = self.fixture_role("selfie_multiclass")
        self.profile({
            "person": dict(person, input_width=672),
            "selfie_multiclass": dict(selfie, mean=[0.5] * 3, std=[0.5] * 3),
        })
        error = self.report("verify", code=1)["errorMessage"]
        self.assertIn("person: Portable texture requires modnet 512×512", error)
        self.assertIn("selfie_multiclass: Portable texture requires mean", error)

    @unittest.skipUnless(MODELS, "requires models and ONNX Runtime")
    def test_partial_profile_with_equivalent_yunet_scaling(self):
        self.env = os.environ.copy()
        detector = self.fixture_role("face_detect")
        self.profile({"face_detect": dict(detector, mean=[0.0] * 3, std=[1 / 255] * 3)})
        result = self.report("verify")
        self.assertTrue(result["yuNetRan"])
        self.assertEqual(result["loadedRoles"], ["face_detect"])
        self.assertCountEqual(result["missingStylesRoles"],
                              ["person", "sky", "face_landmarks", "selfie_multiclass"])

    @unittest.skipUnless(MODELS, "requires models and ONNX Runtime")
    def test_real_sessions_and_yunet(self):
        self.env = os.environ.copy()
        result = self.report("verify", "--models-dir", MODELS)
        self.assertTrue(result["yuNetRan"])
        self.assertIn("face_landmarks", result["loadedRoles"])
        self.assertEqual(result["missingStylesRoles"], [])


if __name__ == "__main__":
    unittest.main()
