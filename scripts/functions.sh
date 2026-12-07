#!/usr/bin/env bash

function get_docker_compose_command() {
    local DCC=
    docker-compose version >/dev/null 2>/dev/null && DCC='docker-compose'
    docker compose version >/dev/null 2>/dev/null && DCC='docker compose'
    # Use Podman if there is no Docker daemon to talk to
    if ! docker info >/dev/null 2>/dev/null && podman compose version >/dev/null 2>/dev/null; then
        DCC='podman compose'
    fi
    if [ -z "$DCC" ]; then
        return
    fi
    echo "$DCC"
}

function docker_compose() {
    DCC=$(get_docker_compose_command)
    if [ -z "$DCC" ]; then
        echo "❌ Install docker-compose (or podman with docker-compose) before running this script"
        exit 1
    fi
    $DCC "$@"
}