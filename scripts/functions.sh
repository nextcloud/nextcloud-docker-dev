#!/usr/bin/env bash

# Prints the container engine to use: docker or podman
function get_container_engine() {
    if ! command -v podman >/dev/null 2>&1; then
        echo docker
        return
    fi
    # No Docker or the docker command of podman-docker that runs Podman
    if ! command -v docker >/dev/null 2>&1 || docker --version 2>/dev/null | grep -qi podman; then
        echo podman
        return
    fi
    if docker info >/dev/null 2>&1; then
        echo docker
    else
        echo "ℹ️ No Docker daemon is running, using Podman" >&2
        echo podman
    fi
}

# Prints the compose command for the container engine given as first argument (detected if missing)
function get_docker_compose_command() {
    local ENGINE=${1:-$(get_container_engine)}
    local DCC=
    if [ "$ENGINE" = podman ]; then
        podman compose version >/dev/null 2>/dev/null && DCC='podman compose'
    else
        docker-compose version >/dev/null 2>/dev/null && DCC='docker-compose'
        docker compose version >/dev/null 2>/dev/null && DCC='docker compose'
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
