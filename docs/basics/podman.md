# Podman

The setup can run on [Podman](https://podman.io/) instead of Docker. Podman runs the containers through its Docker compatible API, using `docker-compose` as the compose provider of `podman compose`. This has been tested with rootless Podman on Linux.

## Requirements

- Podman and `docker-compose` (Podman uses it for `podman compose` when installed)
- The Podman API socket, which the proxy and the log collection use to find the other containers:

```bash
systemctl --user enable --now podman.socket
```

- Rootless Podman can only listen on ports from 1024 by default. The proxy needs the ports 80 and 443, so allow lower ports:

```bash
echo 'net.ipv4.ip_unprivileged_port_start=80' | sudo tee /etc/sysctl.d/50-unprivileged-ports.conf
sudo sysctl --system
```

## Setup

`./bootstrap.sh` and the scripts in `scripts/` use Podman if Docker is not installed, if no Docker daemon is running, or if the `docker` command is Podman's Docker emulation (`podman-docker`). If Docker is installed but its daemon is not running, they print a note that they use Podman.

`./bootstrap.sh` checks the requirements above and adds the location of the Podman socket to the `.env` file it creates:

```bash
DOCKER_SOCKET=/run/user/1000/podman/podman.sock
```

If you already have a `.env` file, add this line yourself. Get the path of the socket with:

```bash
podman info --format '{{.Host.RemoteSocket.Path}}'
```

Running `./bootstrap.sh` again with an existing `.env` file reports a missing `DOCKER_SOCKET`.

Use `podman compose` instead of `docker compose` for all commands, for example:

```bash
podman compose up -d nextcloud
```

## Differences to Docker

- SELinux labeling is disabled for the containers that mount files from the host, otherwise they can not read your source code or the Podman socket on systems with SELinux enabled.
- Xdebug connects to `host.docker.internal`, which Podman maps to the IP address of your machine and not to `127.0.0.1`. Your IDE needs to listen for Xdebug on all interfaces.
- The web server logs show the IP address of the proxy as the client address.
- The AppAPI containers have not been tested with Podman. `appapi-dsp-https` binds to the Docker bridge address `172.17.0.1` by default, which does not exist with Podman.
