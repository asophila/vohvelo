#!/bin/sh
# plex-replace.sh ORIGINAL CONVERTIDO
# Receta local para vohvelo --then, después de plexify.sh:
#   vohvelo.sh -H user@host -f examples/plexify.sh \
#     --then 'sh examples/plex-replace.sh "$1" "$2"' \
#     'sh plexify.sh "$1" "$2"' - '/staging/{stem}.mp4'
# 1. Verifica el convertido (h264, audio AAC 2.0 por defecto, misma duración).
# 2. Extrae los subtítulos de texto del original a <dir>/<stem>.<idioma>[.forced].srt.
# 3. Reemplaza el original por <dir>/<stem>.mp4 (PLEX_REPLACE_TRASH=/ruta para no borrarlo).
# 4. Copia dueño, grupo y permisos del original.
set -eu
orig=$1 new=$2
die() { echo "plex-replace: $*" >&2; exit 1; }
[ -f "$orig" ] && [ -f "$new" ] || die "faltan archivos: $orig / $new"
p() { ffprobe -v error -select_streams "$1" -show_entries "$2" -of default=nw=1:nk=1 "$3"; }
dur() { ffprobe -v error -show_entries format=duration -of default=nw=1:nk=1 "$1"; }

# --- 1. Verificar sin tocar nada
[ "$(p v stream=codec_name "$new" | grep -c '^h264$')" -ge 1 ] || die "el convertido no tiene video h264"
[ "$(p v stream=codec_name "$new" | grep -vc '^mjpeg$\|^png$')" -eq 1 ] || die "el convertido debe tener un solo video"
[ "$(p a:0 stream=codec_name "$new")" = aac ] || die "la primera pista de audio no es AAC"
[ "$(p a:0 stream=channels "$new")" = 2 ] || die "la primera pista de audio no es estéreo"
[ "$(p a:0 stream_disposition=default "$new")" = 1 ] || die "la primera pista de audio no es la predeterminada"
awk -v a="$(dur "$orig")" -v b="$(dur "$new")" 'BEGIN {
  d = a - b; if (d < 0) d = -d; t = a / 100; if (t < 2) t = 2; exit !(a > 0 && d <= t) }' ||
  die "la duración no coincide con el original"

dir=$(dirname -- "$orig") base=$(basename -- "$orig")
stem=${base%.*}; [ -n "$stem" ] || stem=$base
target=$dir/$stem.mp4

# --- 2. Subtítulos de texto embebidos -> .srt junto al original (sin sobrescribir)
for i in $(p s stream=index "$orig"); do
  case $(p "$i" stream=codec_name "$orig") in subrip | ass | ssa | mov_text | webvtt) ;; *) continue ;; esac
  lang=$(p "$i" stream_tags=language "$orig"); lang=${lang:-und}
  forced=""; [ "$(p "$i" stream_disposition=forced "$orig")" = 1 ] && forced=.forced
  srt=$dir/$stem.$lang$forced.srt
  [ -e "$srt" ] && { echo "plex-replace: ya existe $srt, no se toca" >&2; continue; }
  ffmpeg -nostdin -v error -i "$orig" -map "0:$i" -c:s srt "$srt" || { rm -f "$srt"; die "falló extraer $srt"; }
done

# --- 3 y 4. Pasar a un temporal en la misma carpeta, ajustar dueño/permisos y mover.
# Si el convertido ya está en ese sistema de archivos, mv es un rename: en un NAS evita
# leer y escribir el archivo entero otra vez por la red. Si algo falla, vuelve a su lugar.
tmp=$dir/.$stem.mp4.plex-replace.$$
trap '[ ! -e "$tmp" ] || mv -f -- "$tmp" "$new"' EXIT
if [ "$(stat -c %d -- "$new" 2>/dev/null || stat -f %d -- "$new")" = \
     "$(stat -c %d -- "$dir" 2>/dev/null || stat -f %d -- "$dir")" ]; then mv -- "$new" "$tmp"
else trap 'rm -f "$tmp"' EXIT; cp -- "$new" "$tmp"; fi
if own=$(stat -c '%u:%g' -- "$orig" 2>/dev/null); then mode=$(stat -c '%a' -- "$orig")   # GNU
else own=$(stat -f '%u:%g' -- "$orig"); mode=$(stat -f '%Lp' -- "$orig"); fi          # BSD/macOS
chown "$own" "$tmp" 2>/dev/null || echo "plex-replace: no se pudo cambiar el dueño a $own" >&2
chmod "$mode" "$tmp"
mv -f -- "$tmp" "$target"
if ! [ "$orig" -ef "$target" ]; then # mismo archivo = el original ya era <stem>.mp4
  if [ -n "${PLEX_REPLACE_TRASH:-}" ]; then mkdir -p "$PLEX_REPLACE_TRASH" && mv -- "$orig" "$PLEX_REPLACE_TRASH/"
  else rm -f -- "$orig"; fi
fi
[ ! -e "$new" ] || [ "$new" -ef "$target" ] || rm -f -- "$new"
echo "plex-replace: $orig -> $target" >&2
