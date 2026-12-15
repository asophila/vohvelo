#!/bin/sh
# plexify.sh ENTRADA SALIDA
# Convierte un video a un MP4 que Plex reproduce directo (sin transcodificar) en
# televisores Samsung/LG, Android TV y navegadores: H.264 8 bits SDR + AAC estéreo.
# Solo usa sh, ffmpeg y ffprobe. Pensado para vohvelo:
#   vohvelo.sh -f examples/plexify.sh -H user@host 'sh plexify.sh "$1" "$2"' peli.mkv '{stem}.mp4'
# PLEXIFY_ENC=libx264|h264_nvenc|h264_qsv|h264_vaapi fuerza el codificador.
# Con NVENC también decodifica y escala en la GPU (si falla, reintenta por CPU);
# PLEXIFY_HWDEC=no lo desactiva.
# Si SALIDA está en la red (NFS, SMB...), codifica en un disco local (PLEXIFY_TMP, por
# defecto ~/.cache/plexify) y copia al final una sola vez; sin espacio, escribe directo.
set -eu
in=$1 out=$2
[ -f "$in" ] || { echo "plexify: no existe $in" >&2; exit 1; }
exec 3>&2 # los mensajes de plexify van por 3: el stderr de ffmpeg puede ir a otro lado
log() { echo "plexify: $*" >&3; }
scratch="" gerr=""
cleanup() { rm -f -- ${scratch:+"$scratch"} ${gerr:+"$gerr"}; }
trap cleanup EXIT
trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM # para que corra cleanup

# Un campo de un stream (por índice absoluto) o del formato.
sget() { ffprobe -v error -select_streams "$1" -show_entries "stream=$2" -of default=nw=1:nk=1 "$in" | head -n 1; }
fget() { ffprobe -v error -show_entries "format=$1" -of default=nw=1:nk=1 "$in" | head -n 1; }
num() { case $1 in '' | *[!0-9]*) echo 0 ;; *) echo "$1" ;; esac; }

# --- Video: primer stream de video que no sea portada (attached_pic)
vi=""
for l in $(ffprobe -v error -select_streams v -show_entries stream=index:stream_disposition=attached_pic \
  -of compact=p=0:nk=1 "$in" | tr '|' ','); do
  ap=${l#*,}; ap=${ap%%,*} # índice,attached_pic[,…]: el HDR agrega campos de side data
  [ "$ap" = 0 ] && { vi=${l%%,*}; break; }
done
[ -n "$vi" ] || { log "no hay stream de video"; exit 1; }
vcodec=$(sget "$vi" codec_name) pix=$(sget "$vi" pix_fmt) trc=$(sget "$vi" color_transfer)
w=$(num "$(sget "$vi" width)") h=$(num "$(sget "$vi" height)") vbr=$(num "$(sget "$vi" bit_rate)")
fps=$(sget "$vi" avg_frame_rate)
if [ "$vbr" = 0 ]; then # estimar: tamaño x 8 / duración - audio
  size=$(num "$(fget size)") d=$(fget duration) d=$(num "${d%.*}") abr=0
  for b in $(ffprobe -v error -select_streams a -show_entries stream=bit_rate -of default=nw=1:nk=1 "$in"); do
    abr=$((abr + $(num "$b")))
  done
  [ "$d" -gt 0 ] && vbr=$((size * 8 / d - abr))
fi
hdr=no; case $trc in smpte2084 | arib-std-b67) hdr=yes ;; esac
if [ "$h" -gt 720 ]; then cap=6000000 maxrate=5M bufsize=10M; else cap=3000000 maxrate=2500k bufsize=5M; fi
copy=no
if [ "$vcodec" = h264 ] && [ "$hdr" = no ] && [ "$vbr" -le "$cap" ] && [ "$w" -le 1920 ] && [ "$h" -le 1080 ]; then
  case $pix in yuv420p | yuvj420p) copy=yes ;; esac
fi

gop=48 # ~2 s
case $fps in */*) n=$(num "${fps%/*}") dd=$(num "${fps#*/}")
  [ "$dd" -gt 0 ] && [ "$n" -gt 0 ] && gop=$(((2 * n + dd / 2) / dd)) ;; esac

# --- Codificador. Cada variante: opciones de entrada | formato final del filtro | opciones de video
encin() { case $1 in h264_vaapi) echo "-vaapi_device /dev/dri/renderD128" ;; esac; }
encfmt() { case $1 in h264_vaapi) echo format=nv12,hwupload ;; h264_qsv*) echo format=nv12 ;; *) echo format=yuv420p ;; esac; }
encopts() {
  case $1 in
    h264_nvenc) echo "-c:v:0 h264_nvenc -preset:v:0 p4 -rc:v:0 vbr -cq:v:0 21 -b:v:0 0 -spatial-aq:v:0 1
      -temporal-aq:v:0 1 -rc-lookahead:v:0 20 -bf:v:0 3 -b_ref_mode:v:0 middle" ;;
    h264_qsv) echo "-c:v:0 h264_qsv -preset:v:0 slower -global_quality:v:0 21 -look_ahead:v:0 1" ;;
    h264_qsv_nola) echo "-c:v:0 h264_qsv -preset:v:0 slower -global_quality:v:0 21" ;; # iGPU sin lookahead
    h264_vaapi) echo "-c:v:0 h264_vaapi -qp:v:0 21" ;;
    *) echo "-c:v:0 libx264 -preset:v:0 medium -crf:v:0 21" ;;
  esac
  echo "-profile:v:0 high -level:v:0 4.1 -maxrate:v:0 $maxrate -bufsize:v:0 $bufsize -g:v:0 $gop"
}
# El primero que funcione de verdad: 1 s de testsrc con exactamente las mismas opciones.
pick() {
  [ -n "${PLEXIFY_ENC:-}" ] && { echo "$PLEXIFY_ENC"; return; }
  for e in h264_nvenc h264_qsv h264_qsv_nola h264_vaapi; do
    # shellcheck disable=SC2046
    ffmpeg -nostdin -v error $(encin $e) -f lavfi -i testsrc=d=1:s=640x360 -vf "$(encfmt $e)" \
      $(encopts $e) -f null - >/dev/null 2>&1 && { echo $e; return; }
  done
  echo libx264
}

if [ "$copy" = yes ]; then
  log "video: copia ($vcodec ${h}p, $((vbr / 1000)) kb/s)"
else
  enc=$(pick)
  vf="scale='min(1920,iw)':-2"
  if [ "$hdr" = yes ]; then
    if ffmpeg -hide_banner -filters 2>/dev/null | grep -q ' zscale '; then
      vf="zscale=t=linear:npl=100,format=gbrpf32le,tonemap=hable:desat=0,zscale=p=bt709:t=bt709:m=bt709:r=tv,format=yuv420p,$vf"
    elif ffmpeg -hide_banner -filters 2>/dev/null | grep -q ' libplacebo '; then
      vf="libplacebo=tonemapping=hable:colorspace=bt709:color_primaries=bt709:color_trc=bt709:range=tv:format=yuv420p,$vf"
    else
      log "AVISO: sin zscale ni libplacebo; el HDR no se convierte a SDR"
    fi
  fi
fi
# --- Destino. +faststart reescribe el archivo entero al terminar: sobre la red sería otra
# lectura y escritura completas. Si la carpeta de salida es de red, se codifica en un
# disco local y se copia una vez; si no hay espacio, se escribe directo sin faststart
# (Plex y sus clientes leen igual el índice al final).
dst=$out fast=yes
case $(stat -f -c %T -- "$(dirname -- "$out")" 2>/dev/null) in
  nfs* | cifs | smb* | fuse* | 9p | ceph | afs | lustre | gpfs)
    base=${PLEXIFY_TMP:-${XDG_CACHE_HOME:-$HOME/.cache}/plexify}
    mkdir -p "$base" 2>/dev/null || true
    find "$base" -maxdepth 1 -name 'plexify.*' -mmin +720 -exec rm -f {} + 2>/dev/null || true # restos de cortes
    need=$(($(num "$(wc -c <"$in")") * 2 / 1024 + 1048576)) # KiB: doble (por si hay otro slot) + 1 GiB
    free=$(num "$(df -Pk "$base" 2>/dev/null | awk 'NR == 2 { print $4 }')")
    if [ "$free" -ge "$need" ] && scratch=$(mktemp "$base/plexify.XXXXXX" 2>/dev/null); then
      dst=$scratch; log "salida en red: codifica en $base y copia al final"
    else
      fast=no; log "salida en red y sin espacio en $base: escribe directo, sin faststart"
    fi ;;
esac

mode=cpu
[ "$copy" = no ] && [ "${enc:-}" = h264_nvenc ] && [ "${PLEXIFY_HWDEC:-}" != no ] && mode=gpu
[ "$copy" = no ] && log "video: recodifica $vcodec ${pix} ${h}p hdr=$hdr con $enc ($( [ $mode = gpu ] && echo "decodifica en GPU" || echo "decodifica en CPU"))"

alog() { [ "${retry:-}" ] || log "$@"; }
encode() { # $1 = gpu | cpu: arma los argumentos y corre ffmpeg
set -- "$1" -nostdin -v error -stats -y
if [ "$copy" = yes ]; then
  set -- "$@" -i "$in" -map "0:$vi" -c:v:0 copy
elif [ "$1" = gpu ] && [ "$hdr" = yes ]; then # Vulkan: decodifica y hace el tonemap (libplacebo)
  set -- "$@" -init_hw_device vulkan=vk -hwaccel vulkan -hwaccel_device vk -hwaccel_output_format vulkan \
    -i "$in" -map "0:$vi" -filter:v:0 "libplacebo=w='min(1920,iw)':h=-2:tonemapping=hable:colorspace=bt709:color_primaries=bt709:color_trc=bt709:range=tv:format=yuv420p,hwdownload,format=yuv420p"
  # shellcheck disable=SC2046
  set -- "$@" $(encopts "$enc") -color_primaries:v:0 bt709 -color_trc:v:0 bt709 -colorspace:v:0 bt709
elif [ "$1" = gpu ]; then # CUDA: decodifica y escala sin salir de la GPU. setparams marca bt709
  # sin convertir: si el original no lo dice, ffmpeg querría convertir con un filtro de CPU y falla
  set -- "$@" -hwaccel cuda -hwaccel_output_format cuda -i "$in" -map "0:$vi" \
    -filter:v:0 "scale_cuda=w='min(1920,iw)':h=-2:format=nv12,setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709"
  # shellcheck disable=SC2046
  set -- "$@" $(encopts "$enc") -color_primaries:v:0 bt709 -color_trc:v:0 bt709 -colorspace:v:0 bt709
else
  # shellcheck disable=SC2046
  set -- "$@" $(encin "$enc") -i "$in" -map "0:$vi" -filter:v:0 "$vf,$(encfmt "$enc")" $(encopts "$enc") \
    -color_primaries:v:0 bt709 -color_trc:v:0 bt709 -colorspace:v:0 bt709
fi
shift # quita el modo
# Audio: pista 1 = AAC 2.0 por defecto; pista 2 = original si es multicanal o no AAC
acodec=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of default=nw=1:nk=1 "$in" | head -n 1)
ach=$(num "$(ffprobe -v error -select_streams a:0 -show_entries stream=channels -of default=nw=1:nk=1 "$in" | head -n 1)")
if [ -z "$acodec" ]; then
  alog "audio: no hay"
elif [ "$acodec" = aac ] && [ "$ach" = 2 ]; then
  alog "audio: copia AAC estéreo"
  set -- "$@" -map 0:a:0 -c:a:0 copy -disposition:a:0 default
else
  alog "audio: AAC 2.0 a partir de $acodec ${ach}ch"
  set -- "$@" -map 0:a:0 -c:a:0 aac -b:a:0 192k -ac:a:0 2 -disposition:a:0 default
  if [ "$ach" -gt 2 ] || [ "$acodec" != aac ]; then
    case $acodec in # solo códecs que MP4 acepta
      ac3 | eac3 | mp3 | aac | alac | flac | opus | dts | truehd)
        set -- "$@" -map 0:a:0 -c:a:1 copy -disposition:a:1 0 -strict -2 ;;
      *) alog "audio: no se conserva la pista original ($acodec no cabe en MP4)" ;;
    esac
  fi
fi

[ $fast = yes ] && set -- "$@" -movflags +faststart
set -- "$@" -map_chapters 0 -map_metadata 0 -max_muxing_queue_size 4096 -f mp4 "$dst"
ffmpeg "$@"
}

retry=""
if [ $mode = cpu ]; then encode cpu
else
  gerr=$(mktemp "${TMPDIR:-/tmp}/plexify.XXXXXX")
  if ! encode gpu 2>"$gerr"; then
    log "la GPU no pudo con este archivo ($(grep -v '^frame=' "$gerr" | grep -m1 -E 'lacking|Impossible|rror' | cut -c1-100)); reintento decodificando en CPU"
    retry=1; encode cpu
  fi
fi
if [ -n "$scratch" ]; then
  log "copia el resultado ($(($(wc -c <"$scratch") / 1048576)) MiB) a $(dirname -- "$out")"
  cp -- "$scratch" "$out" || { rm -f -- "$out"; exit 1; }
fi
