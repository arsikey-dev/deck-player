#!/usr/bin/env bash
# Deck Player — запуск. Добавляется в Steam как «не-Steam игра».
DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
APP=io.mpv.Mpv

if ! flatpak info "$APP" >/dev/null 2>&1; then
    echo "mpv (Flatpak) не установлен. Запустите install.sh в режиме рабочего стола." >&2
    exit 1
fi

# --device=all             — доступ к геймпаду (Steam Input) из песочницы
# --filesystem=…:ro        — флешки и microSD только для чтения
# --filesystem=~/Videos    — сюда сохраняются файлы, принятые по Wi-Fi
# --share=network          — приём файлов по Wi-Fi
exec flatpak run \
    --device=all \
    --share=network \
    --filesystem=/run/media:ro \
    --filesystem=/media:ro \
    --filesystem=~/Videos:create \
    --filesystem="$DIR":ro \
    "$APP" --config-dir="$DIR/mpv" "$@"
