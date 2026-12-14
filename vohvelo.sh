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
declare -A cli=(); cli_hosts=(); cli_files=()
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
    -t|--then) cli[THEN]=${2?}; shift ;;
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
[[ $RETRIES =~ ^[1-9][0-9]*$ && $PARALLEL =~ ^[1-9][0-9]*$ ]] || die "-r y -p deben ser enteros >= 1"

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

ts() { printf '%(%H:%M:%S)T' -1; }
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
SCPO=()
case $BANDWIDTH_LIMIT in # scp -l usa Kbit/s
  "") ;; *[kK]) SCPO=(-l $((${BANDWIDTH_LIMIT%?} * 8))) ;;
  *[mM]) SCPO=(-l $((${BANDWIDTH_LIMIT%?} * 8192))) ;; *) SCPO=(-l "$BANDWIDTH_LIMIT") ;;
esac

q() { printf "'%s'" "${1//\'/\'\\\'\'}"; }            # cita para sh, en cualquier remoto
lp() { [[ $1 == /* ]] && printf %s "$1" || printf ./%s "$1"; }  # 'a:b' no es un host para scp
sx() { local b=${1##*/}; [[ $b == ?*.* ]] && b=${b##*.} && printf .%s "${b//[^A-Za-z0-9]/}"; }
rsh() { ssh "${SSHO[@]}" -o "ControlPath=$state/c$hi" -o ControlMaster=no "$H" "$@" </dev/null; }
xcp() { scp -q "${SSHO[@]}" "${SCPO[@]}" -o "ControlPath=$state/c$hi" -o ControlMaster=no "$@" </dev/null; }
retry() { # reintenta con espera creciente: RETRY_DELAY, x2, x4...
  local i d=$RETRY_DELAY
  for ((i = 1; ; i++)); do
    "$@" && return 0
    ((i >= RETRIES)) || [[ -e $state/stop ]] && return 1
    sleep "$d"; d=$((d * 2))
  done
}
step() { retry "$@" && return 0; retry rsh true >/dev/null && return 1 || return 2; } # 2 = host caído

job() { # corre la entrada n en el host hi
  local n=$1 in=${IN[$1]} out=${OUT[$1]} t0 t1 rc=0 msg="" s jd rin rout
  jd=$HD/$n rin=$HD/$n/in$(sx "$in") rout=$HD/$n/out/out$(sx "$out")
  printf -v t0 '%(%s)T' -1
  event "$H" inicio "$in"
  [[ -f $in ]] || { rc=1 msg="no existe la entrada"; }
  ((rc)) || step rsh "mkdir -p $jd/out && cd $jd && for f in ../files/*; do [ -e \"\$f\" ] && ln -s \"\$f\" .; done; true" ||
    { rc=$? msg="no se pudo preparar el directorio remoto"; }
  ((rc)) || step xcp "$(lp "$in")" "$H:$rin" || { rc=$? msg="falló la copia de la entrada"; }
  if ((rc == 0)); then
    ssh "${SSHO[@]}" -o "ControlPath=$state/c$hi" -o ControlMaster=no -tt -q "$H" \
      "cd $jd && sh -c $(q "$CMD") vohvelo $rin $rout </dev/null; s=\$?
       [ \$s = 0 ] && [ ! -f $rout ] && { echo 'vohvelo: el comando terminó sin crear \$2' >&2; s=1; }; exit \$s" \
      </dev/null >"$state/o$n" 2>&1
    s=$?
    if ((s)); then
      ((s == 255)) && ! retry rsh true >/dev/null && rc=2 || rc=1
      msg="el comando falló (código $s)"
    fi
  fi
  ((rc)) || [[ $out != */* ]] || mkdir -p -- "${out%/*}" || { rc=1 msg="no se pudo crear la carpeta de salida"; }
  ((rc)) || step xcp "$H:$rout" "$(lp "$out").part" || { rc=$? msg="falló la copia de la salida"; }
  ((rc)) || mv -f -- "$out.part" "$out" || { rc=1 msg="no se pudo mover la salida"; }
  rm -f -- "$out.part"
  ((rc)) || [[ -z $THEN ]] || sh -c "$THEN" vohvelo "$in" "$out" </dev/null >>"$state/o$n" 2>&1 ||
    { rc=1 msg="--then falló"; }
  rsh "rm -rf $jd" >/dev/null 2>&1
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
    event "$H" FALLO "$in" "$(dur $((t1 - t0)))"; logrow "$H" FALLO $((t1 - t0)) "$in" "$out" "$msg"
  else
    printf 'ok\t\n' >"$state/done/$n"
    event "$H" ok "$in" "$(dur $((t1 - t0)))"; logrow "$H" ok $((t1 - t0)) "$in" "$out" ""
  fi
  return 0
}

worker() { # un slot: toma entradas de la cola común hasta que no quede nada
  local k=0 n d
  while [[ ! -e $state/stop && ! -e $state/dead$hi ]]; do
    if ((k >= ${#Q[@]})); then
      d=("$state"/done/*); ((${#d[@]} >= ${#Q[@]})) && return
      sleep 2; k=0; continue  # quedan entradas en curso en otros hosts: pueden volver a la cola
    fi
    n=${Q[k++]}
    mkdir "$state/claim/$n" 2>/dev/null && { job "$n" || return; }
  done
}

finish() { # $1 = código de salida
  local n st msg ok=0 bad=() t
  for hi in "${!HN[@]}"; do
    H=${HN[hi]}
    [[ -n ${HDIRS[hi]:-} ]] && rsh "rm -rf ${HDIRS[hi]}" >/dev/null 2>&1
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

on_signal() {
  trap '' INT TERM
  : >"$state/stop"
  echo "vohvelo: interrumpido, limpiando..." >&2
  for p in "${PIDS[@]}"; do kill -TERM -- "-$p" 2>/dev/null; done
  wait
  for n in "$state"/claim/*; do rm -f -- "${OUT[${n##*/}]}.part"; done
  finish 130
}

printf -v T0 '%(%s)T' -1
HN=() HDIRS=() PIDS=() LF=()
for f in "${FILES[@]}"; do LF+=("$(lp "$f")"); done
set -m # cada slot en su propio grupo de procesos, para poder matarlo entero
trap on_signal INT TERM
for hi in "${!HOSTS[@]}"; do
  spec=${HOSTS[hi]} slots=$PARALLEL
  [[ $spec =~ ^(.+):([0-9]+)$ ]] && spec=${BASH_REMATCH[1]} slots=${BASH_REMATCH[2]}
  H=$spec HN[hi]=$spec
  if retry ssh "${SSHO[@]}" -o "ControlPath=$state/c$hi" -o ControlMaster=yes -o ControlPersist=yes \
       -fN "$H" </dev/null >/dev/null &&
     HD=$(retry rsh 'd=$(mktemp -d /tmp/vohvelo.XXXXXX) && mkdir "$d/files" && echo "$d"') &&
     HDIRS[hi]=$HD && { ((${#FILES[@]} == 0)) || retry xcp "${LF[@]}" "$H:$HD/files/"; }
  then
    for ((s = 0; s < slots; s++)); do worker & PIDS+=($!); done
  else
    event "$H" caído "no responde tras $RETRIES intentos"
  fi
done
((${#PIDS[@]})) || { echo "vohvelo: ningún host disponible" >&2; finish 1; }
wait
finish 0
#!/bin/bash

# Vohvelo - Remote Process Execution Tool
# Executes processes on a remote machine and retrieves the results

set -e  # Exit on error
set -u  # Exit on undefined variable

# Constants
VERSION="1.0.0"
SCRIPT_NAME=$(basename "$0")

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Global variables
declare -g sshfifos  # SSH control socket directory
declare -g ctl       # Current SSH control socket path

# Job queue
declare -a job_queue=()
declare -A job_status=()

# Function to display error messages
error() {
    echo -e "${RED}Error: $1${NC}" >&2
    exit 1
}

# Function to display warning messages
warn() {
    echo -e "${YELLOW}Warning: $1${NC}" >&2
}

# Function to display success messages
success() {
    echo -e "${GREEN}$1${NC}"
}

# Function to display usage information
show_usage() {
    cat << EOF
Usage: $SCRIPT_NAME [options]

Options:
  -i, --input FILE      Input file to copy to remote machine (can be used multiple times)
  -o, --output FILE     Output file to copy back (can be used multiple times)
  -h, --host HOST       Remote host in user@hostname format
  -c, --command CMD     Command to execute on the remote machine
  -I, --interactive     Enter interactive job creation mode
  -d, --debug          Enable debug mode
  -q, --quiet          Suppress progress output
  -j, --job-file FILE  Load job definition from file
  -s, --save-job FILE  Save job definition to file for later use
  -p, --parallel N     Run up to N jobs in parallel (default: 1)
  -w, --wait           Wait for all jobs to complete before exiting
      --help           Show this help message and exit
  -v, --version        Show version information and exit

Examples:
  # Basic command execution
  $SCRIPT_NAME -h user@host -c "ls -la"

  # Process a file
  $SCRIPT_NAME -i input.txt -o output.txt -h user@host -c "sort input.txt > output.txt"

  # Video transcoding
  $SCRIPT_NAME -i video.mkv -o video.mp4 -h user@host \\
    -c "ffmpeg -i video.mkv -c:v libx264 video.mp4"

  # Multiple input files
  $SCRIPT_NAME -i file1.txt -i file2.txt -o result.txt -h user@host \\
    -c "cat file1.txt file2.txt > result.txt"

  # Interactive job creation
  $SCRIPT_NAME --interactive

Note: Both relative and absolute paths are supported for input and output files.
EOF
    exit 0
}

# Function to show version information
show_version() {
    echo "Vohvelo v$VERSION"
    exit 0
}

# Function to validate input file
validate_input_file() {
    local input_file="$1"
    
    # Check if input file exists
    if [[ ! -f "$input_file" ]]; then
        error "Input file does not exist: $input_file"
    fi
    
    # Check if input file is readable
    if [[ ! -r "$input_file" ]]; then
        error "Input file is not readable: $input_file"
    fi
}

# Function to validate output path
validate_output_path() {
    local output_file="$1"
    local output_dir
    
    # Get directory path from output file
    output_dir=$(dirname "$output_file")
    
    # If output directory doesn't exist, try to create it
    if [[ ! -d "$output_dir" ]]; then
        mkdir -p "$output_dir" || error "Cannot create output directory: $output_dir"
    fi
    
    # Check if output directory is writable
    if [[ ! -w "$output_dir" ]]; then
        error "Output directory is not writable: $output_dir"
    fi
}

# Function to setup SSH control connection
setup_ssh_connection() {
    local connection_user="$1"
    local connection_host="$2"
    
    # Setup SSH control socket directory
    sshfifos=~/.ssh/controlmasters
    [[ -d $sshfifos ]] || mkdir -p "$sshfifos"
    chmod 755 "$sshfifos"
    
    # Create control socket path
    ctl="$sshfifos/$connection_user@$connection_host:22"
    
    # Setup trap to close SSH connection on exit
    trap 'cleanup_ssh_connection' EXIT INT TERM
    
    # Start SSH control connection
    if ! ssh -fNMS "$ctl" "$connection_user@$connection_host"; then
        error "Failed to establish SSH connection to $connection_user@$connection_host"
    fi
    
    success "SSH connection established"
}

# Function to cleanup SSH connection
cleanup_ssh_connection() {
    if [[ -n "${ctl:-}" ]]; then
        # Extract connection info from ctl path
        local connection_info
        connection_info=$(basename "$ctl" | sed 's/:22$//')
        
        if [[ -e "$ctl" ]]; then
            # Close the connection
            ssh -S "$ctl" -O exit "$connection_info" 2>/dev/null || true
            rm -f "$ctl" 2>/dev/null
            [[ "$quiet_mode" != true ]] && success "SSH connection closed"
        fi
        
        # Clear the global ctl variable
        ctl=""
    fi
}

# Function to create remote temporary directory
create_remote_temp_dir() {
    local connection_user="$1"
    local connection_host="$2"
    
    local remote_dir
    remote_dir=$(ssh -S "$ctl" "$connection_user@$connection_host" "mktemp -d /tmp/vohvelo.XXXXXX") || error "Failed to create remote temporary directory"
    echo "$remote_dir"
}

# Function to copy file to remote host
copy_to_remote() {
    local file="$1"
    local connection_user="$2"
    local connection_host="$3"
    local remote_dir="$4"
    
    echo "Copying $(basename "$file") to remote host..."
    if ! scp -o ControlPath="$ctl" "$file" "$connection_user@$connection_host:$remote_dir/"; then
        error "Failed to copy file to remote host"
    fi
    success "File copied successfully"
}

# Function to copy file from remote host
copy_from_remote() {
    local remote_file="$1"
    local local_file="$2"
    local connection_user="$3"
    local connection_host="$4"
    
    echo "Copying result from remote host..."
    if ! scp -o ControlPath="$ctl" "$connection_user@$connection_host:$remote_file" "$local_file"; then
        error "Failed to copy file from remote host"
    fi
    success "File retrieved successfully"
}

# Function to cleanup remote directory
cleanup_remote_dir() {
    local connection_user="$1"
    local connection_host="$2"
    local remote_dir="$3"
    
    echo "Cleaning up remote directory..."
    if ! ssh -S "$ctl" "$connection_user@$connection_host" "rm -rf '$remote_dir'"; then
        warn "Failed to cleanup remote directory: $remote_dir"
    fi
}

# Function to create a new job
create_job() {
    local -a job_inputs=()
    local -a job_outputs=()
    local job_host
    local job_command
    
    # Parse input arrays
    if [[ -n "${1:-}" ]]; then
        read -r -a job_inputs <<< "$1"
    fi
    
    if [[ -n "${2:-}" ]]; then
        read -r -a job_outputs <<< "$2"
    fi
    
    job_host="${3:-}"
    job_command="${4:-}"
    
    # Create job definition
    local job="job_inputs=(${job_inputs[*]:-}); job_outputs=(${job_outputs[*]:-}); job_host=$job_host; job_command=$job_command"
    job_queue+=("$job")
    job_status["${#job_queue[@]}-1"]="pending"
}

# Function to run interactive mode
run_interactive_mode() {
    echo -e "\n${BLUE}Vohvelo Interactive Job Creator v$VERSION${NC}"
    echo -e "${BLUE}-----------------------------------${NC}\n"
    
    local job_count=0
    local last_host=""
    
    while true; do
        job_count=$((job_count + 1))
        echo "Job #$job_count:"
        
        # Get host
        echo -e "\n${BLUE}Remote Host${NC}"
        echo "Format: user@hostname (e.g., jetson@192.168.1.100)"
        echo "This is the remote machine where the command will be executed."
        local default_host="${last_host:-}"
        local host
        if [[ -n "$default_host" ]]; then
            read -p "Remote host [$default_host]: " host_input
            host="${host_input:-$default_host}"
        else
            read -p "Remote host: " host_input
            host="$host_input"
        fi
        
        # Clean up host input
        host=$(echo "$host" | tr -d '[:space:]')
        if [[ ! "$host" =~ ^[^@]+@[^@]+$ ]]; then
            echo -e "${RED}Error: Invalid host format. Must be 'user@hostname'${NC}"
            continue
        fi
        last_host="$host"
        
        # Get input files
        echo -e "\n${BLUE}Input Files${NC}"
        echo "These files will be copied to the remote machine before execution."
        echo "Examples: video.mkv (for transcoding), data.csv (for processing)"
        echo "Press enter without typing anything when done adding files."
        local -a inputs=()
        local file_num=1
        while true; do
            read -p "Input file #$file_num: " input
            [[ -z "$input" ]] && break
            if [[ -f "$input" ]]; then
                inputs+=("$input")
                ((file_num++))
            else
                echo -e "${YELLOW}Warning: File '$input' not found${NC}"
                read -p "Use anyway? [y/N] " yn
                if [[ "${yn,,}" == "y" ]]; then
                    inputs+=("$input")
                    ((file_num++))
                fi
            fi
        done
        
        # Get output files
        echo -e "\n${BLUE}Output Files${NC}"
        echo "These files will be copied back after command execution."
        echo "Examples: output.mp4 (transcoded video), results.txt (command output)"
        echo "Press enter without typing anything when done adding files."
        local -a outputs=()
        local seen_outputs=()
        local file_num=1
        while true; do
            read -p "Output file #$file_num: " output
            [[ -z "$output" ]] && break
            
            # Validate output filename
            if [[ "$output" =~ [^a-zA-Z0-9._/-] ]]; then
                echo -e "${YELLOW}Warning: Output file contains invalid characters${NC}"
                continue
            fi
            
            # Check for duplicates
            if [[ " ${seen_outputs[*]} " =~ " ${output} " ]]; then
                echo -e "${YELLOW}Warning: Output file '$output' already added${NC}"
                continue
            fi
            
            # Add output file
            outputs+=("$output")
            seen_outputs+=("$output")
            ((file_num++))
        done
        
        # Get command
        echo -e "\n${BLUE}Remote Command${NC}"
        echo "The command to execute on the remote machine."
        echo "Examples:"
        echo "  ls -la > list.txt              (list directory contents)"
        echo "  ffmpeg -i in.mkv out.mp4       (transcode video)"
        echo "  python3 script.py data.csv     (process data)"
        read -p "Command: " command_input
        
        # Clean up command input
        command=$(echo "$command_input" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        if [[ -z "$command" ]]; then
            echo -e "${RED}Error: Command cannot be empty${NC}"
            continue
        fi
        
        # Fix common command mistakes
        if [[ "$command" =~ "<" || "$command" =~ ">" ]]; then
            command=$(echo "$command" | sed 's/[<>]\+/>/g' | sed 's/> *>/>/g')
            echo -e "${YELLOW}Note: Fixed redirection syntax to: $command${NC}"
        fi
        
        # Show command preview
        echo -e "\nJob created:"
        echo "$SCRIPT_NAME \\"
        for input in "${inputs[@]}"; do
            echo "  -i \"$input\" \\"
        done
        for output in "${outputs[@]}"; do
            echo "  -o \"$output\" \\"
        done
        echo "  -h \"$host\" \\"
        echo "  -c \"$command\""
        
        # Create job
        create_job "${inputs[*]:-}" "${outputs[*]:-}" "$host" "$command"
        
        # Ask to add another job
        read -p $'\nAdd another job? [y/N]: ' add_another
        [[ "${add_another,,}" != "y" ]] && break
        echo
    done
    
    # Initialize job status array
    for i in "${!job_queue[@]}"; do
        job_status[$i]="pending"
    done
    
    # Show job summary
    echo -e "\n${BLUE}Job Queue Summary${NC}"
    echo -e "${BLUE}----------------${NC}"
    for i in "${!job_queue[@]}"; do
        echo "Job #$((i+1)): ${job_status[$i]}"
    done
    
    # Ask to run jobs
    read -p $'\nRun jobs now? [Y/n]: ' run_now
    [[ "${run_now,,}" != "n" ]] && run_job_queue
}

# Function to process a single job
process_job() {
    local -a job_inputs=()
    local -a job_outputs=()
    local job_host
    local job_command
    
    # Parse input arrays
    if [[ -n "${1:-}" ]]; then
        read -r -a job_inputs <<< "$1"
    fi
    
    if [[ -n "${2:-}" ]]; then
        read -r -a job_outputs <<< "$2"
    fi
    
    job_host="${3:-}"
    job_command="${4:-}"
    
    [[ "$debug_mode" == true ]] && {
        echo "Input files: ${job_inputs[*]:-}"
        echo "Output files: ${job_outputs[*]:-}"
        echo "Host: $job_host"
        echo "Command: $job_command"
    }
    
    # Split host into user and hostname
    local job_user job_hostname
    IFS='@' read -r job_user job_hostname <<< "$job_host"
    if [[ -z "$job_user" || -z "$job_hostname" ]]; then
        error "Invalid host format. Use 'user@hostname'"
        return 1
    fi
    
    # Setup SSH connection
    setup_ssh_connection "$job_user" "$job_hostname"
    
    # Create remote temporary directory
    local job_remote_dir
    job_remote_dir=$(create_remote_temp_dir "$job_user" "$job_hostname")
    [[ "$debug_mode" == true ]] && echo "Remote directory: $job_remote_dir"
    
    # Copy input files to remote host
    for file in "${job_inputs[@]}"; do
        copy_to_remote "$file" "$job_user" "$job_hostname" "$job_remote_dir"
    done
    
    # Prepare command with correct paths
    local modified_job_command="$job_command"
    for file in "${job_inputs[@]}"; do
        filename=$(basename "$file")
        modified_job_command=${modified_job_command//"$filename"/"$job_remote_dir/$filename"}
    done
    for file in "${job_outputs[@]}"; do
        filename=$(basename "$file")
        modified_job_command=${modified_job_command//"$filename"/"$job_remote_dir/$filename"}
    done
    
    # Execute remote process
    [[ "$quiet_mode" != true ]] && echo "Starting remote process..."
    local output
    # Handle redirection in the command
    if [[ "$modified_job_command" =~ ">" ]]; then
        local cmd_parts
        read -r cmd_parts redirect_file <<< "${modified_job_command//>/ }"
        # Create a script to handle redirection
        if ! output=$(ssh -S "$ctl" "$job_user@$job_hostname" "cd \"$job_remote_dir\" && $cmd_parts > \"$redirect_file\"" 2>&1); then
            error "Remote process failed: $output"
            return 1
        fi
    else
        if ! output=$(ssh -S "$ctl" "$job_user@$job_hostname" "cd \"$job_remote_dir\" && $modified_job_command" 2>&1); then
            error "Remote process failed: $output"
            return 1
        fi
    fi
    [[ "$quiet_mode" != true ]] && success "Remote process completed"
    [[ -n "$output" ]] && echo -e "\nCommand output:\n$output"
    
    # Copy output files back
    for file in "${job_outputs[@]}"; do
        filename=$(basename "$file")
        copy_from_remote "$job_remote_dir/$filename" "$file" "$job_user" "$job_hostname"
    done
    
    # Cleanup remote directory
    cleanup_remote_dir "$job_user" "$job_hostname" "$job_remote_dir"
    
    return 0
}

# Function to run the job queue
run_job_queue() {
    local total_jobs=${#job_queue[@]}
    echo -e "\nRunning $total_jobs jobs..."
    
    for i in "${!job_queue[@]}"; do
        echo -e "\n${BLUE}Running Job #$((i+1))${NC}"
        job_status[$i]="running"
        
        # Create local variables for job
        local -a job_inputs=()
        local -a job_outputs=()
        local job_host=""
        local job_command=""
        
        # Evaluate job definition to set local variables
        eval "${job_queue[$i]}"
        
        # Run the job
        if process_job "${job_inputs[*]:-}" "${job_outputs[*]:-}" "$job_host" "$job_command"; then
            job_status[$i]="completed"
            echo -e "${GREEN}Job #$((i+1)) completed successfully${NC}"
        else
            job_status[$i]="failed"
            echo -e "${RED}Job #$((i+1)) failed${NC}"
            [[ "$wait_mode" != true ]] && error "Job failed and --wait not specified"
        fi
    done
    
    # Show final summary
    echo -e "\n${BLUE}Final Job Status${NC}"
    echo -e "${BLUE}---------------${NC}"
    for i in "${!job_queue[@]}"; do
        echo "Job #$((i+1)): ${job_status[$i]}"
    done
}

# Initialize variables
declare -a input_files=()
declare -a output_files=()
host=""
command=""
debug_mode=false
quiet_mode=false
interactive_mode=false
parallel_jobs=1
wait_mode=false
job_file=""
save_job=""

# Parse command line options
while [[ $# -gt 0 ]]; do
    case $1 in
        --help)
            show_usage
            ;;
        -v|--version)
            show_version
            ;;
        -i|--input)
            shift
            [[ $# -eq 0 ]] && error "Missing argument for -i/--input"
            input_files+=("$1")
            shift
            ;;
        -o|--output)
            shift
            [[ $# -eq 0 ]] && error "Missing argument for -o/--output"
            output_files+=("$1")
            shift
            ;;
        -h|--host)
            shift
            [[ $# -eq 0 ]] && error "Missing argument for -h/--host"
            host="$1"
            shift
            ;;
        -c|--command)
            shift
            [[ $# -eq 0 ]] && error "Missing argument for -c/--command"
            command="$1"
            shift
            ;;
        -I|--interactive)
            interactive_mode=true
            shift
            ;;
        -d|--debug)
            debug_mode=true
            shift
            ;;
        -q|--quiet)
            quiet_mode=true
            shift
            ;;
        -j|--job-file)
            shift
            [[ $# -eq 0 ]] && error "Missing argument for -j/--job-file"
            job_file="$1"
            shift
            ;;
        -s|--save-job)
            shift
            [[ $# -eq 0 ]] && error "Missing argument for -s/--save-job"
            save_job="$1"
            shift
            ;;
        -p|--parallel)
            shift
            [[ $# -eq 0 ]] && error "Missing argument for -p/--parallel"
            parallel_jobs="$1"
            shift
            ;;
        -w|--wait)
            wait_mode=true
            shift
            ;;
        *)
            error "Unknown option: $1"
            ;;
    esac
done

# Check if interactive mode is requested
if [[ "$interactive_mode" == true ]]; then
    run_interactive_mode
    exit 0
fi

# Check required arguments in non-interactive mode
if [[ -z "$host" ]]; then
    error "Missing required argument: -h/--host\nUse '$SCRIPT_NAME --help' for usage information"
fi

if [[ -z "$command" ]]; then
    error "Missing required argument: -c/--command\nUse '$SCRIPT_NAME --help' for usage information"
fi

# Validate input files
for file in "${input_files[@]}"; do
    validate_input_file "$file"
done

# Validate output paths
for file in "${output_files[@]}"; do
    validate_output_path "$file"
done

# Process the job
if process_job "${input_files[*]:-}" "${output_files[*]:-}" "$host" "$command"; then
    success "Process completed successfully"
    if [[ ${#output_files[@]} -gt 0 ]]; then
        echo "Output files:"
        printf '%s\n' "${output_files[@]}"
    fi
    exit 0
else
    error "Process failed"
fi
