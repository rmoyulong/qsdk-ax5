# 可复现构建环境：锁定打包工具版本。
# 用法:
#   docker build -t ax5-repro -f tools/Dockerfile tools/
#   docker run --rm -v "$PWD":/work -w /work ax5-repro ./tools/repack.sh verify
#
# 实测结论（2026-12-18）:
#   - squashfs-tools 4.6.1 + mtd-utils 2.2.0（Ubuntu 24.04 默认）在
#     SOURCE_DATE_EPOCH + -all-root + 固定 image_seq 下，可字节级复现官方 ubi。
#   - ubinize 2.2.0 与官方 2.1.1 输出一致，版本差异不是问题，固定即可。
# 因此固定到 Ubuntu 24.04，二者版本确定；不要随宿主漂移。
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
        squashfs-tools mtd-utils coreutils ca-certificates python3 \
    && rm -rf /var/lib/apt/lists/* \
    && echo "squashfs-tools: $(mksquashfs -version 2>&1 | head -1)" \
    && echo "mtd-utils: $(ubinize -V 2>&1 | head -1)"

WORKDIR /work
