# LoongArch 构建

- .github/workflows/linux-loongarch64.yml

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
build_tools/hack/loongarch/build-stage.sh runtime-tests
build_tools/hack/loongarch/build-stage.sh math-libs
build_tools/hack/loongarch/build-stage.sh comm-libs
build_tools/hack/loongarch/build-stage.sh storage-libs
build_tools/hack/loongarch/build-stage.sh debug-tools
build_tools/hack/loongarch/build-stage.sh dctools-core
build_tools/hack/loongarch/build-stage.sh profiler-apps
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
  -e CCACHE_CONFIGPATH="$workspace/.ccache/ccache.conf" \
  ghcr.io/loong64/rocm/therock_build_manylinux_loongarch64 bash
```

```bash
export THEROCK_LOCAL_STAGING_DIR="$PWD/output/staging"
build_tools/hack/loongarch/build-stage.sh stage-artifacts all
build_tools/hack/loongarch/build-stage.sh package-deb
build_tools/hack/loongarch/build-stage.sh package-rpm
build_tools/hack/loongarch/build-stage.sh package-tarball
```
