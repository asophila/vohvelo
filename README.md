<div align="center">
  <a href="https://github.com/asophila/vohvelo">
    <img src="images/vohvelo-logo.png" alt="Logo" width="300" height="300">
  </a>
  <h3>VOHVELO</h3>
  <p>
    Corre un comando en otra máquina con tus archivos y trae el resultado de vuelta.
    <br />
    <a href="https://github.com/asophila/vohvelo/issues">Reportar un error</a>
    ·
    <a href="https://github.com/asophila/vohvelo/issues">Pedir una mejora</a>
  </p>
</div>

Vohvelo [βo̞ʰ ve̞lo̞ʰ] copia un archivo a otra máquina por SSH, ejecuta ahí un comando,
trae la salida y limpia el remoto. Nació de querer transcodificar videos x265 en una
Raspberry Pi y terminar mandando el trabajo al computador grande de la casa.

Es un solo script de bash. Solo necesita `bash` ≥ 4, `ssh` y `scp` en tu máquina, y `sh`
(más lo que use tu comando) en la remota. Funciona en Linux y en macOS (con el bash de Homebrew).

## Uso básico

```sh
./vohvelo.sh user 192.168.0.45 'ffmpeg -i "$1" -c:v libx264 -crf 23 "$2"' movie.mkv movie.mp4
```

El comando corre en `192.168.0.45` con `$1` = la entrada y `$2` = la salida. Usa comillas
simples para que tu shell no expanda `$1` y `$2`.

## Varios archivos, varios hosts

```sh
find ~/videos -name '*.mkv' | ./vohvelo.sh -H ana@pc1 -H bob@pc2:2 \
    'ffmpeg -i "$1" -c:v libx264 -crf 23 "$2"' - '{dir}/{stem}.mp4'
```

- `-` lee la lista de entradas desde stdin, una por línea (aguanta miles).
- `-H user@host:N` agrega un host con `N` trabajos simultáneos. Todos toman de una sola cola.
- El último argumento es un **patrón de salida**:

  | Token | Valor para `/media/tv/Show/S01E01 - Pilot.mkv` |
  |---|---|
  | `{dir}` | `/media/tv/Show` |
  | `{name}` | `S01E01 - Pilot.mkv` |
  | `{stem}` | `S01E01 - Pilot` |
  | `{ext}` | `mkv` |
  | `%d` | posición de la entrada en la lista (1, 2, …) |

- **Reanudable:** si la salida ya existe, la entrada se salta. Si cortas y vuelves a lanzar
  el mismo comando, sigue donde quedó. `-F` fuerza a reprocesar.
- `-n` muestra qué entrada va a qué salida, sin conectarse.

Salida en pantalla, una línea por evento:

```
[21:04:11] ana@pc1  inicio   /home/yo/videos/a.mkv
[21:06:40] ana@pc1  ok       /home/yo/videos/a.mkv (2m29s)
ok: 12  fallidos: 1  saltados: 30  tiempo: 41m03s
  FALLO /home/yo/videos/roto.mkv
```

El código de salida es 0 si nada falló y 1 si algo falló (130 si lo interrumpes).

## Opciones

```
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
-h, --help             ayuda
```

`-f` sirve para llevar un script: `-f mi.sh 'sh mi.sh "$1" "$2"'`. Se copia una vez por host
y queda en el directorio de trabajo de cada trabajo.

`-t` corre en **tu** máquina después de cada trabajo exitoso, con `$1` = entrada y
`$2` = salida. Si falla, el trabajo cuenta como fallido (la salida se conserva).

### Archivo de configuración

Es bash. La línea de comandos manda sobre el archivo y el archivo sobre los valores por defecto.

```sh
HOSTS=(ana@pc1 bob@pc2:2)   # con HOSTS no hace falta -H
LOG_FILE=~/vohvelo.log
BANDWIDTH_LIMIT=2m
COMPRESSION=true
RETRIES=5
RETRY_DELAY=5               # primera espera entre reintentos, en segundos (luego x2)
PARALLEL=1
```

Si hay hosts (por `-H` o `HOSTS`), los argumentos son `<comando> <entrada>... <salida>`.
Si no, se usa la forma clásica `<usuario> <host> <comando> <entrada>... <salida>`.

### Log

`vohvelo.log` es un TSV al que solo se le agregan líneas:
`fecha  host  estado  segundos  entrada  salida  mensaje`. Cuando un trabajo falla, las
últimas 20 líneas de su salida quedan en `vohvelo.log.d/<n>.err`.

## Cómo funciona

1. Cada slot reclama la siguiente entrada libre de la cola (con `mkdir` como lock).
2. Crea un directorio temporal propio en el remoto (`/tmp/vohvelo.*`).
3. Copia la entrada con `scp`, reintentando con espera creciente si falla.
4. Ejecuta `sh -c <comando> vohvelo <entrada> <salida>` en ese directorio. El comando no se reintenta.
5. Trae la salida como `<salida>.part` y la renombra al terminar, así nunca queda un archivo a medias.
6. Corre `--then`, si lo hay.
7. Borra el temporal remoto y anota el resultado.

Una conexión SSH maestra por host se comparte entre sus slots. Si un host deja de
responder, sus trabajos vuelven a la cola y lo siguen los demás. Ctrl-C mata los procesos
remotos y deja todo limpio.

## Receta: biblioteca de Plex

[`examples/plexify.sh`](examples/plexify.sh) convierte cualquier video a un MP4 que Plex
reproduce directo en Samsung/LG, Android TV y navegadores (H.264 8 bits SDR + AAC estéreo
por defecto). Copia el video si ya sirve y si no lo recodifica con NVENC, QSV, VAAPI o x264,
según lo que funcione en el host. Convierte HDR a SDR y baja 4K a 1080p.

[`examples/plex-replace.sh`](examples/plex-replace.sh) corre en tu máquina como `--then`:
verifica el resultado, extrae los subtítulos de texto a `.srt` y reemplaza el original.

```sh
find /media/tv -name '*.mkv' | ./vohvelo.sh -H ana@pc1 -f examples/plexify.sh \
    --then 'sh examples/plex-replace.sh "$1" "$2"' \
    'sh plexify.sh "$1" "$2"' - '/media/staging/{stem}.mp4'
```

## Pruebas

```sh
./test.sh                                  # contra localhost (ssh con clave)
VOHVELO_TEST_HOST=user@host ./test.sh      # contra otro host
./test.sh 1 5 6                            # solo algunos casos
```

## Alternativas

[GNU parallel](https://www.gnu.org/software/parallel/) hace esto y mucho más
(`--sshlogin --transfer --return --cleanup`). Vohvelo es la versión que se entiende de un
vistazo: un archivo de bash que puedes leer entero antes de correrlo.

## Hecho

- [x] Rutas completas y nombres con espacios, comillas, `$` y acentos
- [x] Varios archivos con patrón de salida (`{dir}`, `{stem}`, `%d`…)
- [x] Varios hosts con una cola común (`-H user@host:N`)
- [x] Reanudación: se salta lo que ya existe
- [x] Reintentos en cada transferencia y recuperación de hosts caídos
- [x] Salida atómica (`.part`) y limpieza al interrumpir
- [x] Archivos auxiliares (`-f`) y acciones locales posteriores (`--then`)
- [x] Compresión, límite de ancho de banda, log TSV y archivo de configuración

## Licencia

MIT.

## Contacto

Alejandro Sophila - [@asophila](https://lile.cl/asophila) · [github.com/asophila/vohvelo](https://github.com/asophila/vohvelo)
