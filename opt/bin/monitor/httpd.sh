#!/bin/sh
# HTTP server on socat for KVAS monitoring
# Static files + CGI
PORT=${1:-8085}
WWW_DIR=/opt/apps/kvas/bin/monitor/www
PID_FILE=/var/run/kvas-monitor-web.pid
LOG_FILE=${MONITOR_WEB_LOG:-/tmp/kvas-monitor-web.log}

log() {
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
    [ -z "$ts" ] && ts="unknown-time"
    echo "[$ts] [httpd] $*" >> "$LOG_FILE"
}

if [ "$1" = "stop" ]; then
    log "stop requested"
    [ -f "$PID_FILE" ] && kill "$(cat "$PID_FILE")" 2>/dev/null
    rm -f "$PID_FILE"
    exit 0
fi

if ! command -v socat >/dev/null 2>&1; then
    log "socat not found"
    echo "ERROR: socat not found"
    exit 1
fi

if [ ! -d "$WWW_DIR" ]; then
    log "www dir not found: $WWW_DIR"
    echo "ERROR: www dir not found: $WWW_DIR"
    exit 1
fi

# CGI handler — written to file, no heredoc issues
handler=$(mktemp /tmp/kvas-httpd-handler.XXXXXX) || exit 1
trap 'rm -f "$handler"' EXIT
cat > "$handler" << 'HANDLER_EOF'
#!/bin/sh
W="/opt/apps/kvas/bin/monitor/www"
LOG_FILE=${MONITOR_WEB_LOG:-/tmp/kvas-monitor-web.log}
log() {
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
    [ -z "$ts" ] && ts="unknown-time"
    echo "[$ts] [handler] $*" >> "$LOG_FILE"
}
R=""
L=""
CL=""
while IFS='' read -r L; do
    L=$(echo "$L" | tr -d '\r')
    [ -z "$L" ] && break
    [ -z "$R" ] && R="$L"
    # Парсим Content-Length для POST
    case "$L" in
        [Cc]ontent-[Ll]ength:*) CL=$(printf '%s' "${L#*:}" | tr -d ' \t') ;;
    esac
done
M=$(echo "$R" | awk '{print $1}')
P=$(echo "$R" | awk '{print $2}')
S=$(echo "$P" | sed 's/[?#].*//')
log "request method=${M:-unknown} path=${S:-/} content-length=${CL:-0}"
case "$S" in */../*|*/..|*/kvas_backup.tar.gz) printf 'HTTP/1.0 404 Not Found\r\n\r\n'; exit 0;; esac
if [ "$M" = POST ]; then
    case "$CL" in ''|*[!0-9]*) printf 'HTTP/1.0 400 Bad Request\r\n\r\n{"error":"Content-Length required"}'; exit 0;; esac
    if ! [ "$CL" -le 268435456 ] 2>/dev/null; then
        printf 'HTTP/1.0 413 Payload Too Large\r\nContent-Type: application/json\r\n\r\n{"error":"Лимит загрузки 256 МиБ"}'
        exit 0
    fi
fi

if echo "$S" | grep -q '^/cgi-bin/'; then
    Q="${P#*\?}"
    [ "$Q" = "$P" ] && Q=""
    X="$W$S"
    if [ -x "$X" ]; then
        export QUERY_STRING="$Q"
        export REQUEST_METHOD="$M"
        export CONTENT_LENGTH="$CL"
        # Для POST: пишем body в временный файл, потом передаём через stdin
        if [ "$M" = "POST" ] && [ -n "$CL" ] && [ "$CL" -gt 0 ] 2>/dev/null; then
            # POST: создаём временный файл с body, передаём через переменную
            _post_file=$(mktemp /opt/.kvas_post_body_XXXXXX) || exit 1
            trap 'rm -f "$_post_file"' EXIT
            if ! head -c "$CL" > "$_post_file" || [ "$(wc -c < "$_post_file")" -ne "$CL" ]; then
                printf 'HTTP/1.0 400 Bad Request\r\nContent-Type: application/json\r\n\r\n{"error":"Загрузка прервана или не хватает места"}'
                exit 0
            fi
            printf "HTTP/1.0 200 OK\r\nContent-Type: application/json\r\nAccess-Control-Allow-Origin: *\r\n\r\n"
            export KVAS_POST_BODY="$_post_file"
            "$X"
            rm -f "$_post_file"
        elif [ "$S" = /cgi-bin/manage.sh ] && [ "${Q%%&*}" = action=backup_file ]; then
            export KVAS_DOWNLOAD=1
            "$X"
        else
            printf "HTTP/1.0 200 OK\r\nContent-Type: application/json\r\nAccess-Control-Allow-Origin: *\r\n\r\n"
            "$X"
        fi
        log "cgi ok script=$X"
    else
        log "cgi missing script=$X"
        printf "HTTP/1.0 404 Not Found\r\nContent-Type: application/json\r\n\r\n{\"error\":\"script not found\"}"
    fi
else
    if [ -z "$S" ] || [ "$S" = "/" ]; then
        S="/index.html"
    fi
    F="$W$S"
    if [ -f "$F" ]; then
        T="text/html"
        case "$S" in
            *.css) T="text/css";;
            *.js) T="application/javascript";;
            *.json) T="application/json";;
            *.png) T="image/png";;
            *.jpg) T="image/jpeg";;
            *.gif) T="image/gif";;
            *.svg) T="image/svg+xml";;
            *.ico) T="image/x-icon";;
        esac
        log "static ok file=$F type=$T"
        printf "HTTP/1.0 200 OK\r\nContent-Type: %s\r\nCache-Control: no-cache\r\n\r\n" "$T"
        cat "$F"
    else
        log "static missing file=$F"
        printf "HTTP/1.0 404 Not Found\r\nContent-Type: text/plain\r\n\r\nNot found: %s" "$S"
    fi
fi
HANDLER_EOF
[ "$?" = 0 ] && chmod 700 "$handler" && mv -f "$handler" /tmp/kvas-httpd-handler.sh || exit 1
[ "$1" != refresh ] || exit 0

log "starting socat listener on port $PORT"
MONITOR_WEB_LOG="$LOG_FILE" socat TCP-LISTEN:"$PORT",bind=0.0.0.0,reuseaddr,fork EXEC:"sh /tmp/kvas-httpd-handler.sh" >> "$LOG_FILE" 2>&1 &
echo $! > "$PID_FILE"
sleep 1
if kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
    log "socat listener started with pid $(cat "$PID_FILE")"
    echo "OK socat $PORT"
else
    log "socat listener failed to start"
    echo "ERROR: socat failed to start on port $PORT"
    rm -f "$PID_FILE"
    exit 1
fi
