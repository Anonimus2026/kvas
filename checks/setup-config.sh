#!/bin/sh
# Run with busybox ash; pass the unpacked opt/apps/kvas directory.
set -eu
base=$(cd "${1:-opt}" && pwd)
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cd "$dir"
KVAS_CONF_FILE=$dir/kvas.conf
template=$base/etc/conf/kvas.conf
cr=$(printf '\r')
if grep -q "$cr" "$template"; then echo 'CR in kvas.conf' >&2; exit 1; fi
sed -n '/^get_config_value()/,/^}/p; /^set_config_value()/,/^}/p' "$base/bin/libs/main" > funcs
sed -n '/^setup_wizard_select()/,/^}/p; /^setup_wizard_run()/,/^}/p' "$base/bin/main/setup" >> funcs
. ./funcs
for format in LF CRLF; do
    case $format in
        LF) cp "$template" kvas.conf ;;
        CRLF) sed "s/$/$cr/" "$template" > kvas.conf ;;
    esac
    for key in INFACE_ENT INFACE_CLI SETUP_FINISHED SETUP_CONNECTIONS; do
        grep -q "^$key=" kvas.conf
        [ -z "$(get_config_value "$key")" ]
    done
    setup_wizard_run </dev/null
    [ "$WIZ_RAN" = 0 ]
    sed -n '/^[[:space:]]*set_config_value .SETUP_FINISHED. .true.$/,/^[[:space:]]*fi$/p' "$base/bin/main/setup" > finish
    . ./finish
    [ "$(get_config_value SETUP_WIZARD_TODO)" = true ]
    [ "$(get_config_value SETUP_FINISHED)" = true ]
    sed -n '/^_kvas_gate=0$/,/^fi$/p' "$base/bin/kvas" > gate
    echo ':' >> gate
    for cmd in '' setup init upgrade update rollback; do
        set -- "$cmd"
        . ./gate
        if [ -z "$cmd" ]; then [ "$_kvas_gate" = 2 ]; else [ "$_kvas_gate" = 0 ]; fi
    done
    echo "PASS $format: empty fields, deferred wizard, command routing"
done
