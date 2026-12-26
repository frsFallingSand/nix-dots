#!/usr/bin/env bash
set -euo pipefail

if [ "$EUID" -ne 0 ]; then
    echo "请使用 sudo 运行，例如: sudo --preserve-env=PATH ./pack-from-live-iso.sh /mnt/out"
    exit 1
fi

if [ $# -lt 1 ]; then
    echo "用法: $0 <外接可写盘挂载目录> [基础引导ISO路径(可选)]"
    echo "示例: $0 /mnt/out"
    exit 1
fi

OUT_ROOT="$(readlink -m "$1")"
BASE_ISO="${2:-}"

# 来自你 hardware-configuration.nix / base.nix 的物理 LUKS 分区 UUID
HOST_LUKS_UUID="e7754520-7257-4f05-aee2-f9cf884d13a5"

# SquashFS 压缩参数：1 MiB 大块 + Zstd level 9（比 Btrfs 默认 128K zstd 压缩率更高）
# 如果觉得打包太慢，可改为 SQFS_LEVEL=6；追求极限压缩可改为 15
SQFS_BLOCK="1M"
SQFS_LEVEL="9"

# 可选排除项（排除运行期临时 socket / 无用缓存，但保留全部 /nix/store、db.sqlite、gcroots）
NIX_EXCLUDES=(
    "var/nix/daemon-socket/*"
    "var/nix/temproots/*"
)
HOME_EXCLUDES=(
    # 如果你不希望打包浏览器缓存或超大游戏目录，可取消注释：
    # "fgsd/.cache/*"
    # "fgsd/.local/share/Steam/steamapps/*"
)
PERSIST_EXCLUDES=(
    # "var/lib/docker/*"
)

for cmd in blockdev btrfs mksquashfs cryptsetup mkfs.ext4 xorriso findmnt; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "缺少命令: $cmd"
        echo "请先在官方 Live ISO 中运行: nix-shell -p squashfsTools xorriso cryptsetup e2fsprogs"
        exit 1
    fi
done

if [ ! -d "$OUT_ROOT" ] || ! mountpoint -q "$OUT_ROOT"; then
    echo "错误: $OUT_ROOT 不是一个已挂载的目录，请先挂载外接硬盘/大容量U盘到 $OUT_ROOT"
    exit 1
fi

OUT_FSTYPE="$(findmnt -n -o FSTYPE -T "$OUT_ROOT")"
if [ "$OUT_FSTYPE" = "tmpfs" ] || [ "$OUT_FSTYPE" = "vfat" ]; then
    echo "错误: $OUT_ROOT 的文件系统是 $OUT_FSTYPE，不支持放几十 GB 的大文件，请使用 ext4/btrfs/exfat 外接盘。"
    exit 1
fi

HOST_MNT="/mnt/host-btrfs-ro"
WORKDIR="$OUT_ROOT/.iso-pack-work.$$"
OUTPUT_ISO="$OUT_ROOT/nixos-encrypted-live.iso"
OPENED_HOST_LUKS=0

cleanup() {
    set +e
    if mountpoint -q "$WORKDIR/crypt-mnt"; then
        umount "$WORKDIR/crypt-mnt"
    fi
    if [ -e /dev/mapper/nixos-iso-build ]; then
        cryptsetup close nixos-iso-build
    fi
    rm -rf "$WORKDIR"
    if mountpoint -q "$HOST_MNT"; then
        umount "$HOST_MNT"
    fi
    rmdir "$HOST_MNT" 2>/dev/null || true
    if [ "$OPENED_HOST_LUKS" -eq 1 ] && [ -e /dev/mapper/host-cryptroot ]; then
        cryptsetup close host-cryptroot
    fi
}
trap cleanup EXIT

echo ">>> [1/6] 以严格只读模式解锁并挂载宿主机 LUKS + Btrfs..."
if [ -e /dev/mapper/host-cryptroot ]; then
    echo "错误: /dev/mapper/host-cryptroot 已存在，请先卸载关闭再运行以防误写。"
    exit 1
fi

echo "请输入你宿主机磁盘 (${HOST_LUKS_UUID}) 的解锁密码："
cryptsetup open --readonly "/dev/disk/by-uuid/${HOST_LUKS_UUID}" host-cryptroot
OPENED_HOST_LUKS=1

# 硬件块设备级校验：确认 dm-crypt 处于 RO=1 只读锁定状态
if [ "$(blockdev --getro /dev/mapper/host-cryptroot)" != "1" ]; then
    echo "致命错误: host-cryptroot 未进入内核只读状态，终止运行！"
    exit 1
fi

mkdir -p "$HOST_MNT"
# ro + rescue=nologreplay 确保即使底层存在残留日志也绝不触发任何写操作
mount -o ro,rescue=nologreplay,subvolid=5 /dev/mapper/host-cryptroot "$HOST_MNT"

for sub in "@nix" "@home" "@persist"; do
    if [ ! -d "$HOST_MNT/$sub" ]; then
        echo "错误: 在宿主机 Btrfs 中找不到子卷 $sub"
        exit 1
    fi
done

echo "已确认宿主机只读挂载成功: RO=$(blockdev --getro /dev/mapper/host-cryptroot), options=$(findmnt -n -o OPTIONS "$HOST_MNT")"

# 自动解析宿主机预先构建的 base-iso-result 软链接（注意不能用 readlink -f，必须手动映射到 $HOST_MNT/@nix）
if [ -z "$BASE_ISO" ]; then
    LINK_PATH="$(find "$HOST_MNT/@home" "$HOST_MNT/@persist" -maxdepth 4 -type l -name "base-iso-result" 2>/dev/null | head -n1 || true)"
    if [ -z "$LINK_PATH" ]; then
        echo "错误: 未自动找到 base-iso-result 软链接。"
        echo "请确保关机前已在宿主机执行过 nix build .#nixosConfigurations.liveIso.config.system.build.isoImage -o ./base-iso-result"
        echo "或者将基础 ISO 路径作为第 2 个参数传入本脚本。"
        exit 1
    fi
    TARGET_IN_NIX="$(readlink "$LINK_PATH")"
    BASE_ISO="$(echo "$HOST_MNT/@nix${TARGET_IN_NIX#/nix}"/iso/*.iso)"
fi

if [ ! -f "$BASE_ISO" ]; then
    echo "错误: 找不到基础引导 ISO: $BASE_ISO"
    exit 1
fi
echo "使用引导骨架 ISO: $BASE_ISO"

mkdir -p "$WORKDIR"

echo ">>> [2/6] 压缩完整 @nix 子卷 -> nix.squashfs (zstd level ${SQFS_LEVEL}, block ${SQFS_BLOCK})..."
NIX_EX_ARGS=()
if [ "${#NIX_EXCLUDES[@]}" -gt 0 ]; then
    NIX_EX_ARGS=(-wildcards -e "${NIX_EXCLUDES[@]}")
fi
mksquashfs "$HOST_MNT/@nix" "$WORKDIR/nix.squashfs" \
    -b "$SQFS_BLOCK" -comp zstd -Xcompression-level "$SQFS_LEVEL" -noappend "${NIX_EX_ARGS[@]}"

echo ">>> [3/6] 压缩 @home 子卷 -> home.squashfs..."
HOME_EX_ARGS=()
if [ "${#HOME_EXCLUDES[@]}" -gt 0 ]; then
    HOME_EX_ARGS=(-wildcards -e "${HOME_EXCLUDES[@]}")
fi
mksquashfs "$HOST_MNT/@home" "$WORKDIR/home.squashfs" \
    -b "$SQFS_BLOCK" -comp zstd -Xcompression-level "$SQFS_LEVEL" -noappend "${HOME_EX_ARGS[@]}"

echo ">>> [4/6] 压缩 @persist 子卷 -> persist.squashfs..."
PERSIST_EX_ARGS=()
if [ "${#PERSIST_EXCLUDES[@]}" -gt 0 ]; then
    PERSIST_EX_ARGS=(-wildcards -e "${PERSIST_EXCLUDES[@]}")
fi
mksquashfs "$HOST_MNT/@persist" "$WORKDIR/persist.squashfs" \
    -b "$SQFS_BLOCK" -comp zstd -Xcompression-level "$SQFS_LEVEL" -noappend "${PERSIST_EX_ARGS[@]}"

echo ">>> [5/6] 创建并写入 LUKS2 加密容器 system.luks..."
BYTES_NIX="$(stat -c%s "$WORKDIR/nix.squashfs")"
BYTES_HOME="$(stat -c%s "$WORKDIR/home.squashfs")"
BYTES_PERSIST="$(stat -c%s "$WORKDIR/persist.squashfs")"
SIZE_MB=$(((BYTES_NIX + BYTES_HOME + BYTES_PERSIST) / 1024 / 1024 + 256))

echo "压缩后各分区大小:"
echo "  - nix.squashfs:     $((BYTES_NIX / 1024 / 1024)) MiB"
echo "  - home.squashfs:    $((BYTES_HOME / 1024 / 1024)) MiB"
echo "  - persist.squashfs: $((BYTES_PERSIST / 1024 / 1024)) MiB"
echo "  - 加密容器总大小:   ${SIZE_MB} MiB"

truncate -s "${SIZE_MB}M" "$WORKDIR/system.luks"

echo "请设置新生成的【加密 ISO】启动解锁密码："
cryptsetup luksFormat \
    --type luks2 \
    --cipher aes-xts-plain64 \
    --key-size 512 \
    --hash sha256 \
    --pbkdf argon2id \
    --pbkdf-memory 262144 \
    "$WORKDIR/system.luks"

echo "请再次输入刚才设置的密码以写入镜像内容："
cryptsetup open "$WORKDIR/system.luks" nixos-iso-build

mkfs.ext4 -F -N 1024 -m 0 -O ^has_journal -L LIVE_CRYPT /dev/mapper/nixos-iso-build

mkdir -p "$WORKDIR/crypt-mnt"
mount /dev/mapper/nixos-iso-build "$WORKDIR/crypt-mnt"
cp "$WORKDIR/nix.squashfs" "$WORKDIR/crypt-mnt/nix.squashfs"
cp "$WORKDIR/home.squashfs" "$WORKDIR/crypt-mnt/home.squashfs"
cp "$WORKDIR/persist.squashfs" "$WORKDIR/crypt-mnt/persist.squashfs"
sync
umount "$WORKDIR/crypt-mnt"
cryptsetup close nixos-iso-build

# 写完容器就可以立即删除这 3 个中间 squashfs 文件，释放外接盘空间供最后生成 ISO 使用
rm -f "$WORKDIR/nix.squashfs" "$WORKDIR/home.squashfs" "$WORKDIR/persist.squashfs"

echo ">>> [6/6] 封装最终加密可启动 ISO -> $OUTPUT_ISO"
rm -f "$OUTPUT_ISO"
xorriso \
    -indev "$BASE_ISO" \
    -outdev "$OUTPUT_ISO" \
    -rm /toplevel-ref.txt -- \
    -map "$WORKDIR/system.luks" /system.luks \
    -volid "NIXOS_ENC_LIVE" \
    -boot_image any replay \
    -compliance iso_9660_level=3:no_emul_toc \
    -padding included

echo ">>> 全部完成！"
echo "最终加密可启动 ISO: $OUTPUT_ISO ($(du -h "$OUTPUT_ISO" | cut -f1))"
