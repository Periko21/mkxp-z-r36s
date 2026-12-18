#!/bin/bash
# ---------------------------------------------------------------------------
# Pokemon Fire Ash  --  motor mkxp-z compilado para R36S / ArkOS (ARMv7)
#
# Este archivo va en la RAIZ de /roms/ports  (junto a StardewValley.sh, etc.)
# y la carpeta "mkxp" -- con el motor y los archivos del juego -- al lado.
#
# Esta version incluye un muestreador de diagnostico: escribe en perf-log.txt
# la temperatura, la frecuencia de CPU y la memoria libre cada 5 segundos, para
# poder distinguir por que baja el rendimiento con el paso de los minutos.
# ---------------------------------------------------------------------------
DIR="/roms/ports/mkxp"
LOG="$DIR/mkxp-log.txt"
PERF="$DIR/perf-log.txt"

# --- PortMaster control.txt (antes de cambiar XDG_DATA_HOME o LD_LIBRARY_PATH)
# Si PortMaster esta presente en la consola (ArkOS / dArkOSen / AmberELEC),
# cargarlo en la shell principal permite usar el hotkey nativo del sistema
# (SELECT+START o FN+START en N36S/R36S) sin exponer librerias ARMv7 a gptokeyb.
ORIG_XDG_DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
PM_LOADED=0
if [ -d "/opt/system/Tools/PortMaster/" ]; then
    controlfolder="/opt/system/Tools/PortMaster"
elif [ -d "/opt/tools/PortMaster/" ]; then
    controlfolder="/opt/tools/PortMaster"
elif [ -d "$ORIG_XDG_DATA_HOME/PortMaster/" ]; then
    controlfolder="$ORIG_XDG_DATA_HOME/PortMaster"
elif [ -d "/roms2/ports/PortMaster/" ]; then
    controlfolder="/roms2/ports/PortMaster"
else
    controlfolder="/roms/ports/PortMaster"
fi

if [ -f "$controlfolder/control.txt" ]; then
    source "$controlfolder/control.txt"
    [ -f "${controlfolder}/mod_${CFW_NAME}.txt" ] && source "${controlfolder}/mod_${CFW_NAME}.txt"
    type get_controls >/dev/null 2>&1 && get_controls
    PM_LOADED=1
fi

cd "$DIR" || exit 1

# Privilegios best-effort para /dev/input/event* (exitwatch) en ArkOS sin root.
SYS_SUDO=""
if [ "$(id -u)" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
        SYS_SUDO="sudo -n"
    fi
fi

# --- Modo rendimiento ------------------------------------------------------
# Por defecto la consola usa un governor "ondemand"/"schedutil": mantiene la
# CPU baja y solo sube al detectar carga, con retardo. RPG Maker genera carga a
# rafagas (cada evento del mapa ejecuta Ruby en cada fotograma), justo el patron
# que peor detecta ese algoritmo.
#
# OJO: subir la frecuencia tambien sube la temperatura. Si resultase que lo que
# frena el juego es el recorte termico, esto podria empeorarlo -- por eso el
# muestreador de abajo registra temperatura y frecuencia, para poder verlo.
#
# Best-effort: si el sistema no deja escribir, se ignora y el juego arranca.
SAVED_GOV=""
WATCH_PID=""
PERF_PID=""
CLEANED_UP=0
set_performance() {
    local f orig
    for f in /sys/devices/system/cpu/cpufreq/policy*/scaling_governor \
             /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor \
             /sys/class/devfreq/*/governor; do
        [ -w "$f" ] || continue
        orig=$(cat "$f" 2>/dev/null) || continue
        [ "$orig" = "performance" ] && continue
        if echo performance > "$f" 2>/dev/null; then
            SAVED_GOV="$SAVED_GOV$f|$orig"$'\n'
        fi
    done
}
restore_governors() {
    local f orig
    while IFS='|' read -r f orig; do
        [ -n "$f" ] && [ -w "$f" ] && echo "$orig" > "$f" 2>/dev/null
    done <<< "$SAVED_GOV"
}
cleanup() {
    [ "$CLEANED_UP" = "1" ] && return 0
    CLEANED_UP=1
    [ -n "$WATCH_PID" ] && $SYS_SUDO kill "$WATCH_PID" 2>/dev/null || true
    $SYS_SUDO pkill -f "$DIR/exitwatch" 2>/dev/null || true
    [ -n "$PERF_PID" ]  && kill "$PERF_PID" 2>/dev/null || true
    if [ "$PM_LOADED" = "1" ] && type pm_finish >/dev/null 2>&1; then
        pm_finish
    else
        $SYS_SUDO pkill -9 -f "gptokeyb.*mkxp-z" 2>/dev/null || true
    fi
    restore_governors
    sync
    return 0
}
trap cleanup EXIT
set_performance

# --- Muestreador de diagnostico --------------------------------------------
# Una muestra cada 5 s. El coste es leer cuatro archivos de /proc y /sys, o sea
# nada; puedes borrar este bloque cuando ya no haga falta diagnosticar.
sample_perf() {
    local pid=$1 t f g mem swap rss zone hz cpu prev now
    zone=$(ls /sys/class/thermal/thermal_zone*/temp 2>/dev/null | head -1)
    hz=$(getconf CLK_TCK 2>/dev/null); hz=${hz:-100}
    g=$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_governor \
           /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null | head -1)
    {
        echo "# governor=${g:-?}  nucleos=$(nproc 2>/dev/null)  CLK_TCK=$hz"
        echo "# seg  temp_C  cpu_MHz  cpu_%  mem_libre_MB  swap_MB  rss_MB"
    } > "$PERF"

    # utime+stime en ticks; la diferencia entre muestras dice cuanta CPU real
    # consume el juego. ~100% = un nucleo saturado -> el cuello es la CPU.
    # Muy por debajo con pocos fps -> el cuello esta en la GPU o en la microSD.
    prev=$(awk '{print $14+$15}' /proc/"$pid"/stat 2>/dev/null); prev=${prev:-0}

    local s=0
    while [ -d "/proc/$pid" ]; do
        sleep 5
        s=$((s+5))
        t=$(cat "$zone" 2>/dev/null); t=$(( ${t:-0} / 1000 ))
        f=$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_cur_freq \
               /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq 2>/dev/null | head -1)
        f=$(( ${f:-0} / 1000 ))
        now=$(awk '{print $14+$15}' /proc/"$pid"/stat 2>/dev/null); now=${now:-$prev}
        cpu=$(( (now - prev) * 100 / (5 * hz) )); prev=$now
        mem=$(awk '/^MemAvailable:/{print int($2/1024)}' /proc/meminfo 2>/dev/null)
        swap=$(awk '/^SwapTotal:/{a=$2} /^SwapFree:/{b=$2} END{if(a>0)print int((a-b)/1024); else print 0}' /proc/meminfo 2>/dev/null)
        rss=$(awk '/^VmRSS:/{print int($2/1024)}' /proc/"$pid"/status 2>/dev/null)
        printf '%5d %7d %8d %6d %13s %8s %7s\n' \
            "$s" "$t" "$f" "$cpu" "${mem:-?}" "${swap:-?}" "${rss:-?}" >> "$PERF"
    done
    echo "# fin del muestreo tras ${s}s (el juego termino)" >> "$PERF"
}

# --- Librerias -------------------------------------------------------------
# El motor trae su propia libstdc++ / libgomp / libgcc_s / libruby por si las
# de la consola son mas antiguas. La libc SI es la de la consola (a proposito).
# Se pasa inline a ./mkxp-z (no exportado) para que gptokeyb (64-bit) y
# pm_finish no hereden librerias ARMv7.

# Doble buffer: quita un fotograma de retardo a cambio de algo de rendimiento.
# Desactivado porque ahora el problema es la fluidez, no la latencia.
# export SDL_VIDEO_DOUBLE_BUFFER=1

# Diagnostico SOLO si existe "debug.txt" en esta carpeta: log detallado de SDL
# y muestreo de temperatura/CPU/memoria. Dejarlo activado siempre significa
# escribir en la microSD en cada fotograma, y eso ya ralentiza de por si.
if [ -f "$DIR/debug.txt" ]; then
    export MKXPZ_SDL_DEBUG=1
fi

# --- Lanzamiento -----------------------------------------------------------
{
    echo "=== inicio: $(date '+%Y-%m-%d %H:%M:%S') ==="
    echo "=== PortMaster: loaded=$PM_LOADED  cf=${controlfolder:-none}  cfw=${CFW_NAME:-?}  gptokeyb=${GPTOKEYB:-none} ==="
} > "$LOG"

# Hotkey de salida nativo de PortMaster (modo kill-only, sin -c para no
# interferir con el mando SDL del motor): soporta SELECT+START y FN+START.
if [ "$PM_LOADED" = "1" ] && [ -n "$GPTOKEYB" ]; then
    $ESUDO killall -9 gptokeyb gptokeyb2 2>/dev/null || true
    $GPTOKEYB "mkxp-z" &
    type pm_platform_helper >/dev/null 2>&1 && pm_platform_helper "$DIR/mkxp-z"
fi

LD_LIBRARY_PATH="$DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
SDL_VIDEODRIVER=kmsdrm \
./mkxp-z >> "$LOG" 2>&1 &
GAME_PID=$!

if [ -f "$DIR/debug.txt" ]; then
    sample_perf "$GAME_PID" &
    PERF_PID=$!
fi

# Respaldo independiente de PortMaster: exitwatch lee /dev/input/event* en
# solo lectura para SELECT+START en consolas sin PortMaster.
if [ -x "$DIR/exitwatch" ]; then
    $SYS_SUDO "$DIR/exitwatch" "$GAME_PID" &
    WATCH_PID=$!
fi

wait "$GAME_PID"
[ -n "$WATCH_PID" ] && $SYS_SUDO kill "$WATCH_PID" 2>/dev/null || true
[ -n "$PERF_PID" ]  && kill "$PERF_PID" 2>/dev/null || true

# Red de seguridad: SOLO si el motor aborto por no encontrar tarjeta de sonido,
# reintenta una vez con la salida de audio nula.
if grep -qF "Could not detect an available audio device" "$LOG"; then
    echo "--- reintentando sin audio (ALSOFT_DRIVERS=null) ---" >> "$LOG"
    ALSOFT_DRIVERS=null \
    LD_LIBRARY_PATH="$DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    SDL_VIDEODRIVER=kmsdrm \
    ./mkxp-z >> "$LOG" 2>&1
fi
