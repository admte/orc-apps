# opencode

Installs the [OpenCode](https://github.com/anomalyco/opencode) coding agent and points it at your own
OpenAI-compatible model server, such as vLLM. OpenCode comes from its official GitHub release
assets, checked against the release's published SHA256SUMS. It does not use the `curl | bash`
installer. Installing another version switches the machine to it and keeps the earlier one.

## Settings

| Setting | Required | What it is for |
|---|---|---|
| `base_url` | yes | The server's OpenAI-compatible API, including `/v1`, e.g. `http://vllm.example.internal:8000/v1`. |
| `model` | yes | The model name as the server lists it under `/v1/models`. For vLLM that is `--served-model-name`, or the model path given to `vllm serve`. |
| `api_key` | no | The bearer token the server expects (vLLM's `--api-key`). Leave it empty when the server needs none. |

You choose the OpenCode version, or get the latest stable release. The catalog offers 2.2.0 and
later, the first releases that publish checksums.

## What it writes

When it starts, the app writes OpenCode's system configuration, `/etc/opencode/opencode.json`,
which applies to every user on the machine. The file adds a provider `vllm-server` that uses the
`openai-compatible` package with your `base_url`. It lists your `model` and makes
`vllm-server/<model>` the default. It also turns off OpenCode's own update checks, since the app
manages the version.

The API key does not go into that file. It is written to `/etc/opencode/api-key`, mode `0600`,
owned by root, and the configuration refers to it as `{file:/etc/opencode/api-key}`. It is never
printed to a log or passed on a command line.

## Lifecycle

- **install** downloads the release for this machine (glibc or musl, x64 or arm64) and checks it
  against `SHA256SUMS`. It unpacks it into `/opt/opencode/<version>/` and links
  `/usr/local/bin/opencode`. A release that publishes no checksum fails.
- **start** writes the configuration below and exits. It runs in `start` rather than `install`, so
  a pool image baked from the install phase carries no API key.
- **uninstall** removes its version, and the link while it still points into that version. When no
  version is left, it also removes the configuration this app wrote.

The scripts also run by hand: `sh install-opencode.sh --version=2.5.1`, then
`BASE_URL=… MODEL=… API_KEY_FILE=… sh start-opencode.sh`. Build with `orc build apps/opencode`.

## Limitations

- **The key is readable by root only.** OpenCode run by root sends it. Another user's OpenCode
  cannot read the file, so it sends no key, which works only with a server that needs none. To let
  other users in, give them read access to `/etc/opencode/api-key` yourself, for example through a
  group.
- **The system configuration outranks user and project settings.** A user can still pick another
  model in a session, but the default model and the `vllm-server` provider are fixed by this file.
- **An existing system configuration is not replaced.** If `/etc/opencode/opencode.json` was not
  written by this app, or `/etc/opencode/opencode.jsonc` exists, start fails and names the file.
  Merge it by hand or remove it.
- **Model limits are OpenCode's defaults** for a model it does not know: a 200,000-token context
  and 32,000-token output, with tool calls on. If your server's `--max-model-len` is smaller, long
  sessions fail when they exceed it. Tool calls need vLLM started with `--enable-auto-tool-choice`
  and a `--tool-call-parser` that matches the model.
- **Removal leaves no OpenCode files of its own** but does not touch what users created in their
  home directories, such as `~/.local/share/opencode`.

## Platforms

Linux on amd64 and arm64, with glibc or musl (Alpine). CPUs without AVX2 get upstream's
`baseline` build. On Alpine the musl build needs `libstdc++` and `libgcc`: install adds them with
`apk` when they are missing, and uninstall leaves them in place. Not packaged for macOS or Windows.
