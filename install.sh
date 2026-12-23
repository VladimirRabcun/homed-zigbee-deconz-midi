#!/bin/sh

set -e

REPO="VladimirRabcun/homed-zigbee-deconz-midi"
BRANCH="main"
BASE="https://raw.githubusercontent.com/$REPO/$BRANCH"
DIR="/data/homed"
ZDIR="/data/zigbee"
BUNDLE="homed-midi-bundle.tar.gz"
SELFDIR=$(dirname "$0")
ALL="zigbee web automation custom recorder modbus display mcp cloud camera"

MQTT_HOST="${1:-127.0.0.1}"
MQTT_PORT="${2:-1883}"
MQTT_USER="${3:-}"
MQTT_PASS="${4:-}"
PREFIX_ARG="${5:-}"
REQ=$(printf '%s' "${6:-zigbee,web}" | tr ',' ' ')
RADIO_ONLY=0
case "$REQ" in
    zigbee-service|zigbee_service|radio|zigbee-only) RADIO_ONLY=1; REQ="" ;;
esac

if [ "$(id -u)" != "0" ]; then
    echo "Ошибка: нужен root." >&2
    exit 1
fi

if [ ! -d /data ]; then
    echo "Ошибка: каталог /data не найден." >&2
    exit 1
fi

remove_all() {
    echo ">> удаляю HOMEd и ZigBee..."
    for n in homed-web homed-zigbee homed-automation homed-recorder homed-custom homed-modbus homed-display homed-mcp homed-cloud homed-camera zigbee_service; do
        killall "$n" 2>/dev/null || true
    done
    sleep 2

    CFG="/system/vendor/quasar/quasar.cfg"
    BAK="/data/zigbee/quasar.cfg.before-zigbee"
    if [ -x "$ZDIR/rollback.sh" ]; then
        echo "   откатываю quasar.cfg..."
        sh "$ZDIR/rollback.sh" || true
    else
        if [ -f "$BAK" ]; then
            echo "   восстанавливаю quasar.cfg из бэкапа..."
            mount -o remount,rw / 2>/dev/null || true
            cp -f "$BAK" "$CFG" 2>/dev/null || true
            sync
            mount -o remount,ro / 2>/dev/null || true
        fi
        if [ -e "$ZDIR" ] || [ -f "$BAK" ] || [ -e /dev/zigbee-tty ]; then
            rm -f /dev/ttyS2
            mknod /dev/ttyS2 c 510 2 2>/dev/null || true
            chmod 660 /dev/ttyS2 2>/dev/null || true
            chown root:root /dev/ttyS2 2>/dev/null || true
            rm -f /dev/zigbee-tty
            for pid in $(ps | grep 'maind --platformd' | grep -v grep | awk '{print $1}' || true); do
                kill "$pid" 2>/dev/null || true
            done
        fi
    fi

    if [ -f "$BAK" ]; then
        if cmp -s "$BAK" "$CFG"; then
            echo "   quasar.cfg восстановлен"
        else
            echo "   Внимание: quasar.cfg не совпадает с бэкапом" >&2
        fi
    fi

    rm -rf "$DIR" "$ZDIR" /data/share
    rm -f /data/zigbee/quasar.cfg.before-zigbee /data/zigbee/quasar.cfg.new
    rm -f /dev/zigbee-tty
    rm -f /data/local/tmp/install.sh /data/local/tmp/homed-midi-bundle.tar.gz /data/local/tmp/cleanup-215.sh /data/local/tmp/cleanup.sh /data/local/tmp/homed-mqtt-check /data/local/tmp/pkt.bin /data/local/tmp/telnet-out.bin /data/local/tmp/telnet-err.txt
    if [ -e /etc/init.d/S96zzz-zigbee-rollback ]; then
        mount -o remount,rw / 2>/dev/null || true
        rm -f /etc/init.d/S96zzz-zigbee-rollback
        sync
        mount -o remount,ro / 2>/dev/null || true
    fi
    sync
    echo "Готово: HOMEd и ZigBee удалены."
}

case "${1:-}" in
    remove|--remove|uninstall|--uninstall)
        remove_all
        exit 0
        ;;
esac

has() {
    case " $1 " in *" $2 "*) return 0 ;; *) return 1 ;; esac
}

existing_prefix() {
    for f in "$DIR"/homed-*.conf; do
        [ -f "$f" ] || continue
        p=$(sed -n 's/^[[:space:]]*prefix[[:space:]]*=[[:space:]]*//p' "$f" | head -n 1 | tr -d '\r')
        [ -n "$p" ] || continue
        [ "$p" = "homeassistant" ] && continue
        printf '%s\n' "$p"
        return 0
    done
    return 1
}

MQTT_CHECK="$DIR/homed-mqtt-check"
PREFIX_BUSY_TOPIC=""
check_prefix() {
    if [ ! -x "$MQTT_CHECK" ]; then
        echo "   Внимание: нет $MQTT_CHECK — проверить занятость MQTT-префикса нельзя." >&2
        return 2
    fi
    if out=$("$MQTT_CHECK" "$MQTT_HOST" "$MQTT_PORT" "$MQTT_USER" "$MQTT_PASS" "$1" 2>&1); then
        return 0
    else
        rc=$?
    fi
    if [ "$rc" = 1 ]; then
        PREFIX_BUSY_TOPIC=$out
        return 1
    fi
    echo "   Внимание: не удалось проверить MQTT-префикс '$1': $out" >&2
    return 2
}

for c in $REQ; do
    if ! has "$ALL" "$c"; then
        echo "Ошибка: неизвестный компонент '$c'. Доступны: $ALL" >&2
        exit 1
    fi
done

LIST=""
for c in $REQ; do
    has "$LIST" "$c" || LIST="${LIST:+$LIST }$c"
done
if [ -f "$DIR/components.txt" ]; then
    for c in $(tr ',' ' ' < "$DIR/components.txt"); do
        has "$LIST" "$c" || LIST="${LIST:+$LIST }$c"
    done
fi
if [ "$RADIO_ONLY" = 1 ]; then
    LIST=""
fi

TMP="/tmp/homed-install.$$"
mkdir -p "$TMP"
trap 'rm -rf "$TMP"' EXIT

is_base_bundle() {
    gzip -dc "$1" 2>/dev/null | tar -tf - 2>/dev/null | grep -q '^zstd$'
}

if [ -f "$SELFDIR/$BUNDLE" ] && is_base_bundle "$SELFDIR/$BUNDLE"; then
    echo ">> беру базовый комплект рядом со скриптом..."
    cp "$SELFDIR/$BUNDLE" "$TMP/$BUNDLE"
elif [ -f "/data/local/tmp/$BUNDLE" ] && is_base_bundle "/data/local/tmp/$BUNDLE"; then
    echo ">> беру базовый комплект из /data/local/tmp..."
    cp "/data/local/tmp/$BUNDLE" "$TMP/$BUNDLE"
elif [ -f "/tmp/$BUNDLE" ] && is_base_bundle "/tmp/$BUNDLE"; then
    echo ">> беру базовый комплект из /tmp..."
    cp "/tmp/$BUNDLE" "$TMP/$BUNDLE"
elif [ -x "$DIR/homed-https-get" ]; then
    echo ">> скачиваю базовый комплект..."
    if ! "$DIR/homed-https-get" "$BASE/$BUNDLE" > "$TMP/$BUNDLE"; then
        echo "Ошибка: не удалось скачать $BASE/$BUNDLE" >&2
        exit 1
    fi
else
    echo "Ошибка: не найден $BUNDLE и нет $DIR/homed-https-get." >&2
    echo "Запустите установку с компьютера (install-pc.ps1) или положите $BUNDLE рядом с install.sh." >&2
    exit 1
fi

echo ">> распаковываю базовый комплект..."
mkdir -p "$TMP/x"
gzip -dc "$TMP/$BUNDLE" | tar -xf - -C "$TMP/x"

mkdir -p "$DIR/lib" "$DIR/share"
for f in homed-https-get homed-mqtt-check; do
    if [ -f "$TMP/x/$f" ]; then
        cp -f "$TMP/x/$f" "$DIR/$f"
        chmod 755 "$DIR/$f"
    fi
done
if [ ! -e /data/share ]; then
    ln -s "$DIR/share" /data/share 2>/dev/null || true
fi

HTTP="$DIR/homed-https-get"
if [ ! -x "$HTTP" ]; then
    echo "Ошибка: нет HTTPS-хелпера $HTTP" >&2
    exit 1
fi

ZSTD="$TMP/x/zstd"
if [ -f "$ZSTD" ]; then
    chmod 755 "$ZSTD"
fi

resolve_deb() {
    pkg="$1"
    list=$("$HTTP" "https://apt.homed.dev/pool/main/h/$pkg/" 2>/dev/null) || return 1
    [ -n "$list" ] || return 1
    printf '%s\n' "$list" | grep -o "${pkg}_[0-9][^\"<]*_armhf\.deb" | sort -V | tail -n 1
}

ver_from_deb() {
    file="$1"
    pkg="$2"
    ver=${file#${pkg}_}
    printf '%s' "${ver%_armhf.deb}"
}

fetch_deb() {
    pkg="$1"
    attempt=1
    while [ "$attempt" -le 3 ]; do
        rm -rf "$TMP/deb/$pkg"
        rm -f "$TMP/deb/$pkg.deb"
        DEB_FILE=$(resolve_deb "$pkg") || DEB_FILE=""
        if [ -n "$DEB_FILE" ]; then
            echo "   $pkg: $DEB_FILE"
            mkdir -p "$TMP/deb/$pkg"
            if "$HTTP" "https://apt.homed.dev/pool/main/h/$pkg/$DEB_FILE" > "$TMP/deb/$pkg.deb" && [ -s "$TMP/deb/$pkg.deb" ]; then
                if ( cd "$TMP/deb/$pkg" && ar x "../$pkg.deb" ); then
                    rm -f "$TMP/deb/$pkg.deb"
                    ok=1
                    for member in "$TMP/deb/$pkg"/data.tar*; do
                        [ -f "$member" ] || continue
                        case "$member" in
                            *.zst)
                                if [ ! -x "$ZSTD" ]; then
                                    echo "Ошибка: в базовом комплекте нет zstd" >&2
                                    return 1
                                fi
                                if ! LD_LIBRARY_PATH="$TMP/x/zstdlib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$ZSTD" -d -c "$member" | tar -xf - -C "$TMP/deb/$pkg"; then
                                    ok=0
                                fi
                                ;;
                            *.xz)
                                if ! xz -d -c "$member" | tar -xf - -C "$TMP/deb/$pkg"; then ok=0; fi
                                ;;
                            *.gz)
                                if ! gzip -dc "$member" | tar -xf - -C "$TMP/deb/$pkg"; then ok=0; fi
                                ;;
                            *)
                                if ! tar -xf "$member" -C "$TMP/deb/$pkg"; then ok=0; fi
                                ;;
                        esac
                        rm -f "$member"
                        [ "$ok" = 1 ] || break
                    done
                    if [ "$ok" = 1 ]; then
                        return 0
                    fi
                fi
            fi
        fi
        rm -rf "$TMP/deb/$pkg"
        rm -f "$TMP/deb/$pkg.deb"
        if [ "$attempt" -lt 3 ]; then
            echo "   Внимание: $pkg не получен (попытка $attempt из 3), повторяю..." >&2
            sleep 2
        fi
        attempt=$((attempt+1))
    done
    return 1
}

apt_pkg() {
    pkg="$1"
    key="$2"
    if ! fetch_deb "$pkg"; then
        echo "Ошибка: не удалось скачать/распаковать $pkg с apt.homed.dev" >&2
        exit 1
    fi
    ver=$(ver_from_deb "$DEB_FILE" "$pkg")
    root="$TMP/deb/$pkg"
    if [ -d "$root/usr/share" ]; then
        cp -a "$root/usr/share/." "$DIR/share/"
    fi
    if [ "$pkg" = "homed-qt" ]; then
        if [ -d "$root/usr/lib" ]; then
            mkdir -p "$DIR/lib"
            cp -a "$root/usr/lib/libQt5"*.so* "$DIR/lib/" 2>/dev/null || true
            cp -a "$root/usr/lib/arm-linux-gnueabihf/libQt5"*.so* "$DIR/lib/" 2>/dev/null || true
            if [ -d "$root/usr/lib/qt5/plugins" ]; then
                mkdir -p "$DIR/lib/qtplugins"
                cp -a "$root/usr/lib/qt5/plugins/." "$DIR/lib/qtplugins/"
            fi
        fi
    else
        bin="$root/usr/bin/$pkg"
        if [ -f "$bin" ]; then
            cp -f "$bin" "$DIR/$pkg"
            chmod 755 "$DIR/$pkg"
        elif [ "$pkg" != "homed-common" ]; then
            echo "Ошибка: в пакете $pkg нет usr/bin/$pkg" >&2
            exit 1
        fi
    fi
    echo "homed-$key $ver" >> "$TMP/versions.txt"
}

: > "$TMP/versions.txt"

if has "$LIST" zigbee; then
    echo ">> скачиваю homed-zigbee (наш релиз)..."
    mkdir -p "$TMP/zb-release"
    ZB_URL="https://github.com/$REPO/releases/latest/download"
    if ! "$HTTP" "$ZB_URL/homed-zigbee-linux-armhf.tar.gz" > "$TMP/zb-release/release.tar.gz"; then
        echo "Ошибка: не удалось скачать релиз homed-zigbee ($ZB_URL)" >&2
        exit 1
    fi
    if ! "$HTTP" "$ZB_URL/homed-zigbee.version" > "$TMP/zb-release/version"; then
        echo "Ошибка: не удалось получить версию релиза homed-zigbee" >&2
        exit 1
    fi
    if ! gzip -dc "$TMP/zb-release/release.tar.gz" | tar -xf - -C "$TMP/zb-release"; then
        echo "Ошибка: не удалось распаковать релиз homed-zigbee" >&2
        exit 1
    fi
    if [ ! -f "$TMP/zb-release/homed-zigbee" ]; then
        echo "Ошибка: в релизе homed-zigbee нет бинарника" >&2
        exit 1
    fi
    cp -f "$TMP/zb-release/homed-zigbee" "$DIR/homed-zigbee"
    chmod 755 "$DIR/homed-zigbee"
    if [ -d "$TMP/zb-release/share" ]; then
        cp -a "$TMP/zb-release/share/." "$DIR/share/"
    fi
    ZB_VER=$(tr -d '\r\n' < "$TMP/zb-release/version")
    [ -n "$ZB_VER" ] || ZB_VER="unknown"
    echo "homed-zigbee $ZB_VER" >> "$TMP/versions.txt"
fi

if [ "$RADIO_ONLY" = 0 ]; then
    echo ">> скачиваю готовые пакеты HOMEd из apt.homed.dev..."
    apt_pkg homed-common common
    apt_pkg homed-qt qt
    for c in $LIST; do
        case "$c" in
            zigbee) ;;
            *) apt_pkg "homed-$c" "$c" ;;
        esac
    done
fi

{
    date '+%Y-%m-%d'
    cat "$TMP/versions.txt"
    if [ -f "$TMP/x/version-base.txt" ]; then
        cat "$TMP/x/version-base.txt"
    fi
} > "$DIR/version.txt"

if [ "$RADIO_ONLY" = 0 ]; then
    OLD_PREFIX=$(existing_prefix || true)
    if [ -n "$PREFIX_ARG" ]; then
        PREFIX="$PREFIX_ARG"
    elif [ -n "$OLD_PREFIX" ]; then
        PREFIX="$OLD_PREFIX"
    else
        PREFIX="homed-midi"
    fi

    if [ -n "$OLD_PREFIX" ] && [ "$OLD_PREFIX" = "$PREFIX" ]; then
        echo ">> MQTT-префикс '$PREFIX' уже используется этой установкой — оставляю."
    else
        if check_prefix "$PREFIX"; then
            echo ">> MQTT-префикс '$PREFIX' свободен."
        else
            rc=$?
            if [ "$rc" = 1 ]; then
                BUSY_TOPIC="$PREFIX_BUSY_TOPIC"
                SUF=$(hostname 2>/dev/null | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9' | tail -c 4)
                [ -n "$SUF" ] || SUF=2
                CAND="homed-midi-$SUF"
                n=1
                while [ "$n" -le 9 ]; do
                    if check_prefix "$CAND"; then
                        rc2=0
                        break
                    else
                        rc2=$?
                    fi
                    [ "$rc2" = 2 ] && break
                    n=$((n+1))
                    CAND="homed-midi-$SUF-$n"
                done
                echo "Ошибка: имя MQTT-префикса '$PREFIX' уже занято в брокере ($BUSY_TOPIC)." >&2
                echo "Предлагаю другое имя '$CAND'. Укажите его 5-м аргументом." >&2
                exit 1
            fi
        fi
    fi

    UIDNAME=$(printf '%s' "$PREFIX" | tr -c 'a-zA-Z0-9_' '_')
fi

write_conf() {
    c="$1"
    f="$DIR/homed-$c.conf"
    if [ -f "$f" ]; then
        echo "   homed-$c.conf уже есть — оставляю"
        return
    fi
    echo "   пишу homed-$c.conf"
    case "$c" in
        zigbee) cat > "$f" <<EOF
[log]
enabled=true
file=$DIR/homed.log

[mqtt]
host=$MQTT_HOST
port=$MQTT_PORT
username=$MQTT_USER
password=$MQTT_PASS
prefix=$PREFIX
interval=15
instance=
names=false
debounce=true

[homeassistant]
enabled=false
prefix=homeassistant
status=homeassistant/status

[default]
discovery=false
cloud=false

[device]
database=$DIR/database.json
properties=$DIR/properties.json
options=$DIR/options.json
library=$DIR/share/homed-zigbee
expose=$DIR/share/homed-common/expose.json
external=$DIR/external
ota=$DIR/ota

[gpio]
status=-1
blink=-1
boot=-1
reset=-1

[zigbee]
adapter=deconz
port=tcp://127.0.0.1:6638
baudrate=115200
panid=0x4660
channel=11
reset=soft
write=false

[security]
key=0xf19bd930647cd2b022bf65cf9dd8edff

[debug]
port=false
adapter=false
zigbee=false
EOF
            ;;
        web) cat > "$f" <<EOF
[log]
enabled=true
file=$DIR/homed-web.log

[mqtt]
host=$MQTT_HOST
port=$MQTT_PORT
username=$MQTT_USER
password=$MQTT_PASS
prefix=$PREFIX
interval=15

[server]
address=0.0.0.0
port=8080
database=$DIR/web-database.json
frontend=$DIR/share/homed-web
title=HOMEd
EOF
            ;;
        automation) cat > "$f" <<EOF
[log]
enabled=true
file=$DIR/homed-automation.log

[mqtt]
host=$MQTT_HOST
port=$MQTT_PORT
username=$MQTT_USER
password=$MQTT_PASS
prefix=$PREFIX
interval=15
instance=

[automation]
database=$DIR/automation-database.json

[location]
latitude=
longitude=

[telegram]
token=
chat=
update=true
timeout=60
EOF
            ;;
        custom) cat > "$f" <<EOF
[log]
enabled=true
file=$DIR/homed-custom.log

[mqtt]
host=$MQTT_HOST
port=$MQTT_PORT
username=$MQTT_USER
password=$MQTT_PASS
prefix=$PREFIX
interval=15
instance=
names=false
debounce=true

[homeassistant]
enabled=false
prefix=homeassistant
status=homeassistant/status

[device]
database=$DIR/custom-database.json
properties=$DIR/custom-properties.json
expose=$DIR/share/homed-common/expose.json
EOF
            ;;
        recorder) cat > "$f" <<EOF
[log]
enabled=true
file=$DIR/homed-recorder.log

[mqtt]
host=$MQTT_HOST
port=$MQTT_PORT
username=$MQTT_USER
password=$MQTT_PASS
prefix=$PREFIX
interval=15

[database]
file=$DIR/recorder.db
days=7
daily=true
debug=false
EOF
            ;;
        modbus) cat > "$f" <<EOF
[log]
enabled=true
file=$DIR/homed-modbus.log

[mqtt]
host=$MQTT_HOST
port=$MQTT_PORT
username=$MQTT_USER
password=$MQTT_PASS
prefix=$PREFIX
interval=15
instance=
names=false
debounce=true

[homeassistant]
enabled=false
prefix=homeassistant
status=homeassistant/status

[device]
database=$DIR/modbus-database.json
expose=$DIR/share/homed-common/expose.json
EOF
            ;;
        display) cat > "$f" <<EOF
[log]
enabled=true
file=$DIR/homed-display.log

[mqtt]
host=$MQTT_HOST
port=$MQTT_PORT
username=$MQTT_USER
password=$MQTT_PASS
prefix=$PREFIX
interval=15
instance=
names=false
debounce=true

[homeassistant]
enabled=false
prefix=homeassistant
status=homeassistant/status

[device]
database=$DIR/display-database.json
EOF
            ;;
        mcp) cat > "$f" <<EOF
[log]
enabled=true
file=$DIR/homed-mcp.log

[mqtt]
host=$MQTT_HOST
port=$MQTT_PORT
username=$MQTT_USER
password=$MQTT_PASS
prefix=$PREFIX
interval=15

[server]
port=8086
token=
text=true
write=false
debug=false
initialize=$DIR/share/homed-mcp/initialize.json
resources=$DIR/share/homed-mcp/resources.json
tools=$DIR/share/homed-mcp/tools.json
EOF
            ;;
        cloud) cat > "$f" <<EOF
[log]
enabled=true
file=$DIR/homed-cloud.log

[mqtt]
host=$MQTT_HOST
port=$MQTT_PORT
username=$MQTT_USER
password=$MQTT_PASS
prefix=$PREFIX
interval=15

[cloud]
host=cloud.homed.dev
port=8042
uniqueid=$UIDNAME
token=
EOF
            ;;
        camera) cat > "$f" <<EOF
[log]
enabled=true
file=$DIR/homed-camera.log

[mqtt]
host=$MQTT_HOST
port=$MQTT_PORT
username=$MQTT_USER
password=$MQTT_PASS
prefix=$PREFIX
interval=15

[device]
database=$DIR/camera-database.json

[rtc]
url=http://localhost:1984
prefix=homed
debug=false
EOF
            ;;
    esac
}

if [ "$RADIO_ONLY" = 0 ]; then
    echo ">> конфиги..."
    for c in $LIST; do
        write_conf "$c"
    done
    printf '%s\n' "$LIST" | tr ' ' ',' > "$DIR/components.txt"
fi

start_script() {
    case "$1" in
        zigbee) echo "start_homed.sh" ;;
        web) echo "start_web.sh" ;;
        *) echo "start_homed-$1.sh" ;;
    esac
}


ZB_SYS="/sys/devices/platform/zigbee"
ZB_CFG="/system/vendor/quasar/quasar.cfg"
ZB_BAK="/data/zigbee/quasar.cfg.before-zigbee"
ZB_INIT="/etc/init.d/S96zzz-zigbee-rollback"
ZB_READY=0
if [ -e "$ZB_SYS/zb-reset/value" ] && [ -e "$ZB_SYS/zb-boot/value" ]; then
    ZB_READY=1
else
    echo ">> модуль ZigBee не найден ($ZB_SYS) — пропускаю zigbee_service и прошивку."
fi

if [ "$ZB_READY" = 1 ]; then
    echo ">> ZigBee: сервис pulsar и прошивка радиомодуля..."
    mkdir -p "$TMP/zb" "$ZDIR"

    cat > "$TMP/zb/run.sh" <<'EOF'
#!/system/bin/sh
export ZIGBEE_ROLE=${ZIGBEE_ROLE:-coordinator}
export ZIGBEE_TTY=${ZIGBEE_TTY:-/dev/ttyS2}
export ZIGBEE_RESET=${ZIGBEE_RESET:-/sys/devices/platform/zigbee/zb-reset/value}
export ZIGBEE_BOOT=${ZIGBEE_BOOT:-/sys/devices/platform/zigbee/zb-boot/value}
export ZIGBEE_COORD_IMAGE=${ZIGBEE_COORD_IMAGE:-/data/zigbee/zigbee-coordinator.ybl}
export ZIGBEE_ROUTER_IMAGE=${ZIGBEE_ROUTER_IMAGE:-/data/zigbee/zigbee-router.ybl}
export ZIGBEE_DECONZ_PORT=${ZIGBEE_DECONZ_PORT:-6638}
exec /data/zigbee/zigbee_service >>/data/zigbee/zigbee_service.log 2>&1
EOF

    cat > "$TMP/zb/start_coord.sh" <<'EOF'
#!/system/bin/sh
export ZIGBEE_TTY=/dev/zigbee-tty
export ZIGBEE_ROLE=coordinator
exec sh /data/zigbee/run.sh
EOF

    cat > "$TMP/zb/rollback.sh" <<'EOF'
#!/system/bin/sh
LOG=/data/zigbee/rollback.log
echo "rollback triggered" >> $LOG
mount -o remount,rw / 2>>$LOG
cp /data/zigbee/quasar.cfg.before-zigbee /system/vendor/quasar/quasar.cfg 2>>$LOG
sync
mount -o remount,ro / 2>>$LOG
sha256sum /system/vendor/quasar/quasar.cfg >> $LOG 2>&1
rm -f /dev/ttyS2
mknod /dev/ttyS2 c 510 2 2>>$LOG
chmod 660 /dev/ttyS2 2>>$LOG
chown root:root /dev/ttyS2 2>>$LOG
rm -f /dev/zigbee-tty
for pid in $(ps | grep 'maind --platformd' | grep -v grep | awk '{print $1}'); do kill $pid 2>>$LOG; done
echo "done" >> $LOG
EOF

    cat > "$TMP/zb/S96zzz-zigbee-rollback" <<'EOF'
#!/bin/sh
if [ -f /data/zigbee/ok ]; then
    sh /data/zigbee/boot.sh
elif [ -f /data/zigbee/quasar.cfg.before-zigbee ]; then
    sh /data/zigbee/rollback.sh
fi
EOF

    ZB_SVC_CHANGED=0
    for f in zigbee_service zigbee-coordinator.ybl zigbee-router.ybl; do
        if [ -f "$TMP/x/zigbee/$f" ]; then
            if [ ! -f "$ZDIR/$f" ] || ! cmp -s "$TMP/x/zigbee/$f" "$ZDIR/$f"; then
                cp -f "$TMP/x/zigbee/$f" "$ZDIR/$f"
                ZB_SVC_CHANGED=1
            fi
        else
            echo "Внимание: в комплекте нет zigbee/$f" >&2
        fi
    done
    [ -f "$ZDIR/zigbee_service" ] && chmod 755 "$ZDIR/zigbee_service"

    for f in run.sh start_coord.sh rollback.sh; do
        if [ ! -f "$ZDIR/$f" ] || ! cmp -s "$TMP/zb/$f" "$ZDIR/$f"; then
            cp -f "$TMP/zb/$f" "$ZDIR/$f"
            chmod 755 "$ZDIR/$f"
            ZB_SVC_CHANGED=1
        fi
    done

    if [ ! -f "$ZB_INIT" ] || ! cmp -s "$TMP/zb/S96zzz-zigbee-rollback" "$ZB_INIT"; then
        echo "   ставлю $ZB_INIT"
        mount -o remount,rw / 2>/dev/null || true
        cp -f "$TMP/zb/S96zzz-zigbee-rollback" "$ZB_INIT"
        chmod 755 "$ZB_INIT"
        sync
        mount -o remount,ro / 2>/dev/null || true
    fi

    ZB_CFG_CHANGED=0
    if [ -f "$ZB_CFG" ]; then
        if [ ! -f "$ZB_BAK" ]; then
            cp "$ZB_CFG" "$ZB_BAK"
            echo "   сохранена копия quasar.cfg: $ZB_BAK"
        fi
        if grep -q '"zbControl":true' "$ZB_CFG" || grep -q '"Zigbee":true' "$ZB_CFG"; then
            echo "   отключаю штатный ZigBee Яндекса в quasar.cfg"
            sed -e 's/"zbControl":true/"zbControl":false/' -e 's/"Zigbee":true/"Zigbee":false/' "$ZB_CFG" > "$ZDIR/quasar.cfg.new"
            if grep -q '"zbControl":false' "$ZDIR/quasar.cfg.new" && grep -q '"Zigbee":false' "$ZDIR/quasar.cfg.new"; then
                mount -o remount,rw / 2>/dev/null || true
                cp -f "$ZDIR/quasar.cfg.new" "$ZB_CFG"
                chmod 644 "$ZB_CFG"
                sync
                mount -o remount,ro / 2>/dev/null || true
                ZB_CFG_CHANGED=1
            else
                rm -f "$ZDIR/quasar.cfg.new"
                echo "Внимание: не удалось поправить quasar.cfg — штатный ZigBee не отключён." >&2
            fi
        fi
    fi

    rm -f /dev/zigbee-tty
    mknod /dev/zigbee-tty c 510 2 2>/dev/null && chmod 600 /dev/zigbee-tty
    rm -f /dev/ttyS2
    mknod /dev/ttyS2 c 1 3 2>/dev/null && chmod 660 /dev/ttyS2

    if [ "$ZB_CFG_CHANGED" = 1 ]; then
        for pid in $(ps | grep 'maind --platformd' | grep -v grep | awk '{print $1}'); do
            kill "$pid" 2>/dev/null || true
        done
        sleep 2
    fi

    if ! pidof zigbee_service >/dev/null 2>&1; then
        ZB_SVC_CHANGED=1
    fi
    if [ "$ZB_SVC_CHANGED" = 1 ] || [ "$ZB_CFG_CHANGED" = 1 ]; then
        zp=$(pidof zigbee_service 2>/dev/null || true)
        if [ -n "$zp" ]; then
            kill $zp 2>/dev/null || true
            sleep 2
        fi
        rm -f "$ZDIR/zigbee_service.log"
        setsid sh "$ZDIR/start_coord.sh" </dev/null >/dev/null 2>&1 &
        echo "   запускаю zigbee_service (при необходимости прошивка радиомодуля, 20–30 с)..."
        i=0
        while [ $i -lt 90 ]; do
            grep -q "coordinator:" "$ZDIR/zigbee_service.log" 2>/dev/null && break
            sleep 2
            i=$((i+1))
        done
        if grep -q "coordinator:" "$ZDIR/zigbee_service.log" 2>/dev/null; then
            echo "   zigbee_service: координатор готов"
        else
            echo "Внимание: zigbee_service не поднял координатор за 3 мин — смотрите $ZDIR/zigbee_service.log" >&2
        fi
    fi
    if grep -q "coordinator:" "$ZDIR/zigbee_service.log" 2>/dev/null; then
        touch "$ZDIR/ok"
    fi

    cat > "$ZDIR/boot.sh" <<'EOF'
#!/system/bin/sh
LOG=/data/zigbee/boot.log
echo "boot $(date)" >> $LOG
rm -f /data/zigbee/zigbee_service.log
rm -f /dev/zigbee-tty
mknod /dev/zigbee-tty c 510 2 2>>$LOG && chmod 600 /dev/zigbee-tty 2>>$LOG
rm -f /dev/ttyS2
mknod /dev/ttyS2 c 1 3 2>>$LOG && chmod 660 /dev/ttyS2 2>>$LOG
setsid sh /data/zigbee/start_coord.sh </dev/null >/dev/null 2>&1 &
echo "started zigbee_service launcher pid $!" >> $LOG
EOF
    chmod 755 "$ZDIR/boot.sh"
fi

echo ">> настраиваю автозапуск..."
if [ -d "$ZDIR" ]; then
    for c in $LIST; do
        sn=$(start_script "$c")
        if [ "$c" = "zigbee" ]; then
            cat > "$ZDIR/$sn" <<'EOF'
#!/system/bin/sh
i=0
while [ $i -lt 70 ]; do
  grep -q "coordinator:" /data/zigbee/zigbee_service.log 2>/dev/null && break
  sleep 2
  i=$((i+1))
done
sleep 3
cd /data/homed
export LD_LIBRARY_PATH=/data/homed/lib
export QT_PLUGIN_PATH=/data/homed/lib/qtplugins
exec /data/homed/homed-zigbee -c /data/homed/homed-zigbee.conf >>/data/homed/stdout.log 2>&1
EOF
        else
            cat > "$ZDIR/$sn" <<EOF
#!/system/bin/sh
cd /data/homed
export LD_LIBRARY_PATH=/data/homed/lib
export QT_PLUGIN_PATH=/data/homed/lib/qtplugins
exec /data/homed/homed-$c -c /data/homed/homed-$c.conf >>/data/homed/$c-stdout.log 2>&1
EOF
        fi
        chmod 755 "$ZDIR/$sn"
    done
    if [ -f "$ZDIR/boot.sh" ]; then
        for c in $LIST; do
            sn=$(start_script "$c")
            if ! grep -q "$sn" "$ZDIR/boot.sh"; then
                printf 'setsid sh /data/zigbee/%s </dev/null >/dev/null 2>&1 &\n' "$sn" >> "$ZDIR/boot.sh"
            fi
        done
    else
        echo "Внимание: $ZDIR/boot.sh не найден — сервисы придётся запускать вручную."
    fi
else
    echo "Внимание: каталог $ZDIR не найден — автозапуск не настроен."
    echo "Запуск вручную: cd $DIR && LD_LIBRARY_PATH=$DIR/lib QT_PLUGIN_PATH=$DIR/lib/qtplugins ./homed-zigbee -c $DIR/homed-zigbee.conf"
fi

echo
if [ "$RADIO_ONLY" = 1 ]; then
    echo "Готово. Компоненты: zigbee_service (только ZigBee-сервис, без HOMEd)"
else
    echo "Готово. Компоненты: $LIST"
fi
echo "Версия комплекта: $(head -n 1 "$DIR/version.txt" 2>/dev/null)"
echo "Перезагрузите колонку (reboot) — сервисы запустятся автоматически."
if [ "$RADIO_ONLY" = 1 ]; then
    echo "ZigBee: deCONZ TCP 6638 — подключайте ZHA или Zigbee2MQTT."
else
    echo "MQTT: $MQTT_HOST:$MQTT_PORT, префикс $PREFIX"
fi
