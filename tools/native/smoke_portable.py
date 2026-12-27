#!/usr/bin/env python3
"""Exercise the desktop Portable path through the installed XDRemux C ABI."""

import argparse
import ctypes as c
import json
import os
from pathlib import Path
import sys
import tempfile


def core_file(path):
    if path.is_file():
        return path
    locations = {
        "win32": ["xdremux_core.dll"],
        "linux": [
            "lib/libxdremux_core.so",
            "bundle/lib/libxdremux_core.so",
            "usr/bin/lib/libxdremux_core.so",
        ],
        "darwin": ["Contents/Frameworks/libxdremux_core.dylib"],
    }
    for name in locations[sys.platform]:
        if (path / name).is_file():
            return path / name
    raise FileNotFoundError(f"Cannot find XDRemux core under {path}")


def check(condition, details):
    if not condition:
        raise RuntimeError(details)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("core", type=Path, help="installed app directory or exact core library")
    parser.add_argument("models", type=Path, help="directory containing models.json")
    parser.add_argument("photo", type=Path, help="still photo eligible for Styles 3")
    parser.add_argument("--profile", default="standard")
    args = parser.parse_args()
    lib = c.CDLL(str(core_file(args.core.resolve())))
    lib.xdremux_free_string.argtypes = [c.c_void_p]
    lib.xdremux_free_string.restype = None
    lib.xdremux_verify_styles3_output.argtypes = [c.c_char_p]
    lib.xdremux_verify_styles3_output.restype = c.c_bool
    report = lib.xdremux_models_report
    report.argtypes = [c.c_char_p, c.c_char_p, c.c_bool]
    plan = lib.xdremux_plan_output
    plan.argtypes = [c.c_char_p, c.c_char_p]
    convert = lib.xdremux_convert_pipeline
    convert.argtypes = [c.c_char_p, c.c_char_p, c.c_char_p, c.c_uint32]

    def call(fn, *values):
        fn.restype = c.c_void_p
        ptr = fn(*values)
        check(ptr, f"{fn.__name__} returned NULL")
        try:
            return json.loads(c.string_at(ptr))
        finally:
            lib.xdremux_free_string(ptr)

    models = str(args.models.resolve())
    profile = args.profile.encode()
    src = str(args.photo.resolve(strict=True)).encode()
    options = dict(
        outputMode="apple",
        applePhotographicStyles3=True,
        modelsDir=models,
        modelProfile=args.profile,
        inferenceBackend="portable",
    )
    config = json.dumps(options).encode()
    with tempfile.TemporaryDirectory(prefix="xdremux portable ") as tmp:
        output = Path(tmp) / "成品 1.heic"
        dest = str(output).encode()
        output.write_bytes(b"KEEP")
        previous = os.environ.get("ORT_DYLIB_PATH")
        os.environ["ORT_DYLIB_PATH"] = str(Path(tmp) / "absent-runtime")
        os.environ["XDREMUX_MODELS_DIR"] = ""
        os.environ["XDREMUX_PORTABLE_MODELS_DIR"] = models
        inventory = call(report, b"", None, False)
        check(inventory.get("success"), inventory)
        os.environ["XDREMUX_MODELS_DIR"] = str(Path(tmp) / "absent-models")
        missing = call(report, models.encode(), profile, False)
        blocked = call(plan, src, config)
        failed = call(convert, src, dest, config, 0)
        for result, key in [
            (missing, "errorMessage"),
            (blocked, "convertError"),
            (failed, "errorMessage"),
        ]:
            check("absent-runtime" in (result.get(key) or ""), result)
        check(not missing["success"] and not blocked["convertible"] and not failed["success"], failed)
        check(output.read_bytes() == b"KEEP", "Missing runtime modified the previous result")
        offline = json.dumps(dict(options, modelsDir="", inferenceBackend="standard")).encode()
        if call(plan, src, offline).get("requestSatisfied"):
            check(lib.xdremux_verify_styles3_output(src), "Unverified result marked as satisfied")
            standard_result = "source already satisfies Standard"
        else:
            standard = call(convert, src, str(Path(tmp) / "standard.heic").encode(), offline, 0)
            check(standard.get("success") and standard.get("styles3Inference") == "standard", standard)
            standard_result = "Standard succeeded offline"
        print(f"Missing runtime rejected, existing result intact, {standard_result}", flush=True)
        if previous is None:
            del os.environ["ORT_DYLIB_PATH"]
        else:
            os.environ["ORT_DYLIB_PATH"] = previous

        verified = call(report, models.encode(), profile, False)
        check(
            verified.get("success") and verified["yuNetRan"] and not verified["missingStylesRoles"],
            verified,
        )
        if previous:
            check(os.path.samefile(verified["runtimeLibrary"], previous), verified)
        print(json.dumps(verified, ensure_ascii=False), flush=True)
        decision = call(plan, src, config)
        check(decision.get("convertible") and not decision.get("requestSatisfied"), decision)
        output.unlink()
        converted = call(convert, src, dest, config, 0)
        check(
            converted.get("success")
            and converted.get("styles3Inference") == "portable"
            and converted.get("styles3Applied")
            and "styles" in converted.get("verified", []),
            converted,
        )
        check(lib.xdremux_verify_styles3_output(dest), "Styles 3 readback failed")
        print(f"Portable {converted['styles3Mode']} verified, {output.stat().st_size} bytes")


if __name__ == "__main__":
    main()
