# LoongArch 构建

- .github/workflows/linux-loongarch64.yml

## 手动构建

```bash
workspace=$(pwd -P)
mkdir -p "$workspace/.container-cache/ccache"
docker run -it \
  -v "$workspace:$workspace" -w "$workspace" \
  -e CCACHE_DIR="$workspace/.container-cache/ccache" \
  -e CCACHE_CONFIGPATH="$workspace/.ccache/ccache.conf" \
  ghcr.io/loong64/rocm/therock_build_manylinux_loongarch64 bash
```

```bash
python -m pip install -r requirements.txt
python build_tools/fetch_sources.py --patch-tag amd-mainline
```

```bash
export THEROCK_GPU_FAMILY=all
build_tools/hack/loongarch/build-stage.sh compiler-runtime
build_tools/hack/loongarch/build-stage.sh emulation
build_tools/hack/loongarch/build-stage.sh runtime-tests
build_tools/hack/loongarch/build-stage.sh math-libs
build_tools/hack/loongarch/build-stage.sh comm-libs
build_tools/hack/loongarch/build-stage.sh storage-libs
build_tools/hack/loongarch/build-stage.sh debug-tools
build_tools/hack/loongarch/build-stage.sh dctools-core
build_tools/hack/loongarch/build-stage.sh profiler-apps
build_tools/hack/loongarch/build-stage.sh cv-libs
build_tools/hack/loongarch/build-stage.sh media-libs
```

```bash
cmake --build build-loong64-release-compiler-runtime --target build-test-amd-comgr -- -k 0
ctest --test-dir build-loong64-release-compiler-runtime --output-on-failure
```

```bash
workspace=$(pwd -P)
docker run -it \
  -v "$workspace:$workspace" -w "$workspace" \
  -e THEROCK_RUN_ID="local" \
  -e THEROCK_GPU_FAMILY=all \
  ghcr.io/loong64/rocm/no_rocm_image_debian13 bash
```

```bash
git config --global --add safe.directory "$PWD"
sudo mkdir -p /opt/py3
sudo chown 1000:1000 /opt/py3
export PATH="/opt/py3/bin:$PATH"
export UV_EXTRA_INDEX_URL=https://gitlab.com/api/v4/projects/65746188/packages/pypi/simple
uv venv --python 3.12 /opt/py3
uv pip install --python /opt/py3/bin/python pyelftools boto3 jinja2 pyzstd
sudo apt-get update
sudo apt-get install -y llvm rpm debhelper-compat build-essential dpkg-dev createrepo-c patchelf

export THEROCK_LOCAL_STAGING_DIR="$PWD/output/staging"
build_tools/hack/loongarch/build-stage.sh stage-artifacts all
build_tools/hack/loongarch/build-stage.sh package-deb
build_tools/hack/loongarch/build-stage.sh package-rpm
build_tools/hack/loongarch/build-stage.sh package-tarball
```
