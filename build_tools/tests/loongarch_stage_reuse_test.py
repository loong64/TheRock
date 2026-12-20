# Copyright Advanced Micro Devices, Inc.
# SPDX-License-Identifier: MIT

"""Exercise the local CI backend without a GPU, GitHub credentials or S3."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
REUSE = "build_tools/hack/loongarch/stage_reuse.py"
MANAGER = "build_tools/artifact_manager.py"


@unittest.skipUnless(sys.platform == "linux", "Linux staging layout")
class LocalStageReuseTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.env = dict(
            os.environ,
            THEROCK_LOCAL_STAGING_DIR=tmp.name,
            THEROCK_RUN_ID="100-1",
            THEROCK_PACKAGE_VERSION="10.0.0",
            THEROCK_GPU_FAMILY="gfx94x",
            GITHUB_SHA="a" * 40,
            GITHUB_ENV=str(self.root / "env"),
            GITHUB_OUTPUT=str(self.root / "output"),
            BASELINE_RUN_ID="",
            PREBUILT_STAGES="",
            STAGE_REUSE_MODE="dry-run",
        )
        self.invoke(REUSE, "prepare")
        artifact = self.root / "artifacts/core-hip_lib_generic"
        stage = artifact / "core/clr/stage"
        stage.mkdir(parents=True)
        (stage / "libhip.so").write_bytes(b"fixture")
        (artifact / "artifact_manifest.txt").write_text("core/clr/stage\n")
        self.invoke(MANAGER, "push", "--stage", "compiler-runtime", "--build-dir", tmp.name)
        self.invoke(REUSE, "record", "compiler-runtime")
        self.env.update(THEROCK_RUN_ID="100-2", BASELINE_RUN_ID="100-1")

    def invoke(self, *args, error=None):
        result = subprocess.run(
            [sys.executable, *args], cwd=ROOT, env=self.env,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        )
        if error:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(error, result.stdout)
        else:
            self.assertEqual(result.returncode, 0, result.stdout)

    def test_manual_copy_bootstraps_without_build_tree(self):
        self.env["PREBUILT_STAGES"] = "compiler-runtime"
        self.invoke(REUSE, "prepare")
        out = self.root / "bootstrap"
        self.invoke(MANAGER, "fetch", "--stage", "runtime-tests", "--bootstrap",
                    "--output-dir", str(out))
        self.assertEqual((out / "core/clr/stage/libhip.so").read_bytes(), b"fixture")
        self.assertTrue((out / "core/clr/stage.prebuilt").exists())

    def test_automatic_reuse_is_opt_in(self):
        self.env["BASELINE_RUN_ID"] = ""
        self.invoke(REUSE, "prepare")
        self.assertFalse(list((self.root / "100-2-linux").glob("*.tar.zst")))
        self.env.update(THEROCK_RUN_ID="100-3", STAGE_REUSE_MODE="reuse-stage")
        self.invoke(REUSE, "prepare")
        self.assertTrue((self.root / "100-3-linux/core-hip_lib_generic.tar.zst").exists())

    def test_automatic_retry_rebuilds_corrupt_stage(self):
        self.env.update(BASELINE_RUN_ID="", STAGE_REUSE_MODE="reuse-stage")
        (self.root / "100-1-linux/core-hip_lib_generic.tar.zst").write_bytes(b"broken")
        self.invoke(REUSE, "prepare")
        self.assertFalse(list((self.root / "100-2-linux").glob("*.tar.zst")))

    def test_package_retry_rejects_incomplete_staging(self):
        self.env.update(THEROCK_RUN_ID="100-1", GITHUB_RUN_ATTEMPT="2")
        self.invoke(REUSE, "verify", error="incomplete stages before packaging")
        self.env["GITHUB_SHA"] = "b" * 40
        self.invoke(REUSE, "verify", error="Build inputs do not match")

    def test_reject_incomplete_or_corrupt_baseline(self):
        self.env["PREBUILT_STAGES"] = "all"
        self.invoke(REUSE, "prepare", error="incomplete baseline")
        self.env.update(PREBUILT_STAGES="compiler-runtime", THEROCK_GPU_FAMILY="gfx1010")
        self.invoke(REUSE, "prepare", error="do not match")
        self.env["THEROCK_GPU_FAMILY"] = "gfx94x"
        (self.root / "100-1-linux/core-hip_lib_generic.tar.zst").write_bytes(b"broken")
        self.invoke(REUSE, "prepare", error="Corrupt copied artifact")
