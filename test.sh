#!/usr/bin/env bash
# Los comandos para el remoto van entre comillas simples a propósito: $1 y $2 se expanden allá.
# shellcheck disable=SC2016
# Pruebas de aceptación de vohvelo.
#   ./test.sh                                   # contra localhost (ssh sin contraseña)
#   VOHVELO_TEST_HOST=user@host ./test.sh       # contra otro host
#   VOHVELO_TEST_MAP=/mnt/nas=/var/mnt/nas      # caso 18: carpeta compartida (local=remota)
# Requiere ffmpeg/ffprobe local (para generar videos) y en el remoto (casos 1 y 12).
# Uso: ./test.sh [número de caso...]
set -uo pipefail
cd "$(dirname "$0")" || exit 1
ROOT=$PWD V=$PWD/vohvelo.sh
HOST=${VOHVELO_TEST_HOST:-$USER@localhost}
WORK=$(mktemp -d "${TMPDIR:-/tmp}/vohvelo-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
CONF=$WORK/test.conf
printf 'RETRIES=2\nRETRY_DELAY=1\nWHEN_WAIT=1\n' >"$CONF"
pass=0 fail=0 failed=()
ok() { echo "  ok   $*"; }
no() { echo "  FAIL $*"; bad=1; }
check() { local msg=$1; shift; if "$@"; then ok "$msg"; else no "$msg"; fi; }
vv() { "$V" -c "$CONF" "$@"; }
gen() { ffmpeg -nostdin -v error -y "$@"; }
remote() { ssh -o BatchMode=yes "$HOST" "$@" </dev/null; }
no_parts() { [[ -z $(find "$WORK" -name '*.part' -print -quit) ]]; }
no_remote_tmp() { [[ -z $(remote 'ls -d /tmp/vohvelo.* 2>/dev/null') ]]; }
vprobe() { ffprobe -v error -select_streams "$2" -show_entries "$3" -of default=nw=1:nk=1 "$1" | paste -sd, -; }
vmd5() { ffmpeg -nostdin -v error -i "$1" -map 0:v:0 -c copy -f md5 - 2>/dev/null; }

run() { # run N título
  local n=$1; shift
  ((${#SEL[@]} == 0)) || [[ " ${SEL[*]} " == *" $n "* ]] || return 0
  echo "[$n] $1"
  bad=0; D=$WORK/c$n; mkdir -p "$D"; cd "$D" || exit 1
  "t$n"
  cd "$ROOT" || exit 1
  ((bad)) && { fail=$((fail + 1)); failed+=("$n"); } || pass=$((pass + 1))
}

t1() {
  gen -f lavfi -i testsrc=d=2:s=320x240 -f lavfi -i sine=d=2 -c:v mpeg4 -c:a mp3 movie.mkv
  local user=${HOST%@*} host=${HOST#*@}
  cp "$V" ./vohvelo.sh
  ./vohvelo.sh -c "$CONF" "$user" "$host" 'ffmpeg -i "$1" -c:v libx264 -crf 23 "$2"' movie.mkv movie.mp4 >out 2>&1
  check "exit 0" [ $? = 0 ]
  check "movie.mp4 es h264" [ "$(vprobe movie.mp4 v:0 stream=codec_name)" = h264 ]
}

t2() {
  local names=("a b.txt" "it's.txt" 'say "hi".txt' '$HOME y $(id).txt' "canción ñandú.txt" "-raro:x.txt")
  mkdir -p "dir con espacio/sub'q"
  local paths=()
  for f in "${names[@]}"; do echo "contenido de $f" >"dir con espacio/sub'q/$f"; paths+=("dir con espacio/sub'q/$f"); done
  vv -H "$HOST" -p 3 'cat "$1" "$1" > "$2"' "${paths[@]}" '{dir}/{stem}.out' >out 2>&1
  check "exit 0" [ $? = 0 ]
  local f all=0
  for f in "${names[@]}"; do
    [[ $(<"dir con espacio/sub'q/${f%.txt}.out") == "$(cat "dir con espacio/sub'q/$f"{,})" ]] || { all=1; echo "    mal: $f"; }
  done
  check "todas las salidas correctas" [ $all = 0 ]
}

t3() {
  mkdir d1 d2; echo uno >d1/x.txt; echo dos >d2/x.txt
  vv -H "$HOST:2" 'sleep 1; cp "$1" "$2"' d1/x.txt d2/x.txt '{dir}/{stem}.out' >out 2>&1
  check "exit 0" [ $? = 0 ]
  check "d1 correcto" [ "$(cat d1/x.out)" = uno ]
  check "d2 correcto" [ "$(cat d2/x.out)" = dos ]
}

t4() {
  local i; for i in $(seq 1 20); do echo "$i" >"f$i.txt"; done
  vv -H "$HOST" -H "$HOST:2" -l log 'sleep 0.3; cp "$1" "$2"' f*.txt '{stem}.out' >out 2>&1
  check "exit 0" [ $? = 0 ]
  check "20 salidas" [ "$(find . -maxdepth 1 -name '*.out' | wc -l)" -eq 20 ]
  check "cada entrada procesada exactamente una vez" \
    [ "$(awk -F'\t' '$3=="ok"{print $5}' log | sort | uniq -d | wc -l)" -eq 0 -a "$(grep -c $'\tok\t' log)" -eq 20 ]
}

t5() {
  echo a >a.txt; echo b >b.txt
  vv -H "$HOST" 'cp "$1" "$2"' a.txt b.txt '{stem}.out' >/dev/null 2>&1
  vv -H "$HOST" 'cp "$1" "$2"' a.txt b.txt '{stem}.out' >out 2>&1
  check "segunda ejecución: 2 saltados" [ "$(grep -c ' saltado ' out)" = 2 ]
  check "resumen dice saltados: 2" grep -q 'saltados: 2' out
  echo viejo >a.out
  vv -H "$HOST" -F 'cp "$1" "$2"' a.txt b.txt '{stem}.out' >out 2>&1
  check "con -F: 2 ok" [ "$(grep -c ' ok ' out)" = 2 ]
  check "con -F se reescribe" [ "$(cat a.out)" = a ]
}

t6() {
  echo bien >a.txt; echo bad >b.txt; echo bien >c.txt
  vv -H "$HOST:2" -l log 'if grep -q bad "$1"; then echo "me niego" >&2; exit 3; fi; cp "$1" "$2"' \
    a.txt b.txt c.txt '{stem}.out' >out 2>&1
  check "exit 1" [ $? = 1 ]
  check "a y c terminan" [ -f a.out -a -f c.out ]
  check "b no tiene salida" [ ! -e b.out ]
  check "el resumen lista b" grep -q 'FALLO b.txt' out
  check "sin .part" no_parts
  check "stderr guardado en log.d/2.err" grep -q 'me niego' log.d/2.err
}

t7() {
  echo a >a.txt
  vv -H "$HOST" -t 'test "$2" = a.out && exit 1' 'cp "$1" "$2"' a.txt '{stem}.out' >out 2>&1
  check "exit 1" [ $? = 1 ]
  check "FALLO en el resumen" grep -q 'fallidos: 1' out
  check "se conserva la salida" [ -f a.out ]
}

t8() {
  mkdir in; local i; for i in $(seq 1 1000); do echo "$i" >"in/$i.txt"; done
  find in -name '*.txt' | vv -H "$HOST:8" -r 3 'cp "$1" "$2"' - '{dir}/{stem}.out' >out 2>&1
  check "exit 0" [ $? = 0 ]
  check "1000 salidas" [ "$(find in -name '*.out' | wc -l)" -eq 1000 ]
  check "resumen ok: 1000" grep -q 'ok: 1000 ' out
}

t9() {
  echo 1 >a.txt; echo 2 >b.txt; mkdir x y; echo 3 >x/c.txt; echo 4 >y/c.txt
  local t0=$SECONDS
  vv -H nadie@host.invalido 'cp "$1" "$2"' a.txt b.txt salida.txt >out 2>&1
  check "patrón sin tokens: exit 2" [ $? = 2 ]
  check "mensaje claro" grep -q 'no tiene {dir}' out
  vv -H nadie@host.invalido 'cp "$1" "$2"' x/c.txt y/c.txt '{stem}.out' >out 2>&1
  check "colisión: exit 2" [ $? = 2 ]
  check "mensaje de colisión" grep -q 'misma salida' out
  check "sin conectarse (rápido)" [ $((SECONDS - t0)) -lt 3 ]
}

t10() {
  echo a >a.txt; echo b >b.txt; echo c >c.txt
  set -m # para que el proceso en segundo plano reciba SIGINT
  "$V" -c "$CONF" -H "$HOST:2" 'sleep 37; cp "$1" "$2"' a.txt b.txt c.txt '{stem}.out' >out 2>&1 &
  local pid=$!
  set +m
  sleep 4; kill -INT "$pid"; wait "$pid"
  check "exit 130" [ $? = 130 ]
  sleep 1
  check "sin .part locales" no_parts
  check "sin /tmp/vohvelo.* remotos" no_remote_tmp
  check "sin procesos remotos colgados" [ -z "$(remote 'pgrep -f "sleep 37"')" ]
  check "resumen mostrado" grep -q 'fallidos: 3' out
}

t11() {
  echo a >a.txt; echo b >b.txt; echo hecho >b.out
  vv -n -H nadie@host.invalido 'cp "$1" "$2"' a.txt b.txt '{stem}.out' >out 2>&1
  check "exit 0" [ $? = 0 ]
  check "lista a -> a.out" grep -q 'a.txt  ->  a.out' out
  check "lista b como saltado" grep -q 'saltado  b.txt' out
  check "no crea nada" [ ! -e a.out ]
}

t12() {
  # HEVC 10 bits HDR 4K con portada mjpeg (adjunto MKV = stream attached_pic)
  gen -f lavfi -i testsrc=d=1:s=300x300 -frames:v 1 cover.jpg
  gen -f lavfi -i testsrc2=d=3:s=3840x2160:r=24 -f lavfi -i sine=d=3 -c:v libx265 -preset ultrafast \
    -x265-params log-level=error -pix_fmt yuv420p10le -color_trc smpte2084 -color_primaries bt2020 \
    -colorspace bt2020nc -c:a aac -attach cover.jpg -metadata:s:t mimetype=image/jpeg hdr.mkv
  # h264 720p a 2 Mb/s con AAC estéreo: debe copiar el video
  gen -f lavfi -i testsrc2=d=3:s=1280x720:r=24 -f lavfi -i sine=d=3 -c:v libx264 -b:v 2M -maxrate 2M \
    -bufsize 2M -pix_fmt yuv420p -c:a aac -ac 2 h264.mkv
  # MPEG-4 720p con AC3 5.1 y subtítulos
  printf '1\n00:00:00,000 --> 00:00:02,000\nhola\n' >s.srt
  gen -f lavfi -i testsrc2=d=3:s=1280x720:r=24 -f lavfi -i "sine=d=3,aformat=channel_layouts=5.1" -i s.srt \
    -map 0 -map 1 -map 2 -c:v mpeg4 -q:v 5 -c:a ac3 -c:s srt -metadata:s:s:0 language=spa mpeg4.mkv
  PLEXIFY_ENC=libx264 vv -H "$HOST:3" -l log -f "$ROOT/examples/plexify.sh" \
    'PLEXIFY_ENC=libx264 sh plexify.sh "$1" "$2"' hdr.mkv h264.mkv mpeg4.mkv 'res/{stem}.mp4' >out 2>&1
  check "exit 0" [ $? = 0 ]
  check "HDR: h264 1920 ancho, 8 bits, bt709" \
    [ "$(vprobe res/hdr.mp4 v stream=codec_name,width,pix_fmt,color_transfer)" = h264,1920,yuv420p,bt709 ]
  check "HDR: sin portada, un solo video" [ "$(vprobe res/hdr.mp4 v stream=index)" = 0 ]
  check "HDR: AAC estéreo por defecto, una pista" [ "$(vprobe res/hdr.mp4 a stream=codec_name,channels)" = aac,2 ]
  check "h264: video copiado" [ "$(vmd5 h264.mkv)" = "$(vmd5 res/h264.mp4)" ]
  check "mpeg4: recodificado a h264" [ "$(vprobe res/mpeg4.mp4 v stream=codec_name)" = h264 ]
  check "mpeg4: 2 pistas, aac 2ch + ac3 6ch" [ "$(vprobe res/mpeg4.mp4 a stream=codec_name,channels)" = aac,2,ac3,6 ]
  check "mpeg4: la AAC es la predeterminada" [ "$(vprobe res/mpeg4.mp4 a stream_disposition=default)" = 1,0 ]
  # plex-replace como --then local
  mkdir lib; cp mpeg4.mkv lib/; mkdir staging
  vv -H "$HOST" -f "$ROOT/examples/plexify.sh" -t "sh $ROOT/examples/plex-replace.sh \"\$1\" \"\$2\"" \
    'PLEXIFY_ENC=libx264 sh plexify.sh "$1" "$2"' lib/mpeg4.mkv 'staging/{stem}.mp4' >out2 2>&1
  check "plex-replace: exit 0" [ $? = 0 ]
  check "plex-replace: reemplaza el original" [ -f lib/mpeg4.mp4 -a ! -e lib/mpeg4.mkv -a ! -e staging/mpeg4.mp4 ]
  check "plex-replace: extrae subtítulo" grep -q hola lib/mpeg4.spa.srt
}

t13() {
  if ! command -v shellcheck >/dev/null; then echo "  (shellcheck no está instalado: se omite)"; return; fi
  check "shellcheck sin advertencias" shellcheck "$ROOT/vohvelo.sh" "$ROOT"/examples/*.sh
}

t14() {
  echo a >a.txt; echo 'echo hola' >aux.sh
  vv -H "$HOST" -k 'command -v no-existe-este-programa' 'cp "$1" "$2"' a.txt '{stem}.out' >out 2>&1
  check "--check falla: exit 1" [ $? = 1 ]
  check "host excluido" grep -q 'excluido' out
  check "sin salida" [ ! -e a.out ]
  vv -H "$HOST" -f aux.sh -k 'command -v sh && test -f aux.sh' 'cp "$1" "$2"' a.txt '{stem}.out' >out 2>&1
  check "--check se cumple (ve los -f): exit 0" [ $? = 0 ]
}

t15() {
  echo a >a.txt; echo b >b.txt
  vv -H "$HOST" 'ps -o ni= -p $$ | tr -d " " >"$2"' a.txt '{stem}.out' >/dev/null 2>&1
  check "nice 19 por defecto" [ "$(cat a.out)" = 19 ]
  printf 'NICE=0\n' | cat "$CONF" - >nice.conf
  "$V" -c nice.conf -H "$HOST" 'ps -o ni= -p $$ | tr -d " " >"$2"' b.txt '{stem}.out' >/dev/null 2>&1
  check "NICE=0 lo desactiva" [ "$(cat b.out)" = 0 ]
}

t16() {
  local flag=/tmp/vohvelo-test-ocupado.$$
  echo a >a.txt; echo b >b.txt
  remote "touch $flag"
  vv -H "$HOST:2" -w "test ! -e $flag" 'cp "$1" "$2"' a.txt b.txt '{stem}.out' >out 2>&1 &
  local pid=$!
  sleep 4
  check "en pausa mientras no se cumple" [ ! -e a.out -a ! -e b.out ]
  check "evento pausa" grep -q ' pausa ' out
  remote "rm -f $flag"
  wait "$pid"
  check "al cumplirse termina: exit 0" [ $? = 0 ]
  check "evento sigue (una sola vez por host)" [ "$(grep -c ' sigue ' out)" = 1 ]
  check "las dos salidas" [ -f a.out -a -f b.out ]
}

t17() {
  head -c 1000 /dev/zero >chico.bin; head -c 3000 /dev/zero >grande.bin; head -c 2000 /dev/zero >medio.bin
  vv -n -H nadie@host.invalido 'cp "$1" "$2"' chico.bin grande.bin medio.bin '{stem}.out' >out 2>&1
  check "los más grandes primero" [ "$(grep -o '^[a-z]*\.bin' out | paste -sd' ' -)" = "grande.bin medio.bin chico.bin" ]
  vv -n -o -H nadie@host.invalido 'cp "$1" "$2"' chico.bin grande.bin medio.bin '{stem}.out' >out 2>&1
  check "-o respeta el orden" [ "$(grep -o '^[a-z]*\.bin' out | paste -sd' ' -)" = "chico.bin grande.bin medio.bin" ]
  vv -H "$HOST" 'cp "$1" "$2"' chico.bin grande.bin medio.bin '{stem}.out' >out 2>&1
  check "progreso 1/3 .. 3/3" [ "$(grep -o '[0-9]/3)' out | sort | paste -sd' ' -)" = "1/3) 2/3) 3/3)" ]
}

t18() {
  local map=${VOHVELO_TEST_MAP:-} L N
  [[ -z $map && $HOST == *@localhost ]] && map=$WORK=$WORK
  [[ -n $map ]] || { echo "  (sin VOHVELO_TEST_MAP: se omite)"; return; }
  L=${map%%=*} N=.vohvelo-test.$$
  mkdir -p "$L/$N/a b" || { no "no se puede escribir en $L"; return; }
  echo "en el nas" >"$L/$N/a b/x ñ.txt"; echo otro >"$L/$N/a b/y.txt"; echo z >"$L/$N/a b/z.txt"
  vv -H "$HOST" -m "$map" 'cp "$1" "$2"' "$L/$N/a b/x ñ.txt" '{dir}/sub/{stem}.out' >out 2>&1
  check "directo: exit 0" [ $? = 0 ]
  check "directo: lee y escribe en el NAS" grep -q 'lee del NAS, escribe en el NAS' out
  check "directo: salida correcta" [ "$(cat "$L/$N/a b/sub/x ñ.out" 2>/dev/null)" = "en el nas" ]
  vv -H "$HOST" -m "$L=/proc/no-existe" 'cp "$1" "$2"' "$L/$N/a b/y.txt" '{dir}/{stem}.out' >out 2>&1
  check "el host no lo ve: copia y funciona" [ $? = 0 -a "$(cat "$L/$N/a b/y.out" 2>/dev/null)" = otro ]
  check "el host no lo ve: sin NAS" eval "! grep -q NAS out"
  if [[ $HOST != *@localhost ]]; then
    echo z >z.txt
    vv -H "$HOST" -m "$L=/tmp/vohvelo-test-mal.$$" 'cp "$1" "$2"' z.txt "$L/$N/{stem}.out" >out 2>&1
    check "mapeo equivocado: falla" [ $? = 1 ]
    check "mapeo equivocado: lo explica" grep -q -- '-m correcto' vohvelo.log
    remote "rm -rf /tmp/vohvelo-test-mal.$$"
  fi
  set -m
  "$V" -c "$CONF" -H "$HOST" -m "$map" 'sleep 37; cp "$1" "$2"' "$L/$N/a b/z.txt" '{dir}/{stem}.lento' >out 2>&1 &
  local pid=$!
  set +m
  sleep 3; kill -INT "$pid"; wait "$pid"
  check "Ctrl-C: exit 130" [ $? = 130 ]
  check "Ctrl-C: sin .vohvelo.* en el NAS" [ -z "$(find "$L/$N" -name '.vohvelo.*')" ]
  rm -rf "${L:?}/$N"
}

SEL=("$@")
echo "host de prueba: $HOST"
remote true || { echo "no se puede entrar por ssh a $HOST sin contraseña" >&2; exit 2; }
run 1 "ejemplo básico del README (B1)"
run 2 "nombres raros"
run 3 "mismo nombre en carpetas distintas (B7)"
run 4 "-H x2: cada entrada una sola vez"
run 5 "reanudación y -F"
run 6 "una entrada falla"
run 7 "--then que falla"
run 8 "1000 entradas por stdin"
run 9 "colisión / patrón sin tokens"
run 10 "Ctrl-C a mitad"
run 11 "-n (dry run)"
run 12 "examples/plexify.sh y plex-replace.sh"
run 13 "shellcheck"
run 14 "--check excluye hosts que no sirven"
run 15 "nice en el remoto"
run 16 "--when pausa y sigue"
run 17 "los más grandes primero y progreso"
run 18 "almacenamiento compartido (-m)"
echo "pasaron: $pass  fallaron: $fail${failed:+  (${failed[*]})}"
((fail == 0))
