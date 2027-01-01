# LoongArch 构建

构建环境和步骤见 [Linux LoongArch64 CI](../../../.github/workflows/linux-loongarch64.yml)。

```bash
export THEROCK_GPU_FAMILY=all
build_tools/hack/loongarch/build-stage.sh list-families
build_tools/hack/loongarch/build-stage.sh compiler-runtime
```
