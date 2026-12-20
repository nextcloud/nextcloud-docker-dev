#!/usr/bin/env bash

set -e
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" &> /dev/null && pwd)
# shellcheck source=example.env
source "${SCRIPT_DIR}/../.env"
# shellcheck source=scripts/functions.sh
source "${SCRIPT_DIR}/functions.sh"
cd "${SCRIPT_DIR}/.."

show_help() {
    cat << EOF
$0: Reinstall a Nextcloud instance from scratch
Usage:
    $0 [PARAMS] [INSTANCE]

INSTANCE is master (the default, the nextcloud container with the server checkout of
REPO_PATH_SERVER), a stable major version (34) or a stable container name (stable34).

The container, its config, data and apps-writable volumes and its database are removed.
The container is then started again and installs Nextcloud from its server checkout
(admin/admin).

Before the installation, the checkouts in apps-extra and apps-shared of the apps that will be
enabled (those given with --apps or --git, and the defaultEnabled apps of core/shipped.json,
which the installation enables itself) get their PHP dependencies (composer, when vendor/ is
missing) and their JavaScript (npm ci and npm run build in a node:MAJOR container, MAJOR from
engines.node in package.json, when js/ is missing or empty). Other checkouts are not touched.

Possible options for PARAMS:
  --apps/-a APPS     Comma separated app IDs to set up after the installation. An app whose code is
                     in the instance (server, apps-extra, apps-shared) is enabled. Any other app is
                     installed from the app store, or, if the app store has no release for this
                     version (activity, circles, notifications, viewer), cloned and built as with
                     --git. Can be given more than once.
  --git/-g APPS      Comma separated app IDs to clone from https://github.com/nextcloud/APP into
                     apps-extra, build and enable, also when the app store has them. The branch is
                     main, or master if the app has no main, for master and stableVERSION for a
                     stable instance, unless given as APP@BRANCH. An existing checkout is kept.
                     Can be given more than once.
  --shipped/-s       Clone every app listed in shippedApps of the instance's core/shipped.json that
                     is not part of the server checkout into apps-extra (same branches as --git)
                     and build it, so all shipped apps are available. The installation enables
                     the defaultEnabled ones; the others can be enabled with occ app:enable.
                     Apps without a public repository (support) are skipped with a warning.
  --yes/-y           Do not ask for confirmation
  --timeout SECONDS  Maximum time to wait for the installation (Default: 600)
  --help/-h          Print this help and exit

Examples:

    $0
        Reinstall the master instance

    $0 -a forms 34
        Reinstall the stable34 instance, then enable forms

    $0 -a forms,activity,circles,notifications,viewer stable34
        Reinstall the stable34 instance, then enable forms and set up the other apps from their
        existing checkouts or from git

    $0 -g circles,activity -a forms 34
        Reinstall stable34, check out circles and activity on stable34 if missing, enable them and forms

    $0 --shipped -a forms
        Reinstall the master instance with all shipped apps checked out and built, then enable forms
EOF
}

container=
apps=
git_apps=
shipped=
assume_yes=
timeout=600

while [ $# -gt 0 ]
do
    case "$1" in
        --apps|-a)
            apps="${apps:+$apps,}$2"
            shift
            ;;
        --git|-g)
            git_apps="${git_apps:+$git_apps,}$2"
            shift
            ;;
        --shipped|-s)
            shipped=1
            ;;
        --yes|-y)
            assume_yes=1
            ;;
        --timeout)
            timeout="$2"
            shift
            ;;
        --help|-h)
            show_help
            exit
            ;;
        *)
            container="$1"
            ;;
    esac
    shift
done

if [[ $container =~ ^[0-9]+$ ]]
then
    container="stable$container"
fi
case "$container" in
    ''|master|main|nextcloud)
        container=nextcloud
        server_dir="${REPO_PATH_SERVER}"
        default_branches="main master"
        ;;
    stable[0-9]*)
        server_dir="${STABLE_ROOT_PATH}/$container"
        default_branches="$container"
        ;;
esac
if [ -z "$server_dir" ] || [[ ! $container =~ ^(nextcloud|stable[0-9]+)$ ]]
then
    show_help
    exit 1
fi
if ! docker_compose config --services | grep -qx "$container"
then
    echo "❌ There is no $container service in the compose setup"
    exit 1
fi
if [ ! -f "$server_dir/version.php" ]
then
    echo "❌ No server checkout at $server_dir, see docs/basics/stable-versions.md"
    exit 1
fi

sql=${SQL:-mysql}
case "$sql" in
    mysql|pgsql|sqlite) ;;
    *)
        echo "❌ Resetting is supported for SQL=mysql, pgsql and sqlite, not $sql"
        exit 1
        ;;
esac

occ() {
    docker_compose exec -T --user www-data "$container" ./occ "$@"
}

# Installs the PHP dependencies and builds the JavaScript of an app checkout when they are missing.
# HOST_DIR is the checkout on the host, CONTAINER_DIR the same directory in the container.
build_app() {
    local app="$1" host_dir="$2" container_dir="$3"
    if [ -f "$host_dir/composer.json" ] && [ ! -d "$host_dir/vendor" ]
    then
        echo "📦 Installing the PHP dependencies of $app"
        docker_compose run --rm --no-deps -T --entrypoint composer --user "$(id -u):$(id -g)" \
            -e COMPOSER_HOME=/tmp/composer "$container" \
            install --no-dev --no-interaction --no-progress --working-dir="$container_dir"
    fi
    if [ -f "$host_dir/package.json" ] && grep -q '"build":' "$host_dir/package.json" \
        && [ -z "$(ls -A "$host_dir/js" 2> /dev/null)" ]
    then
        local node_major
        node_major=$(sed -n 's/.*"node": *"[^0-9]*\([0-9][0-9]*\).*/\1/p' "$host_dir/package.json" | head -1)
        node_major=${node_major:-24}
        echo "🛠 Building the JavaScript of $app with Node $node_major"
        "$(get_container_engine)" run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -e npm_config_update_notifier=false \
            -v "$host_dir:/app" -w /app "node:$node_major" \
            sh -c 'npm ci --no-audit --no-fund && npm run build'
    fi
}

# Clones nextcloud/APP into apps-extra unless it is checked out there, using the first of the
# space separated BRANCHES that exists
clone_app() {
    local app="$1" branches="$2" branch
    local target="$extra_dir/$app"
    if [ -d "$target" ]
    then
        echo "📂 $app is already checked out at $target, keeping it"
        return
    fi
    for branch in $branches
    do
        if GIT_TERMINAL_PROMPT=0 git ls-remote --exit-code --heads "https://github.com/nextcloud/$app.git" "$branch" &> /dev/null
        then
            echo "⬇ Cloning $app ($branch) into $target"
            GIT_TERMINAL_PROMPT=0 git clone --branch "$branch" "https://github.com/nextcloud/$app.git" "$target"
            return
        fi
    done
    echo "❌ Could not clone nextcloud/$app, no branch ${branches// / or }"
    return 1
}

extra_dir="$server_dir/apps-extra"
shared_dir=$(realpath "${ADDITIONAL_APPS_PATH:-./data/apps-extra}")

if [ -z "$assume_yes" ]
then
    read -r -p "This deletes all users, files and settings of $container and its $sql database. Continue? [y/N] " answer
    [[ $answer =~ ^[yY]$ ]] || exit 1
fi

IFS=',' read -r -a git_ids <<< "$git_apps"
for entry in "${git_ids[@]}"
do
    [ -n "$entry" ] || continue
    branches="$default_branches"
    [[ $entry == *@* ]] && branches="${entry#*@}"
    clone_app "${entry%@*}" "$branches"
done

shipped_apps=" "
if [ -n "$shipped" ]
then
    for app in $(sed -n '/"shippedApps"/,/]/p' "$server_dir/core/shipped.json" | grep -o '"[a-z0-9_]*"' | tr -d '"')
    do
        [ -d "$server_dir/apps/$app" ] && continue
        if clone_app "$app" "$default_branches"
        then
            shipped_apps+="$app "
        else
            echo "⚠ Skipping the shipped app $app"
        fi
    done
fi

default_enabled=$(sed -n '/"defaultEnabled"/,/]/p' "$server_dir/core/shipped.json" | grep -o '"[a-z0-9_]*"' | tr -d '"')
enabled_apps=" $(echo "$default_enabled" | tr '\n' ' ') ${apps//,/ } "
for entry in "${git_ids[@]}"
do
    enabled_apps+="${entry%@*} "
done

for dir in "$extra_dir"/*/ "$shared_dir"/*/
do
    [ -f "$dir/appinfo/info.xml" ] || continue
    dir="${dir%/}"
    app=$(basename "$dir")
    [[ $enabled_apps == *" $app "* || $shipped_apps == *" $app "* ]] || continue
    if [[ $dir == "$extra_dir"/* ]]
    then
        build_app "$app" "$dir" "/var/www/html/apps-extra/$app"
    else
        build_app "$app" "$dir" "/var/www/html/apps-shared/$app"
    fi
done

echo "🗑 Removing the $container container and its volumes"
docker_compose down --volumes "$container"

if [ "$sql" = "mysql" ]
then
    echo "🗑 Dropping the $container MySQL database"
    docker_compose up -d database-mysql
    until docker_compose exec -T database-mysql mysqladmin -uroot -pnextcloud ping --silent &> /dev/null; do sleep 1; done
    docker_compose exec -T database-mysql mysql -uroot -pnextcloud -e "DROP DATABASE IF EXISTS \`$container\`"
elif [ "$sql" = "pgsql" ]
then
    echo "🗑 Dropping the $container PostgreSQL database"
    docker_compose up -d database-pgsql
    until docker_compose exec -T database-pgsql pg_isready -U postgres &> /dev/null; do sleep 1; done
    docker_compose exec -T database-pgsql psql -U postgres -c "DROP DATABASE IF EXISTS \"$container\""
fi

echo "🚀 Starting $container"
docker_compose up -d "$container"

echo "⏳ Waiting for the installation (up to ${timeout}s)"
waited=0
until occ status --output=json 2> /dev/null | grep -q '"installed":true'
do
    if docker_compose logs "$container" 2> /dev/null | grep -q "Server installation failed"
    then
        echo "❌ The installation of $container failed:"
        docker_compose logs --no-log-prefix "$container" 2> /dev/null | grep -A 3 "unhandled exception" | head -8
        exit 1
    fi
    if [ "$waited" -ge "$timeout" ]
    then
        echo "❌ $container is not installed after ${timeout}s, check: docker compose logs $container"
        exit 1
    fi
    sleep 5
    waited=$((waited + 5))
done
# The entrypoint keeps configuring the instance after the install, wait until it serves requests
until docker_compose exec -T "$container" test ! -f /var/www/html/installing.html; do sleep 2; done

for entry in "${git_ids[@]}"
do
    [ -n "$entry" ] || continue
    echo "🔌 Enabling ${entry%@*}"
    occ app:enable "${entry%@*}"
done

IFS=',' read -r -a app_ids <<< "$apps"
for app in "${app_ids[@]}"
do
    [ -n "$app" ] || continue
    if occ app:getpath "$app" &> /dev/null
    then
        echo "🔌 Enabling $app"
        occ app:enable "$app"
        continue
    fi
    echo "📦 Installing $app from the app store"
    if ! occ app:install "$app"
    then
        echo "↪ $app is not available in the app store, setting it up from git"
        clone_app "$app" "$default_branches"
        build_app "$app" "$extra_dir/$app" "/var/www/html/apps-extra/$app"
        echo "🔌 Enabling $app"
        occ app:enable "$app"
    fi
done

echo "✅ $container reinstalled: $(occ status --output=json | grep -o '"versionstring":"[^"]*"')"
