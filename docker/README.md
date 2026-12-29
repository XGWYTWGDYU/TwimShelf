# TwimShelf server with Docker

English | [简体中文](README.zh-CN.md)

## Install

```bash
docker run -d --name twimshelf --restart unless-stopped \
  -p 2778:2778 -v /srv/twimshelf:/data \
  -e PUID=$(id -u) -e PGID=$(id -g) \
  ghcr.io/xgwytwgdyu/twimshelf:latest
```

Or use [`compose.yaml`](compose.yaml). It uses host networking, which syncing with other devices needs:

```bash
docker compose -f docker/compose.yaml up -d
```

Then open `http://<server address>:2778` in a browser.

To build the image yourself, run the command below. The finished image is in `build/apps`.

```bash
scripts/build.sh docker
```

## Folders and port

| In the container | What it is |
| --- | --- |
| `/app` | The program. It is replaced with every update |
| `/data` | Everything you keep: `library` (posts and media), `cache` (thumbnails, video covers, fonts), `models`, `exports` (backups and exports), `uploads` (files uploaded for import), `app` (keys, password, settings) |
| `2778` | The port of the web page |

You can map both to whatever you like, for example `-p 8080:2778 -v /srv/twimshelf:/data`.

## Password

The first start makes a random password. It is in the log, and in `/data/app/initial-password.txt`:

```bash
docker logs twimshelf
```

Set your own, with at least 8 characters:

```bash
docker exec -it twimshelf twimshelf passwd
```

For a new random one, add `--random`. After a change, every browser has to sign in again, and `initial-password.txt` is deleted.

## Settings

Set these as environment variables:

| Variable | Default | What it does |
| --- | --- | --- |
| `PUID`, `PGID` | `1000` | The user the server runs as, who also gets to own `/data`. In compose you can use `user:` instead |
| `TL_PASSWORD` | none | Sets the password |
| `TL_ALLOW_PUBLIC` | `false` | Only the local network can connect, including Tailscale (100.64.0.0/10). `true` lets the whole internet in, which is dangerous |
| `TL_DEVICE_NAME` | `TwimShelf Linux Server` | The name other devices and the browser extension see |
| `TL_PORT` | `2778` | The port inside the container |
| `TL_DATA` | `/data` | The data folder inside the container |
| `TL_WEB` | `/app/web` | The folder with the web pages inside the container |

## Features

The same as the Linux desktop app. Several browsers and devices can use it at the same time without harming the data.

## Browser extension

Open **Settings → Browser Extension → Bind a Browser** on the web page, copy the binding text and paste it into the extension. More is in [extension/README.md](../extension/README.md) (Chinese).

## Sync with other devices

Devices find each other over the local network with mDNS. This only reaches the container with host networking (`network_mode: host` or `--network host`). With `-p`, the web page works as usual, but other devices are not found.

If you use a firewall, allow TCP connections to the container and UDP port 5353. The port for syncing is chosen automatically.

## Access from the internet

Connections from the internet are refused by default, also when they come through a reverse proxy. To allow them:

1. Set `TL_ALLOW_PUBLIC=true`.
2. Put the server behind an HTTPS reverse proxy, such as Caddy, Nginx or Cloudflare Tunnel.
3. Set a strong password of your own with `twimshelf passwd`.

There is no guarantee that the server cannot be used to break into your network.

## Update

Your data is in `/data`, outside the container. Get the new image and create the container again with the same `/data`. If the library needs converting, this happens by itself at the next start.

```bash
docker compose -f docker/compose.yaml pull
```

```bash
docker compose -f docker/compose.yaml up -d
```

If you used `docker run`: run `docker pull ghcr.io/xgwytwgdyu/twimshelf:latest`, then `docker rm -f twimshelf`, then your first `docker run` command again with the same options.

## GPU

Local models only run on a GPU, never on the CPU, because of the power it would use. Give the container an NVIDIA, AMD or Intel GPU. Without one, an external model is the better choice.

### AMD and Intel

Pass `/dev/dri` to the container. Graphics cards and built-in graphics from recent years work.

```bash
docker run -d --name twimshelf --device /dev/dri -p 2778:2778 -v /path/to/data:/data ghcr.io/xgwytwgdyu/twimshelf:latest
```

With compose, turn on these lines in [`compose.yaml`](compose.yaml). They are already there; remove the `# ` in front:

```yaml
    devices:
      - /dev/dri:/dev/dri
```

You don't have to set permissions. The server joins the groups that own `/dev/dri` by itself.

### NVIDIA

For RTX 20 cards and later.

1. Install the NVIDIA driver and the [NVIDIA Container Toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html).
2. Start the container with `--gpus all`:

   ```bash
   docker run -d --name twimshelf --gpus all -p 2778:2778 -v /path/to/data:/data ghcr.io/xgwytwgdyu/twimshelf:latest
   ```

   With compose, turn on these lines in [`compose.yaml`](compose.yaml):

   ```yaml
       deploy:
         resources:
           reservations:
             devices:
               - driver: nvidia
                 count: all
                 capabilities: [gpu]
   ```

3. Download the CUDA component on the AI page. It is kept in `/data`, so you only do this once. Images up to 2.3.0 had CUDA built in; after updating from one of them, download it once.

### More than one GPU

The server times each GPU on a real task and uses the fastest. It compares them again when a GPU is added or removed. An NVIDIA card can appear twice, once with CUDA and once with Vulkan. The results are in the log, for example `local ai: CUDA0 (…) 412 ms`.
