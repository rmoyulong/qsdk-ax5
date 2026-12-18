#!/usr/bin/env python3
"""按 tools/remove.list 从解包后的 rootfs 彻底删除条目，并清理 opkg status 记录。

用法: prune-rootfs.py <rootfs_dir> <remove.list>
- 清单每行一条相对路径（不含开头的 /），支持 # 注释与空行。
- `@status` 单独一行作为分界，其后的每行是需要从 usr/lib/opkg/status
  移除的包名（对应实际文件在 overlay 里、squashfs 里只有状态记录的包）。
- 文件/符号链接用 unlink，目录用 rmtree；条目不存在时静默跳过（便于重复执行）。
"""
import os
import shutil
import sys


def parse_list(listfile):
    paths, packages = [], []
    in_status = False
    with open(listfile, encoding="utf-8") as f:
        for line in f:
            s = line.strip()
            if not s or s.startswith("#"):
                continue
            if s == "@status":
                in_status = True
                continue
            if in_status:
                packages.append(s)
            else:
                if s.startswith("/"):
                    print(f"[prune][FAIL] 清单条目必须是相对路径: {s}", file=sys.stderr)
                    sys.exit(1)
                paths.append(s)
    return paths, packages


def prune_status(rootfs, packages):
    p = os.path.join(rootfs, "usr/lib/opkg/status")
    if not os.path.isfile(p):
        return 0
    with open(p, encoding="utf-8", errors="replace") as f:
        blocks = f.read().split("\n\n")
    want = set(packages)
    kept, removed = [], []
    for b in blocks:
        name = None
        for line in b.splitlines():
            if line.startswith("Package: "):
                name = line[len("Package: "):].strip()
                break
        if name in want:
            removed.append(name)
        else:
            kept.append(b)
    if removed:
        with open(p, "w", encoding="utf-8") as f:
            f.write("\n\n".join(kept))
    # 规整结尾：确保以单个 \n 结尾且无多余空行
    with open(p, "rb") as f:
        data = f.read()
    with open(p, "wb") as f:
        f.write(data.rstrip(b"\n") + b"\n")
    return len(removed)


def main():
    if len(sys.argv) != 3:
        print("用法: prune-rootfs.py <rootfs_dir> <remove.list>", file=sys.stderr)
        return 2
    rootfs, listfile = sys.argv[1], sys.argv[2]
    if not os.path.isdir(rootfs):
        print(f"[prune][FAIL] rootfs 不存在: {rootfs}", file=sys.stderr)
        return 1

    paths, packages = parse_list(listfile)

    hit, miss = 0, 0
    for rel in paths:
        target = os.path.join(rootfs, rel)
        if os.path.islink(target) or os.path.isfile(target):
            os.unlink(target)
            hit += 1
        elif os.path.isdir(target):
            shutil.rmtree(target)
            hit += 1
        else:
            miss += 1  # 不存在，静默跳过（清单元数据容错）

    nstatus = prune_status(rootfs, packages)
    print(f"[prune] 删除 {hit} 项（清单不存在 {miss} 项已跳过），"
          f"清理 opkg status 记录 {nstatus}/{len(packages)} 个")
    return 0


if __name__ == "__main__":
    sys.exit(main())
