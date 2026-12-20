#!/usr/bin/env bash
# Разовая смена ключа подписи VideoVault БЕЗ потери данных на телефоне.
#
# Что делает: создаёт НОВЫЙ ключ и «цепочку преемственности» (lineage), подписанную старым
# ключом из репозитория. Android 9+ принимает APK, подписанный новым ключом вместе с такой
# цепочкой, как обновление поверх установленной сборки со старым ключом — переустановка и
# потеря скачанных видео не нужны.
#
# Нужны: JDK (keytool) и Android SDK build-tools (apksigner). Запуск из корня проекта:
#   bash tools/rotate-signing-key.sh
# Результат — папка signing-out/ (в .gitignore; в репозиторий НЕ добавлять). См. SECURITY.md.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/signing-out}"
OLD_KS="$ROOT/android/keystore/videovault.keystore"
OLD_PASS="videovault123"; OLD_ALIAS="videovault"
NEW_ALIAS="videovault"

command -v keytool >/dev/null || { echo "Не найден keytool (установите JDK 17)"; exit 1; }
[ -f "$OLD_KS" ] || { echo "Не найден старый ключ $OLD_KS — нечем подписать цепочку преемственности"; exit 1; }

APKSIGNER="${APKSIGNER:-}"
if [ -z "$APKSIGNER" ]; then
  SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Android/Sdk}}"
  APKSIGNER="$(ls "$SDK"/build-tools/*/apksigner 2>/dev/null | sort -V | tail -1 || true)"
fi
[ -x "${APKSIGNER:-/nonexistent}" ] || { echo "Не найден apksigner. Укажите ANDROID_HOME или APKSIGNER=путь"; exit 1; }

mkdir -p "$OUT"
[ -e "$OUT/release.keystore" ] && { echo "$OUT/release.keystore уже существует — не перезаписываю. Удалите папку, если нужно начать заново."; exit 1; }

# Случайный пароль (PKCS12: пароль хранилища и ключа совпадают)
PASS="$(head -c 24 /dev/urandom | base64 | tr -d '/+=\n' | head -c 32)"

keytool -genkeypair -keystore "$OUT/release.keystore" -storetype PKCS12 \
  -alias "$NEW_ALIAS" -keyalg RSA -keysize 4096 -validity 36500 \
  -storepass "$PASS" -keypass "$PASS" -dname "CN=VideoVault" >/dev/null

"$APKSIGNER" rotate --out "$OUT/lineage.bin" \
  --old-signer --ks "$OLD_KS" --ks-key-alias "$OLD_ALIAS" \
    --ks-pass "pass:$OLD_PASS" --key-pass "pass:$OLD_PASS" \
  --new-signer --ks "$OUT/release.keystore" --ks-key-alias "$NEW_ALIAS" \
    --ks-pass "pass:$PASS" --key-pass "pass:$PASS"

b64() { base64 < "$1" | tr -d '\n'; }
b64 "$OUT/release.keystore" > "$OUT/VV_KEYSTORE_BASE64.txt"
b64 "$OUT/lineage.bin" > "$OUT/VV_LINEAGE_BASE64.txt"
cat > "$OUT/secrets.txt" <<EOT
Секреты GitHub (Settings → Secrets and variables → Actions → New repository secret):

VV_KEYSTORE_BASE64   = (содержимое файла VV_KEYSTORE_BASE64.txt)
VV_LINEAGE_BASE64    = (содержимое файла VV_LINEAGE_BASE64.txt)
VV_KEYSTORE_PASSWORD = $PASS
VV_KEY_ALIAS         = $NEW_ALIAS
VV_KEY_PASSWORD      = $PASS
EOT

echo
echo "Готово: $OUT"
echo " 1) Внесите 5 секретов в GitHub (значения — в $OUT/secrets.txt и *_BASE64.txt)."
echo " 2) СОХРАНИТЕ $OUT/release.keystore и пароль в надёжном месте (менеджер паролей, флешка)."
echo "    Потеряете ключ — обновить приложение поверх станет невозможно."
echo " 3) После внесения секретов удалите *_BASE64.txt и secrets.txt, не публикуйте папку."
