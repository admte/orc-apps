# openhands

Runs [OpenHands Agent Canvas](https://github.com/OpenHands/OpenHands), a self-hosted web UI for
coding agents, from its Docker image `ghcr.io/openhands/agent-canvas`. The UI is on port **3000**
at `http://<machine>:3000/canvas`. It is not on 8000, so the app can share a machine with the
`vllm` app.

If the machine has no Docker, the app installs it the same way the `docker` app does, so it works
on its own in a pool. The version is an Agent Canvas release, such as `1.57.0`. Leave it empty to
get the latest stable release when the app is installed. The image is pinned by the digest pulled
at install, so a restart always runs the same image.

It needs no settings.

## Signing in

The UI asks for a session key, from anyone who opens it. The key is never shown in the page and
never written to the logs. It is generated on first start and kept in the state volume. To read
it on the machine:

```sh
docker exec openhands cat /home/openhands/.openhands/agent-canvas/api-key.txt
```

## Connecting a model

Agent Canvas takes its LLM only in the UI, under **Settings → LLM**. It does not read a base URL,
model or API key from its environment at startup, so this app has no parameters for them. To use
the `vllm` app on the same machine, choose an OpenAI-compatible provider and enter:

- base URL: `http://<machine>:8000/v1`. Not `localhost`: that is the container itself.
- model: `openai/<the model vllm serves>`, for example `openai/meta-llama/Llama-3.1-8B-Instruct`
- API key: any non-empty value, unless vLLM was started with one

The settings are stored encrypted in the state volume and survive restarts and version changes.

## Where things are kept

- `openhands-state`, a Docker volume: settings, secrets, conversations and the session key
- `/var/lib/openhands/projects`, mounted at `/projects`: the code the agent works on. The agent
  can read and change anything here. The directory belongs to uid 10001, the image's user.
- `/opt/openhands/<version>`: which image each installed version runs

Uninstalling removes the version's image, but keeps the volume, the projects directory and Docker,
because they hold your work. To remove them by hand:

```sh
docker volume rm openhands-state
rm -rf /var/lib/openhands
```

## Limitations

- The agent runs inside the Agent Canvas container, with its own tools. This app does not give it
  the host's Docker socket.
- Upstream publishes no signature or checksum for the image. The app trusts ghcr.io over TLS and
  pins the digest it pulled.
- Only one version runs at a time on a machine: every version uses the same container name and
  port.
- Each release's image is about 1.8 GB to download and 7 GB on disk. During a version change both
  images are on the machine until the old version is uninstalled, so allow about 15 GB free.

Runs on Linux (amd64, arm64) with systemd: Ubuntu, Debian and RHEL-compatible systems, as for the
`docker` app.
