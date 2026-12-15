#!/usr/bin/env bash
# vohvelo: corre un comando en otra(s) máquina(s). Copia la entrada, ejecuta el
# comando con $1 = entrada y $2 = salida, trae la salida y limpia el remoto.
# Dependencias locales: bash >= 4, ssh, scp. En el remoto: sh.
# https://github.com/asophila/vohvelo
set -uo pipefail
shopt -s nullglob
VERSION=2.0.0
((BASH_VERSINFO[0] >= 4)) || { echo "vohvelo: requiere bash >= 4" >&2; exit 2; }

usage() {
  cat <<EOF
Uso: vohvelo.sh [opciones] <usuario> <host> <comando> <entrada>... <salida>
     vohvelo.sh [opciones] -H usuario@host [-H ...] <comando> <entrada>... <salida>

<comando> corre en el remoto con \$1 = entrada y \$2 = salida. Si <entrada> es -,
la lista se lee de stdin (una por línea). <salida> es un patrón que admite
{dir} {name} {stem} {ext} y %d (índice), p. ej. '{dir}/{stem}.mp4'.
Las entradas cuya salida ya existe se saltan (salvo con -F).

Opciones:
  -H, --host U@H[:N]     host trabajador con N slots (repetible; N por defecto = -p)
  -p, --parallel N       slots por host (por defecto 1)
  -f, --file ARCHIVO     archivo auxiliar copiado a cada host (repetible)
  -t, --then CMD         comando local tras cada éxito: sh -c CMD _ entrada salida
  -k, --check CMD        condición remota, una vez por host: si falla, el host no se usa
  -w, --when CMD         condición remota antes de cada trabajo: si falla, el host espera
  -o, --in-order         procesar en el orden dado (por defecto, los más grandes primero)
  -m, --map LOCAL=REMOTO almacenamiento compartido (NAS): el host ve LOCAL en REMOTO y lee
                         y escribe ahí directo, sin copiar. Tras -H vale para ese host;
                         antes de todo -H, para todos (repetible)
  -F, --force            reprocesar aunque la salida exista
  -n, --dry-run          mostrar el plan sin conectarse
  -r, --retries N        intentos por conexión/transferencia (por defecto 3)
  -b, --bandwidth LIM    límite de transferencia: 500k o 2m (bytes/s)
  -z, --compress         compresión SSH
  -l, --log ARCHIVO      log TSV, se agrega al final (por defecto vohvelo.log)
  -c, --config ARCHIVO   configuración (por defecto ~/.vohvelo.conf)
  -v, --version          versión
  -h, --help             esta ayuda
EOF
}
die() { echo "vohvelo: $*" >&2; exit 2; }

# --- Opciones: línea de comandos > archivo de configuración > valores por defecto
CONFIG_FILE=~/.vohvelo.conf LOG_FILE=vohvelo.log BANDWIDTH_LIMIT="" COMPRESSION=false
RETRIES=3 RETRY_DELAY=5 PARALLEL=1 FORCE=false DRY_RUN=false THEN="" HOSTS=() FILES=()
CHECK="" WHEN="" WHEN_WAIT=60 NICE=19 ORDER=size DEAD_WAIT=60 DEAD_MAX=21600
declare -A cli=() cli_hmap=() HOST_MAP=(); cli_hosts=(); cli_files=(); cli_map=(); MAP=()
while (($#)); do
  case $1 in
    -c|--config) CONFIG_FILE=${2?}; shift ;;
    -l|--log) cli[LOG_FILE]=${2?}; shift ;;
    -b|--bandwidth) cli[BANDWIDTH_LIMIT]=${2?}; shift ;;
    -z|--compress) cli[COMPRESSION]=true ;;
    -r|--retries) cli[RETRIES]=${2?}; shift ;;
    -p|--parallel) cli[PARALLEL]=${2?}; shift ;;
    -H|--host) cli_hosts+=("${2?}"); shift ;;
    -f|--file) cli_files+=("${2?}"); shift ;;
    -m|--map) [[ ${2?} == /*=/* ]] || die "-m espera /ruta/local=/ruta/remota: $2"
      if ((${#cli_hosts[@]})); then h=${cli_hosts[${#cli_hosts[@]} - 1]}; cli_hmap[${h%:[0-9]*}]+=$2$'\n'
      else cli_map+=("$2"); fi; shift ;;
    -t|--then) cli[THEN]=${2?}; shift ;;
    -k|--check) cli[CHECK]=${2?}; shift ;;
    -w|--when) cli[WHEN]=${2?}; shift ;;
    -o|--in-order) cli[ORDER]=input ;;
    -F|--force) cli[FORCE]=true ;;
    -n|--dry-run) cli[DRY_RUN]=true ;;
    -v|--version) echo "vohvelo $VERSION"; exit 0 ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    -?*) die "opción desconocida: $1 (ver --help)" ;;
    *) break ;;
  esac
  shift
done
# shellcheck source=/dev/null
[[ -f $CONFIG_FILE ]] && { source "$CONFIG_FILE" || die "error en $CONFIG_FILE"; }
for k in "${!cli[@]}"; do printf -v "$k" '%s' "${cli[$k]}"; done
((${#cli_hosts[@]})) && HOSTS=("${cli_hosts[@]}")
((${#cli_files[@]})) && FILES=("${cli_files[@]}")
((${#cli_map[@]})) && MAP=("${cli_map[@]}")
for h in "${!cli_hmap[@]}"; do HOST_MAP[$h]=${cli_hmap[$h]}; done
[[ $RETRIES =~ ^[1-9][0-9]*$ && $PARALLEL =~ ^[1-9][0-9]*$ ]] || die "-r y -p deben ser enteros >= 1"
[[ "$NICE $WHEN_WAIT $DEAD_WAIT $DEAD_MAX" =~ ^[0-9]+\ [0-9]+\ [1-9][0-9]*\ [0-9]+$ ]] ||
  die "NICE, WHEN_WAIT y DEAD_MAX deben ser enteros >= 0; DEAD_WAIT >= 1"

# --- Argumentos posicionales (sin -H ni HOSTS en la configuración: sintaxis v2)
if ((${#HOSTS[@]} == 0)); then
  (($# >= 5)) || { usage >&2; exit 2; }
  HOSTS=("$1@$2"); shift 2
fi
(($# >= 3)) || { usage >&2; exit 2; }
CMD=$1 PATTERN=${!#}
INPUTS=("${@:2:$#-2}")
if [[ ${INPUTS[*]} == - ]]; then
  INPUTS=(); while IFS= read -r l || [[ -n $l ]]; do l=${l%$'\r'}; [[ -n $l ]] && INPUTS+=("$l"); done
fi
((${#INPUTS[@]})) || die "no hay entradas"
for f in "${FILES[@]}"; do [[ -f $f ]] || die "no existe el archivo auxiliar: $f"; done

# --- Plan: expandir el patrón de salida por entrada y detectar colisiones
[[ $PATTERN =~ \{(dir|name|stem|ext)\}|%d ]] || ((${#INPUTS[@]} == 1)) ||
  die "varias entradas y el patrón de salida '$PATTERN' no tiene {dir} {name} {stem} {ext} ni %d"
declare -A seen=()
IN=() OUT=() Q=() SKIP=()
for i in "${!INPUTS[@]}"; do
  in=${INPUTS[i]} n=$((i + 1))
  [[ $in == */* ]] && dir=${in%/*} || dir=.
  [[ -z $dir ]] && dir=/
  name=${in##*/} stem=${name%.*} ext=""
  [[ $name == *.* && -n $stem ]] && ext=${name##*.} || stem=$name
  o=${PATTERN//"{dir}"/"$dir"}; o=${o//"{name}"/"$name"}
  o=${o//"{stem}"/"$stem"}; o=${o//"{ext}"/"$ext"}; o=${o//"%d"/"$n"}
  [[ -n ${seen[$o]:-} ]] && die "'${seen[$o]}' y '$in' producirían la misma salida: $o"
  seen[$o]=$in IN[n]=$in OUT[n]=$o
  if [[ -e $o && $FORCE != true ]]; then SKIP+=("$n"); else Q+=("$n"); fi
done
if [[ $ORDER == size ]] && ((${#Q[@]} > 1)); then
  mapfile -t Q < <(for n in "${Q[@]}"; do s=0; [[ -f ${IN[n]} ]] && s=$(wc -c <"${IN[n]}")
    echo "$((s)) $n"; done | sort -k1,1nr -k2,2n | cut -d' ' -f2)
fi

ts() { printf '%(%H:%M:%S)T' -1; }
progress() { local fin=("$state"/done/*); echo "${#fin[@]}/${#Q[@]}"; }
dur() { local s=$1; ((s >= 60)) && printf '%dm%02ds' $((s / 60)) $((s % 60)) || printf '%ds' "$s"; }
event() { printf '[%s] %-*s %-8s %s%s\n' "$(ts)" "$HW" "$1" "$2" "$3" "${4:+ ($4)}"; }
logrow() { # host estado segundos entrada salida mensaje
  printf '%(%Y-%m-%d %H:%M:%S)T\t%s\t%s\t%s\t%s\t%s\t%s\n' -1 "$@" >>"$LOG_FILE"
}
HW=1; for h in "${HOSTS[@]}"; do h=${h%:[0-9]*}; ((${#h} > HW)) && HW=${#h}; done

if [[ $DRY_RUN == true ]]; then
  for n in "${SKIP[@]}"; do echo "saltado  ${IN[n]}  (ya existe ${OUT[n]})"; done
  for n in "${Q[@]}"; do
    [[ -f ${IN[n]} ]] && echo "${IN[n]}  ->  ${OUT[n]}" || echo "FALTA    ${IN[n]}  (no existe)"
  done
  echo "hosts: ${HOSTS[*]}  pendientes: ${#Q[@]}  saltados: ${#SKIP[@]}"
  exit 0
fi

# --- Ejecución
mkdir -p "$LOG_FILE.d" || die "no se puede escribir el log en $LOG_FILE"
for n in "${SKIP[@]}"; do event - saltado "${IN[n]}"; logrow - saltado 0 "${IN[n]}" "${OUT[n]}" "ya existe"; done
((${#Q[@]})) || { echo "ok: 0  fallidos: 0  saltados: ${#SKIP[@]}  tiempo: 0s"; exit 0; }

state=$(mktemp -d /tmp/vohvelo.XXXXXX) || die "no se pudo crear el directorio temporal"
mkdir "$state/claim" "$state/done"
SSHO=(-o ServerAliveInterval=15 -o ServerAliveCountMax=4 -o ConnectTimeout=15)
[[ $COMPRESSION == true ]] && SSHO+=(-o Compression=yes)
SCPO=() NP="" # prioridad baja en el remoto: no molestar a quien usa esa máquina
((NICE)) && NP="nice -n $NICE \$(command -v ionice >/dev/null 2>&1 && echo ionice -c 3)"
case $BANDWIDTH_LIMIT in # scp -l usa Kbit/s
  "") ;; *[kK]) SCPO=(-l $((${BANDWIDTH_LIMIT%?} * 8))) ;;
  *[mM]) SCPO=(-l $((${BANDWIDTH_LIMIT%?} * 8192))) ;; *) SCPO=(-l "$BANDWIDTH_LIMIT") ;;
esac

q() { printf "'%s'" "${1//\'/\'\\\'\'}"; }            # cita para sh, en cualquier remoto
lp() { [[ $1 == /* ]] && printf %s "$1" || printf ./%s "$1"; }  # 'a:b' no es un host para scp
sx() { local b=${1##*/}; [[ $b == ?*.* ]] && b=${b##*.} && printf .%s "${b//[^A-Za-z0-9]/}"; }
rsh() { ssh "${SSHO[@]}" -o "ControlPath=$state/c$hi" -o ControlMaster=no "$H" "$@" </dev/null; }
# shellcheck disable=SC2329 # se invoca a través de step/retry
xcp() { scp -q "${SSHO[@]}" "${SCPO[@]}" -o "ControlPath=$state/c$hi" -o ControlMaster=no "$@" </dev/null; }
hpart() { # $1 ruta, $2 n: nombre oculto único por corrida, que este cliente nunca consultó
  local b=.vohvelo.${state##*.}.$2.${1##*/}
  [[ $1 == */* ]] && printf %s "${1%/*}/$b" || printf %s "$b"
}
mapto() { # ruta local -> ruta en el host hi según -m; falla si no hay mapeo
  local p=$1 m l r; [[ $p == /* ]] || p=$PWD/$p
  while IFS= read -r m; do
    [[ -n $m ]] || continue; l=${m%%=*} r=${m#*=}; l=${l%/} r=${r%/}
    [[ $p == "$l"/* ]] && { printf %s "$r${p#"$l"}"; return 0; }
  done <<<"${HMAP[$hi]:-}"
  return 1
}
seen() { # en NFS, leer la carpeta invalida la caché de "no existe" de este cliente
  local i c p parts d=.; [[ $1 == */* ]] && d=${1%/*}
  for ((i = 0; i < 30; i++)); do
    p=""; IFS=/ read -ra parts <<<"$d"; for c in "${parts[@]}"; do p+=$c/; : "$p"*; done # de arriba hacia abajo
    [[ -f $1 ]] && return 0; sleep 1
  done
  return 1
}
retry() { # reintenta con espera creciente: RETRY_DELAY, x2, x4...
  local i delay=$RETRY_DELAY
  for ((i = 1; ; i++)); do
    "$@" && return 0
    ((i >= RETRIES)) || [[ -e $state/stop ]] && return 1
    sleep "$delay"; delay=$((delay * 2))
  done
}
step() { retry "$@" && return 0; retry rsh true >/dev/null 2>&1 && return 1 || return 2; } # 2 = host caído

job() { # corre la entrada n en el host hi
  local n=$1 in=${IN[$1]} out=${OUT[$1]} t0 t1 rc=0 msg="" s jd rin rout din="" dout="" via="" prep
  jd=$HD/$n rin=$HD/$n/in$(sx "$in") rout=$HD/$n/out/out$(sx "$out")
  printf -v t0 '%(%s)T' -1
  [[ -f $in ]] || { rc=1 msg="no existe la entrada"; }
  prep="mkdir -p $jd/out && cd $jd && for f in ../files/*; do [ -e \"\$f\" ] && ln -s \"\$f\" .; done"
  # NAS (-m): si el host ve la entrada (mismo tamaño) o puede escribir en la carpeta de salida, no se copia
  ((rc)) || ! din=$(mapto "$in") || prep+="; [ \$(wc -c <$(q "$din") 2>/dev/null) -eq $(($(wc -c <"$in"))) ] && echo IN"
  dout=$(mapto "$out") && prep+="; mkdir -p $(q "${dout%/*}") 2>/dev/null && [ -w $(q "${dout%/*}") ] && echo OUT"
  ((rc)) || via=$(step rsh "$prep; true") || { rc=$? msg="no se pudo preparar el directorio remoto"; }
  [[ $via == *IN* ]] && rin=$din || din=""
  [[ $via == *OUT* ]] && rout=$(hpart "$dout" "$n") || dout=""
  event "$H" inicio "$in" "${din:+lee del NAS}${din:+${dout:+, }}${dout:+escribe en el NAS}"
  ((rc)) || [[ -n $din ]] || step xcp "$(lp "$in")" "$H:$rin" || { rc=$? msg="falló la copia de la entrada"; }
  if ((rc == 0)); then
    ssh "${SSHO[@]}" -o "ControlPath=$state/c$hi" -o ControlMaster=no -tt -q "$H" \
      "cd $jd && $NP sh -c $(q "$CMD") vohvelo $(q "$rin") $(q "$rout") </dev/null; s=\$?
       [ \$s = 0 ] && [ ! -f $(q "$rout") ] && { echo 'vohvelo: el comando terminó sin crear \$2' >&2; s=1; }; exit \$s" \
      </dev/null >"$state/o$n" 2>&1
    s=$?
    if ((s)); then
      ((s == 255)) && ! retry rsh true >/dev/null 2>&1 && rc=2 || rc=1
      msg="el comando falló (código $s)"
    fi
  fi
  if [[ -n $dout ]]; then
    # El nombre final lo pone este cliente: si lo renombrara el host, la caché NFS de aquí
    # podría seguir diciendo "no existe" (el plan ya preguntó por ese nombre) por minutos.
    ((rc)) || seen "$(hpart "$out" "$n")" ||
      { rc=1 msg="$H escribió $rout, pero aquí no aparece en 30s (¿-m correcto?)"; }
    ((rc)) || mv -f -- "$(hpart "$out" "$n")" "$out" || { rc=1 msg="no se pudo renombrar la salida en el NAS"; }
    # Si falló (o el host cayó y no puede limpiar), el resto a medias se borra desde aquí
    ((rc == 0)) || rm -f -- "$(hpart "$out" "$n")"
  else
    ((rc)) || [[ $out != */* ]] || mkdir -p -- "${out%/*}" || { rc=1 msg="no se pudo crear la carpeta de salida"; }
    ((rc)) || step xcp "$H:$rout" "$(lp "$out").part" || { rc=$? msg="falló la copia de la salida"; }
    ((rc)) || mv -f -- "$out.part" "$out" || { rc=1 msg="no se pudo mover la salida"; }
  fi
  rm -f -- "$out.part"
  ((rc)) || [[ -z $THEN ]] || sh -c "$THEN" vohvelo "$in" "$out" </dev/null >>"$state/o$n" 2>&1 ||
    { rc=1 msg="--then falló"; }
  rsh "rm -rf $jd${dout:+; rm -f $(q "$rout")}" >/dev/null 2>&1
  printf -v t1 '%(%s)T' -1
  if ((rc == 2)); then # host caído: la entrada vuelve a la cola
    : >"$state/dead$hi"; rmdir "$state/claim/$n"
    event "$H" caído "$in" "se devuelve a la cola"; logrow "$H" caído $((t1 - t0)) "$in" "$out" "$msg"
    return 2
  fi
  s=$([[ -f $state/o$n ]] && tr '\r' '\n' <"$state/o$n" | grep -v '^[[:space:]]*$' | tail -n 20)
  if ((rc)); then
    [[ -n $s ]] && printf '%s\n' "$s" >"$LOG_FILE.d/$n.err" && msg="$msg: ${s##*$'\n'}"
    printf 'FALLO\t%s\n' "$msg" >"$state/done/$n"
    event "$H" FALLO "$in" "$(dur $((t1 - t0))), $(progress)"; logrow "$H" FALLO $((t1 - t0)) "$in" "$out" "$msg"
  else
    printf 'ok\t\n' >"$state/done/$n"
    event "$H" ok "$in" "$(dur $((t1 - t0))), $(progress)"; logrow "$H" ok $((t1 - t0)) "$in" "$out" ""
  fi
  return 0
}

# shellcheck disable=SC2016 # el $d de mktemp se expande en el remoto, no aquí
hup() { # conecta el host hi y le prepara una carpeta; su ruta queda en HD y en $state/hd$hi
  ssh -o "ControlPath=$state/c$hi" -O exit "$H" >/dev/null 2>&1; rm -f -- "$state/c$hi"
  retry ssh "${SSHO[@]}" -o "ControlPath=$state/c$hi" -o ControlMaster=yes -o ControlPersist=yes \
    -fN "$H" </dev/null >/dev/null &&
  HD=$(retry rsh 'd=$(mktemp -d /tmp/vohvelo.XXXXXX) && mkdir "$d/files" && echo "$d"') &&
  printf %s "$HD" >"$state/hd$hi" && { ((${#FILES[@]} == 0)) || retry xcp "${LF[@]}" "$H:$HD/files/"; }
}
alldone() { local fin=("$state"/done/*); ((${#fin[@]} >= ${#Q[@]})); }
revive() { # $1 = slot. Host caído: el slot 0 lo sondea cada DEAD_WAIT s hasta DEAD_MAX s y lo
  local t=0 old=$HD  # vuelve a preparar (pudo reiniciarse); los otros slots lo esperan
  if (($1 == 0)); then
    event "$H" espera "sin conexión; reintenta cada ${DEAD_WAIT}s por hasta $(dur "$DEAD_MAX")"
    while ((t < DEAD_MAX)) && [[ ! -e $state/stop ]] && ! alldone; do
      sleep "$DEAD_WAIT"; t=$((t + DEAD_WAIT))
      rsh true >/dev/null 2>&1 || continue
      rsh "rm -rf $old" >/dev/null 2>&1
      if hup; then rm -f "$state/dead$hi"; event "$H" vuelve "de nuevo en línea"; return 0; fi
    done
    ((t < DEAD_MAX)) || event "$H" abandona "sin conexión por $(dur "$t")"
    : >"$state/gone$hi"; return 1
  fi
  while [[ -e $state/dead$hi && ! -e $state/gone$hi && ! -e $state/stop ]]; do sleep 2; done
  [[ ! -e $state/dead$hi ]] && HD=$(<"$state/hd$hi")
}

worker() { # $1 = slot: toma entradas de la cola común hasta que no quede nada
  local k=0 n fin
  while [[ ! -e $state/stop ]]; do
    if [[ -e $state/dead$hi ]]; then revive "$1" || return; k=0; continue; fi
    if ((k >= ${#Q[@]})); then
      alldone && return
      sleep 2; k=0; continue  # quedan entradas en curso en otros hosts: pueden volver a la cola
    fi
    n=${Q[k]}
    [[ -d $state/claim/$n ]] && { k=$((k + 1)); continue; }
    if [[ -n $WHEN ]] && ! rsh "$WHEN" >/dev/null 2>&1; then # host ocupado: esperar sin reclamar
      mkdir "$state/pause$hi" 2>/dev/null && event "$H" pausa "--when no se cumple; reintenta cada ${WHEN_WAIT}s"
      sleep "$WHEN_WAIT"; continue
    fi
    rmdir "$state/pause$hi" 2>/dev/null && event "$H" sigue "--when se cumple"
    k=$((k + 1))
    mkdir "$state/claim/$n" 2>/dev/null && job "$n" # si el host cae, la vuelta del ciclo espera
  done
}

finish() { # $1 = código de salida
  local n st msg ok=0 bad=() t
  for hi in "${!HN[@]}"; do
    H=${HN[hi]}
    [[ -f $state/hd$hi ]] && rsh "rm -rf $(<"$state/hd$hi")" >/dev/null 2>&1
    ssh -o "ControlPath=$state/c$hi" -O exit "$H" >/dev/null 2>&1
  done
  for n in "${Q[@]}"; do
    st=; [[ -f $state/done/$n ]] && IFS=$'\t' read -r st msg <"$state/done/$n"
    [[ $st == ok ]] && ok=$((ok + 1)) || bad+=("$n")
    [[ -z $st ]] && logrow - FALLO 0 "${IN[n]}" "${OUT[n]}" "no procesado"
  done
  printf -v t '%(%s)T' -1
  echo "ok: $ok  fallidos: ${#bad[@]}  saltados: ${#SKIP[@]}  tiempo: $(dur $((t - T0)))"
  for n in "${bad[@]}"; do echo "  FALLO ${IN[n]}"; done
  rm -rf "$state"
  ((${#bad[@]})) && (($1 == 0)) && exit 1
  exit "$1"
}

# shellcheck disable=SC2329 # se invoca desde trap
on_signal() {
  trap '' INT TERM
  : >"$state/stop"
  echo "vohvelo: interrumpido, limpiando..." >&2
  for p in "${PIDS[@]}"; do kill -TERM -- "-$p" 2>/dev/null; done
  wait
  for n in "$state"/claim/*; do n=${n##*/}; rm -f -- "${OUT[n]}.part" "$(hpart "${OUT[n]}" "$n")"; done
  finish 130
}

printf -v T0 '%(%s)T' -1
HN=() PIDS=() LF=(); declare -A HMAP=()
for f in "${FILES[@]}"; do LF+=("$(lp "$f")"); done
set -m # cada slot en su propio grupo de procesos, para poder matarlo entero
trap on_signal INT TERM
for hi in "${!HOSTS[@]}"; do
  spec=${HOSTS[hi]} slots=$PARALLEL
  [[ $spec =~ ^(.+):([0-9]+)$ ]] && spec=${BASH_REMATCH[1]} slots=${BASH_REMATCH[2]}
  H=$spec HN[hi]=$spec HMAP[$hi]=${HOST_MAP[$spec]:-}$'\n'$(printf '%s\n' "${MAP[@]}")
  if hup; then
    if [[ -n $CHECK ]] && ! rsh "cd $HD/files && $CHECK" >/dev/null 2>&1; then
      event "$H" excluido "no cumple --check"; continue
    fi
    for ((s = 0; s < slots; s++)); do worker "$s" & PIDS+=($!); done
  else
    event "$H" caído "no responde tras $RETRIES intentos"
  fi
done
((${#PIDS[@]})) || { echo "vohvelo: ningún host disponible" >&2; finish 1; }
set +m # los grupos ya están creados; sin esto bash avisa "Terminated" al interrumpir
wait
finish 0
