#!/usr/bin/env bash
# =============================================================================
# PolarisOS — prueba de humo: arranca la ISO en QEMU sin pantalla y comprueba
# que el sistema llega al escritorio. Guarda una captura y el registro.
#
# Uso:   scripts/prueba-humo.sh [ISO]
#        (sin argumento usa la ISO amd64 más reciente de salida/)
#
# Variables:  RAM=2048  TIEMPO_MAX=900 (segundos)  SALIDA=salida/prueba-humo
# Requiere:   qemu-system-x86 y xorriso; ImageMagick (opcional) para el PNG.
#
# El kernel se arranca directamente (sin el menú GRUB) con console=ttyS0 para
# poder leer los mensajes de systemd por el puerto serie.
# =============================================================================
set -euo pipefail

RAIZ="$(cd "$(dirname "$0")/.." && pwd)"
ISO="${1:-$(find "$RAIZ/salida" -maxdepth 1 -name '*-amd64.iso' -printf '%T@ %p\n' 2>/dev/null \
	| sort -rn | head -n 1 | cut -d' ' -f2-)}"
RAM="${RAM:-2048}"
TIEMPO_MAX="${TIEMPO_MAX:-900}"
SALIDA="$(realpath -m "${SALIDA:-$RAIZ/salida/prueba-humo}")"

error() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }
[[ -n "$ISO" && -f "$ISO" ]] || error "No encontré la ISO (pásala como argumento)."
command -v qemu-system-x86_64 >/dev/null || error "Falta qemu-system-x86"
command -v xorriso >/dev/null || error "Falta xorriso"

TMP="$(mktemp -d)"
mkdir -p "$SALIDA"
SERIE="$SALIDA/serie.log"
: > "$SERIE"

limpiar() {
	if [[ -f "$TMP/qemu.pid" ]]; then
		kill "$(cat "$TMP/qemu.pid")" 2>/dev/null || true
	fi
	rm -rf "$TMP"
}
trap limpiar EXIT

# live-build puede nombrar el kernel /live/vmlinuz o /live/vmlinuz-<versión>
# (y lo mismo el initrd), así que se buscan los archivos reales por patrón.
buscar_en_iso() {
	xorriso -indev "$ISO" -find /live -type f -name "$1" 2>/dev/null \
		| sed -n "s/^'\(.*\)'$/\1/p" | sort -V | tail -n 1
}

echo "Extrayendo el kernel y el initrd de $(basename "$ISO")..."
KERNEL_ISO="$(buscar_en_iso 'vmlinuz*')"
INITRD_ISO="$(buscar_en_iso 'initrd*')"
if [[ -z "$KERNEL_ISO" || -z "$INITRD_ISO" ]]; then
	echo "Contenido de /live en la ISO:" >&2
	xorriso -indev "$ISO" -ls /live >&2 2>/dev/null || true
	error "No encontré el kernel o el initrd en /live de la ISO"
fi
echo "  kernel: $KERNEL_ISO"
echo "  initrd: $INITRD_ISO"
xorriso -osirrox on -indev "$ISO" \
	-extract "$KERNEL_ISO" "$TMP/vmlinuz" \
	-extract "$INITRD_ISO" "$TMP/initrd.img" >"$TMP/xorriso.log" 2>&1 \
	|| { cat "$TMP/xorriso.log" >&2; error "No pude extraer el kernel y el initrd de la ISO"; }

PARAMETROS="boot=live components username=polaris user-fullname=PolarisOS hostname=polarisos"
PARAMETROS+=" locales=en_US.UTF-8 keyboard-layouts=us timezone=Etc/UTC"
PARAMETROS+=" console=ttyS0,115200 systemd.show_status=1"

ACELERACION=(-cpu max)
if [[ -w /dev/kvm ]]; then
	ACELERACION=(-enable-kvm -cpu host)
else
	echo "Aviso: sin KVM, la prueba será lenta."
fi

echo "Arrancando PolarisOS con ${RAM} MB de RAM..."
qemu-system-x86_64 -m "$RAM" -smp 2 "${ACELERACION[@]}" \
	-cdrom "$ISO" -kernel "$TMP/vmlinuz" -initrd "$TMP/initrd.img" -append "$PARAMETROS" \
	-vga virtio -display none -nic "user,model=virtio-net-pci" \
	-serial "file:$SERIE" \
	-monitor "unix:$TMP/monitor.sock,server,nowait" \
	-daemonize -pidfile "$TMP/qemu.pid"

# systemd colorea sus mensajes con códigos ANSI ("Started \e[0;1;39mlightdm"),
# así que se quitan antes de buscar.
serie_limpia() { sed 's/\x1b\[[0-9;?]*[A-Za-z]//g' "$SERIE" | tr -d '\r'; }

INICIO=$SECONDS
ESTADO="tiempo agotado"
while (( SECONDS - INICIO < TIEMPO_MAX )); do
	if serie_limpia | grep -q 'Kernel panic'; then
		ESTADO="kernel panic"
		break
	fi
	if serie_limpia | grep -Eq 'Started lightdm\.service|Reached target graphical\.target|^[[:alnum:]-]+ login:'; then
		ESTADO="ok"
		break
	fi
	sleep 5
done
DURACION=$(( SECONDS - INICIO ))

if [[ "$ESTADO" == "ok" ]]; then
	echo "El sistema arrancó en ${DURACION} s. Esperando el escritorio para la captura..."
	sleep 90
	python3 - "$TMP/monitor.sock" "$TMP/pantalla.ppm" <<'EOF'
import socket, sys, time
sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
sock.connect(sys.argv[1])
time.sleep(0.5)
sock.sendall(f"screendump {sys.argv[2]}\n".encode())
time.sleep(3)
sock.close()
EOF
	if [[ -f "$TMP/pantalla.ppm" ]]; then
		if command -v convert >/dev/null; then
			convert "$TMP/pantalla.ppm" "$SALIDA/escritorio.png"
			# Una pantalla negra o de un solo color tiene desviación casi 0.
			VARIACION="$(convert "$TMP/pantalla.ppm" -colorspace Gray -format '%[fx:standard_deviation]' info:)"
			echo "Variación de la captura: ${VARIACION}"
			if ! awk -v v="$VARIACION" 'BEGIN { exit !(v > 0.02) }'; then
				ESTADO="pantalla vacía"
			fi
		else
			cp "$TMP/pantalla.ppm" "$SALIDA/escritorio.ppm"
		fi
	fi
fi

{
	echo "ISO:       $(basename "$ISO")"
	echo "RAM:       ${RAM} MB"
	echo "Resultado: ${ESTADO}"
	echo "Tiempo:    ${DURACION} s hasta el inicio de sesión"
	echo "Errores de systemd en el arranque:"
	serie_limpia | grep -E '\[FAILED\]' | sed 's/^/  /' || echo "  ninguno"
} | tee "$SALIDA/resumen.txt"

if [[ "$ESTADO" != "ok" ]]; then
	echo "Últimas líneas del puerto serie ($(wc -l < "$SERIE") en total):" >&2
	tail -n 80 "$SERIE" | sed 's/^/  | /' >&2
	error "La prueba de humo falló: ${ESTADO}. Revisa $SERIE"
fi
echo "Prueba de humo superada. Captura: $SALIDA/escritorio.*"
