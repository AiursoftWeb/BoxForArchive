#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

# The shared stage layout is maintained against BoxForGlobal/deploy.sh.
TARGET_STAGE=0
STACK_FILTER=
# Allow an early starting stage to run infrastructure with an intentionally unmatched filter.
ALLOW_INFRA_ONLY=0

# Preserve the order of business stacks on existing installations.
SORT_STACK_NAMES=1

print_info() { printf '\033[36m[ INFO ]\033[0m %s\n' "$*"; }
print_ok() { printf '\033[32m[  OK  ]\033[0m %s\n' "$*"; }
print_warn() { printf '\033[33m[ WARN ]\033[0m %s\n' "$*"; }
print_error() { printf '\033[31m[FAILED]\033[0m %s\n' "$*" >&2; }
fail() { print_error "$@"; exit 1; }

while (( $# )); do
    case "$1" in
        --stage)
            [[ "${2:-}" =~ ^[0-4]$ ]] || fail '--stage requires an integer from 0 to 4.'
            TARGET_STAGE=$2
            shift 2
            ;;
        --filter)
            [[ -n "${2:-}" && $2 != --* ]] || fail '--filter requires a stack-name substring.'
            STACK_FILTER=$2
            shift 2
            ;;
        -h|--help)
            printf '%s\n' 'Usage: deploy.sh [--stage 0..4] [--filter <stage-4 stack name substring>]'
            exit 0
            ;;
        *) fail "Unknown option: $1" ;;
    esac
done

STAGE4_STACKS=()
if (( SORT_STACK_NAMES )); then
    stack_dirs=(stage4/stacks/*)
else
    mapfile -d '' -t stack_dirs < <(find stage4/stacks -mindepth 1 -maxdepth 1 -type d -print0)
fi
for stack_dir in "${stack_dirs[@]}"; do
    [[ -f "$stack_dir/docker-compose.yml" ]] || continue
    stack_name=${stack_dir##*/}
    if [[ "$stack_name" == *"$STACK_FILTER"* ]]; then
        STAGE4_STACKS+=("$stack_name")
    fi
done
if (( ${#STAGE4_STACKS[@]} == 0 )); then
    if [[ -z "$STACK_FILTER" ]] || (( TARGET_STAGE == 4 || ! ALLOW_INFRA_ONLY )); then
        fail "No stage-4 stack matched the filter '$STACK_FILTER'."
    fi
    print_info "No stage-4 stack matched '$STACK_FILTER'; running infrastructure and shared preparation only."
fi

DOCKER=(sudo docker)
STACK_OPTIONS=(--prune --with-registry-auth)
REGISTRY_LOGGED_IN=0

ENV_FILE=
if [[ -f .env.prod ]]; then
    ENV_FILE=.env.prod
elif [[ -f .env ]]; then
    ENV_FILE=.env
fi
[[ -n "$ENV_FILE" ]] || fail "Missing .env.prod. Copy .env.example and fill in the required values."

get_env_value() {
    local key=$1 line
    [[ -n "$ENV_FILE" ]] || fail "No environment file found for $key."
    line=$(grep -m1 -E "^${key}=" "$ENV_FILE" || true)
    [[ -n "$line" && -n "${line#*=}" ]] || fail "'$key' is missing or empty in $ENV_FILE."
    printf '%s' "${line#*=}"
}

render_compose() {
    local template=$1 line key value
    if [[ -z "$ENV_FILE" ]]; then
        cat -- "$template"
        return
    fi
    # Feed sed the replacements on stdin so credentials stay out of process arguments.
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == *=* && "$line" != \#* ]] || continue
        key=${line%%=*}
        [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
        value=${line#*=}
        value=${value//\\/\\\\}
        value=${value//&/\\&}
        value=${value//\//\\/}
        printf 's/{{%s}}/%s/g\n' "$key" "$value"
    done < "$ENV_FILE" | sed -f - "$template" |
        sed '/{{[A-Z0-9_][A-Z0-9_]*}}/Q1' || {
            print_error "Could not render $template. Check for unresolved Compose variables."
            return 1
        }
}

deploy_stack() {
    local template=$1 stack_name=$2 resolve=$3 compose
    shift 3
    # Render completely before Docker sees the stack. The marker preserves trailing YAML newlines.
    compose=$(render_compose "$template" "$@" && printf '.') || return 1
    print_info "Deploying stack '$stack_name'."
    printf '%s' "${compose%.}" |
        "${DOCKER[@]}" stack deploy --compose-file - --detach "${STACK_OPTIONS[@]}" --resolve-image "$resolve" "$stack_name"
}

ensure_overlay_network() {
    local name=$1
    shift
    if ! "${DOCKER[@]}" network inspect "$name" >/dev/null 2>&1; then
        print_info "Creating overlay network '$name'."
        "${DOCKER[@]}" network create --driver overlay --attachable --scope swarm "$@" "$name" >/dev/null
    fi
}

verify_overlay_network() {
    local name=$1
    [[ $("${DOCKER[@]}" network inspect --format '{{.Driver}} {{.Scope}}' "$name") == 'overlay swarm' ]] ||
        fail "The $name network must be a Swarm overlay."
}

ensure_commands() {
    local missing=()
    local command_name
    for command_name in docker curl jq; do
        command -v "$command_name" >/dev/null 2>&1 || missing+=("$command_name")
    done
    [ "${#missing[@]}" -eq 0 ] || fail "Missing commands: ${missing[*]}. Run ./deploy.sh --stage 0 first."
}

configure_docker_storage_dependency() {
    local temp_file
    local drop_in=/etc/systemd/system/docker.service.d/storage-mounts.conf
    temp_file=$(mktemp)
    cat > "$temp_file" <<'EOF'
[Unit]
RequiresMountsFor=/swarm-vol
ConditionPathIsMountPoint=/swarm-vol
EOF

    sudo mkdir -p "$(dirname "$drop_in")"
    if ! sudo cmp -s "$temp_file" "$drop_in"; then
        sudo install -m 0644 "$temp_file" "$drop_in"
        sudo systemctl daemon-reload
    fi
    rm -f "$temp_file"
}

install_host_dependencies() {
    print_info "Installing the minimal archive host dependencies..."
    sudo apt-get update
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
        ca-certificates curl docker-buildx docker-compose-v2 docker.io jq
    sudo systemctl enable --now docker
    sudo usermod -aG docker "$USER"
    print_ok "Host dependencies are ready."
}

function setup_docker_auto_clean() {
    echo "Configuring watermark-driven Docker cleanup every 30 minutes (with daily prune)..."
    local temp_dir
    local unit
    local changed=0
    temp_dir=$(mktemp -d)

    cat > "$temp_dir/docker-disk-monitor.sh" <<'DISKMON_EOF'
#!/usr/bin/env bash
set -euo pipefail

DOCKER_BIN=${DOCKER_BIN:-/usr/bin/docker}
DF_BIN=${DF_BIN:-df}
FAST_EXIT_PERCENT=${FAST_EXIT_PERCENT:-70}
HIGH_WATERMARK_PERCENT=${HIGH_WATERMARK_PERCENT:-75}
EMERGENCY_WATERMARK_PERCENT=${EMERGENCY_WATERMARK_PERCENT:-90}
DAILY_INTERVAL_SECONDS=${DAILY_INTERVAL_SECONDS:-82800}
PROTECT_WINDOW=${PROTECT_WINDOW:-2h}
BUILDKIT_CONTAINER=${BUILDKIT_CONTAINER:-buildx_buildkit_aiur-global-builder0}
BUILDKIT_HIGH_WATERMARK_MB=${BUILDKIT_HIGH_WATERMARK_MB:-200000}
BUILDKIT_KEEP_STORAGE_MB=${BUILDKIT_KEEP_STORAGE_MB:-100000}
BUILDKIT_EMERGENCY_KEEP_STORAGE_MB=${BUILDKIT_EMERGENCY_KEEP_STORAGE_MB:-50000}
STAMP_FILE=${STAMP_FILE:-/var/lib/docker-disk-monitor/last-daily-prune}
LOCK_FILE=${LOCK_FILE:-/run/docker-disk-monitor.lock}

mkdir -p "$(dirname "$LOCK_FILE")" "$(dirname "$STAMP_FILE")"
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    echo "docker-disk-monitor: another cleanup run is already in progress; exiting."
    exit 0
fi

if [ -n "${DOCKER_ROOT_OVERRIDE:-}" ]; then
    docker_root="$DOCKER_ROOT_OVERRIDE"
else
    docker_root=$("$DOCKER_BIN" info --format '{{.DockerRootDir}}' 2>/dev/null || true)
    if [ -z "$docker_root" ]; then
        echo "docker-disk-monitor: docker daemon is not reachable; exiting."
        exit 0
    fi
fi

fs_percent() {
    local path=$1 out pct
    if ! out=$(LC_ALL=C "$DF_BIN" --output=pcent "$path"); then
        echo "docker-disk-monitor: ERROR: failed to query disk usage for '$path'." >&2
        return 1
    fi
    pct=$(printf '%s\n' "$out" | awk 'NR==2 { gsub(/[^0-9]/, "", $1); print $1 }')
    if ! [[ "$pct" =~ ^[0-9]+$ ]] || [ "$pct" -gt 100 ]; then
        echo "docker-disk-monitor: ERROR: unexpected df output for '$path': $out" >&2
        return 1
    fi
    printf '%s' "$((10#$pct))"
}

get_disk_percent() {
    local root_pct docker_pct
    root_pct=$(fs_percent /) || return 1
    if [ -d "$docker_root" ]; then
        docker_pct=$(fs_percent "$docker_root") || return 1
    else
        docker_pct=$root_pct
    fi
    if [ "$docker_pct" -gt "$root_pct" ]; then
        printf '%s' "$docker_pct"
    else
        printf '%s' "$root_pct"
    fi
}

buildkit_running() {
    local state
    state=$("$DOCKER_BIN" inspect -f '{{.State.Running}}' "$BUILDKIT_CONTAINER" 2>/dev/null || true)
    [ "$state" = "true" ]
}

get_buildkit_mb() {
    local du_out
    du_out=$("$DOCKER_BIN" exec "$BUILDKIT_CONTAINER" buildctl du 2>/dev/null || true)
    printf '%s\n' "$du_out" | awk '
        /^Total:/ {
            val = $2
            num = val
            sub(/[^0-9.].*$/, "", num)
            unit = val
            sub(/^[0-9.]+/, "", unit)
            unit = tolower(unit)
            if (num != "") {
                n = num + 0
                if (unit == "b") mb = n / 1000000
                else if (unit == "kb") mb = n / 1000
                else if (unit == "kib") mb = n * 1024 / 1000000
                else if (unit == "mb") mb = n
                else if (unit == "mib") mb = n * 1048576 / 1000000
                else if (unit == "gb") mb = n * 1000
                else if (unit == "gib") mb = n * 1073741824 / 1000000
                else if (unit == "tb") mb = n * 1000000
                else if (unit == "tib") mb = n * 1099511627776 / 1000000
                else mb = 0
                printf "%.0f\n", mb
                found = 1
                exit
            }
        }
        END { if (!found) print 0 }
    '
}

run_protected_prune() {
    "$DOCKER_BIN" system prune -a -f --filter "until=${PROTECT_WINDOW}"
    if buildkit_running; then
        "$DOCKER_BIN" exec "$BUILDKIT_CONTAINER" buildctl prune --all \
            --keep-storage "$BUILDKIT_KEEP_STORAGE_MB" \
            --keep-duration "$PROTECT_WINDOW" || true
    fi
}

run_emergency_prune_if_needed() {
    local post_pct
    post_pct=$(get_disk_percent)
    if [ "$post_pct" -ge "$EMERGENCY_WATERMARK_PERCENT" ]; then
        echo "docker-disk-monitor: disk usage still ${post_pct}% (>= ${EMERGENCY_WATERMARK_PERCENT}%) after protected prune; running emergency prune."
        "$DOCKER_BIN" system prune -a -f
        if buildkit_running; then
            "$DOCKER_BIN" exec "$BUILDKIT_CONTAINER" buildctl prune --all \
                --keep-storage "$BUILDKIT_EMERGENCY_KEEP_STORAGE_MB" || true
        fi
        post_pct=$(get_disk_percent)
    fi
    echo "docker-disk-monitor: cleanup complete; disk usage is now ${post_pct}% (docker_root=${docker_root})."
}

now=${NOW_EPOCH:-$(date +%s)}
daily_due=1
if [ -f "$STAMP_FILE" ]; then
    last_daily=$(cat "$STAMP_FILE" 2>/dev/null || true)
    if [[ "$last_daily" =~ ^[0-9]+$ ]] && [ $((now - last_daily)) -lt "$DAILY_INTERVAL_SECONDS" ]; then
        daily_due=0
    fi
fi

disk_pct=$(get_disk_percent)
buildkit_mb=0
has_buildkit=0
if buildkit_running; then
    has_buildkit=1
fi

if [ "$daily_due" -eq 0 ] && [ "$disk_pct" -lt "$FAST_EXIT_PERCENT" ]; then
    if [ "$has_buildkit" -eq 0 ]; then
        exit 0
    fi
    buildkit_mb=$(get_buildkit_mb)
    if [ "$buildkit_mb" -le "$BUILDKIT_HIGH_WATERMARK_MB" ]; then
        exit 0
    fi
elif [ "$has_buildkit" -eq 1 ]; then
    buildkit_mb=$(get_buildkit_mb)
fi

if [ "$daily_due" -eq 1 ]; then
    echo "docker-disk-monitor: daily cleanup due (disk=${disk_pct}%, docker_root=${docker_root}, buildkit=${buildkit_mb}MB); pruning data older than ${PROTECT_WINDOW}."
    run_protected_prune
    printf '%s\n' "$now" > "${STAMP_FILE}.tmp"
    mv -f "${STAMP_FILE}.tmp" "$STAMP_FILE"
    run_emergency_prune_if_needed
    exit 0
fi

if [ "$disk_pct" -ge "$HIGH_WATERMARK_PERCENT" ] || [ "$buildkit_mb" -gt "$BUILDKIT_HIGH_WATERMARK_MB" ]; then
    echo "docker-disk-monitor: watermark triggered (disk=${disk_pct}% >= ${HIGH_WATERMARK_PERCENT}% or buildkit=${buildkit_mb}MB > ${BUILDKIT_HIGH_WATERMARK_MB}MB; docker_root=${docker_root}); pruning data older than ${PROTECT_WINDOW}."
    run_protected_prune
    run_emergency_prune_if_needed
    exit 0
fi

echo "docker-disk-monitor: watch band (disk=${disk_pct}%, buildkit=${buildkit_mb}MB, docker_root=${docker_root}); below ${HIGH_WATERMARK_PERCENT}% watermark, skipping prune."
DISKMON_EOF

    # Keep the existing unit names so upgrades replace the old 23-hour timer.
    cat > "$temp_dir/docker-disk-monitor.service" <<'EOF'
[Unit]
Description=Check Docker disk usage and prune unused Docker data
After=docker.service

[Service]
Type=oneshot
ExecCondition=/usr/bin/systemctl is-active --quiet docker.service
ExecStart=/usr/local/bin/docker-disk-monitor.sh
User=root
EOF

    cat > "$temp_dir/docker-disk-monitor.timer" <<'EOF'
[Unit]
Description=Check Docker disk usage every 30 minutes and run daily cleanup

[Timer]
OnActiveSec=5m
OnUnitActiveSec=30m
RandomizedDelaySec=1m
Unit=docker-disk-monitor.service

[Install]
WantedBy=timers.target
EOF

    if ! sudo cmp -s "$temp_dir/docker-disk-monitor.sh" "/usr/local/bin/docker-disk-monitor.sh"; then
        sudo install -m 0755 "$temp_dir/docker-disk-monitor.sh" "/usr/local/bin/docker-disk-monitor.sh"
        changed=1
    fi

    for unit in docker-disk-monitor.service docker-disk-monitor.timer; do
        if ! sudo cmp -s "$temp_dir/$unit" "/etc/systemd/system/$unit"; then
            sudo install -m 0644 "$temp_dir/$unit" "/etc/systemd/system/$unit"
            changed=1
        fi
    done
    rm -rf "$temp_dir"

    if [ "$changed" -eq 1 ]; then
        sudo systemctl daemon-reload
        sudo systemctl enable docker-disk-monitor.timer
        sudo systemctl restart docker-disk-monitor.timer
    else
        # Starting an already active timer leaves its schedule unchanged.
        sudo systemctl enable --now docker-disk-monitor.timer
    fi
}

configure_docker_daemon() {
    if sudo test -f /etc/docker/daemon.json && sudo jq -e '."userland-proxy" == false' /etc/docker/daemon.json >/dev/null; then
        return
    fi
    [ "$(sudo docker info --format '{{.Swarm.LocalNodeState}}')" = "inactive" ] || fail "Configure userland-proxy=false during maintenance before deploying."
    local config
    config=$(mktemp)
    if sudo test -f /etc/docker/daemon.json; then sudo cat /etc/docker/daemon.json; else echo '{}'; fi | jq '. + {"userland-proxy": false}' > "$config"
    sudo dockerd --validate --config-file="$config"
    sudo install -D -m 0644 "$config" /etc/docker/daemon.json
    rm -f "$config"
    sudo systemctl restart docker.service
}

function ensure_docker_network() {
    local swarm
    swarm=$(sudo docker info --format '{{.Swarm.LocalNodeState}} {{.Swarm.ControlAvailable}} {{.Swarm.Nodes}}')
    [[ "$swarm" = "inactive false 0" || "$swarm" = "active true 1" ]] || { echo "Expected a new host or an independent Swarm manager." >&2; return 1; }
    sudo test ! -f /var/lib/box-docker-network/pending.json || { echo "Finish the pending network migration before deploying." >&2; return 1; }
    sudo jq -e '."userland-proxy" == false' /etc/docker/daemon.json >/dev/null || { echo "Configure userland-proxy=false before initializing the gateway." >&2; return 1; }
    if sudo docker network inspect docker_gwbridge >/dev/null 2>&1; then
        [ "$(sudo docker network inspect --format '{{.Driver}} {{.EnableIPv6}} {{index .Options "com.docker.network.bridge.name"}}' docker_gwbridge)" = "bridge true docker_gwbridge" ] || { echo "Existing Docker gateway is not dual-stack; migrate it before deploying." >&2; return 1; }
    else
        [ "$swarm" = "inactive false 0" ] || { echo "Active Swarm has no gateway; repair it before deploying." >&2; return 1; }
        sudo docker network create --driver bridge --ipv6 --opt com.docker.network.bridge.name=docker_gwbridge --opt com.docker.network.bridge.enable_icc=false --opt com.docker.network.bridge.enable_ip_masquerade=true docker_gwbridge
    fi
    if [ "$swarm" = "inactive false 0" ]; then
        sudo docker swarm init --advertise-addr "$(hostname -I | awk '{print $1}')"
    fi
}

ensure_independent_swarm() {
    configure_docker_daemon
    ensure_docker_network
    sudo docker node ls >/dev/null 2>&1 || fail "This node is not a Swarm manager. BoxForArchive must remain independent."
    local node_count
    node_count=$(sudo docker node ls -q | wc -l | tr -d ' ')
    [ "$node_count" = "1" ] || fail "This Swarm contains $node_count nodes. BoxForArchive requires exactly one node."

    local allowed='^(incoming|download|gitea|peertube|shepherd|offline-bundles|swarm-watchdog)$'
    local unknown_stacks
    unknown_stacks=$(sudo docker stack ls --format '{{.Name}}' | grep -Ev "$allowed" || true)
    [ -z "$unknown_stacks" ] || fail "Unknown legacy stacks are still present: $(echo "$unknown_stacks" | tr '\n' ' ')"
}

ensure_caddy_data_directory() {
    sudo mkdir -p /swarm-vol/sites-data
}

login_to_registry() {
    [ "$REGISTRY_LOGGED_IN" = "1" ] && return
    local host username password verification_image
    host=$(get_env_value REGISTRY_HOST)
    username=$(get_env_value REGISTRY_USERNAME)
    password=$(get_env_value REGISTRY_PASSWORD)
    verification_image=$(get_env_value REGISTRY_VERIFICATION_IMAGE)

    print_info "Logging in to $host..."
    printf '%s' "$password" | sudo docker login "$host" --username "$username" --password-stdin
    unset password
    sudo docker manifest inspect "$host/$verification_image" >/dev/null
    REGISTRY_LOGGED_IN=1
    print_ok "PubHub access verified with $verification_image."
}

validate_recovered_data() {
    local stack_name=$1
    case "$stack_name" in
        download)
            sudo test -d /swarm-vol/download-data || fail "Missing /swarm-vol/download-data; refusing to create an empty download service."
            sudo find /swarm-vol/download-data -type f -print -quit | grep . >/dev/null || fail "Download data contains no files."
            ;;
        gitea)
            sudo test -s /swarm-vol/gitea-data/gitea/gitea.db || fail "Missing recovered Gitea database."
            ;;
        peertube)
            sudo test -s /swarm-vol/peertube/config/local-production.json || fail "Missing recovered PeerTube configuration."
            sudo test -s /swarm-vol/peertube/db17/PG_VERSION || fail "Missing restored PeerTube PostgreSQL 17 cluster."
            local postgres_version
            postgres_version=$(sudo cat /swarm-vol/peertube/db17/PG_VERSION)
            [ "$postgres_version" = "17" ] || fail "PeerTube requires the restored PostgreSQL 17 cluster; found '$postgres_version'."
            sudo test -d /swarm-vol/peertube/data || fail "Missing recovered PeerTube data directory."
            ;;
    esac
}

stage0() {
    install_host_dependencies
    setup_docker_auto_clean
}

prepare_deployment() {
    ensure_commands
    ensure_independent_swarm
    ensure_overlay_network proxy_app --subnet 10.233.0.0/16 --opt com.docker.network.driver.mtu=1400
    verify_overlay_network proxy_app
    ensure_caddy_data_directory
}

stage2() {
    login_to_registry
    local image_dir=stage2/images/sites
    rm -rf "$image_dir/discovered" "$image_dir/Dist"
    mkdir -p "$image_dir/discovered"
    find stage4/stacks -name '*.conf' -type f -exec cp {} "$image_dir/discovered/" \;

    (
        cd "$image_dir"
        ./build_proxy.sh
    )

    print_info "Building the local archive Caddy image from PubHub base images..."
    sudo docker build --pull --tag boxforarchive/archive-caddy:latest "$image_dir"
    deploy_stack stage2/stacks/incoming/docker-compose.yml incoming never

    # Rebuilt local tags leave the Swarm spec unchanged; recreate Caddy from the local image.
    sudo docker service update --force --no-resolve-image incoming_sites
}

prepare_business_stacks() {
    local stack_name
    login_to_registry
    for stack_name in "${STAGE4_STACKS[@]}"; do
        validate_recovered_data "$stack_name"
    done
}

stage4() {
    local stack_name
    prepare_business_stacks
    for stack_name in "${STAGE4_STACKS[@]}"; do
        deploy_stack "stage4/stacks/$stack_name/docker-compose.yml" "$stack_name" always
    done
}

configure_docker_storage_dependency

if (( TARGET_STAGE <= 0 )); then
    print_info "Stage 0: prepare the host and Swarm."
    stage0
fi

prepare_deployment

if (( TARGET_STAGE <= 2 )); then
    print_info "Stage 2: deploy the incoming proxy."
    stage2
fi

print_info "Stage 4: deploy business stacks."
stage4
"${DOCKER[@]}" stack ls
