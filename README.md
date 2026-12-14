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
# 🚀 Vohvelo

![Vohvelo Logo](images/vohvelo-logo.png)

> Vohvelo [βo̞ʰ ve̞lo̞ʰ] is a powerful tool for executing processes on remote machines. It automates the entire workflow of file transfers, remote execution, and result retrieval, making distributed processing seamless and efficient.

## 📖 Table of Contents
- [Features](#-features)
- [Installation](#-installation)
- [Basic Usage](#-basic-usage)
- [Advanced Usage](#-advanced-usage)
  - [Interactive Mode](#interactive-mode)
  - [Job Queue](#job-queue)
  - [Video Processing](#video-processing)
  - [Data Processing](#data-processing)
  - [Multiple Files](#multiple-files)
  - [Debug Mode](#debug-mode)
- [Command Reference](#-command-reference)
- [Use Cases](#-use-cases)
- [Future Improvements](#-future-improvements)
- [Contributing](#-contributing)
- [License](#-license)

## ✨ Features

- **Universal Command Execution**: Run any command on remote machines
- **Interactive Job Creation**: Create and manage multiple jobs interactively
- **Job Queue Management**: Queue multiple jobs and execute them sequentially
- **Multiple File Support**: Handle multiple input and output files
- **Robust Error Handling**: Comprehensive validation and error messages
- **Path Flexibility**: Support for both relative and absolute paths
- **Space-Safe**: Properly handle filenames containing spaces
- **Secure**: Use SSH for secure file transfers and execution
- **Clean**: Automatic temporary file management
- **User-Friendly**: Colored output and progress indicators
- **Efficient**: SSH control connections for faster operations
- **Debug Mode**: Detailed progress information for troubleshooting
- **Parallel Processing**: Infrastructure for running multiple jobs in parallel
- **Wait Mode**: Option to continue on job failure
- **Job Files**: Save and load job definitions

## 📥 Installation

1. Clone the repository:
   ```bash
   git clone https://github.com/bicubico/vohvelo.git
   cd vohvelo
   ```

2. Make the script executable:
   ```bash
   chmod +x vohvelo.sh
   ```

3. (Optional) Add to your PATH:
   ```bash
   sudo cp vohvelo.sh /usr/local/bin/vohvelo
   ```

### Prerequisites

- bash
- ssh
- scp

## 🚀 Basic Usage

The basic syntax is:
```bash
vohvelo.sh [options]
```

### Options

**Required Parameters:**
- `-h, --host HOST`: Remote host in user@hostname format (e.g., user@192.168.1.100)
- `-c, --command CMD`: Command to execute on the remote machine

**File Transfer Parameters:**
- `-i, --input FILE`: Input file to copy to remote machine (can be used multiple times)
- `-o, --output FILE`: Output file to copy back (can be used multiple times)

**Mode Parameters:**
- `-I, --interactive`: Enter interactive job creation mode
- `-d, --debug`: Enable debug mode with detailed progress information
- `-q, --quiet`: Suppress progress output
- `-w, --wait`: Continue execution even if a job fails

**Information Parameters:**
- `--help`: Show help message and usage information
- `-v, --version`: Show version information

**Note:** The following parameters are planned for future implementation:
- `-j, --job-file FILE`: Load job definition from file
- `-s, --save-job FILE`: Save job definition to file for later use
- `-p, --parallel N`: Run up to N jobs in parallel (default: 1)

### Simple Example
```bash
# Run a command on remote machine
vohvelo.sh -h user@host -c "ls -la"

# Process a file and get results
vohvelo.sh -i input.txt -o output.txt -h user@host -c "sort input.txt > output.txt"
```

## 🔧 Advanced Usage

### Interactive Mode

The interactive mode (`-I` or `--interactive`) provides a guided interface for creating and running jobs:

```
Vohvelo Interactive Job Creator v1.0.0
-----------------------------------

Job #1:

Remote Host
Format: user@hostname (e.g., jetson@192.168.1.100)
This is the remote machine where the command will be executed.
Remote host: jetson@192.168.31.217

Input Files
These files will be copied to the remote machine before execution.
Examples: video.mkv (for transcoding), data.csv (for processing)
Press enter without typing anything when done adding files.
Input file #1: 

Output Files
These files will be copied back after command execution.
Examples: output.mp4 (transcoded video), results.txt (command output)
Press enter without typing anything when done adding files.
Output file #1: list.txt
Output file #2: 

Remote Command
The command to execute on the remote machine.
Examples:
  ls -la > list.txt              (list directory contents)
  ffmpeg -i in.mkv out.mp4       (transcode video)
  python3 script.py data.csv     (process data)
Command: ls > list.txt

Job created:
vohvelo.sh \
  -o "list.txt" \
  -h "jetson@192.168.31.217" \
  -c "ls > list.txt"
```

**Features:**

1. **Step-by-Step Job Creation**
   - Guided prompts for each component
   - Clear examples and explanations
   - Input validation and error handling
   - Command syntax assistance

2. **Multiple Job Support**
   ```
   Add another job? [y/N]: 
   
   Job Queue Summary
   ----------------
   Job #1: pending
   
   Run jobs now? [Y/n]: 
   ```
   - Create multiple jobs in one session
   - Review job queue before execution
   - Execute all jobs sequentially

3. **Real-Time Feedback**
   ```
   Running Job #1
   SSH connection established
   Starting remote process...
   Remote process completed
   
   Command output:
   [Directory listing appears here]
   
   Copying result from remote host...
   File retrieved successfully
   ```
   - See command output in real-time
   - Track job progress
   - View execution results

4. **Job Status Tracking**
   ```
   Final Job Status
   ---------------
   Job #1: completed
   ```
   - Monitor job completion
   - See final execution status
   - Handle multiple job results

### Job Queue Management

The script provides job queue management through interactive mode:

1. **Job Creation**
   ```bash
   # Start interactive job creation
   vohvelo.sh --interactive
   ```

2. **Job Features**
   - Create multiple jobs in one session
   - Review job queue before execution
   - Execute jobs sequentially
   - Track job status and progress
   - View command output in real-time

### Video Processing

1. Basic Video Transcoding
   ```bash
   vohvelo.sh -i video.mkv -o output.mp4 -h user@host \
     -c "ffmpeg -i video.mkv -c:v libx264 -preset medium output.mp4"
   ```

2. Complex Video Processing
   ```bash
   vohvelo.sh -i input.mp4 -o output.mp4 -h user@host \
     -c 'ffmpeg -i input.mp4 -vf "scale=1920:1080,fps=30" \
     -c:v libx264 -preset slow -crf 22 \
     -c:a aac -b:a 128k output.mp4'
   ```

3. Batch Processing with Debug Info
   ```bash
   vohvelo.sh -d \
     -i video1.mp4 -i video2.mp4 \
     -o processed1.mp4 -o processed2.mp4 \
     -h user@host \
     -c './process_videos.sh video1.mp4 video2.mp4'
   ```

### Data Processing

1. Text File Processing
   ```bash
   vohvelo.sh \
     -i data.csv -i config.json \
     -o results.csv \
     -h user@host \
     -c "python3 process_data.py data.csv config.json results.csv"
   ```

2. Image Processing
   ```bash
   vohvelo.sh \
     -i "input folder/image.jpg" \
     -o "processed/result.png" \
     -h user@host \
     -c "convert 'input folder/image.jpg' -resize 50% 'processed/result.png'"
   ```

### Multiple Files

1. Merge and Process
   ```bash
   vohvelo.sh \
     -i part1.txt -i part2.txt -i part3.txt \
     -o merged.txt -o stats.json \
     -h user@host \
     -c "cat part*.txt > merged.txt && analyze_text.py merged.txt stats.json"
   ```

2. Parallel Processing
   ```bash
   vohvelo.sh \
     -i dataset.csv -i script.R \
     -o plot1.pdf -o plot2.pdf -o stats.txt \
     -h user@host \
     -c "Rscript script.R dataset.csv"
   ```

### Debug Mode

Enable detailed progress information:
```bash
vohvelo.sh -d \
  -i large_file.dat -o results.dat \
  -h user@host \
  -c "./process_data large_file.dat results.dat"
```

## 📚 Command Reference

### Command Structure

```bash
vohvelo.sh [options]
```

**Required Parameters:**
- `-h, --host HOST`: Remote host in user@hostname format (e.g., user@192.168.1.100)
- `-c, --command CMD`: Command to execute on the remote machine

**File Transfer Parameters:**
- `-i, --input FILE`: Input file to copy to remote machine (can be used multiple times)
- `-o, --output FILE`: Output file to copy back (can be used multiple times)

**Mode Parameters:**
- `-I, --interactive`: Enter interactive job creation mode
- `-d, --debug`: Enable debug mode with detailed progress information
- `-q, --quiet`: Suppress progress output
- `-w, --wait`: Continue execution even if a job fails

**Information Parameters:**
- `--help`: Show help message and usage information
- `-v, --version`: Show version information

**Note:** The following parameters are planned for future implementation:
- `-j, --job-file FILE`: Load job definition from file
- `-s, --save-job FILE`: Save job definition to file for later use
- `-p, --parallel N`: Run up to N jobs in parallel (default: 1)

### Path Handling
- Relative paths are resolved from the current directory
- Absolute paths are preserved
- Spaces in paths are handled automatically
- Remote paths are managed in a temporary directory

## 🎯 Use Cases

### 1. High-Performance Computing
Offload intensive computations to more powerful machines:
```bash
vohvelo.sh \
  -i dataset.h5 -i analysis.py \
  -o results.h5 -o plots.pdf \
  -h user@powerful-server \
  -c "python3 analysis.py dataset.h5 results.h5 plots.pdf"
```

### 2. Media Processing
Transform media files using remote resources:
```bash
vohvelo.sh \
  -i raw.mkv \
  -o compressed.mp4 -o thumbnail.jpg \
  -h user@media-server \
  -c 'ffmpeg -i raw.mkv -vf "thumbnail" thumbnail.jpg && \
   ffmpeg -i raw.mkv -c:v libx264 compressed.mp4'
```

### 3. Distributed Processing
Process parts of data on different machines:
```bash
vohvelo.sh \
  -i chunk1.dat -i processor.py \
  -o processed1.dat \
  -h user@compute-node-1 \
  -c "python3 processor.py chunk1.dat processed1.dat"
```

## 🔄 Future Improvements

1. **Parallel Job Execution**
   - Implement true parallel job execution
   - Add job dependency management
   - Add resource allocation and management

2. **Job Management**
   - Add job templates
   - Add job history and logging
   - Add job status persistence
   - Add job retry mechanisms

3. **Remote Host Management**
   - Add host configuration files
   - Add host groups for job distribution
   - Add host health checking
   - Add host resource monitoring

4. **Security Enhancements**
   - Add SSH key management
   - Add support for SSH config files
   - Add connection pooling
   - Add connection encryption options

5. **User Interface**
   - Add progress bars for file transfers
   - Add real-time job monitoring
   - Add web interface option
   - Add remote process monitoring

6. **Error Handling**
   - Add automatic retry for failed transfers
   - Add network failure recovery
   - Add timeout management
   - Add cleanup verification

7. **Performance**
   - Add file compression options
   - Add bandwidth management
   - Add caching mechanisms
   - Add delta transfers

8. **Integration**
   - Add CI/CD pipeline integration
   - Add container support
   - Add cloud provider support
   - Add scheduling system integration

## 🤝 Contributing

Contributions are welcome! Here's how you can help:

1. Fork the repository
2. Create a feature branch
   ```bash
   git checkout -b feature/amazing-feature
   ```
3. Commit your changes
   ```bash
   git commit -m 'Add amazing feature'
   ```
4. Push to your branch
   ```bash
   git push origin feature/amazing-feature
   ```
5. Open a Pull Request

## 📄 License

Distributed under the MIT License. See `LICENSE.txt` for more information.

---

**Project Link**: [https://github.com/bicubico/vohvelo](https://github.com/bicubico/vohvelo)
