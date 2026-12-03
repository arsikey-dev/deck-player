#!/usr/bin/env bash
# Установка Deck Player на Steam Deck. Запускать в режиме рабочего стола (Konsole):
#   bash install.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST="$HOME/Applications/DeckPlayer"
APP=io.mpv.Mpv
DESKTOP="$HOME/.local/share/applications/deck-player.desktop"

echo "==> Deck Player: установка в $DEST"

if ! flatpak info "$APP" >/dev/null 2>&1; then
    echo "==> Устанавливаю mpv из Flathub (нужен интернет)…"
    if ! flatpak install -y --noninteractive flathub "$APP"; then
        flatpak remote-add --user --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
        flatpak install -y --noninteractive --user flathub "$APP"
    fi
else
    echo "==> mpv уже установлен"
fi

mkdir -p "$DEST"
# Сохраняем пользовательские настройки при обновлении
OPTS="$DEST/mpv/script-opts/deck_player.conf"
SAVED=""
if [ -f "$OPTS" ]; then SAVED="$(cat "$OPTS")"; fi
rm -rf "$DEST/mpv"
cp -r "$SRC/mpv" "$DEST/"
cp "$SRC/deck-player.sh" "$DEST/"
chmod +x "$DEST/deck-player.sh"
if [ -n "$SAVED" ]; then printf '%s\n' "$SAVED" > "$OPTS"; fi

mkdir -p "$(dirname "$DESKTOP")"
cat > "$DESKTOP" <<EOF
[Desktop Entry]
Type=Application
Name=Deck Player
Comment=Медиаплеер для флешек и microSD
Exec=$DEST/deck-player.sh
Icon=io.mpv.Mpv
Categories=AudioVideo;Player;
Terminal=false
EOF
chmod +x "$DESKTOP"
echo "==> Ярлык создан: $DESKTOP"

if command -v steamos-add-to-steam >/dev/null 2>&1 && pgrep -x steam >/dev/null 2>&1; then
    echo "==> Добавляю в библиотеку Steam…"
    steamos-add-to-steam "$DESKTOP" || echo "!! Не получилось автоматически — добавьте вручную (см. README)"
else
    echo "!! Steam не запущен или нет steamos-add-to-steam."
    echo "   Добавьте вручную: Steam → Добавить игру → Добавить стороннюю игру → Deck Player"
fi

echo
echo "Готово! Вернитесь в Game Mode и запустите «Deck Player» из библиотеки (раздел «Не из Steam»)."
