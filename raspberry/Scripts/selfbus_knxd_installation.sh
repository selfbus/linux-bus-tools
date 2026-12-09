#!/usr/bin/env bash
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# selfbus_knxd_setup.sh: knxd für den Selfbus FT1.2- bzw. TPUART-HAT auf dem Raspberry Pi einrichten und bedienen.
#
# Zielsystem: Raspberry Pi OS Bookworm oder Trixie (Lite empfohlen), Raspberry Pi 3, 4 und 5.
#
# Aufruf:
#   sudo ./selfbus_knxd_setup.sh                Menü (whiptail)
#   sudo ./selfbus_knxd_setup.sh --probelauf    Menü, zeigt aber nur, was geändert würde
#   sudo ./selfbus_knxd_setup.sh --auto [Optionen]
#                                               alles ohne Rückfragen
#   Optionen für --auto:
#     --treiber ft12|ft12cemi|tpuarts   (Standard ft12)
#     --adresse 1.1.250                 eigene physikalische Adresse von knxd
#     --clients 1.1.251:8               Adressbereich für Tunnel-Clients (ETS)
#     --routing                         Multicast-Routing (-R) einschalten
#     --kein-upgrade  --keine-zeitzone
#     --neustart                        neu starten, falls die UART geändert wurde
#
# History
# 2018-01-07    v1.00: Erste Version für Raspbian Stretch/Jessie.
# 2018-01-09    v1.01: Anpassung RPi 3, Fehlerkorrekturen.
# 2018-01-18    v1.02: stabiles knxd-Repository.
# 2022-11-19    v2.00: Überarbeitung: knxd-Branch debian, Erkennung mehrerer RPi-Generationen,
#                      TPUART und FT1.2.
# 2026-12-04    v3.00: Neufassung für Bookworm/Trixie und Raspberry Pi 5:
#                      knxd aus dem Debian-Paket statt Eigenbau, /boot/firmware,
#                      RP1-UART0 (dtparam=uart0=on), udev-Regel über KERNEL,
#                      kein fester Benutzer, Menüoberfläche (whiptail), Probelauf,
#                      Backups mit Wiederherstellung, Status, Busmonitor,
#                      knxd bedienen (Start, Stopp, Autostart, Log),
#                      Konfiguration ändern mit Übernahme und Restart,
#                      Neustart-Hinweis nur nach tatsächlicher UART-Änderung.
# 2026-12-07    v3.01: KNXD_OPTS robuster zerlegen: Werte mit "-" nie als Argument nehmen,
#                      Treiber ohne -b erkennen, Werte von -f/-t erhalten (stehen vor -b),
#                      Korrekturen anzeigen, Konfiguration vor dem Schreiben prüfen.

set -Eeuo pipefail

VERSION="3.01"
TITLE="Selfbus knxd-Setup v${VERSION}"
LOG="/var/log/selfbus-knxd-setup.log"
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_ROOT="/var/backups/selfbus-knxd"
BACKUP_DIR="${BACKUP_ROOT}/${STAMP}"
UDEV_RULE="/etc/udev/rules.d/70-selfbus-knxd.rules"
KNXD_CONF="/etc/knxd.conf"
UART_DEV="ttyAMA0"
KNX_LINK="ttyKNX1"
MARK_BEGIN="# >>> selfbus-knxd (von selfbus_knxd_setup.sh verwaltet)"
MARK_END="# <<< selfbus-knxd"
# Liegt in /run (tmpfs) und verschwindet daher beim nächsten Neustart von selbst
REBOOT_FLAG="/run/selfbus-knxd-neustart-noetig"
TRACE_OPTS="-f9 -t1023"

# Einstellungen (Menü oder Kommandozeile)
DRYRUN=0
AUTO=0
DRIVER="ft12"
DEVICE="/dev/${KNX_LINK}"
ADDR="1.1.250"
CLIENTS="1.1.251:8"
ROUTING=0
TRACE=0
TRACE_ARGS=""
EXTRA=""
PARSE_HAVE_B=0
PARSE_WARN=""
DO_UPGRADE=1
SET_TZ=1
TZ_NAME="Europe/Berlin"
DO_REBOOT=0

# Zustand dieses Laufs
APPLY_CHANGED=0
REBOOT_PENDING_RUN=0
TMPFILES=()

# ---------------------------------------------------------------------------
# Hilfsfunktionen
# ---------------------------------------------------------------------------

cleanup() {
    local f
    for f in "${TMPFILES[@]+"${TMPFILES[@]}"}"; do
        rm -f -- "$f"
    done
}
trap cleanup EXIT

mktemp_tracked() {
    local f
    f="$(mktemp)"
    TMPFILES+=("$f")
    printf '%s' "$f"
}

log() {
    printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG"
}

say() {
    # Fortschrittsausgabe im Terminal und im Protokoll
    printf '\n\033[1;32m==>\033[0m \033[1m%s\033[0m\n' "$*"
    log "==> $*"
}

warn() {
    printf '\033[1;33m[Warnung]\033[0m %s\n' "$*"
    log "WARNUNG: $*"
}

die() {
    printf '\033[1;31m[Fehler]\033[0m %s\n' "$*" >&2
    log "FEHLER: $*"
    if [ "$AUTO" -eq 0 ] && command -v whiptail >/dev/null 2>&1; then
        whiptail --title "$TITLE" --msgbox "Fehler:\n\n$*\n\nDetails: $LOG" 14 72 || true
    fi
    exit 1
}

on_error() {
    local line="$1" cmd="$2"
    die "Befehl fehlgeschlagen (Zeile ${line}): ${cmd}"
}
trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR

# Führt einen ändernden Befehl aus; im Probelauf nur Anzeige
run() {
    if [ "$DRYRUN" -eq 1 ]; then
        printf '   \033[36m[Probelauf]\033[0m %s\n' "$*"
        log "[Probelauf] $*"
        return 0
    fi
    log "+ $*"
    "$@" 2>&1 | tee -a "$LOG"
    return "${PIPESTATUS[0]}"
}

# Sichert eine Datei einmal je Lauf mit vollem Pfad unter BACKUP_DIR
backup_file() {
    local f="$1"
    [ -e "$f" ] || return 0
    if [ -e "${BACKUP_DIR}${f}" ]; then
        return 0
    fi
    if [ "$DRYRUN" -eq 1 ]; then
        printf '   \033[36m[Probelauf]\033[0m Sicherung %s -> %s\n' "$f" "$BACKUP_DIR"
        return 0
    fi
    mkdir -p "$BACKUP_DIR"
    cp -a --parents "$f" "$BACKUP_DIR/"
    log "Sicherung: $f -> ${BACKUP_DIR}${f}"
}

# Übernimmt eine neu erzeugte Fassung (tmp) nach Ziel und zeigt den Unterschied.
# APPLY_CHANGED=1, wenn sich der Inhalt ändert (im Probelauf: ändern würde).
apply_file() {
    local target="$1" newfile="$2"
    APPLY_CHANGED=0
    if [ -e "$target" ] && cmp -s "$target" "$newfile"; then
        printf '   %s ist bereits aktuell.\n' "$target"
        return 0
    fi
    APPLY_CHANGED=1
    printf '   Änderung an %s:\n' "$target"
    diff -u "${target}" "$newfile" 2>/dev/null | sed -n '3,$p' | sed 's/^/      /' || true
    if [ "$DRYRUN" -eq 1 ]; then
        printf '   \033[36m[Probelauf]\033[0m %s wird nicht geschrieben.\n' "$target"
        return 0
    fi
    backup_file "$target"
    if [ -e "$target" ]; then
        # Inhalt ersetzen, Rechte und Eigentümer der Zieldatei behalten
        cat "$newfile" >"$target"
    else
        install -m 0644 "$newfile" "$target"
    fi
    log "geschrieben: $target"
}

trim() {
    local v="$1"
    v="${v#"${v%%[![:space:]]*}"}"
    v="${v%"${v##*[![:space:]]}"}"
    printf '%s' "$v"
}

onoff() {
    if [ "$1" -eq 1 ]; then printf 'ein'; else printf 'aus'; fi
}

valid_addr() {
    # physikalische Adresse b.l.g mit 0-15 / 0-15 / 0-255
    local a="$1" b l g
    [[ "$a" =~ ^([0-9]{1,2})\.([0-9]{1,2})\.([0-9]{1,3})$ ]] || return 1
    b="${BASH_REMATCH[1]}"; l="${BASH_REMATCH[2]}"; g="${BASH_REMATCH[3]}"
    [ "$b" -le 15 ] && [ "$l" -le 15 ] && [ "$g" -le 255 ]
}

valid_clients() {
    local c="$1" n
    [[ "$c" =~ ^([0-9.]+):([0-9]{1,3})$ ]] || return 1
    n="${BASH_REMATCH[2]}"
    valid_addr "${BASH_REMATCH[1]}" && [ "$n" -ge 1 ] && [ "$n" -le 255 ]
}

# ---------------------------------------------------------------------------
# Neustart-Verwaltung
# ---------------------------------------------------------------------------

mark_reboot() {
    REBOOT_PENDING_RUN=1
    if [ "$DRYRUN" -eq 0 ]; then
        : >"$REBOOT_FLAG"
        log "Neustart nötig (UART-Einstellung geändert)"
    fi
}

reboot_needed() {
    if [ -e "$REBOOT_FLAG" ] || [ "$REBOOT_PENDING_RUN" -eq 1 ]; then
        return 0
    fi
    return 1
}

do_reboot() {
    log "Neustart"
    clear
    systemctl reboot
    exit 0
}

# Nach Assistent, Einzelschritt oder Wiederherstellung: nur fragen, wenn nötig
offer_reboot_if_needed() {
    reboot_needed || return 0
    if [ "$DRYRUN" -eq 1 ]; then
        wt --title "Neustart" --msgbox "Probelauf: Ein echter Lauf würde die UART-Einstellungen ändern.\nDanach wäre ein Neustart nötig." 10 70 || true
        return 0
    fi
    if wt --title "Neustart nötig" --yesno "Die UART-Einstellungen (config.txt bzw. cmdline.txt) wurden geändert.\nSie werden erst nach einem Neustart aktiv; knxd kann bis dahin nicht auf den Bus zugreifen.\n\nJetzt neu starten?" 13 74; then
        do_reboot
    fi
}

# Menüpunkt Neustart: immer möglich, Hinweis je nach Lage
menu_reboot() {
    if [ "$DRYRUN" -eq 1 ]; then
        wt --title "Neustart" --msgbox "Im Probelauf wird nicht neu gestartet." 8 60 || true
        return 0
    fi
    if reboot_needed; then
        offer_reboot_if_needed
    elif wt --title "Neustart" --defaultno --yesno "Derzeit ist kein Neustart nötig.\n\nTrotzdem neu starten?" 10 60; then
        do_reboot
    fi
}

# ---------------------------------------------------------------------------
# KNXD_OPTS lesen, zerlegen und zusammensetzen
# ---------------------------------------------------------------------------

# Baut KNXD_OPTS aus den Einzelwerten.
# -D Discovery, -T Tunneling, -S KNXnet/IP-Server, -R Routing (Multicast).
# -u/-i nicht setzen: das erledigen knxd.socket und knxd-net.socket.
# Weitere Optionen (EXTRA) und die Log-Optionen (-f/-t) stehen direkt vor -b,
# weil knxd sie auf das folgende -b anwendet (Filter wie -B, Trace der Schnittstelle).
knxd_opts() {
    local s="-e ${ADDR} -E ${CLIENTS} -D -T"
    if [ "$ROUTING" -eq 1 ]; then s+=" -R"; fi
    s+=" -S"
    if [ -n "$EXTRA" ]; then s+=" ${EXTRA}"; fi
    if [ "$TRACE" -eq 1 ]; then s+=" ${TRACE_ARGS:-$TRACE_OPTS}"; fi
    s+=" -b ${DRIVER}:${DEVICE}"
    printf '%s' "$s"
}

set_layer2() {
    local val="$1"
    if [ "$PARSE_HAVE_B" -eq 1 ]; then
        EXTRA+=" -b ${val}"
        return 0
    fi
    PARSE_HAVE_B=1
    DRIVER="${val%%:*}"
    if [ "$val" = "$DRIVER" ]; then
        DEVICE=""
    else
        DEVICE="${val#*:}"
    fi
}

parse_warn() { PARSE_WARN+="\n - $1"; }

# Zerlegt einen KNXD_OPTS-Text in die Einzelwerte. Unbekanntes landet in EXTRA.
# Robust gegen Handeingaben: Ein Wert, der mit "-" beginnt, wird nie als Argument
# der vorigen Option genommen (z. B. "-b -f 9 ... ft12:/dev/x"). Steht der Treiber
# ohne -b in der Zeile, wird er erkannt. Was korrigiert wurde, steht in PARSE_WARN.
parse_opts() {
    local s="$1" tok nxt i n drv_open=0
    local -a t=()
    TRACE=0; TRACE_ARGS=""; ROUTING=0; EXTRA=""; PARSE_HAVE_B=0; PARSE_WARN=""
    read -r -a t <<<"$s" || true
    n="${#t[@]}"
    i=0
    while [ "$i" -lt "$n" ]; do
        tok="${t[$i]}"
        nxt="${t[$((i + 1))]:-}"
        # nxt nur als Wert nehmen, wenn es keine Option ist
        if [[ "$nxt" == -* ]]; then nxt=""; fi
        case "$tok" in
            -e|-E|-b|--layer2|-f|-t)
                if [ -n "$nxt" ]; then i=$((i + 1)); fi
                case "$tok" in
                    -e)  if [ -n "$nxt" ]; then ADDR="$nxt"; else parse_warn "nach -e fehlt die Adresse, bisheriger Wert bleibt"; fi ;;
                    -E)  if [ -n "$nxt" ]; then CLIENTS="$nxt"; else parse_warn "nach -E fehlt der Adressbereich, bisheriger Wert bleibt"; fi ;;
                    -b|--layer2)
                         if [ -n "$nxt" ]; then set_layer2 "$nxt"
                         else drv_open=1; parse_warn "nach -b fehlt der Treiber"; fi ;;
                    -f|-t)
                         if [ -n "$nxt" ]; then TRACE_ARGS+=" ${tok} ${nxt}"
                         else parse_warn "nach ${tok} fehlt der Wert (entfernt)"; fi ;;
                esac
                ;;
            -e*)              ADDR="${tok#-e}" ;;
            --eibaddr=*)      ADDR="${tok#*=}" ;;
            -E*)              CLIENTS="${tok#-E}" ;;
            --client-addrs=*) CLIENTS="${tok#*=}" ;;
            -b*)              set_layer2 "${tok#-b}" ;;
            --layer2=*)       set_layer2 "${tok#*=}" ;;
            -f*|-t*|--trace=*|--error=*) TRACE_ARGS+=" ${tok}" ;;
            --Routing)        ROUTING=1 ;;
            --Discovery|--Tunnelling|--Server) ;;
            -[DTRS]*)
                if [[ "$tok" =~ ^-[DTRS]+$ ]]; then
                    if [[ "$tok" == *R* ]]; then ROUTING=1; fi
                else
                    EXTRA+=" ${tok}"
                fi
                ;;
            *)
                # Treiber ohne (wirksames) -b, z. B. "ft12cemi:/dev/ttyKNX1"
                if [ "$PARSE_HAVE_B" -eq 0 ] && { [ "$drv_open" -eq 1 ] || { [[ "$tok" == *:* ]] && is_our_driver "${tok%%:*}"; }; }; then
                    set_layer2 "$tok"
                    if [ "$drv_open" -eq 1 ]; then
                        parse_warn "Treiber \"${tok}\" stand nicht direkt hinter -b"
                    else
                        parse_warn "Treiber \"${tok}\" stand ohne -b in der Zeile"
                    fi
                    drv_open=0
                else
                    EXTRA+=" ${tok}"
                fi
                ;;
        esac
        i=$((i + 1))
    done
    EXTRA="$(trim "$EXTRA")"
    TRACE_ARGS="$(trim "$TRACE_ARGS")"
    if [ -n "$TRACE_ARGS" ]; then TRACE=1; fi
    if [ "$PARSE_HAVE_B" -eq 0 ]; then
        parse_warn "kein Treiber (-b) gefunden, bisheriger Wert bleibt"
    fi
}

# Prüft die Einzelwerte vor dem Schreiben. Gibt Fehler zeilenweise aus; leer = in Ordnung.
config_errors() {
    local opts
    opts="$(knxd_opts)"
    if [ -z "$DRIVER" ]; then printf ' - kein Treiber gesetzt\n'; fi
    if is_our_driver "$DRIVER" && [ -z "$DEVICE" ]; then printf ' - kein Gerät für %s gesetzt\n' "$DRIVER"; fi
    if ! valid_addr "$ADDR"; then printf ' - knxd-Adresse "%s" ungültig\n' "$ADDR"; fi
    if ! valid_clients "$CLIENTS"; then printf ' - Client-Adressen "%s" ungültig\n' "$CLIENTS"; fi
    if [[ "$opts" == *[\"\'\\\$\`]* ]]; then printf ' - Anführungszeichen, \\, $ und ` sind nicht erlaubt\n'; fi
    if [[ " ${EXTRA} " =~ \ -(u|i|-listen-local|-listen-tcp)(\ |=) ]]; then
        printf ' - -u/-i nicht eintragen, das machen die systemd-Sockets\n'
    fi
    return 0
}

# Zeigt PARSE_WARN, falls vorhanden; Rückgabe 0 immer
show_parse_warn() {
    local was="$1"
    [ -n "$PARSE_WARN" ] || return 0
    wt --title "Eingabe korrigiert" --msgbox "${was} war nicht ganz korrekt:${PARSE_WARN}\n\nSo wird sie verstanden:\n$(knxd_opts)\n\nBitte prüfen; geschrieben wird erst mit \"Übernehmen\"." 18 "$WT_W" || true
}

# KNXD_OPTS aus /etc/knxd.conf (leer, wenn nicht vorhanden)
read_conf_opts() {
    [ -f "$KNXD_CONF" ] || return 0
    grep -E '^[[:space:]]*KNXD_OPTS=' "$KNXD_CONF" | tail -n 1 \
        | sed -E 's/[[:space:]]+(#.*)?$//; s/^[[:space:]]*KNXD_OPTS=//; s/^"(.*)"$/\1/; s/^'"'"'(.*)'"'"'$/\1/' || true
}

is_our_driver() {
    case "$1" in ft12|ft12cemi|tpuarts) return 0 ;; esac
    return 1
}

# Werte aus knxd.conf übernehmen, aber nur, wenn sie schon für einen HAT eingerichtet ist
# (nicht die Paketvorgabe "-b ip:"). Rückgabe 0 = übernommen.
prefill_from_conf() {
    local cur sv_drv sv_dev sv_addr sv_cli sv_r sv_t sv_ta sv_x
    cur="$(read_conf_opts)"
    [ -n "$cur" ] || return 1
    sv_drv="$DRIVER"; sv_dev="$DEVICE"; sv_addr="$ADDR"; sv_cli="$CLIENTS"
    sv_r="$ROUTING"; sv_t="$TRACE"; sv_ta="$TRACE_ARGS"; sv_x="$EXTRA"
    parse_opts "$cur"
    if is_our_driver "$DRIVER"; then
        return 0
    fi
    DRIVER="$sv_drv"; DEVICE="$sv_dev"; ADDR="$sv_addr"; CLIENTS="$sv_cli"
    ROUTING="$sv_r"; TRACE="$sv_t"; TRACE_ARGS="$sv_ta"; EXTRA="$sv_x"; PARSE_WARN=""
    return 1
}

# ---------------------------------------------------------------------------
# Terminal und whiptail
# ---------------------------------------------------------------------------

# Logo aus v2.00; nur im Terminal, ab 80 Spalten (whiptail würde Backslashes umdeuten)
banner() {
    local cols
    cols="$(tput cols 2>/dev/null || echo 80)"
    if [ "$cols" -lt 80 ]; then
        printf '\n  Selfbus RPi HAT Installer  (%s)\n\n' "$TITLE"
        return 0
    fi
    cat <<'EOF'

                _____      ________
  __/|___/|_   / ___/___  / / __/ /_  __  _______   __/|___/|_
 |    /    /   \__ \/ _ \/ / /_/ __ \/ / / / ___/  |    /    /
/_ __/_ __|   ___/ /  __/ / __/ /_/ / /_/ (__  )  /_ __/_ __|
 |/   |/     /____/\___/_/_/ /_.___/\__,_/____/    |/   |/

    ____  ____  _    __  _____  ______   ____           __        ____
   / __ \/ __ \(_)  / / / /   |/_  __/  /  _/___  _____/ /_____ _/ / /__  _____
  / /_/ / /_/ / /  / /_/ / /| | / /     / // __ \/ ___/ __/ __ `/ / / _ \/ ___/
 / _, _/ ____/ /  / __  / ___ |/ /    _/ // / / (__  ) /_/ /_/ / / /  __/ /
/_/ |_/_/   /_/  /_/ /_/_/  |_/_/    /___/_/ /_/____/\__/\__,_/_/_/\___/_/

EOF
    printf '  %s\n\n' "$TITLE"
}

pause() {
    [ "$AUTO" -eq 1 ] && return 0
    printf '\n'
    read -r -p "Weiter mit Enter ..." _ || true
}

# whiptail-Größe an das Terminal anpassen
wt_size() {
    local lines cols
    lines="$(tput lines 2>/dev/null || echo 24)"
    cols="$(tput cols 2>/dev/null || echo 80)"
    WT_H=$(( lines - 4 )); [ "$WT_H" -gt 30 ] && WT_H=30; [ "$WT_H" -lt 18 ] && WT_H=18
    WT_W=$(( cols - 8 ));  [ "$WT_W" -gt 90 ] && WT_W=90; [ "$WT_W" -lt 60 ] && WT_W=60
    WT_L=$(( WT_H - 9 ))
    return 0
}

wt() {
    local bt="$TITLE   |   ${MODEL:-?}   |   ${OS_PRETTY:-?}"
    if [ "$DRYRUN" -eq 1 ]; then bt+="   |   PROBELAUF"; fi
    whiptail --backtitle "$bt" "$@"
}

# Eingabefeld, das auch Werte mit führendem "-" verträgt
# (whiptail hält ein Argument mit "-" am Anfang sonst für eine Option und bricht ab).
# Gibt den getrimmten Wert aus; Rückgabe 1 bei Abbruch.
wt_input() {
    local title="$1" text="$2" init="$3" h="${4:-14}" v
    v="$(wt --title "$title" --inputbox "$text" "$h" "$WT_W" " ${init}" 3>&1 1>&2 2>&3)" || return 1
    trim "$v"
}

# Befehl im Terminal laufen lassen, bis Strg+C gedrückt wird; danach zurück ins Menü
run_until_ctrl_c() {
    clear
    say "$1 (beenden mit Strg+C)"
    shift
    trap ':' INT
    "$@" || true
    trap - INT
    pause
}

# ---------------------------------------------------------------------------
# Systemerkennung
# ---------------------------------------------------------------------------

detect_system() {
    MODEL="$(cat /proc/device-tree/model 2>/dev/null | tr -d '\0' || echo 'unbekannt')"
    [ -n "$MODEL" ] || MODEL="unbekannt"
    case "$MODEL" in
        *"Raspberry Pi 5"*|*"Compute Module 5"*|*"Raspberry Pi 500"*) PIGEN=5 ;;
        *"Raspberry Pi 4"*|*"Compute Module 4"*|*"Raspberry Pi 400"*) PIGEN=4 ;;
        *"Zero 2"*|*"Raspberry Pi 3"*|*"Compute Module 3"*)           PIGEN=3 ;;
        *"Zero W"*)                                                    PIGEN=3 ;;
        *"Raspberry Pi"*)                                              PIGEN=1 ;;
        *)                                                             PIGEN=0 ;;
    esac
    # Modelle mit Bluetooth auf der PL011-UART (GPIO14/15 nur nach disable-bt frei)
    NEED_DISABLE_BT=0
    if [ "$PIGEN" -eq 3 ] || [ "$PIGEN" -eq 4 ]; then
        NEED_DISABLE_BT=1
    fi

    if [ -f /boot/firmware/config.txt ]; then
        BOOTDIR="/boot/firmware"
    else
        BOOTDIR="/boot"
    fi
    CONFIG_TXT="${BOOTDIR}/config.txt"
    CMDLINE_TXT="${BOOTDIR}/cmdline.txt"

    OS_PRETTY="unbekannt"; OS_CODENAME=""
    if [ -r /etc/os-release ]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        OS_PRETTY="${PRETTY_NAME:-unbekannt}"
        OS_CODENAME="${VERSION_CODENAME:-}"
    fi
}

check_preconditions() {
    [ "$(id -u)" -eq 0 ] || { echo "Bitte mit sudo ausführen: sudo $0"; exit 1; }
    touch "$LOG" 2>/dev/null || LOG="/tmp/selfbus-knxd-setup.log"
    log "---- Start v${VERSION}, Modell '${MODEL}', OS '${OS_PRETTY}', Probelauf=${DRYRUN}, Auto=${AUTO}"

    if [ "$AUTO" -eq 0 ] && ! command -v whiptail >/dev/null 2>&1; then
        echo "whiptail fehlt, wird installiert ..."
        apt-get update && apt-get install -y whiptail
    fi
    [ -f "$CONFIG_TXT" ] || die "${CONFIG_TXT} nicht gefunden. Ist das ein Raspberry Pi OS?"
    [ -f "$CMDLINE_TXT" ] || die "${CMDLINE_TXT} nicht gefunden."
}

os_warning() {
    case "$OS_CODENAME" in
        bookworm|trixie) ;;
        *) printf 'Achtung: erkannt wurde "%s". Getestet ist das Skript für Bookworm und Trixie.\n' "$OS_PRETTY" ;;
    esac
    if [ "$PIGEN" -eq 0 ]; then
        printf 'Achtung: kein Raspberry Pi erkannt (%s).\n' "$MODEL"
    fi
    return 0
}

knxd_installed() {
    dpkg-query -W -f='${Status}' knxd 2>/dev/null | grep -q 'install ok installed'
}

knxd_state_line() {
    local act ena
    if ! knxd_installed; then
        printf 'knxd: nicht installiert'
        return 0
    fi
    act="$(systemctl is-active knxd.service 2>/dev/null || true)"
    ena="$(systemctl is-enabled knxd.service 2>/dev/null || true)"
    case "$act" in
        active) act="läuft" ;;
        inactive) act="gestoppt" ;;
        failed) act="FEHLER" ;;
        activating) act="startet" ;;
    esac
    case "$ena" in
        enabled) ena="an" ;;
        disabled) ena="aus" ;;
    esac
    printf 'knxd: %s   |   Autostart: %s' "$act" "$ena"
}

# ---------------------------------------------------------------------------
# Schritte
# ---------------------------------------------------------------------------

step_packages() {
    say "Pakete: Paketliste aktualisieren und knxd installieren"
    export DEBIAN_FRONTEND=noninteractive
    run apt-get update
    if [ "$DO_UPGRADE" -eq 1 ]; then
        run apt-get -y upgrade
    fi
    if ! apt-cache show knxd >/dev/null 2>&1; then
        die "Das Paket knxd ist in den Paketquellen nicht verfügbar (OS: ${OS_PRETTY}). Bookworm oder Trixie verwenden."
    fi
    # Laufenden knxd vor der Neukonfiguration anhalten (falls schon installiert)
    if knxd_installed; then
        run systemctl stop knxd.service knxd.socket knxd-net.socket || true
    fi
    run apt-get install -y knxd knxd-tools
    if [ "$DRYRUN" -eq 0 ]; then
        printf '   knxd-Version: %s\n' "$(dpkg-query -W -f='${Version}' knxd 2>/dev/null || echo '?')"
    fi
}

step_timezone() {
    [ "$SET_TZ" -eq 1 ] || return 0
    say "Zeitzone auf ${TZ_NAME} stellen"
    run timedatectl set-timezone "$TZ_NAME"
}

step_uart() {
    say "UART an GPIO14/15 freigeben (${CONFIG_TXT}, ${CMDLINE_TXT})"
    local new block uart_changed=0

    # config.txt: eigenen Block entfernen und neu anhängen (wiederholbar)
    block="${MARK_BEGIN}"$'\n'"[all]"$'\n'"enable_uart=1"
    if [ "$PIGEN" -eq 5 ]; then
        block+=$'\n'"# Pi 5: UART0 des RP1 an GPIO14/15 als /dev/ttyAMA0"
        block+=$'\n'"dtparam=uart0=on"
    fi
    if [ "$NEED_DISABLE_BT" -eq 1 ]; then
        block+=$'\n'"# Pi 3/4: Bluetooth abschalten, damit die PL011-UART an GPIO14/15 liegt"
        block+=$'\n'"dtoverlay=disable-bt"
    fi
    block+=$'\n'"${MARK_END}"

    new="$(mktemp_tracked)"
    sed "/^${MARK_BEGIN//\//\\/}\$/,/^${MARK_END//\//\\/}\$/d" "$CONFIG_TXT" >"$new"
    # Leerzeilen am Ende kürzen, dann Block anhängen
    sed -i -e ':a' -e '/^\n*$/{$d;N;ba' -e '}' "$new"
    printf '\n%s\n' "$block" >>"$new"
    apply_file "$CONFIG_TXT" "$new"
    if [ "$APPLY_CHANGED" -eq 1 ]; then uart_changed=1; fi

    # cmdline.txt: serielle Konsole von GPIO14/15 entfernen.
    # Beim Pi 5 zeigt serial0 auf den Debug-Stecker (ttyAMA10); die Konsole dort bleibt.
    new="$(mktemp_tracked)"
    if [ "$PIGEN" -eq 5 ]; then
        sed -E 's/(^| )console=ttyAMA0,[0-9]+//g; s/  +/ /g; s/^ //' "$CMDLINE_TXT" >"$new"
    else
        sed -E 's/(^| )console=(serial0|ttyAMA0|ttyS0),[0-9]+//g; s/  +/ /g; s/^ //' "$CMDLINE_TXT" >"$new"
    fi
    apply_file "$CMDLINE_TXT" "$new"
    if [ "$APPLY_CHANGED" -eq 1 ]; then uart_changed=1; fi

    # Login-Konsole auf der UART sperren (wirkt sofort, kein Neustart nötig)
    if [ "$(systemctl is-enabled serial-getty@${UART_DEV}.service 2>/dev/null || true)" != "masked" ]; then
        run systemctl mask serial-getty@${UART_DEV}.service
    fi
    if [ "$NEED_DISABLE_BT" -eq 1 ] && systemctl list-unit-files hciuart.service >/dev/null 2>&1; then
        if systemctl is-enabled --quiet hciuart.service 2>/dev/null; then
            run systemctl disable --now hciuart.service || true
        fi
    fi

    if [ "$uart_changed" -eq 1 ]; then
        mark_reboot
        printf '   UART-Einstellungen geändert: Neustart nötig.\n'
    else
        printf '   UART-Einstellungen unverändert: kein Neustart nötig.\n'
    fi
}

step_udev() {
    say "udev-Regel: /dev/${KNX_LINK} -> /dev/${UART_DEV}"
    local new old
    new="$(mktemp_tracked)"
    cat >"$new" <<EOF
# Von selfbus_knxd_setup.sh angelegt.
# Stabiler Name für die HAT-UART an GPIO14/15 (Pi 3/4: PL011, Pi 5: RP1 UART0, beide /dev/${UART_DEV}).
ACTION=="add", SUBSYSTEM=="tty", KERNEL=="${UART_DEV}", SYMLINK+="${KNX_LINK}", OWNER="knxd", GROUP="dialout", MODE="0660"
EOF
    apply_file "$UDEV_RULE" "$new"

    # Regel des alten Skripts (v1.x) hing an KERNELS/ATTRS des alten Modells
    old="/etc/udev/rules.d/70-knxd.rules"
    if [ -f "$old" ] && grep -q "${KNX_LINK}" "$old"; then
        printf '   Alte Regel %s wird gesichert und entfernt.\n' "$old"
        backup_file "$old"
        run rm -f "$old"
    fi

    if id knxd >/dev/null 2>&1; then
        if ! id -nG knxd | grep -qw dialout; then
            run usermod -aG dialout knxd
        fi
    elif [ "$DRYRUN" -eq 0 ]; then
        warn "Benutzer knxd existiert nicht. Wurde das Paket knxd installiert?"
    fi
    run udevadm control --reload-rules
    run udevadm trigger --subsystem-match=tty --action=add
}

# Schreibt KNXD_OPTS in knxd.conf; APPLY_CHANGED zeigt, ob sich etwas geändert hat
write_knxd_conf() {
    local opts new
    opts="$(knxd_opts)"
    new="$(mktemp_tracked)"
    if [ -f "$KNXD_CONF" ]; then
        awk -v o="KNXD_OPTS=\"${opts}\"" '
            /^[[:space:]]*KNXD_OPTS=/ { if (!done) { print o; done=1 }; next }
            { print }
            END { if (!done) print o }
        ' "$KNXD_CONF" >"$new"
    else
        printf 'KNXD_OPTS="%s"\n' "$opts" >"$new"
    fi
    apply_file "$KNXD_CONF" "$new"
}

knxd_start()   { run systemctl start knxd.socket knxd-net.socket knxd.service; }
knxd_restart() { run systemctl restart knxd.service; }
# Die Sockets mit anhalten, sonst startet systemd knxd beim nächsten Zugriff wieder
knxd_stop()    { run systemctl stop knxd.service knxd.socket knxd-net.socket; }

step_knxd_conf() {
    say "knxd konfigurieren (${KNXD_CONF})"
    write_knxd_conf
    if [ "$(systemctl is-enabled knxd.service 2>/dev/null || true)" != "enabled" ]; then
        run systemctl enable knxd.service knxd.socket knxd-net.socket
    fi
    if reboot_needed; then
        printf '   Neustart steht aus: knxd startet danach mit dieser Konfiguration.\n'
    elif [ ! -e "$DEVICE" ] && [ "$DRYRUN" -eq 0 ]; then
        warn "${DEVICE} existiert nicht. knxd wird nicht gestartet, bitte Status und Diagnose prüfen."
    else
        knxd_stop || true
        knxd_start || warn "knxd startet nicht, bitte Log prüfen."
        if [ "$DRYRUN" -eq 0 ]; then
            sleep 2
            printf '   knxd: %s\n' "$(systemctl is-active knxd.service 2>/dev/null || true)"
        fi
    fi
}

run_all_steps() {
    banner
    step_packages
    step_timezone
    step_uart
    step_udev
    step_knxd_conf
    say "Fertig."
    if [ "$DRYRUN" -eq 1 ]; then
        printf '   Probelauf: es wurde nichts geändert.\n'
    else
        printf '   Sicherungen: %s\n   Protokoll:   %s\n' "$BACKUP_DIR" "$LOG"
    fi
    if reboot_needed; then
        printf '   Neustart nötig, danach: sudo %s  ->  "Status und Diagnose"\n' "$0"
    else
        printf '   Kein Neustart nötig.\n'
    fi
}

# ---------------------------------------------------------------------------
# knxd bedienen
# ---------------------------------------------------------------------------

# Kurzer Ergebnisbericht nach Start/Stopp/Neustart
show_knxd_result() {
    local title="$1" f
    if [ "$DRYRUN" -eq 0 ]; then sleep 2; fi
    f="$(mktemp_tracked)"
    {
        printf '%s\n\n' "$(knxd_state_line)"
        systemctl status knxd.service --no-pager -n 15 2>&1 || true
    } >"$f"
    wt_size
    wt --title "$title" --scrolltext --textbox "$f" "$WT_H" "$WT_W" || true
}

knxd_guard_reboot() {
    reboot_needed || return 0
    wt --title "Neustart steht aus" --defaultno --yesno "Die UART-Einstellungen wurden geändert, der Neustart steht noch aus.\nknxd kann die Schnittstelle vorher nicht nutzen.\n\nTrotzdem fortfahren?" 12 72
}

show_knxd_log() {
    local f
    f="$(mktemp_tracked)"
    journalctl -u knxd.service -n 300 --no-pager >"$f" 2>&1 || true
    if [ ! -s "$f" ]; then printf '(keine Einträge)\n' >"$f"; fi
    wt_size
    wt --title "knxd-Log (letzte 300 Zeilen, Ende unten)" --scrolltext --textbox "$f" "$WT_H" "$WT_W" || true
}

knxd_menu() {
    local c auto_label
    while :; do
        if ! knxd_installed; then
            wt --title "knxd bedienen" --msgbox "knxd ist noch nicht installiert. Bitte zuerst die Komplettinstallation ausführen." 9 70 || true
            return 0
        fi
        if [ "$(systemctl is-enabled knxd.service 2>/dev/null || true)" = "enabled" ]; then
            auto_label="Autostart ausschalten"
        else
            auto_label="Autostart einschalten"
        fi
        wt_size
        c="$(wt --title "knxd bedienen" --cancel-button "Zurück" --menu "$(knxd_state_line)" "$WT_H" "$WT_W" "$WT_L" \
            "1" "Starten" \
            "2" "Stoppen" \
            "3" "Neu starten" \
            "4" "${auto_label}" \
            "5" "Log anzeigen" \
            "6" "Log live verfolgen" \
            "7" "systemctl status" \
            3>&1 1>&2 2>&3)" || return 0
        case "$c" in
            1) knxd_guard_reboot || continue
               clear; knxd_start || true; show_knxd_result "knxd gestartet" ;;
            2) clear; knxd_stop || true; show_knxd_result "knxd gestoppt" ;;
            3) knxd_guard_reboot || continue
               clear; knxd_restart || true; show_knxd_result "knxd neu gestartet" ;;
            4) clear
               if [ "$auto_label" = "Autostart ausschalten" ]; then
                   run systemctl disable knxd.service knxd.socket knxd-net.socket || true
               else
                   run systemctl enable knxd.service knxd.socket knxd-net.socket || true
               fi
               show_knxd_result "Autostart" ;;
            5) show_knxd_log ;;
            6) run_until_ctrl_c "knxd-Log live" journalctl -u knxd.service -f -n 30 --no-pager ;;
            7) show_knxd_result "systemctl status knxd" ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# Konfiguration ändern
# ---------------------------------------------------------------------------

choose_driver() {
    local v extra=()
    # Fremden Treiber als eigene Zeile anbieten; nie mit "-" am Anfang (whiptail hielte ihn für eine Option)
    if [ -n "$DRIVER" ] && [[ "$DRIVER" != -* ]] && ! is_our_driver "$DRIVER"; then
        extra=("$DRIVER" "aktueller Eintrag" "ON")
    fi
    v="$(wt --title "Schnittstelle" --radiolist "Welcher HAT steckt auf dem Pi?" "$WT_H" "$WT_W" 4 \
        "ft12"     "Selfbus FT1.2-HAT (wie bisheriges Skript)"    "$( [ "$DRIVER" = ft12 ] && echo ON || echo OFF )" \
        "ft12cemi" "FT1.2 mit cEMI (z. B. KBerry, neue Firmware)" "$( [ "$DRIVER" = ft12cemi ] && echo ON || echo OFF )" \
        "tpuarts"  "Selfbus TPUART-HAT (Wiki: Nr. 38)"            "$( [ "$DRIVER" = tpuarts ] && echo ON || echo OFF )" \
        "${extra[@]+"${extra[@]}"}" \
        3>&1 1>&2 2>&3)" || return 1
    DRIVER="$v"
}

ask_addr() {
    local v
    while :; do
        v="$(wt_input "Adresse von knxd" "Physikalische Adresse von knxd selbst.\n\nSie muss auf dem Bus frei sein und sollte in der Linie des HAT liegen.\nIn der ETS am besten als Platzhalter-Gerät eintragen." "$ADDR")" || return 1
        if valid_addr "$v"; then ADDR="$v"; return 0; fi
        wt --msgbox "\"$v\" ist keine gültige Adresse (Bereich.Linie.Gerät, z. B. 1.1.250)." 9 64 || true
    done
}

ask_clients() {
    local v
    while :; do
        v="$(wt_input "Adressen für Clients" "Adressbereich für Tunnel-Verbindungen (ETS, Visualisierung):\nStartadresse:Anzahl, z. B. 1.1.251:8 für 1.1.251 bis 1.1.258.\n\nAuch diese Adressen müssen frei sein." "$CLIENTS")" || return 1
        if valid_clients "$v"; then CLIENTS="$v"; return 0; fi
        wt --msgbox "\"$v\" ist ungültig (Format z. B. 1.1.251:8)." 9 64 || true
    done
}

ask_device() {
    local v
    while :; do
        v="$(wt_input "Gerät" "Serielles Gerät für knxd.\n\nStandard ist /dev/${KNX_LINK} (Link auf /dev/${UART_DEV}, angelegt von der udev-Regel)." "$DEVICE" 12)" || return 1
        if [[ "$v" == /dev/* ]]; then DEVICE="$v"; return 0; fi
        wt --msgbox "Bitte einen Pfad unter /dev angeben." 8 60 || true
    done
}

confirm_routing() {
    wt --title "Routing" --defaultno --yesno "Mit -R leitet knxd Telegramme zwischen TP und IP-Multicast weiter.\n\n\
Gibt es im Netz schon einen KNX-IP-Router an derselben Linie, entsteht eine Schleife.\n\
Für die ETS reicht Tunneling (ohne -R).\n\nRouting einschalten?" 15 "$WT_W"
}

# Neue Konfiguration schreiben und knxd neu starten (bzw. auf Wunsch starten)
apply_config() {
    local act err
    err="$(config_errors)"
    if [ -n "$err" ]; then
        wt --title "Nicht übernommen" --msgbox "Die Konfiguration ist so nicht verwendbar:\n${err}\n\nBitte korrigieren." 14 "$WT_W" || true
        return 1
    fi
    if [ ! -e "$DEVICE" ] && ! reboot_needed; then
        wt --title "Übernehmen" --defaultno --yesno "${DEVICE} existiert nicht.\nknxd wird damit nicht starten.\n\nTrotzdem übernehmen?" 11 64 || return 1
    fi
    clear
    say "Konfiguration übernehmen"
    write_knxd_conf
    if reboot_needed; then
        wt --title "Übernommen" --msgbox "Die Konfiguration ist gespeichert.\n\nDer Neustart wegen der UART-Änderung steht noch aus; knxd startet danach mit der neuen Konfiguration." 11 72 || true
        return 0
    fi
    act="$(systemctl is-active knxd.service 2>/dev/null || true)"
    if [ "$act" = "active" ] || [ "$act" = "activating" ] || [ "$act" = "failed" ]; then
        knxd_restart || true
        show_knxd_result "Übernommen, knxd neu gestartet"
    elif wt --title "Übernommen" --yesno "Die Konfiguration ist gespeichert.\nknxd läuft derzeit nicht.\n\nJetzt starten?" 11 64; then
        knxd_start || true
        show_knxd_result "Übernommen, knxd gestartet"
    fi
    return 0
}

config_menu() {
    local orig norm cur c v note=""
    if ! knxd_installed; then
        wt --title "Konfiguration ändern" --msgbox "knxd ist noch nicht installiert. Bitte zuerst die Komplettinstallation ausführen." 9 70 || true
        return 0
    fi
    orig="$(read_conf_opts)"
    if [ -n "$orig" ] && [[ "$orig" != -* ]]; then
        wt --title "Konfiguration ändern" --msgbox "KNXD_OPTS verweist auf eine ini-Datei (${orig}).\nDieses Menü bearbeitet nur Kommandozeilen-Optionen." 10 74 || true
        return 0
    fi
    wt_size
    parse_opts "$orig"
    norm="$(knxd_opts)"
    if [ -n "$PARSE_WARN" ]; then
        show_parse_warn "Die gespeicherte Zeile in ${KNXD_CONF}"
        note="\nGespeicherte Zeile war fehlerhaft; \"Übernehmen\" schreibt die korrigierte."
    elif [ "$norm" != "$orig" ]; then
        note="\n\"Übernehmen\" schreibt die Optionen in der Standard-Reihenfolge."
    fi
    if [ -n "$DRIVER" ] && ! is_our_driver "$DRIVER"; then
        note+="\nHinweis: Treiber \"${DRIVER}\" ist nicht für den HAT (z. B. Paketvorgabe ip:)."
    fi
    while :; do
        cur="$(knxd_opts)"
        wt_size
        c="$(wt --title "Konfiguration ändern" --cancel-button "Zurück" --menu \
            "Gespeichert: ${orig:-(nichts)}\nNeu:         ${cur}${note}" "$WT_H" "$WT_W" "$WT_L" \
            "1" "Schnittstelle:      ${DRIVER:-(fehlt)}" \
            "2" "Gerät:              ${DEVICE:-(fehlt)}" \
            "3" "knxd-Adresse:       ${ADDR}" \
            "4" "Client-Adressen:    ${CLIENTS}" \
            "5" "Routing (-R):       $(onoff "$ROUTING")" \
            "6" "Ausführliches Log:  $(onoff "$TRACE")$( [ "$TRACE" -eq 1 ] && printf ' (%s)' "${TRACE_ARGS:-$TRACE_OPTS}" )" \
            "7" "Weitere Optionen:   ${EXTRA:-(keine)}" \
            "8" "KNXD_OPTS direkt bearbeiten" \
            "9" "Übernehmen und knxd neu starten" \
            3>&1 1>&2 2>&3)" || c="Z"
        case "$c" in
            1) wt_size; choose_driver || true ;;
            2) ask_device || true ;;
            3) ask_addr || true ;;
            4) ask_clients || true ;;
            5) if [ "$ROUTING" -eq 1 ]; then ROUTING=0
               elif confirm_routing; then ROUTING=1; fi ;;
            6) if [ "$TRACE" -eq 1 ]; then TRACE=0; else TRACE=1; fi ;;
            7) if v="$(wt_input "Weitere Optionen" "Zusätzliche knxd-Optionen, die vor -b stehen (z. B. Filter wie \"-B single\").\nKein -b, -e, -E, -f, -t hier; dafür gibt es eigene Punkte. Leer lassen für keine." "$EXTRA" 13)"; then
                   EXTRA="$v"
               fi ;;
            8) if v="$(wt_input "KNXD_OPTS" "Ganze Zeile bearbeiten. Sie wird danach wieder in die Einzelwerte zerlegt;\n-D -T -S werden immer gesetzt, -u und -i bitte nicht eintragen (systemd-Sockets)." "$cur")"; then
                   parse_opts "$v"
                   show_parse_warn "Die Eingabe"
               fi ;;
            9) if [ "$cur" = "$orig" ]; then
                   wt --title "Übernehmen" --msgbox "Keine Änderung gegenüber der gespeicherten Konfiguration." 8 64 || true
               elif apply_config; then
                   return 0
               fi ;;
            *) if [ "$cur" != "$norm" ]; then
                   wt --title "Zurück" --defaultno --yesno "Die Änderungen sind noch nicht übernommen.\n\nVerwerfen?" 10 60 || continue
               fi
               return 0 ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# Status, Busmonitor, Wiederherstellung, Protokoll
# ---------------------------------------------------------------------------

status_report() {
    local ok="[ OK ]" bad="[ !! ]" r
    printf 'Modell:       %s\n' "$MODEL"
    printf 'System:       %s, Kernel %s\n' "$OS_PRETTY" "$(uname -r)"
    printf 'knxd-Paket:   %s\n' "$(dpkg-query -W -f='${Version}' knxd 2>/dev/null || echo 'nicht installiert')"
    printf '%s\n' "$(knxd_state_line)"
    if reboot_needed; then
        printf 'Neustart:     NÖTIG (UART-Einstellungen geändert)\n'
    else
        printf 'Neustart:     nicht nötig\n'
    fi
    printf '\n--- Prüfungen ---\n'

    if grep -q "^${MARK_BEGIN}" "$CONFIG_TXT"; then r="$ok"; else r="$bad"; fi
    printf '%s UART-Block in %s\n' "$r" "$CONFIG_TXT"
    if grep -Eq 'console=(ttyAMA0)' "$CMDLINE_TXT" || { [ "$PIGEN" -ne 5 ] && grep -Eq 'console=serial0' "$CMDLINE_TXT"; }; then
        r="$bad"; else r="$ok"; fi
    printf '%s keine serielle Konsole auf GPIO14/15\n' "$r"
    if [ -e "/dev/${UART_DEV}" ]; then r="$ok"; else r="$bad"; fi
    printf '%s /dev/%s vorhanden (%s)\n' "$r" "$UART_DEV" "$(udevadm info -q path -n "/dev/${UART_DEV}" 2>/dev/null | sed -n 's|.*/\([^/]*serial\)/.*|\1|p' || true)"
    if [ -L "/dev/${KNX_LINK}" ]; then r="$ok"; else r="$bad"; fi
    printf '%s /dev/%s -> %s\n' "$r" "$KNX_LINK" "$(readlink "/dev/${KNX_LINK}" 2>/dev/null || echo '-')"
    if [ "$(stat -L -c %U "/dev/${KNX_LINK}" 2>/dev/null || true)" = "knxd" ]; then r="$ok"; else r="$bad"; fi
    printf '%s Gerät gehört knxd\n' "$r"
    if systemctl is-active --quiet knxd.service; then r="$ok"; else r="$bad"; fi
    printf '%s knxd.service %s\n' "$r" "$(systemctl is-active knxd.service 2>/dev/null || true)"
    if ss -lun 2>/dev/null | grep -q ':3671 '; then r="$ok"; else r="$bad"; fi
    printf '%s KNXnet/IP-Port 3671/udp offen\n' "$r"

    printf '\n--- %s ---\n' "$KNXD_CONF"
    grep '^KNXD_OPTS=' "$KNXD_CONF" 2>/dev/null || echo '(keine KNXD_OPTS)'
    printf '\n--- UART-Block in %s ---\n' "$CONFIG_TXT"
    sed -n "/^${MARK_BEGIN//\//\\/}\$/,/^${MARK_END//\//\\/}\$/p" "$CONFIG_TXT"
    printf '\n--- %s ---\n' "$CMDLINE_TXT"
    cat "$CMDLINE_TXT"
    printf '\n--- journalctl -u knxd (letzte 25 Zeilen) ---\n'
    journalctl -u knxd.service -n 25 --no-pager 2>/dev/null || true
}

show_status() {
    local f
    f="$(mktemp_tracked)"
    status_report >"$f" 2>&1 || true
    wt_size
    wt --title "Status und Diagnose" --scrolltext --textbox "$f" "$WT_H" "$WT_W" || true
}

bus_monitor() {
    if ! command -v knxtool >/dev/null 2>&1; then
        wt --title "Busmonitor" --msgbox "knxtool fehlt (Paket knxd-tools). Bitte zuerst installieren." 10 60 || true
        return 0
    fi
    if ! systemctl is-active --quiet knxd.service; then
        wt --title "Busmonitor" --msgbox "knxd läuft nicht. Bitte unter \"knxd bedienen\" starten." 10 60 || true
        return 0
    fi
    run_until_ctrl_c "Busmonitor (nur lesen)" knxtool vbusmonitor1 local:/run/knx
}

restore_backup() {
    local dirs=() d items=() choice f uart_restored=0 conf_restored=0
    if [ -d "$BACKUP_ROOT" ]; then
        while IFS= read -r d; do dirs+=("$d"); done < <(ls -1r "$BACKUP_ROOT" 2>/dev/null)
    fi
    if [ "${#dirs[@]}" -eq 0 ]; then
        wt --title "Wiederherstellen" --msgbox "Keine Sicherungen unter ${BACKUP_ROOT} gefunden." 10 60 || true
        return 0
    fi
    for d in "${dirs[@]}"; do
        items+=("$d" "$(cd "${BACKUP_ROOT}/${d}" && find . -type f | sed 's|^\.||' | tr '\n' ' ')")
    done
    wt_size
    choice="$(wt --title "Wiederherstellen" --menu "Welche Sicherung zurückspielen?\n(Dateien werden an ihren Ort zurückkopiert.)" \
        "$WT_H" "$WT_W" "$WT_L" "${items[@]}" 3>&1 1>&2 2>&3)" || return 0
    wt --title "Wiederherstellen" --yesno "Sicherung ${choice} zurückspielen?\n\nDie udev-Regel ${UDEV_RULE} wird zusätzlich entfernt, falls sie nicht Teil der Sicherung ist." 12 70 || return 0
    clear
    say "Sicherung ${choice} zurückspielen"
    while IFS= read -r f; do
        f="${f#.}"
        if [ -e "$f" ] && cmp -s "${BACKUP_ROOT}/${choice}${f}" "$f"; then
            printf '   %s ist bereits gleich.\n' "$f"
            continue
        fi
        run cp -a "${BACKUP_ROOT}/${choice}${f}" "$f"
        case "$f" in
            "$CONFIG_TXT"|"$CMDLINE_TXT") uart_restored=1 ;;
            "$KNXD_CONF") conf_restored=1 ;;
        esac
    done < <(cd "${BACKUP_ROOT}/${choice}" && find . -type f)
    if [ ! -e "${BACKUP_ROOT}/${choice}${UDEV_RULE}" ] && [ -e "$UDEV_RULE" ]; then
        run rm -f "$UDEV_RULE"
        run udevadm control --reload-rules
    fi
    if [ "$uart_restored" -eq 1 ]; then
        mark_reboot
    fi
    if [ "$conf_restored" -eq 1 ] && ! reboot_needed && systemctl is-active --quiet knxd.service; then
        knxd_restart || true
    fi
    pause
    offer_reboot_if_needed
}

show_log() {
    if [ ! -s "$LOG" ]; then
        wt --title "Setup-Protokoll" --msgbox "Das Protokoll ${LOG} ist leer." 10 60 || true
        return 0
    fi
    local f
    f="$(mktemp_tracked)"
    tail -n 400 "$LOG" >"$f"
    wt_size
    wt --title "Setup-Protokoll (${LOG})" --scrolltext --textbox "$f" "$WT_H" "$WT_W" || true
}

# ---------------------------------------------------------------------------
# Assistent
# ---------------------------------------------------------------------------

wizard() {
    local v opts sel hinweis vorbelegt=""
    wt_size

    if prefill_from_conf; then
        vorbelegt="\nWerte aus der vorhandenen ${KNXD_CONF} sind vorbelegt."
    fi
    hinweis="$(os_warning)"
    wt --title "Willkommen" --msgbox "Dieser Assistent richtet knxd für den Selfbus-HAT ein.\n\n\
Erkannt:\n  Modell:  ${MODEL}\n  System:  ${OS_PRETTY}\n  Boot:    ${BOOTDIR}\n\n\
Er installiert knxd aus den Debian-Paketen, gibt die UART an GPIO14/15 frei,\n\
legt /dev/${KNX_LINK} an und konfiguriert knxd als KNXnet/IP-Server für die ETS.\n\
Alle geänderten Dateien werden vorher gesichert.${vorbelegt}\n\n${hinweis}" "$WT_H" "$WT_W" || return 0

    choose_driver || return 0
    ask_addr || return 0
    ask_clients || return 0

    sel="$(wt --title "Optionen" --separate-output --checklist "Leertaste wählt, Enter bestätigt." "$WT_H" "$WT_W" 4 \
        "upgrade"  "System vorher aktualisieren (apt upgrade)"               "$( [ "$DO_UPGRADE" -eq 1 ] && echo ON || echo OFF )" \
        "zeitzone" "Zeitzone ${TZ_NAME} setzen"                               "$( [ "$SET_TZ" -eq 1 ] && echo ON || echo OFF )" \
        "routing"  "Multicast-Routing (-R): NICHT bei vorhandenem IP-Router!" "$( [ "$ROUTING" -eq 1 ] && echo ON || echo OFF )" \
        3>&1 1>&2 2>&3)" || return 0
    DO_UPGRADE=0; SET_TZ=0; ROUTING=0
    case "$sel" in *upgrade*)  DO_UPGRADE=1 ;; esac
    case "$sel" in *zeitzone*) SET_TZ=1 ;; esac
    case "$sel" in *routing*)  ROUTING=1 ;; esac

    if [ "$ROUTING" -eq 1 ]; then
        confirm_routing || ROUTING=0
    fi

    opts="$(knxd_opts)"
    if v="$(wt_input "knxd-Optionen" "So wird KNXD_OPTS gesetzt. Bei Bedarf hier anpassen\n(z. B. \"${TRACE_OPTS}\" vor -b für ausführliches Log).\n\n-u und -i nicht eintragen, das machen die systemd-Sockets." "$opts")"; then
        if [ -n "$v" ] && [ "$v" != "$opts" ]; then
            parse_opts "$v"
            show_parse_warn "Die Eingabe"
        fi
    else
        wt --title "knxd-Optionen" --yesno "Eingabe abgebrochen.\n\nMit den vorgeschlagenen Optionen weitermachen?\n\n${opts}" 13 "$WT_W" || return 0
    fi
    v="$(config_errors)"
    if [ -n "$v" ]; then
        wt --title "Nicht verwendbar" --msgbox "Mit diesen knxd-Optionen geht es nicht weiter:\n${v}\n\nBitte den Assistenten neu starten und korrigieren." 15 "$WT_W" || true
        return 0
    fi

    wt --title "Zusammenfassung" --yesno "Bitte prüfen:\n\n\
  Treiber:      ${DRIVER}\n  Gerät:        ${DEVICE}\n\
  knxd-Adresse: ${ADDR}\n  Clients:      ${CLIENTS}\n  Routing:      $(onoff "$ROUTING")\n\
  Upgrade:      $(onoff "$DO_UPGRADE")\n  Zeitzone:     $( [ "$SET_TZ" -eq 1 ] && echo "$TZ_NAME" || echo unverändert )\n\n\
  KNXD_OPTS=\"$(knxd_opts)\"\n\n$( [ "$DRYRUN" -eq 1 ] && echo 'PROBELAUF: es wird nichts geändert.' || echo 'Jetzt installieren?')" "$WT_H" "$WT_W" || return 0

    clear
    run_all_steps
    pause
    if reboot_needed; then
        offer_reboot_if_needed
    elif [ "$DRYRUN" -eq 0 ]; then
        show_knxd_result "Installation abgeschlossen, kein Neustart nötig"
    fi
}

steps_menu() {
    local c
    while :; do
        wt_size
        c="$(wt --title "Einzelschritte" --cancel-button "Zurück" --menu "Schritt auswählen:" "$WT_H" "$WT_W" "$WT_L" \
            "1" "Pakete installieren/aktualisieren (knxd, knxd-tools)" \
            "2" "Zeitzone ${TZ_NAME} setzen" \
            "3" "UART freigeben (config.txt, cmdline.txt)" \
            "4" "udev-Regel /dev/${KNX_LINK}" \
            "5" "knxd.conf schreiben (Treiber ${DRIVER}, Adresse ${ADDR})" \
            3>&1 1>&2 2>&3)" || return 0
        case "$c" in
            1) clear; step_packages; pause ;;
            2) clear; SET_TZ=1; step_timezone; pause ;;
            3) clear; step_uart; pause; offer_reboot_if_needed ;;
            4) clear; step_udev; pause ;;
            5) clear; step_knxd_conf; pause ;;
        esac
    done
}

main_menu() {
    local c info reboot_label
    while :; do
        info="$(knxd_state_line)"
        reboot_label="Neustart"
        if reboot_needed; then
            info+="\nNEUSTART NÖTIG: UART-Einstellungen wurden geändert."
            reboot_label="Neustart  (nötig!)"
        fi
        wt_size
        c="$(wt --title "Hauptmenü" --cancel-button "Beenden" --menu "${info}" "$WT_H" "$WT_W" "$WT_L" \
            "1" "Komplettinstallation (Assistent)" \
            "2" "knxd bedienen (Start, Stopp, Log) ..." \
            "3" "Konfiguration ändern ..." \
            "4" "Status und Diagnose" \
            "5" "Busmonitor (nur lesen)" \
            "6" "Einzelschritte ..." \
            "7" "Sicherung wiederherstellen" \
            "8" "Setup-Protokoll anzeigen" \
            "9" "${reboot_label}" \
            "0" "Beenden" \
            3>&1 1>&2 2>&3)" || break
        case "$c" in
            1) wizard ;;
            2) knxd_menu ;;
            3) config_menu ;;
            4) show_status ;;
            5) bus_monitor ;;
            6) steps_menu ;;
            7) restore_backup ;;
            8) show_log ;;
            9) menu_reboot ;;
            *) break ;;
        esac
    done
    clear
}

# ---------------------------------------------------------------------------
# Kommandozeile
# ---------------------------------------------------------------------------

usage() {
    sed -n '/^# Aufruf:/,/^# History/p' "$0" | sed '$d; s/^# \{0,1\}//'
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --probelauf|--dry-run) DRYRUN=1 ;;
            --auto)                AUTO=1 ;;
            --treiber)             DRIVER="${2:-}"; shift ;;
            --adresse)             ADDR="${2:-}"; shift ;;
            --clients)             CLIENTS="${2:-}"; shift ;;
            --routing)             ROUTING=1 ;;
            --kein-upgrade)        DO_UPGRADE=0 ;;
            --keine-zeitzone)      SET_TZ=0 ;;
            --neustart)            DO_REBOOT=1 ;;
            -h|--help|--hilfe)     usage; exit 0 ;;
            *) echo "Unbekannte Option: $1"; usage; exit 2 ;;
        esac
        shift
    done
    is_our_driver "$DRIVER"  || { echo "Unbekannter Treiber: $DRIVER"; exit 2; }
    valid_addr "$ADDR"       || { echo "Ungültige Adresse: $ADDR"; exit 2; }
    valid_clients "$CLIENTS" || { echo "Ungültiger Client-Bereich: $CLIENTS"; exit 2; }
}

main() {
    parse_args "$@"
    detect_system
    check_preconditions

    if [ "$AUTO" -eq 1 ]; then
        printf 'Modell: %s\nSystem: %s\n' "$MODEL" "$OS_PRETTY"
        os_warning
        run_all_steps
        if reboot_needed && [ "$DRYRUN" -eq 0 ]; then
            if [ "$DO_REBOOT" -eq 1 ]; then
                say "Neustart in 5 Sekunden"
                sleep 5
                systemctl reboot
            else
                printf '\n   Bitte neu starten: sudo reboot\n'
            fi
        fi
        exit 0
    fi

    clear
    banner
    sleep 2
    main_menu
}

main "$@"
