# Unraid and Docker

The `Dockerfile` builds a server image: the engine for one CUDA architecture (sm_86 by default), the Python server and
its pinned dependencies. `unraid/basalt-ampere.xml` is the Unraid template for it. The image runs on any Linux host
with the NVIDIA container runtime; Unraid gets that from the Nvidia Driver plugin.

## Requirements

- An NVIDIA Ampere GPU (RTX 3090), and a driver of the 580 series or newer (CUDA 13). On Unraid, install the
  Nvidia Driver plugin and reboot.
- System RAM for the experts the GPU does not hold. The default config caps the RAM expert cache at 27.5 GiB.
- About 75 GiB on an SSD for the IQ3_XXS model file. The engine reads experts and embedding rows from it while
  serving, so a hard-disk array share is too slow.

## The image

Published images come from the `docker` workflow (`.github/workflows/docker.yml`), run by hand or by a `v*` tag. It
pushes `ghcr.io/<owner>/basalt-ampere` with the tags `latest`, the version and the commit. A new GHCR package is
private; set it to public so Unraid can pull it without logging in.

To build it yourself on any x86-64 Linux machine with Docker (no GPU needed to build):

```sh
docker build -t ghcr.io/wickeddoc/basalt-ampere:latest .
docker save ghcr.io/wickeddoc/basalt-ampere:latest | ssh root@tower docker load
```

| Build argument | Default | What it sets |
| --- | --- | --- |
| `CUDA_ARCH` | `86` | The CUDA architecture; `120` builds the inherited Blackwell path. |
| `CUDA_VERSION` | `13.0.2` | The CUDA toolkit and runtime base image. |
| `BUILD_JOBS` | all cores | Parallel compile jobs; lower it when the build machine runs out of RAM. |

## Installing on Unraid

1. Copy `unraid/basalt-ampere.xml` to `/boot/config/plugins/dockerMan/templates-user/` on the server.
2. Docker > Add Container, select the `basalt-ampere` template.
3. Set the API key. Set GPU to the RTX 3090's UUID (shown on the Nvidia Driver plugin page) when the server has
   more than one NVIDIA card.
4. Point Models at an SSD: a pool path (`/mnt/cache/...`) or an exclusive share. The default under appdata is
   on the pool that holds appdata; exclude it from appdata backups.
5. Apply. The first start downloads the model; the log prints progress every minute. A restart resumes it.

The template adds `--runtime=nvidia --ulimit memlock=-1:-1 --stop-timeout=120`: the GPU, unlimited locked memory for
the pinned expert copy, and time for a clean unload. Post Arguments go to `basalt serve` after the config
(`--parallel 2`, say); they win over the config file.

The web UI is at `http://SERVER:8088/` and the OpenAI-compatible base URL is `http://SERVER:8088/v1`. The page needs
no key; `/v1/*` needs it as `Authorization: Bearer KEY` or `x-api-key`.

## Without Unraid

```sh
docker run -d --name basalt --runtime=nvidia --ulimit memlock=-1:-1 --stop-timeout=120 \
  -e BASALT_API_KEY=change-me -e PUID=$(id -u) -e PGID=$(id -g) \
  -v /srv/basalt/config:/config -v /srv/basalt/models:/models -p 8088:8088 \
  ghcr.io/wickeddoc/basalt-ampere:latest
```

`--gpus all` works in place of `--runtime=nvidia` where the NVIDIA Container Toolkit is set up for Docker.

## Settings

The first start writes `/config/basalt_config.json`. It is the repository's `basalt_config.json` with container paths:
the model in `/models`, the expert profile in `/config/profiles`, and the server listening on `0.0.0.0`. Edit it and
restart the container; every setting is in [configuration](configuration/index.md). Keep the port at 8088 inside the
container (the health check uses it) and change the host side of the port mapping instead.

| Variable | Default | What it does |
| --- | --- | --- |
| `BASALT_API_KEY` | none | Passed as `--api-key`. Without it the server is open to the network and says so. |
| `BASALT_HF_REPO` | `jesdga/Qwen3.8-Flash-Next-Basalt` | Where a missing model file is fetched from, by its file name in the config. Empty turns the download off. |
| `BASALT_HF_REVISION` | `a229744b…` | The repository commit to fetch. The default holds model-file version 1, the version this engine reads; the repository's `main` holds version 2. |
| `HF_TOKEN` | none | Sent with the download, for a private or gated repository. |
| `PUID`, `PGID` | `99`, `100` | The user and group the server runs as; Unraid's `nobody:users`. `PUID=0` keeps root. |
| `NVIDIA_VISIBLE_DEVICES` | `all` | The cards the container sees; `gpu` in the config numbers only these. |

A downloaded file is checked against the SHA-256 the repository lists for it; a mismatch deletes it and the next
start downloads it again. A model already on the server is used as it is: put it in the Models folder under the name
the config gives.

## Running notes

- Memory: the engine reads the container's memory limit and CPU quota and plans within them. A container memory
  limit too small for the load is refused at start with the limit it found. Free RAM taken later by other
  containers or VMs is handled by the RAM guard (`ram-guard-gib`).
- Stopping sends SIGTERM: the server unloads the engine and saves the expert profile before it exits.
- `/config/.cache/basalt` holds the tokenizer and vision files unpacked from the model; it is rebuilt when absent.
- The server's own `network` start-up lines name the container's addresses, not the server's.
