#!/usr/bin/env bash
# Inside the disposable container started by test-pipeline.sh only.
# Inspired by jsmith432/ha-addon-alloy tests/test-pipeline.sh at 753336f.
# Feed synthetic records to the generated process after journal relabelling.
# No journal or external sink. The AppArmor e2e covers those separately.
set -euo pipefail
if [[ ${ALLOY_PIPELINE_FIXTURE:-} != 1 || ! -f /.dockerenv ]]; then
    echo "Use bash .github/scripts/test-pipeline.sh" >&2
    exit 2
fi
cd /tmp
generator=${generator:-/etc/s6-overlay/s6-rc.d/init-alloy/run}
alloy_pid=""
trap 'if [[ -n $alloy_pid ]]; then kill "$alloy_pid" 2>/dev/null || true; fi' EXIT

render() {
    jq -cn --argjson opts "$1" \
        '{loki_url:"http://synthetic.invalid/loki/api/v1/push", host_metrics:false} + $opts' >/data/options.json
    bash "$generator" >render.log 2>&1
}

start() {
    render "$1" || { cat render.log; exit 1; }
    # Keep every generated stage, changing only the destination.
    sed -n '/^loki.process "journal" {/,/^}/p' /etc/alloy/config.alloy \
        | sed 's/loki.write.loki.receiver/loki.echo.test.receiver/' >pipeline.alloy
    grep -q 'loki.echo.test.receiver' pipeline.alloy
    cat >>pipeline.alloy <<'EOF'
loki.echo "test" {}
loki.source.api "fixture" {
  http {
    listen_address = "127.0.0.1"
    listen_port = 19401
  }
  forward_to = [loki.process.journal.receiver]
}
EOF
    /usr/bin/alloy run --disable-reporting --server.http.listen-addr=127.0.0.1:19402 \
        --storage.path=/tmp/state pipeline.alloy </dev/null >pipeline.log 2>&1 &
    alloy_pid=$!
    for _ in {1..100}; do
        if curl -fs http://127.0.0.1:19402/-/ready >/dev/null; then return; fi
        kill -0 "$alloy_pid" || break
        sleep .1
    done
    cat pipeline.log
    exit 1
}

# Each message includes its unique test marker. Pass an empty container name
# for a host line. JSON and plain input mimic the generator's format_as_json.
send() {
    jq -cn --arg ts "$(date +%s%N)" --arg text "$1" --arg name "${2-ssh}" \
        --arg level "${3-error}" --slurpfile opts /data/options.json '
        $opts[0] as $opt |
        ($opt.stream_labels // ["hostname","unit","level"]) as $labels |
        # Match the permanent and temporary labels from loki.relabel. A
        # container can exist in the JSON record without a stream label.
        (if $name != "" and ($opt.level_from_message or
              (($opt.multiline_containers // "") != "") or ($labels | index("container_name")))
          then {container_name:$name} else {} end) as $container |
        (if $opt.level_from_message or ($labels | index("level"))
          then {level:$level} else {} end) as $priority |
        (if $opt.structured_metadata then
          ({MESSAGE:$text, SYSLOG_IDENTIFIER:"INFO"} +
           (if $name != "" then {CONTAINER_NAME:$name} else {} end) | tojson)
        else $text end) as $entry |
        {streams:[{stream:($priority + $container),values:[[$ts,$entry]]}]}' \
        | curl -fsS -H 'Content-Type: application/json' --data-binary @- \
            http://127.0.0.1:19401/loki/api/v1/push
}

stop() {
    local count=0
    for _ in {1..100}; do
        count=$(grep -cF 'component_id=loki.echo.test ' pipeline.log || true)
        if (( count >= $1 )); then break; fi
        sleep .1
    done
    kill -TERM "$alloy_pid"
    wait "$alloy_pid"
    alloy_pid=""
    grep -F 'component_id=loki.echo.test ' pipeline.log >entries || true
    if [[ $(wc -l <entries) -ne $1 ]]; then
        echo "Expected $1 entries"
        cat pipeline.log
        exit 1
    fi
}

check() {
    local entry
    entry=$(grep -F "$1" entries || true)
    if [[ -z $entry || $entry == *$'\n'* || $entry != *"level=\\\"$2\\\""* ]]; then
        echo "Expected one $1 with level $2"
        cat entries
        exit 1
    fi
}

refuse() {
    if render "$1" || ! grep -Fq "$2" render.log; then
        echo "Expected a refusal mentioning $2"
        cat render.log
        exit 1
    fi
}

start '{}'
send 'INFO #default'
stop 1
check '#default' error

for metadata in false true; do
    start "{\"structured_metadata\":$metadata,\"level_from_message\":true,\"strip_ansi\":true}"
    send 'ERROR worker received level=info #leading'
    send 'level=warn message=ERROR #logfmt'
    send 's6-rc: info: started #prefix'
    send $'\033[31mWARNING\033[0m #colour'
    send 'plain stderr #plain'
    send 'INFO system #host' ''
    send 'ERROR stdout #stdout' ssh info
    send '2026/01/01 00:01:02 [warn] INFO #bracket'
    send 'CRITICAL failed #critical'
    send 'disk info: low #prose'
    stop 10
    check '#leading' error
    check '#logfmt' warning
    check '#prefix' info
    check '#colour' warning
    check '#plain' error
    check '#host' error
    check '#stdout' info
    check '#bracket' warning
    check '#critical' crit
    check '#prose' error
done

# Changing the output key must leave the selectors on container_name working.
for metadata in false true; do
    start "{\"structured_metadata\":$metadata,\"level_from_message\":true,\"container_label\":\"container\",\"stream_labels\":[\"container_name\",\"level\"]}"
    send 'INFO #renamed'
    send 'INFO #system' ''
    stop 2
    check '#renamed' info
    check '#system' error
    grep -F '#renamed' entries | grep -Fq 'container=\"ssh\"'
    if grep -Fq 'container_name' entries || grep -F '#system' entries | grep -Fq 'container='; then
        echo "Duplicate or spurious container label"
        cat entries
        exit 1
    fi
done

start '{"stream_labels":["container_name","level"],"container_label":"container"}'
send 'INFO #renameonly'
stop 1
check '#renameonly' error
grep -Fq 'container=\"ssh\"' entries
if grep -Fq 'container_name' entries; then echo "Original label leaked"; exit 1; fi

start '{"stream_labels":["container_name"],"container_label":"container","level_from_message":true,"stderr_info_containers":"ssh"}'
send 'plain stderr #nolevel'
stop 1
grep -Fq 'container=\"ssh\"' entries
if grep -Fq 'level=\"' entries || grep -Fq 'container_name' entries; then
    echo "Temporary labels leaked"
    cat entries
    exit 1
fi

for derive in false true; do
    start "{\"structured_metadata\":true,\"level_from_message\":$derive,\"container_label\":\"container\"}"
    send 'INFO #meta'
    stop 1
    if [[ $derive == true ]]; then check '#meta' info; else check '#meta' error; fi
    grep -Fq '\"container\":\"ssh\"' entries
    if grep -Eq 'container_name|container=' entries; then
        echo "Expected the container only as metadata"
        cat entries
        exit 1
    fi
done

for name in '1invalid' '__internal' 'level' 'job' 'host' 'priority' 'service_name' 'bad-name' 'bad\n' 'bad\"name'; do
    refuse "{\"container_label\":\"$name\"}" container_label
done
for metadata in false true; do
    start "{\"structured_metadata\":$metadata,\"level_from_message\":true,\"container_label\":\"container\",\"stderr_info_containers\":\"ssh|logger\"}"
    send 'plain stderr #chosen'
    send 'plain stderr #other' ssh-other
    send 'ERROR worker received level=info #explicit' logger
    send 'level=warn message=ERROR #warning'
    send 'caller=path/xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx level=debug #late'
    send 'plain stderr #unrelated' ssh warning
    stop 6
    check '#chosen' info
    check '#other' error
    check '#explicit' error
    check '#warning' warning
    check '#late' debug
    check '#unrelated' warning
    if [[ $metadata == false ]] && grep -Eq 'container(_name)?=' entries; then
        echo "Setting a key should not add it to stream_labels"
        cat entries
        exit 1
    fi
done

start '{"level_from_message":true,"stderr_info_containers":".*"}'
send 'plain stderr #all'
send 'plain stderr #noncontainer' ''
send 'audit: type=1400 audit(0.1:42): apparmor=DENIED operation=open name=/synthetic/example #audit' ''
stop 3
check '#all' info
check '#noncontainer' error
check '#audit' error
grep -Fq 'apparmor=DENIED operation=open name=/synthetic/example' entries

start '{"stderr_info_containers":"ssh"}'
send 'plain stderr #ignored'
stop 1
check '#ignored' error

for key in stderr_info_containers multiline_containers; do
    for bad in 'a|b)' 'a++' '(?i)ssh' 'bad\"name'; do
        refuse "{\"$key\":\"$bad\"}" "$key"
    done
done
refuse '{"stderr_info_containers":"ssh\n"}' stderr_info_containers
render '{"raw_config":true,"additional_config":"loki.echo \"raw\" {}","container_label":"job","stderr_info_containers":"(?i)"}'
echo "Generated pipeline fixtures passed"
