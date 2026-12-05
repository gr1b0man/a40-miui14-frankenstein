#!/usr/bin/env bash
set -euo pipefail

WORKDIR="$(pwd)/work"
OUTDIR="$(pwd)/out"
TOOLS="$(pwd)/tools"
PATCHES="$(pwd)/patches"

mkdir -p "$WORKDIR/los" "$WORKDIR/gsi" "$WORKDIR/mnt" "$WORKDIR/mnt_ven" "$WORKDIR/sdat" "$WORKDIR/sdat_ven" "$WORKDIR/sys_cil" "$OUTDIR"

echo "=== 1. Скачиваем базу LOS 20 ==="
curl -fL --retry 3 -o "$WORKDIR/los.zip" "$LOS_URL"
echo "=== LOS20 INTERNALS DUMP ==="
mkdir -p "$WORKDIR/d_los" "$WORKDIR/d_sys" "$WORKDIR/d_boot"
unzip -q "$WORKDIR/los.zip" -d "$WORKDIR/d_los"
curl -sL -o "$WORKDIR/magisk.apk" "https://github.com/topjohnwu/Magisk/releases/download/v28.1/Magisk-v28.1.apk"
unzip -p "$WORKDIR/magisk.apk" "lib/x86_64/libmagiskboot.so" > "$TOOLS/magiskboot" && chmod +x "$TOOLS/magiskboot"
echo "--- ramdisk build.prop ---"
(cd "$WORKDIR/d_boot" && cp "$WORKDIR/d_los/boot.img" . && "$TOOLS/magiskboot" unpack -h boot.img >/dev/null 2>&1 || true)
(cd "$WORKDIR/d_boot" && mkdir -p ram && cd ram && cpio -idmu < ../ramdisk.cpio 2>/dev/null || true)
cat "$WORKDIR/d_boot/ram/system/etc/ramdisk/build.prop" 2>/dev/null || true
echo "--- dtb/dtbo fstab strings ---"
strings "$WORKDIR/d_los/eureka_dtbo.img" | grep -A 3 -E "fstab|by-name/system|by-name/vendor|by-name/metadata|avb" | head -n 40 || true
strings "$WORKDIR/d_los/eureka_dtb.img" | grep -A 3 -E "fstab|by-name/system|by-name/vendor|by-name/metadata|avb" | head -n 40 || true
echo "--- LOS system root & init ---"
brotli -d "$WORKDIR/d_los/system.new.dat.br" -o "$WORKDIR/d_los/system.new.dat"
python3 "$TOOLS/sdat2img/sdat2img.py" "$WORKDIR/d_los/system.transfer.list" "$WORKDIR/d_los/system.new.dat" "$WORKDIR/d_los/system.img" >/dev/null
sudo mount -o loop,ro "$WORKDIR/d_los/system.img" "$WORKDIR/d_sys"
sudo ls -la "$WORKDIR/d_sys"
sudo ls -la "$WORKDIR/d_sys/system"
sudo ls -la "$WORKDIR/d_sys/system/etc/selinux"
sudo grep -rnE "ro\.product\.|ro\.system\.|ro\.build\.version" "$WORKDIR/d_sys/system/build.prop" | head -n 25 || true
sudo umount "$WORKDIR/d_sys"
exit 0
echo "=== 2. Скачиваем MysticGSI ==="
mkdir -p "$WORKDIR/gsi_dl"
FIRST_PART=""
idx=1
for url in $GSI_URL; do
  if echo "$url" | grep -qE "pixeldrain\.com/u/"; then
    url="${url/\/u\///api/file/}"
  fi
  FNAME=$(basename "${url%%\?*}")
  if [ -z "$FNAME" ] || [ "$FNAME" = "download" ]; then
    FNAME="gsi_part_${idx}"
  fi
  DEST="$WORKDIR/gsi_dl/$FNAME"
  echo "Скачиваем часть $idx: $url -> $DEST"
  curl -fL --retry 3 -A "Mozilla/5.0" -o "$DEST" "$url"
  if file -b "$DEST" | grep -qi "HTML"; then
    echo "ОШИБКА: вместо образа скачалась HTML-страница ($url)!"
    exit 1
  fi
  [ -z "$FIRST_PART" ] && FIRST_PART="$DEST"
  idx=$((idx + 1))
done

FILE_TYPE=$(file -b "$FIRST_PART")
echo "Тип скачанного GSI: $FILE_TYPE"

echo "=== 3. Распаковываем GSI ==="
if echo "$FILE_TYPE" | grep -qi "XZ compressed"; then
  mv "$FIRST_PART" "$WORKDIR/gsi/gsi.img.xz"
  xz -d -T0 "$WORKDIR/gsi/gsi.img.xz"
elif echo "$FILE_TYPE" | grep -qi "7-zip"; then
  7z x "$FIRST_PART" -o"$WORKDIR/gsi" -y
elif echo "$FILE_TYPE" | grep -qi "Zip archive"; then
  unzip -o "$FIRST_PART" -d "$WORKDIR/gsi"
elif echo "$FILE_TYPE" | grep -qi "gzip compressed"; then
  mv "$FIRST_PART" "$WORKDIR/gsi/gsi.img.gz"
  gzip -d "$WORKDIR/gsi/gsi.img.gz"
else
  mv "$FIRST_PART" "$WORKDIR/gsi/gsi.img"
fi
rm -rf "$WORKDIR/gsi_dl"

GSI_IMG=$(find "$WORKDIR/gsi" -maxdepth 3 -type f -name "*.img" | head -n 1)
if [ -z "$GSI_IMG" ]; then
  echo "ОШИБКА: .img файл внутри архива GSI не найден!"
  ls -la "$WORKDIR/gsi"
  exit 1
fi
echo "Найден образ GSI: $GSI_IMG"

if file -b "$GSI_IMG" | grep -qi "Android sparse image"; then
  echo "Конвертируем sparse -> raw..."
  simg2img "$GSI_IMG" "$WORKDIR/system_raw.img"
  rm -f "$GSI_IMG"
else
  mv "$GSI_IMG" "$WORKDIR/system_raw.img"
fi

FS_TYPE=$(file -b "$WORKDIR/system_raw.img")
echo "Файловая система GSI: $FS_TYPE"

if echo "$FS_TYPE" | grep -qi "EROFS"; then
  echo "Обнаружен EROFS! Извлекаем и пересобираем в EXT4..."
  mkdir -p "$WORKDIR/erofs_ext"
  sudo fsck.erofs --extract="$WORKDIR/erofs_ext" "$WORKDIR/system_raw.img"
  rm -f "$WORKDIR/system_raw.img"

  USED_MIB=$(sudo du -sxBM "$WORKDIR/erofs_ext" | awk '{print $1}' | tr -dc '0-9')
  TARGET_MIB=$((USED_MIB + 250))
  truncate -s "${TARGET_MIB}M" "$WORKDIR/system.img"
  mkfs.ext4 -F -b 4096 -m 0 -N 32768 -O ^64bit,^metadata_csum,^metadata_csum_seed,^orphan_file,^has_journal -L system "$WORKDIR/system.img"
  sudo mount -o loop,rw "$WORKDIR/system.img" "$WORKDIR/mnt"
  sudo cp -a "$WORKDIR/erofs_ext/." "$WORKDIR/mnt/"
  sudo rm -rf "$WORKDIR/erofs_ext"
else
  mv "$WORKDIR/system_raw.img" "$WORKDIR/system_ro.img"
  mkdir -p "$WORKDIR/mnt_ro"
  sudo mount -o loop,ro "$WORKDIR/system_ro.img" "$WORKDIR/mnt_ro"
  USED_DF=$(df -BM --output=used "$WORKDIR/mnt_ro" | tail -n 1 | tr -dc '0-9')
  USED_DU=$(sudo du -sxBM "$WORKDIR/mnt_ro" | awk '{print $1}' | tr -dc '0-9')
  USED_MIB=$(( USED_DF > USED_DU ? USED_DF : USED_DU ))
  TARGET_MIB=$((USED_MIB + 250))
  echo "Исходный образ: df=${USED_DF}M, du=${USED_DU}M -> создаём чистый rw EXT4 на ${TARGET_MIB}M"
  truncate -s "${TARGET_MIB}M" "$WORKDIR/system.img"
  mkfs.ext4 -F -b 4096 -m 0 -N 32768 -O ^64bit,^metadata_csum,^metadata_csum_seed,^orphan_file,^has_journal -L system "$WORKDIR/system.img"
  sudo mount -o loop,rw "$WORKDIR/system.img" "$WORKDIR/mnt"
  sudo cp -a "$WORKDIR/mnt_ro/." "$WORKDIR/mnt/"
  sync
  sudo umount "$WORKDIR/mnt_ro"
  rm -f "$WORKDIR/system_ro.img"
fi
if [ -f "$WORKDIR/mnt/system/build.prop" ]; then
  SYS_DIR="$WORKDIR/mnt/system"
else
  SYS_DIR="$WORKDIR/mnt"
fi
echo "Корень Android system: $SYS_DIR"

echo "=== 4. Деблоат и патчи MIUI 14 ==="
if [ -f "$PATCHES/debloat.txt" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    line=$(echo "$line" | tr -d '\r' | xargs || true)
    [[ -z "$line" || "$line" == \#* ]] && continue
    for base in "$SYS_DIR" "$WORKDIR/mnt"; do
      if [ -e "$base/$line" ] && [ ! -L "$base/$line" ]; then
        echo "Удаляем: $base/$line"
        sudo rm -rf "$base/$line"
      fi
    done
  done < "$PATCHES/debloat.txt"
fi

if [ -f "$PATCHES/custom.prop" ]; then
  echo "Добавляем твики в build.prop..."
  sudo bash -c "echo '' >> '$SYS_DIR/build.prop'"
  sudo bash -c "cat '$PATCHES/custom.prop' >> '$SYS_DIR/build.prop'"
fi

# Копируем CIL-политики из system для последующей проверки/фикса vendor
cp "$SYS_DIR/etc/selinux/plat_sepolicy.cil" "$WORKDIR/sys_cil/plat_sepolicy.cil"
cp "$SYS_DIR/etc/selinux/mapping/33.0.cil" "$WORKDIR/sys_cil/plat_33.0.cil"
for d in "$WORKDIR/mnt" "$SYS_DIR"; do
  [ -f "$d/system_ext/etc/selinux/system_ext_sepolicy.cil" ] && cp "$d/system_ext/etc/selinux/system_ext_sepolicy.cil" "$WORKDIR/sys_cil/system_ext_sepolicy.cil"
  [ -f "$d/system_ext/etc/selinux/mapping/33.0.cil" ] && cp "$d/system_ext/etc/selinux/mapping/33.0.cil" "$WORKDIR/sys_cil/system_ext_33.0.cil"
  [ -f "$d/product/etc/selinux/product_sepolicy.cil" ] && cp "$d/product/etc/selinux/product_sepolicy.cil" "$WORKDIR/sys_cil/product_sepolicy.cil"
  [ -f "$d/product/etc/selinux/mapping/33.0.cil" ] && cp "$d/product/etc/selinux/mapping/33.0.cil" "$WORKDIR/sys_cil/product_33.0.cil"
done

echo "=== 4.5. Пересобираем чистый EXT4 под ядро 4.4 и точный размер ==="
USED_MIB=$(df -BM --output=used "$WORKDIR/mnt" | tail -n 1 | tr -dc '0-9')
TARGET_MIB=$((USED_MIB + 120))
echo "Занято в исходном system: ${USED_MIB} MiB -> создаём образ ${TARGET_MIB} MiB"

truncate -s "${TARGET_MIB}M" "$WORKDIR/system_new.img"
mkfs.ext4 -F -b 4096 -m 0 -N 32768 -O ^64bit,^metadata_csum,^metadata_csum_seed,^orphan_file,^has_journal -L system "$WORKDIR/system_new.img"

mkdir -p "$WORKDIR/mnt_new"
sudo mount -o loop,rw "$WORKDIR/system_new.img" "$WORKDIR/mnt_new"
sudo cp -a "$WORKDIR/mnt/." "$WORKDIR/mnt_new/"

# Проверяем, что SELinux-метки (xattrs) сохранились при копировании
sudo python3 - << PYEOF
import os
for p in ["$WORKDIR/mnt_new/system/bin/init", "$WORKDIR/mnt_new/bin/init"]:
    if os.path.exists(p):
        ctx = os.getxattr(p, "security.selinux")
        print(f"SELinux xattr OK ({p}): {ctx}")
        break
PYEOF

sync
df -h "$WORKDIR/mnt_new"
sudo umount "$WORKDIR/mnt_new"
sudo umount "$WORKDIR/mnt"
mv -f "$WORKDIR/system_new.img" "$WORKDIR/system.img"

echo "=== 5. Ужимаем system.img под размер раздела A40 (<4.3 GB) ==="
e2fsck -fy "$WORKDIR/system.img" || [ $? -le 1 ]
resize2fs -M "$WORKDIR/system.img" || true
e2fsck -fy "$WORKDIR/system.img" || [ $? -le 1 ]

IMG_BYTES=$(stat -c%s "$WORKDIR/system.img")
IMG_MIB=$((IMG_BYTES / 1024 / 1024))
IMG_GB=$(awk "BEGIN {printf \"%.2f\", $IMG_BYTES / 1000000000}")
echo "Итоговый размер system.img: ${IMG_MIB} MiB (${IMG_GB} GB)"

if [ "$IMG_BYTES" -gt 4300000000 ]; then
  echo "ВНИМАНИЕ: system.img (${IMG_GB} GB) превышает 4.3 GB!"
  exit 1
fi

echo "=== 6. Конвертируем system.img -> system.new.dat.br ==="
img2simg "$WORKDIR/system.img" "$WORKDIR/system_sparse.img"
rm -f "$WORKDIR/system.img"

python3 "$TOOLS/img2sdat/img2sdat.py" "$WORKDIR/system_sparse.img" -o "$WORKDIR/sdat" -v 4 -p system
rm -f "$WORKDIR/system_sparse.img"

brotli -q 5 "$WORKDIR/sdat/system.new.dat" -o "$WORKDIR/sdat/system.new.dat.br"
rm -f "$WORKDIR/sdat/system.new.dat"

echo "=== 7. Распаковываем базу LOS 20 и подменяем system ==="
unzip -q "$WORKDIR/los.zip" -d "$WORKDIR/los"
rm -f "$WORKDIR/los.zip"

cp -f "$WORKDIR/sdat/system.new.dat.br" "$WORKDIR/los/system.new.dat.br"
cp -f "$WORKDIR/sdat/system.transfer.list" "$WORKDIR/los/system.transfer.list"
: > "$WORKDIR/los/system.patch.dat"

rm -f "$WORKDIR/los/recovery.img"
UPDATER="$WORKDIR/los/META-INF/com/google/android/updater-script"
if [ -f "$UPDATER" ]; then
  sed -i '/recovery\.img/d' "$UPDATER"
fi

echo "=== 7.5. Чиним SELinux конфликты в vendor (secilc авто-фикс) ==="
brotli -d "$WORKDIR/los/vendor.new.dat.br" -o "$WORKDIR/los/vendor.new.dat"
python3 "$TOOLS/sdat2img/sdat2img.py" "$WORKDIR/los/vendor.transfer.list" "$WORKDIR/los/vendor.new.dat" "$WORKDIR/vendor.img" >/dev/null
rm -f "$WORKDIR/los/vendor.new.dat"

e2fsck -fy "$WORKDIR/vendor.img" || [ $? -le 1 ]
sudo mount -o loop,rw "$WORKDIR/vendor.img" "$WORKDIR/mnt_ven"

# Убираем старый precompiled_sepolicy, чтобы init гарантированно собрал политику из исправленных .cil и освободилось место
sudo rm -f "$WORKDIR/mnt_ven/etc/selinux/precompiled_sepolicy"*

cp "$WORKDIR/mnt_ven/etc/selinux/plat_pub_versioned.cil" "$WORKDIR/sys_cil/plat_pub_versioned.cil"
cp "$WORKDIR/mnt_ven/etc/selinux/vendor_sepolicy.cil" "$WORKDIR/sys_cil/vendor_sepolicy.cil"

python3 - "$WORKDIR/sys_cil" << 'EOF'
import sys, os, re, subprocess

cil_dir = sys.argv[1]
ordered = [
    "plat_sepolicy.cil",
    "plat_33.0.cil",
    "system_ext_sepolicy.cil",
    "system_ext_33.0.cil",
    "product_sepolicy.cil",
    "product_33.0.cil",
    "plat_pub_versioned.cil",
    "vendor_sepolicy.cil",
]
files = [os.path.join(cil_dir, f) for f in ordered if os.path.exists(os.path.join(cil_dir, f))]
vendor_cil = os.path.join(cil_dir, "vendor_sepolicy.cil")

added = set()
for i in range(100):
    res = subprocess.run(
        ["secilc", "-m", "-M", "true", "-G", "-N", "-c", "33", "-o", "/tmp/test_pol", "-f", "/dev/null"] + files,
        capture_output=True, text=True
    )
    if res.returncode == 0:
        print(f"SECILC_OK! Исправлено типов: {len(added)}")
        sys.exit(0)

    out = res.stderr + "\n" + res.stdout
    m = re.search(r"Type (\S+) is invalid for role (\S+)", out)
    if m:
        t, r = m.group(1), m.group(2)
        rule = f"(roletype {r} {t})"
        if rule in added:
            print("Зацикливание при фиксе:", out)
            sys.exit(1)
        print(f"[{i+1}] Добавляем в vendor_sepolicy.cil: {rule}")
        with open(vendor_cil, "a") as f:
            f.write(f"\n{rule}\n")
        added.add(rule)
    else:
        print("Неизвестная ошибка secilc:")
        print(out)
        sys.exit(1)

print("Превышен лимит итераций secilc!")
sys.exit(1)
EOF

sudo cp "$WORKDIR/sys_cil/vendor_sepolicy.cil" "$WORKDIR/mnt_ven/etc/selinux/vendor_sepolicy.cil"
sudo chmod 644 "$WORKDIR/mnt_ven/etc/selinux/vendor_sepolicy.cil"

sync
sudo umount "$WORKDIR/mnt_ven"
e2fsck -fy "$WORKDIR/vendor.img" || [ $? -le 1 ]

img2simg "$WORKDIR/vendor.img" "$WORKDIR/vendor_sparse.img"
rm -f "$WORKDIR/vendor.img"
python3 "$TOOLS/img2sdat/img2sdat.py" "$WORKDIR/vendor_sparse.img" -o "$WORKDIR/sdat_ven" -v 4 -p vendor
rm -f "$WORKDIR/vendor_sparse.img"
brotli -q 3 "$WORKDIR/sdat_ven/vendor.new.dat" -o "$WORKDIR/sdat_ven/vendor.new.dat.br"
rm -f "$WORKDIR/sdat_ven/vendor.new.dat"

cp -f "$WORKDIR/sdat_ven/vendor.new.dat.br" "$WORKDIR/los/vendor.new.dat.br"
cp -f "$WORKDIR/sdat_ven/vendor.transfer.list" "$WORKDIR/los/vendor.transfer.list"
: > "$WORKDIR/los/vendor.patch.dat"

if [ "${SELINUX_PERMISSIVE:-true}" = "true" ]; then
  echo "=== 8. Патчим boot.img (SELinux Permissive) ==="
  curl -fL -o "$WORKDIR/magisk.apk" "https://github.com/topjohnwu/Magisk/releases/download/v28.1/Magisk-v28.1.apk"
  unzip -p "$WORKDIR/magisk.apk" "lib/x86_64/libmagiskboot.so" > "$TOOLS/magiskboot"
  chmod +x "$TOOLS/magiskboot"

  mkdir -p "$WORKDIR/boot_mod"
  cp "$WORKDIR/los/boot.img" "$WORKDIR/boot_mod/boot.img"
  pushd "$WORKDIR/boot_mod" >/dev/null
    "$TOOLS/magiskboot" unpack -h boot.img
    if [ -f header ]; then
      sed -i 's/androidboot.selinux=enforcing//g' header
      sed -i '/^cmdline=/ s/$/ androidboot.selinux=permissive/' header
      cat header
    fi
    "$TOOLS/magiskboot" repack boot.img new-boot.img
    mv new-boot.img "$WORKDIR/los/boot.img"
  popd >/dev/null
fi

echo "=== 9. Собираем финальный ZIP ==="
OUT_ZIP="$OUTDIR/MIUI14-Frankenstein-a40-$(date +%Y%m%d-%H%M).zip"
pushd "$WORKDIR/los" >/dev/null
  zip -r1 "$OUT_ZIP" ./*
popd >/dev/null

ls -lh "$OUT_ZIP"
echo "Готово!"
