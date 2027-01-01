import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "hack/loongarch/whl_index.py"


class WheelIndexTest(unittest.TestCase):
    def test_release_frameworks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            repo = base / "repo/rocm"
            cmd = [sys.executable, SCRIPT, repo, "--stream", "stable"]
            products = {
                "core": "rocm-10.2.0.tar.gz",
                "jax": "jax_rocm10_plugin-0.11.1+rocm10.2.0-cp312-cp312-linux_loongarch64.whl",
                "pytorch": "triton_rocm-3.9.0+rocm10.2.0-cp312-abi3-linux_loongarch64.whl",
            }
            for product, filename in products.items():
                dist = base / product
                dist.mkdir()
                (dist / filename).touch()
                cmd.extend(["--stage", product, dist])
            subprocess.run(cmd, check=True)
            for product, filename in products.items():
                name = filename.split("-")[0].replace("_", "-")
                path = repo / product / "whl-next" / name
                self.assertTrue((path / filename).samefile(base / product / filename))
                self.assertIn(name, (repo / "whl-next/index.html").read_text())

    def test_merge(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "rocm"
            core = root / "core/whl-next/rocm"
            core.mkdir(parents=True)
            (core / "rocm-10.0.0.tar.gz").touch()
            subprocess.run([sys.executable, SCRIPT, root], check=True)
            (core / "rocm-10.1.0.tar.gz").touch()
            libs = root / "migraphx/whl-next/migraphx-libs"
            libs.mkdir(parents=True)
            wheel = "migraphx_libs-2.17.0+rocm10.0.0-py3-none-linux_loongarch64.whl"
            (libs / wheel).touch()
            subprocess.run([sys.executable, SCRIPT, root], check=True)
            aggregate = root / "whl-next"
            routes = json.loads((Path(tmp) / "rocm-whl-next-routes.json").read_text())
            self.assertEqual(
                {r["package"]: r["target"] for r in routes["routes"]},
                {
                    "rocm": "/rocm/core/whl-next/rocm/",
                    "migraphx-libs": "/rocm/migraphx/whl-next/migraphx-libs/",
                },
            )
            self.assertEqual(list(aggregate.iterdir()), [aggregate / "index.html"])
            index = (aggregate / "index.html").read_text()
            self.assertEqual(index.count("href="), 2)
            for name in ("rocm", "migraphx-libs"):
                self.assertIn(f'href="{name}/">{name}</a>', index)
            for version in ["10.0.0", "10.1.0"]:
                self.assertIn(
                    f'href="rocm-{version}.tar.gz"',
                    (core / "index.html").read_text(),
                )
            self.assertIn(
                f'href="{wheel.replace("+", "%2B")}">{wheel}</a>',
                (libs / "index.html").read_text(),
            )
