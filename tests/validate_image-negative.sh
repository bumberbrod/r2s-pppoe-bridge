#!/bin/bash
# tests/validate_image-negative.sh — негативный контроль приёмочной валидации
# образа (карта S5-ФИКС, находка К1 QA t_b2567c4d).
#
# Зачем: «сторож ловит дефект» — утверждение, которое надо предъявлять, а не
# заявлять. Скрипт берёт ПОЛНЫЙ образ, вырезает из его rootfs один обязательный
# файл, пересобирает squashfs и дисковый образ (та же таблица разделов, тот же
# и прогоняет на мутанте tests/validate_image.sh. Тот обязан покраснеть
# (exit 1) РОВНО на этой проверке: провал один, он называет удалённый файл, а
# общее число проверок совпадает с прогоном на полном образе (зелёных на одну
# меньше) — значит, мутант отличается от образца только удалённым файлом, а не
# чем-то ещё.
#
# Пересборка не требует ни сборки образа из исходников (~20 мин), ни железа:
#   образ.img.gz → gzip-поток (диск) → rootfs-раздел → unsquashfs → rm файла →
#   mksquashfs (тот же компрессор/блок) → тот же раздел/диск → gzip + тот же
#   хвост fwimage. MBR, LBA и размеры разделов не меняются, поэтому мутант
#   отличается от образца только удалённым файлом.
#
# Результаты (образ-эталон негатива рядом с логом, совет QA — находка К2):
#   build/out/neg/<имя-образа>/full-validate.log          — прогон на образце
#   build/out/neg/<имя-образа>/<файл>/mutant-*.img.gz     — образ-мутант
#   build/out/neg/<имя-образа>/<файл>/validate.log        — прогон на мутанте
#   build/out/neg/<имя-образа>/<файл>/info.txt            — sha256 мутанта, числа
#   каталог можно сменить: --out <dir> (или переменная NEG_OUT).
#   sha256 мутанта воспроизводится побайтово: пересборка детерминирована
#   (mkfs_time и права нормализуются, см. комментарии в сборщике).
#
# Запуск:
#   tests/validate_image-negative.sh [путь-к-образу.img.gz] [--remove <rel>]... [--out <dir>] [--keep]
#     без аргумента берётся самый свежий образ из build/out/;
#     без --remove проверяются четыре файла: etc/config/pppoe (находка К1),
#     lib/netifd/proto/ppp.sh, usr/share/rpcd/ucode/pppoe-bridge.uc и
#     usr/lib/lua/luci/i18n/pppoe-bridge.ru.lmo (сторож переводов, карта S7);
#     --keep — оставить распакованные деревья мутантов (нужны для разбора).
#
# Требуется: python3, unsquashfs и mksquashfs (squashfs-tools). Root не нужен.
# Коды возврата: 0 — все негативы покраснели как ожидалось; 1 — контроль не
# сошёлся (сторож молчит или краснеет не на том); 2 — нет образа, нет
# инструментов или не разобран ИТОГ базового прогона.

set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
IMG=""
KEEP=0
OUT_BASE="${NEG_OUT:-$REPO/build/out/neg}"
REMOVE=()

while [ $# -gt 0 ]; do
	case "$1" in
		--keep) KEEP=1; shift ;;
		--out) OUT_BASE="${2:?--out требует каталог}"; shift 2 ;;
		--remove) REMOVE+=("${2:?--remove требует путь}"); shift 2 ;;
		-h|--help) sed -n '2,39p' "$0"; exit 0 ;;
		*) IMG="$1"; shift ;;
	esac
done
if [ ${#REMOVE[@]} -eq 0 ]; then
	REMOVE=(etc/config/pppoe lib/netifd/proto/ppp.sh usr/share/rpcd/ucode/pppoe-bridge.uc \
		usr/lib/lua/luci/i18n/pppoe-bridge.ru.lmo)
fi
if [ -z "$IMG" ]; then
	IMG="$(find "$REPO/build/out" -maxdepth 1 -name '*sysupgrade.img.gz' -printf '%T@ %p\n' 2>/dev/null |
		sort -rn | head -n1 | cut -d' ' -f2- || true)"
fi
if [ -z "$IMG" ] || [ ! -f "$IMG" ]; then
	echo "не найден sysupgrade-образ: укажите путь аргументом или положите его в build/out/" >&2
	exit 2
fi
for t in python3 unsquashfs mksquashfs; do
	command -v "$t" >/dev/null 2>&1 || { echo "нет $t — нужен для сборки мутанта" >&2; exit 2; }
done

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '  \033[32mOK\033[0m   %s\n' "$*"; }
no() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
note() { printf '       %s\n' "$*"; }

TAG="$(basename "$IMG" .img.gz)"
OUT="$OUT_BASE/$TAG"
mkdir -p "$OUT"

echo "образ-образец: $IMG"
echo "каталог негативов: $OUT"

# run_validate <образ> <рабочий каталог> <лог> → rc, ok_n, fail_n
# Числа берём из строки ИТОГ самого валидатора (не считаем цветные строки).
run_validate() {
	rm -rf "$2"
	VALIDATE_DIR="$2" bash "$REPO/tests/validate_image.sh" "$1" >"$3" 2>&1 && rc=0 || rc=$?
	ok_n="$(sed -n 's/^ИТОГ: пройдено \([0-9]*\), провалено [0-9]*$/\1/p' "$3" | tail -n1)"
	fail_n="$(sed -n 's/^ИТОГ: пройдено [0-9]*, провалено \([0-9]*\)$/\1/p' "$3" | tail -n1)"
	[ -n "$ok_n" ] || ok_n="?"
	[ -n "$fail_n" ] || fail_n="?"
}

############################################################
step "0. Базовый прогон на полном образе (эталон «зелёного»)"
############################################################
run_validate "$IMG" "$OUT/work-full" "$OUT/full-validate.log"
BASE_OK="$ok_n"
BASE_FAIL="$fail_n"
# Дальше числа базового прогона идут в арифметику — если ИТОГ не разобран,
# честнее остановиться сразу, чем считать «провалов нет» по пустой строке.
case "$BASE_OK$BASE_FAIL" in
	*[!0-9]*)
		no "не разобран ИТОГ базового прогона валидатора — негативный контроль невозможен"
		echo; echo "ИТОГ негативного контроля: базовый прогон не разобран"
		exit 2
		;;
esac
note "полный образ: пройдено $ok_n, провалено $fail_n, exit $rc (log: full-validate.log)"
if [ "$rc" = 0 ] && [ "$fail_n" = 0 ]; then
	ok "на полном образе валидатор зелёный — негативный контроль имеет смысл"
else
	no "валидатор красный уже на полном образе (exit $rc, провалено $fail_n) — негативный контроль недействителен"
fi
rm -rf "$OUT/work-full"

############################################################
step "1. Мутанты: файл вырезан из rootfs, валидатор обязан покраснеть"
############################################################
for rel in "${REMOVE[@]}"; do
	mname="$(printf '%s' "$rel" | tr '/' '_')"
	dir="$OUT/$mname"
	mkdir -p "$dir"
	printf '\n-- мутант: без %s\n' "$rel"

	if ! out="$(python3 - "$IMG" "$dir" "$rel" 2>&1 <<'PY'
"""Собрать мутант-образ: вырезать один файл из rootfs и пересобрать образ."""
import hashlib
import os
import shutil
import struct
import subprocess
import sys
import zlib
from pathlib import Path

img, outdir, rel = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
work = outdir / "work"
if work.exists():
    shutil.rmtree(work)
work.mkdir(parents=True)

raw = img.read_bytes()
d = zlib.decompressobj(31)
disk = d.decompress(raw)
if not d.eof:
    sys.exit("gzip-поток образца не завершён")
trailer = d.unused_data          # fwimage-трейлер: копируем как есть
mbr = disk[:512]
if mbr[510:512] != b"\x55\xaa":
    sys.exit("в образце нет MBR")

root = None
for i in range(4):
    e = mbr[446 + 16 * i: 446 + 16 * (i + 1)]
    lba, cnt = struct.unpack("<II", e[8:16])
    if cnt and disk[lba * 512:lba * 512 + 4] == b"hsqs":
        root = (lba, cnt)
if root is None:
    sys.exit("в образце нет squashfs-раздела (rootfs)")
rlba, rcnt = root
part_size = rcnt * 512

sb = disk[rlba * 512:rlba * 512 + 96]
block_size = struct.unpack_from("<I", sb, 12)[0]
comp = {1: "gzip", 2: "lzma", 3: "lzo", 4: "xz", 5: "lz4", 6: "zstd"}.get(
    struct.unpack_from("<H", sb, 20)[0])
if not comp:
    sys.exit("неизвестный компрессор squashfs образца")
used = struct.unpack_from("<Q", sb, 40)[0]
(work / "root.sqfs").write_bytes(disk[rlba * 512:rlba * 512 + used])

tree = work / "rootfs"
r = subprocess.run(["unsquashfs", "-q", "-d", str(tree), str(work / "root.sqfs")],
                   capture_output=True, text=True)
if not tree.is_dir():
    sys.exit("unsquashfs не распаковал rootfs: " + (r.stdout + r.stderr)[-300:])
target = tree / rel
if not target.is_file():
    sys.exit(f"в образце нет {rel} — вырезать нечего (для негатива нужен существующий файл)")
# Время правки каталога после unlink — «сейчас»: если его не вернуть, mtime
# каталога в пересобранном squashfs будет отличаться от прогона к прогону и
# sha256 мутанта перестанет воспроизводиться. Возвращаем как было.
st = target.parent.stat()
target.unlink()
os.utime(target.parent, ns=(st.st_atime_ns, st.st_mtime_ns))

new = work / "mutant.sqfs"
# -all-root: в образе OpenWrt все файлы принадлежат root (uid/gid 0), а сборка
# мутанта идёт от обычного пользователя — без флага в rootfs попали бы 1000/1000.
r = subprocess.run(["mksquashfs", str(tree), str(new), "-noappend", "-no-progress", "-quiet",
                    "-no-duplicates", "-all-root", "-comp", comp, "-b", str(block_size),
                    "-processors", "1"], capture_output=True, text=True)
if r.returncode != 0 or not new.is_file():
    sys.exit("mksquashfs не собрал мутанта: " + (r.stdout + r.stderr)[-300:])
fs = bytearray(new.read_bytes())
# В суперблоке squashfs есть время создания ФС (offset 8, u32 LE) — mksquashfs
# ставит «сейчас». Валидатор его не читает (block_size — 12, размер данных —
# 40), но с ним sha256 мутанта менялся бы от прогона к прогону, и образ-эталон
# негатива нельзя было бы сверить с прогоном ревьюера. Обнуляем.
fs[8:12] = b"\0\0\0\0"
fs = bytes(fs)
if len(fs) > part_size:
    sys.exit(f"мутант ({len(fs)} Б) не влезает в rootfs-раздел образца ({part_size} Б)")

mut = bytearray(disk)            # MBR и kernel-раздел остаются байт в байт
mut[rlba * 512:rlba * 512 + part_size] = fs + b"\0" * (part_size - len(fs))
co = zlib.compressobj(9, zlib.DEFLATED, 31)
out_img = outdir / f"{img.stem}-neg-{rel.replace('/', '_')}.img.gz"
out_img.write_bytes(co.compress(bytes(mut)) + co.flush() + trailer)
print(f"собран мутант: {out_img}")
print(f"  удалён {rel}; squashfs: {comp}, блок {block_size}, корень {len(fs)} Б "
      f"из раздела {part_size // 1048576} МиБ; байт диска {len(mut)}, хвост {len(trailer)}")
print(f"  sha256: {hashlib.sha256(out_img.read_bytes()).hexdigest()}")
PY
	)"; then
		printf '%s\n' "$out" | sed 's/^/       | /'
		no "мутант без $rel не собран (сообщение выше)"
		continue
	fi
	printf '%s\n' "$out" | sed 's/^/       /'
	mut_img="$(printf '%s\n' "$out" | sed -n 's/^собран мутант: //p' | head -n1)"
	if [ -z "$mut_img" ] || [ ! -f "$mut_img" ]; then
		no "не удалось определить путь мутанта в выводе сборщика"
		continue
	fi

	run_validate "$mut_img" "$dir/work-validate" "$dir/validate.log"
	mutant_fail_line="$(grep -c '^  .*FAIL' "$dir/validate.log" || true)"
	expected_fail="$(grep -F "нет в образе: $rel" "$dir/validate.log" | grep -c 'FAIL' || true)"
	{
		echo "мутант: $mut_img"
		echo "удалённый файл: $rel"
		echo "sha256 мутанта: $(sha256sum "$mut_img" | cut -d' ' -f1)"
		echo "прогон: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
		echo "валидатор: exit $rc, пройдено $ok_n, провалено $fail_n (полный образ: $BASE_OK/$BASE_FAIL, всего $((BASE_OK + BASE_FAIL)))"
		echo "FAIL-строк: $mutant_fail_line; из них про $rel: $expected_fail"
	} > "$dir/info.txt"
	note "мутант: $mut_img"
	note "прогон валидатора: exit $rc, пройдено $ok_n, провалено $fail_n (log: $dir/validate.log)"

	if [ "$rc" = 1 ]; then
		ok "мутант без $rel — валидатор красный (exit 1)"
	else
		no "мутант без $rel: валидатор вернул exit $rc (ожидался 1)"
	fi
	if [ "$fail_n" = 1 ]; then
		ok "мутант без $rel — провал ровно один, посторонних нет"
	else
		no "мутант без $rel: провалов $fail_n, ожидался 1 (остальные проверки не должны зависеть от файла)"
	fi
	if [ "$expected_fail" -ge 1 ]; then
		ok "мутант без $rel — провал называет именно этот файл"
	else
		no "мутант без $rel: в логе нет FAIL «нет в образе: $rel» — красное вызвано не этой проверкой"
	fi
	if [ "$ok_n" = "$((BASE_OK - 1))" ] && [ "$((ok_n + fail_n))" = "$((BASE_OK + BASE_FAIL))" ]; then
		ok "мутант без $rel — остальные проверки зелёные ($ok_n = $BASE_OK − 1, всего проверок $((ok_n + fail_n)))"
	else
		no "мутант без $rel: пройдено $ok_n (ждали $((BASE_OK - 1))), всего $((ok_n + fail_n)) при $((BASE_OK + BASE_FAIL)) на полном образе — мутант задел что-то ещё"
	fi

	if [ "$KEEP" = 0 ]; then rm -rf "$dir/work" "$dir/work-validate"; fi
done

echo
if [ "$KEEP" = 1 ]; then note "распакованные деревья мутантов сохранены (--keep)"; fi
echo "ИТОГ негативного контроля: пройдено $PASS, провалено $FAIL"
if [ "$FAIL" = 0 ]; then
	echo "сторож падает на дефектном образе и зелёный на полном — контроль честный"
	echo "образы-эталоны негатива: $OUT"
else
	echo "НЕГАТИВНЫЙ КОНТРОЛЬ НЕ ПРОЙДЕН — валидатор не сторожит потерянный файл (см. FAIL выше)"
fi
exit "$([ "$FAIL" = 0 ] && echo 0 || echo 1)"
