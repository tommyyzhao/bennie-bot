# bennie

A small Discord persona bot written entirely in [BAML](https://boundaryml.com).
One program, no host language, no database.

**Status: runs against Discord, and its tests run offline.** What is left is
in [docs/plan.md](docs/plan.md).

## What it does

- Takes a turn on every message in the channels you configure. It may stay silent.
- Remembers by keeping one append-only log per channel and searching it (BM25 plus embeddings).
- Has a short list of tools: shell, files, web, image, music, voice, recall, remember, react, say.
- Lets you reword what it reads of its own past (a word or a regular expression, and its replacements) from a small page, without changing the log.
- Never posts anything except what the persona wrote or generated. Errors go to stderr and one debug channel.

**Anyone who can talk to the bot can run commands as the bot's user**, through
the shell and file tools. Commands get none of the bot's environment, and a
message whose text holds one of the configured secrets is not sent. That check
is literal: it does not see a secret that was encoded or put in a file. Give
the bot a user that owns nothing else, and channels you trust.

## Run

```sh
curl -fsSL https://pkg.boundaryml.com/install.sh | sh -s -- --version 0.26.0
baml test                          # everything runs offline; voice tests need ffmpeg
cp -R example-home ~/bennie-home   # then edit config.toml and prompts/
BENNIE_HOME=~/bennie-home baml run main
```

All personalization lives in `$BENNIE_HOME`: prompts, config, notes, logs.
[example-home/](example-home/) is a working generic one. The secrets its
`*_env` keys name are read from the environment.

To try it with no Discord, set `discord.api_base = "http://127.0.0.1:8080"` in
your copy and run the simulator beside the bot; someone speaks every few seconds:

```sh
baml run discord.simulate -- --addr 127.0.0.1:8080 --channel 100000000000000001 --every_seconds 5
```

To deploy, `baml pack main -o bennie` builds one executable;
[deploy/bennie.service](deploy/bennie.service) is a sample systemd unit. The
machine needs `curl` (uploads) and `ffmpeg` with `ffprobe` (voice messages).

To bring in a channel's past before the first start, from Discord and
optionally from a text archive:

```sh
BENNIE_HOME=~/bennie-home baml run import_channel -- --channel <id> --archive <file>
```

## Read next

- [docs/architecture.md](docs/architecture.md): the design on one page
- [AGENTS.md](AGENTS.md): rules for changing this code
- [docs/baml-notes.md](docs/baml-notes.md): verified facts about the BAML toolchain

## License

[MIT](LICENSE)
