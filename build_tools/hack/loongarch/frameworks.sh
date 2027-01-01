#!/usr/bin/env bash
# Run the Linux release wheel steps serially on the manylinux runner.
set -euo pipefail

root=$PWD
cache=${CACHE_DIR:?}/frameworks
packages=${THEROCK_OUTPUT_DIR:?}/whl-official
export ROCM_VERSION=${THEROCK_PACKAGE_VERSION:?}
export PIP_FIND_LINKS="$packages/dist $packages/dependencies"
work=/opt/framework-build
mkdir -p "$work" "$packages"/{jax,pytorch}

apply_patches() (
  cd "$1"
  python3 "$root/build_tools/patch_third_party_source.py" "$root/patches/third-party/$2"
)

build_jax() (
  # multi_arch_build_linux_jax_wheels.yml
  JAX_COMMIT=72111122717c877d27bd40340a303e72c665f918
  git init -q "$work/jax-source"
  git -C "$work/jax-source" fetch --depth=1 https://github.com/ROCm/jax "$JAX_COMMIT"
  git -C "$work/jax-source" checkout --detach FETCH_HEAD
  apply_patches "$work/jax-source" jax
  pip install -r external-builds/jax/requirements-jax.txt

  # SDK setup from ROCm/rocm-jax's manylinux image, using the local SDK wheels.
  python -m pip install --pre --find-links "$packages/dist" "rocm[libraries,devel,device-all]==$ROCM_VERSION"
  rocm-sdk init
  GITHUB_OUTPUT="$work/jax-version" python build_tools/github_actions/resolve_jax_version.py \
    --wheel-type release --rocm-version "$ROCM_VERSION" --jax-source-dir "$work/jax-source"
  ML_WHEEL_VERSION_SUFFIX=$(sed -n 's/^ml_wheel_version_suffix=//p' "$work/jax-version")
  # PyPI has no native jaxlib for this host. Build the matching pair from source.
  JAX_WHEELS="jax,jaxlib,$(sed -n 's/^wheels=//p' "$work/jax-version")"

  cd "$work/jax-source"
  ROCM_ROOT=$(rocm-sdk path --root)
  export PATH="$cache:$ROCM_ROOT/lib/llvm/bin:$PATH" JAVA_HOME="$cache/openjdk"
  export PIP_INDEX_URL="$PIP_EXTRA_INDEX_URL" CLANG_COMPILER_PATH="$ROCM_ROOT/lib/llvm/bin/clang"
  export HOME="$work/jax-home"
  mkdir -p "$HOME"
  printf '%s\n' "startup --server_javabase=$JAVA_HOME" "build --distdir=$cache/distfiles" \
    "build --repository_cache=$cache/repos-cache/repos" > "$HOME/.bazelrc"
  for PYTHON_VERSION in 3.12 3.13 3.14; do
    python build/build.py build \
      --wheels="${JAX_WHEELS}" \
      --python_version="${PYTHON_VERSION}" \
      --bazel_startup_options=--bazelrc=build/rocm/rocm.bazelrc \
      --bazel_options=--config=rocm_release_wheel \
      --bazel_options=--repo_env=ROCM_PATH="${ROCM_ROOT}" \
      --bazel_options=--repo_env=ML_WHEEL_TYPE=release \
      --bazel_options=--repo_env=ML_WHEEL_VERSION_SUFFIX="${ML_WHEEL_VERSION_SUFFIX}" \
      --bazel_options=--//jaxlib/tools:jaxlib_git_hash="${JAX_COMMIT}" \
      --verbose --detailed_timestamped_log --output_path="$(pwd)/dist"
    python "$root/build_tools/github_actions/write_jax_versions.py" --dist-dir "$PWD/dist"
    mv dist "$work/jax-$PYTHON_VERSION"
    cp -n "$work/jax-$PYTHON_VERSION"/*.whl "$packages/jax/"
  done
)

checkout_pytorch() {
  local src=$work/pytorch
  ./external-builds/pytorch/pytorch_torch_repo.py checkout \
    --gitrepo-origin https://github.com/ROCm/pytorch.git --repo-hashtag "$PYTORCH_GIT_REF" \
    --checkout-dir "$src" --no-commit-hipify
  ./external-builds/pytorch/pytorch_audio_repo.py checkout --require-related-commit \
    --torch-dir "$src" --checkout-dir "$work/pytorch_audio" --no-commit-hipify
  ./external-builds/pytorch/pytorch_vision_repo.py checkout --require-related-commit \
    --torch-dir "$src" --checkout-dir "$work/pytorch_vision" --no-commit-hipify
  ./external-builds/pytorch/pytorch_triton_repo.py checkout \
    --torch-dir "$src" --checkout-dir "$work/triton" --no-commit-hipify
  ./external-builds/pytorch/pytorch_apex_repo.py checkout --require-related-commit \
    --torch-dir "$src" --checkout-dir "$work/apex" --no-commit-hipify
  apply_patches "$src" pytorch
  apply_patches "$src/third_party/cpuinfo" cpuinfo
  apply_patches "$src/third_party/sleef" sleef
  apply_patches "$src/third_party/fbgemm" fbgemm
  apply_patches "$src/third_party/XNNPACK" xnnpack
  apply_patches "$src/third_party/ideep/mkl-dnn" onednn
  apply_patches "$work/triton" triton
}

build_pytorch() (
  # multi_arch_build_portable_linux_pytorch_wheels.yml
  PYTORCH_GIT_REF=release/2.16
  sdk=$(rocm-sdk path --root)
  export PATH="$sdk/lib/llvm/bin:$PATH"
  export TRITON_HOME="$cache" TRITON_CACHE_DEPENDENCY_DOWNLOADS=1
  export TRITON_DOWNLOAD_NVIDIA_TOOLCHAIN=OFF TRITON_BUILD_NVIDIA_GSAN_RUNTIME=OFF
  export TRITON_BUILD_PROTON=OFF TRITON_BUILD_WITH_CLANG_LLD=1
  export CMAKE_ARGS="-DSIMDE_INCLUDE_DIR=$cache/deps"
  families=$(python build_tools/hack/loongarch/families.py "$THEROCK_GPU_FAMILY" | paste -sd ';')
  for PYTHON_VERSION in 3.12 3.11 3.13 3.14; do
    (
      cp_version=$(python build_tools/github_actions/python_to_cp_version.py \
        --python-version "$PYTHON_VERSION" --no-write-env-file)
      export PATH="/opt/python/$cp_version/bin:$PATH"
      pip install -r external-builds/pytorch/requirements-ci.txt
      if [[ $PYTHON_VERSION == 3.12 ]]; then checkout_pytorch; fi
      optional=$(python build_tools/github_actions/determine_version.py \
        --rocm-version "$ROCM_VERSION" --no-write-env-file)
      read -ra version_args <<< "$optional"
      AMDGPU_TARGETS=$(python build_tools/github_actions/expand_amdgpu_families.py \
        --amdgpu-families "$families")
      PACKAGE_DIST_DIR="$packages/pytorch-$cp_version"
      python ./external-builds/pytorch/build_prod_wheels.py build \
        --install-rocm --index-url="" --find-links="$packages/dist" --clean \
        --root-checkout-dir "$work" --output-dir "$PACKAGE_DIST_DIR" --use-ccache \
        --release-type=prerelease --pytorch-git-ref="$PYTORCH_GIT_REF" \
        --pytorch-rocm-arch "$AMDGPU_TARGETS" "${version_args[@]}"
      python external-builds/pytorch/sanity_check_wheel.py "$PACKAGE_DIST_DIR/"
      pip install -e rocm-systems/python/rocm-bootstrap -e rocm-systems/shared/kpack
      FAT_STAGE="$work/pytorch-fat"
      mkdir -p "$FAT_STAGE"
      ROCM_SDK_VERSION=$(python -m rocm_sdk version)
      for name in torch torchvision; do
        args=()
        if [[ $name == torch ]]; then args=(--wheel-type torch-fat); fi
        mv "$PACKAGE_DIST_DIR"/"$name"-*.whl "$FAT_STAGE/"
        python -m rocm_kpack.tools.split_python_wheels \
          --input "$FAT_STAGE"/"$name"-*.whl --output-dir "$PACKAGE_DIST_DIR" \
          --device-package-prefix "amd-$name-device" --overlay-root "$name/" "${args[@]}" \
          --device-requires-dist "rocm-sdk-device-@GFXARCH@ == $ROCM_SDK_VERSION" \
          --compression zstd -j "$(nproc)"
        rm -f "$FAT_STAGE"/"$name"-*.whl
      done
      python build_tools/github_actions/write_torch_versions.py --dist-dir "$PACKAGE_DIST_DIR"
      ln -f "$PACKAGE_DIST_DIR"/*.whl "$packages/pytorch/"
    )
  done
)

build_jax
build_pytorch
python "$root/build_tools/hack/loongarch/whl_index.py" "$packages/repo/rocm" \
  --stream stable --stage jax "$packages/jax" --stage pytorch "$packages/pytorch"
