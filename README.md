<div align="center">
  <img src="images/vohvelo-logo.png" alt="vohvelo" width="240" height="240">
  <h1>vohvelo</h1>
  <p>Corre un comando en otra máquina con tus archivos y trae el resultado de vuelta.</p>
</div>

Vohvelo [βo̞ʰ ve̞lo̞ʰ] copia un archivo a otra máquina por SSH, ejecuta ahí un comando,
trae la salida y limpia el remoto. Con varios archivos reparte el trabajo entre varios
hosts, y si lo cortas, al relanzarlo sigue donde quedó.

Nació de querer transcodificar videos en una Raspberry Pi y terminar mandando el trabajo
al computador grande de la casa.

- Un solo script de bash, para leer entero antes de correrlo.
- En tu máquina: `bash` ≥ 4, `ssh` y `scp`. En la remota: `sh` y lo que use tu comando.
- Linux y macOS (en macOS, con el bash de Homebrew).

## Instalación

```sh
curl -O https://raw.githubusercontent.com/asophila/vohvelo/master/vohvelo.sh
chmod +x vohvelo.sh
```

Conviene entrar a los hosts con clave SSH (`ssh-copy-id usuario@host`). Con contraseña
también funciona: se pide una vez por host.

## Uso básico

```sh
./vohvelo.sh user 192.168.0.45 'ffmpeg -i "$1" -c:v libx264 -crf 23 "$2"' movie.mkv movie.mp4
```

El comando corre en `192.168.0.45` con `$1` = la entrada y `$2` = la salida. Ponlo entre
comillas simples para que tu shell no expanda `$1` y `$2` antes de tiempo.

## Muchos archivos, varios hosts

```sh
find ~/videos -name '*.mkv' | ./vohvelo.sh -H ana@pc1 -H bob@pc2:2 \
    'ffmpeg -i "$1" -c:v libx264 -crf 23 "$2"' - '{dir}/{stem}.mp4'
```

- `-` lee la lista de entradas desde stdin, una por línea. Aguanta miles.
- `-H usuario@host:N` agrega un host que corre `N` trabajos a la vez. Todos los hosts toman
  de una sola cola, así que el más rápido hace más.
- El último argumento es el **patrón de salida**:

  | Token | Valor para `/media/tv/Show/S01E01 - Pilot.mkv` |
  |---|---|
  | `{dir}` | `/media/tv/Show` |
  | `{name}` | `S01E01 - Pilot.mkv` |
  | `{stem}` | `S01E01 - Pilot` |
  | `{ext}` | `mkv` |
  | `%d` | posición de la entrada en la lista (1, 2, …) |

  Un patrón relativo como `'{stem}.mp4'` se resuelve desde la carpeta actual, y las
  carpetas que falten se crean. Si dos entradas producirían la misma salida, vohvelo se
  niega a empezar.

### Reanudar y probar

- Los archivos más grandes van primero, así el último trabajo no es una película de 4 horas
  en la máquina más lenta. Con `-o` se respeta el orden dado.
- Si la salida ya existe, esa entrada se salta. Si cortas y vuelves a lanzar el mismo
  comando, sigue donde quedó. Con `-F` reprocesa todo.
- `-n` muestra qué entrada va a qué salida y qué se saltaría, sin conectarse.

### Qué se ve

Una línea por evento:

```
[21:04:11] ana@pc1  inicio   /home/yo/videos/a.mkv
[21:06:40] ana@pc1  ok       /home/yo/videos/a.mkv (2m29s, 1/43)
[21:06:41] bob@pc2  FALLO    /home/yo/videos/roto.mkv (3s, 2/43)
ok: 12  fallidos: 1  saltados: 30  tiempo: 41m03s
  FALLO /home/yo/videos/roto.mkv
```

El código de salida es 0 si nada falló, 1 si algo falló y 130 si lo interrumpiste.

## Opciones

```
-H, --host U@H[:N]     host trabajador con N slots (repetible; N por defecto = -p)
-p, --parallel N       slots por host (por defecto 1)
-f, --file ARCHIVO     archivo auxiliar copiado a cada host (repetible)
-t, --then CMD         comando local tras cada éxito: sh -c CMD _ entrada salida
-k, --check CMD        condición remota, una vez por host: si falla, el host no se usa
-w, --when CMD         condición remota antes de cada trabajo: si falla, el host espera
-o, --in-order         procesar en el orden dado (por defecto, los más grandes primero)
-m, --map LOCAL=REMOTO almacenamiento compartido (NAS): ver más abajo
-F, --force            reprocesar aunque la salida exista
-n, --dry-run          mostrar el plan sin conectarse
-r, --retries N        intentos por conexión/transferencia (por defecto 3)
-b, --bandwidth LIM    límite de transferencia: 500k o 2m (bytes/s)
-z, --compress         compresión SSH
-l, --log ARCHIVO      log TSV, se agrega al final (por defecto vohvelo.log)
-c, --config ARCHIVO   configuración (por defecto ~/.vohvelo.conf)
-v, --version          versión
-h, --help             ayuda
```

**`-f`** lleva un script o cualquier archivo que tu comando necesite. Se copia una vez por
host y queda en la carpeta de trabajo de cada trabajo:
`-f mi.sh 'sh mi.sh "$1" "$2"'`.

**`-t`** corre en **tu** máquina después de cada trabajo exitoso, con `$1` = entrada y
`$2` = salida. Sirve para verificar, mover o avisar. Si falla, el trabajo cuenta como
fallido, pero la salida se conserva.

## Máquinas que también usa alguien

Los hosts de una casa son de todo tipo y a veces alguien los está usando. Vohvelo trata
de ser un buen invitado:

- **Prioridad baja.** El comando remoto corre con `nice -n 19` (y `ionice -c 3` donde
  exista), así quien usa esa máquina casi no lo nota. `NICE=0` en la configuración lo desactiva.
- **`--check`** se evalúa una vez por host al conectar. Si falla, ese host queda fuera
  y los demás siguen:
  `-k 'command -v ffmpeg'`. Corre en la carpeta donde están los `-f`, así que puede usarlos.
- **`--when`** se evalúa antes de cada trabajo. Si falla, ese host no toma trabajos y
  vuelve a mirar cada `WHEN_WAIT` segundos (60 por defecto). Por ejemplo:
  - `-w '! pgrep -x steam'`: no trabajar mientras alguien juega.
  - `-w '[ -z "$(who)" ]'`: solo cuando nadie tiene sesión abierta.
  - `-w '[ $(date +%H) -lt 8 ]'`: solo de madrugada.

  Lo que ya estaba corriendo termina; `--when` solo decide si se empieza algo nuevo.

## Archivos en un NAS

Si los archivos viven en un NAS que montan tanto tu máquina como los hosts, no tiene
sentido que cada video viaje NAS → tu máquina → host → tu máquina → NAS. Con `-m` le
dices a vohvelo dónde ve el host esa misma carpeta, y el host lee y escribe directo:

```sh
find /mnt/nas/tv -name '*.mkv' | ./vohvelo.sh \
    -H ana@pc1 -m /mnt/nas=/var/mnt/nas \
    -H bob@mac -m /mnt/nas=/Volumes/nas \
    'ffmpeg -i "$1" -c:v libx264 -crf 23 "$2"' - '{dir}/{stem}.mp4'
```

- `-m` después de un `-H` vale para ese host; antes de todo `-H`, para todos. Se puede repetir.
- La entrada se lee directo si el host la ve con el mismo tamaño. Si no la ve (NAS no
  montado, otra ruta), se copia como siempre.
- La salida se escribe en el NAS como `.vohvelo.<nombre>` (oculto, para que Plex no la
  indexe a medias) y se renombra al terminar.
- Al final, vohvelo comprueba que la salida aparece **en tu máquina** donde corresponde.
  Si el mapeo apunta a otro lado, el trabajo falla con un mensaje claro.
- La línea de `inicio` dice `(lee del NAS, escribe en el NAS)` cuando se usa.

### Archivo de configuración

`~/.vohvelo.conf` es bash. La línea de comandos manda sobre el archivo, y el archivo
sobre los valores por defecto.

```sh
HOSTS=(ana@pc1 bob@pc2:2)   # con HOSTS no hace falta -H
LOG_FILE=~/vohvelo.log
BANDWIDTH_LIMIT=2m
COMPRESSION=true
RETRIES=5
RETRY_DELAY=5               # primera espera entre reintentos, en segundos (luego x2, x4…)
PARALLEL=1
CHECK='command -v ffmpeg'   # igual que -k
WHEN='! pgrep -x steam'     # igual que -w
WHEN_WAIT=60                # segundos entre intentos de --when
DEAD_WAIT=60                # segundos entre intentos de reconectar un host caído
DEAD_MAX=21600              # tras cuánto sin respuesta se abandona ese host (0 = enseguida)
NICE=19                     # 0 = sin bajar la prioridad
ORDER=size                  # size = grandes primero; input = orden dado (-o)
MAP=(/mnt/nas=/var/mnt/nas) # -m para todos los hosts
HOST_MAP[bob@mac]=/mnt/nas=/Volumes/nas   # -m para un host (varios: uno por línea)
```

Si hay hosts (por `-H` o `HOSTS`), los argumentos son `<comando> <entrada>... <salida>`.
Si no, se usa la forma clásica: `<usuario> <host> <comando> <entrada>... <salida>`.

### Log

`vohvelo.log` es un TSV al que solo se le agregan líneas:

```
fecha  host  estado  segundos  entrada  salida  mensaje
```

Cuando un trabajo falla, las últimas 20 líneas de su salida quedan en
`vohvelo.log.d/<n>.err`.

## Cómo funciona

1. Cada slot, si `--when` se cumple, reclama la siguiente entrada libre de la cola (con `mkdir` como lock).
2. Crea una carpeta temporal propia en el remoto (`/tmp/vohvelo.*`).
3. Copia la entrada con `scp` (o, con `-m`, la lee directo del NAS). Si falla, reintenta con espera creciente.
4. Ejecuta `nice sh -c <comando> vohvelo <entrada> <salida>` en esa carpeta. El comando no se reintenta.
5. Trae la salida como `<salida>.part` (o la escribe en el NAS como `.vohvelo.<nombre>`) y la renombra al terminar, así nunca queda un archivo a medias.
6. Corre `--then`, si lo hay.
7. Borra la carpeta remota y anota el resultado.

Cada host usa una sola conexión SSH, que comparten sus slots. Si un host deja de
responder, su trabajo vuelve a la cola y lo siguen los demás; vohvelo borra desde tu
máquina lo que el host dejó a medias en el NAS. Mientras tanto vuelve a probar el host
cada `DEAD_WAIT` segundos (60) y, si regresa (aunque se haya reiniciado), lo prepara de
nuevo y sigue usándolo. Pasadas `DEAD_MAX` segundos (6 h) sin él, lo da por perdido.
Ctrl-C mata los procesos remotos y no deja `.part` ni temporales.

## Receta: biblioteca de Plex

[`examples/plexify.sh`](examples/plexify.sh) convierte cualquier video a un MP4 que Plex
reproduce directo, sin transcodificar, en Samsung/LG, Android TV y navegadores:
H.264 8 bits SDR con AAC estéreo por defecto.

- Si el video ya sirve, lo copia. Si no, lo recodifica con NVENC, QSV, VAAPI o x264,
  según lo que funcione de verdad en ese host.
- Convierte HDR a SDR y baja 4K a 1080p.
- Conserva el audio original como segunda pista cuando es multicanal.
- Con NVENC también decodifica, escala y convierte el HDR en la GPU: 2–3 veces más rápido
  que por CPU. Si la GPU no soporta ese archivo, reintenta por CPU solo.
- Si la salida va a una carpeta de red (NFS, SMB…), codifica en un disco local del host
  (`PLEXIFY_TMP`, por defecto `~/.cache/plexify`) y copia el resultado una sola vez.
  `+faststart` (el índice al principio, para empezar a reproducir enseguida) reescribe el
  archivo entero: sobre la red costaría otra lectura y escritura completas. Si no hay
  espacio local, escribe directo sin `+faststart`.

NVENC exige que ffmpeg y el driver de NVIDIA se entiendan: ffmpeg 9 pide el driver 610
o más nuevo. Con un driver anterior, un ffmpeg 8 estático (p. ej. de
[BtbN/FFmpeg-Builds](https://github.com/BtbN/FFmpeg-Builds)) en el remoto sirve:
`'PATH=$HOME/.local/opt/ffmpeg8/bin:$PATH sh plexify.sh "$1" "$2"'`.

[`examples/plex-replace.sh`](examples/plex-replace.sh) corre en tu máquina como `--then`.
Verifica el resultado, extrae los subtítulos de texto a `.srt` y reemplaza el original.
Si el convertido está en el mismo disco que el original (p. ej. `'{dir}/.{stem}.tmp.mp4'`
en un NAS), lo renombra en vez de copiarlo.

```sh
find /media/tv -name '*.mkv' | ./vohvelo.sh -H ana@pc1 -f examples/plexify.sh \
    --then 'sh examples/plex-replace.sh "$1" "$2"' \
    'sh plexify.sh "$1" "$2"' - '/media/staging/{stem}.mp4'
```

## ¿Y GNU parallel?

[GNU parallel](https://www.gnu.org/software/parallel/) hace casi lo mismo y bastante más:

```sh
parallel -S 2/ana@pc1,bob@pc2 --trc {.}.mp4 'ffmpeg -i {} -c:v libx264 -crf 23 {.}.mp4' ::: *.mkv
```

Si ya lo usas, probablemente no necesitas vohvelo. Las diferencias:

| | vohvelo | GNU parallel |
|---|---|---|
| Qué necesita | bash, ssh y scp local; `sh` en el remoto | perl local; perl y rsync en el remoto |
| Tamaño | ~300 líneas | ~15.000 líneas, un manual enorme |
| Reanudar | salta lo que ya tiene salida, sin estado guardado | `--joblog` + `--resume` |
| Salida en otra carpeta | `'/staging/{stem}.mp4'` | `--return` trae al mismo camino relativo; moverla es aparte |
| NAS compartido | `-m`: el host lee y escribe directo | a mano, sin `--transfer`, cuidando la ruta en cada host |
| Acción local por trabajo | `--then` | no hay; hay que envolverlo |
| Archivos auxiliares, reintentos, hosts caídos | sí | sí (`--basefile`, `--retries`) |
| Todo lo demás | no | sí |

Vohvelo es para cuando quieres el caso común (archivo de ida, comando, archivo de vuelta)
en algo que puedas leer de una sentada.

## Pruebas

```sh
./test.sh                                  # contra localhost (ssh con clave)
VOHVELO_TEST_HOST=user@host ./test.sh      # contra otro host
./test.sh 1 5 6                            # solo algunos casos
```

Generan sus propios archivos con `ffmpeg`, así que necesitan `ffmpeg` en las dos máquinas.

## Licencia

MIT. Hecho por [@asophila](https://lile.cl/asophila).
