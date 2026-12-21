# Architecture

```
Discord gateway (WebSocket) ─► ns_discord ─► turn machine (per channel) ─► agent loop ─► tools
                                   ▲                    │                       │
                                   │                    ▼                       ▼
                        post(PersonaReply)        channel log  ◄── recall / remember
                        debug(Diagnostic)         (JSONL files)
```

## Namespaces

| Namespace | Owns |
|---|---|
| `core` | Shared types: `Config`, `Home`, `Message`, `PersonaReply`, `Diagnostic`, the turn machine |
| `discord` | Gateway client, REST, the two send functions, the simulated Discord used by tests |
| `brain` | Prompt skeleton, model chain, context builder, running a turn |
| `memory` | Channel log, BM25, embeddings, `recall`, `remember`, history import |
| `tools` | Shell, files, web, image, music, voice, react, say; media jobs |
| `dash` | The owner's page for the rewording and omission rules |

`main.baml` wires them together: one `Bot` holds the client, the memory, the
brain, a turn state per channel, and the heartbeat timer.

The shell tool runs with `PATH`, `HOME` and `LANG` only, so a command does not
inherit the bot's secrets. `ns_discord` refuses to send any message whose text
holds the value of a configured secret, and reports that as a diagnostic.

## Two ways out

- `discord.post(reply: PersonaReply)` sends to a configured channel.
- `discord.debug(d: Diagnostic)` sends one line to `discord.debug_channel`. Listing that channel in `discord.channels` too makes it a place to talk to the bot where its diagnostics also show.

Nothing else sends. `PersonaReply` has two constructors, both in
`ns_core/reply.baml`. File uploads use `curl`, because BAML HTTP bodies are text.

Other namespaces reach Discord through the `core.Door` interface (post, react,
history page) and report failures through a `core.Reporter`. Neither throws:
a failed call reports a `Diagnostic` and returns a plain fact. The door `main`
hands out also logs what it posts, since the gateway drops the bot's own messages.

The one diagnostics sink is built in `main`: a line on stderr, then the
debug channel.

## Tools

A tool is a closure over the turn it belongs to (channel, originating message,
home, door, reporter). `memory` and `tools` each export a function that returns
`ai.tools.Tool[]` for a turn; `main` joins them and hands the list to `brain`.

`web_fetch` returns an HTML page as its text, without scripts, styles and tags,
and a non-2xx response as its status alone. With no `music_models` there is no
`music` tool. `music` tries each configured
model in order: a reply without audio is tried again on the same model, and an
error or a timeout moves on to the next.

## State machines

**Channel turn** (`ns_core/turn.baml`, implemented). `Idle` or `Running{held}`.
A message in an idle channel starts a turn. Messages during a turn are held and
start one combined turn when it finishes.

**Gateway connection.** `Disconnected{attempt}` → `Identifying` → `Ready{session, seq}`;
on a dropped socket `Ready` → `Resuming` → `Ready`, or back to `Disconnected` with
backoff when the session is invalid or the resume fails three times. Heartbeats
run while a socket is open; a missed ack abandons it. What a reconnect cannot
cure leads to `Stopped`: a token refused by REST (401) or the gateway, or
disallowed intents. That ends in one diagnostic, and the process exits cleanly;
any other connect failure is retried with backoff, emitting one diagnostic per
outage until the socket opens again. Only messages people wrote
(Discord types 0 and 19) are delivered or imported, never system notices such
as pins or joins. Mentions reach the log as `@name`, and an author's server
nickname wins over the display name. Message ids already in the log are
dropped, which makes replays after a resume harmless. On `Ready` of a fresh
session (not a resume), each configured channel that has a Discord message in
its log is paged forward from the newest one, and what was said meanwhile is
logged without starting turns; live messages wait until this is done. If
anything was added, one heartbeat runs. Deletions (`MESSAGE_DELETE`,
`MESSAGE_DELETE_BULK`) from any channel are handed on, and so is each guild's
channel list (`GUILD_CREATE`, sent for every guild on each connect); neither
starts a turn. Deletions that happen while the bot is not running are missed.

**Media job.** `NoJob` → `Started{attempts}` → `Done{media}`, `Retrying{attempts}` (when attempts remain), or `Failed`. `music` and `voice` run in the background (one attempt per originating message) and return at once: `Done` posts the file (a song with whatever caption the model writes in answer to `prompts/caption.md`, bare when it answers `NO_REPLY`; a voice message as it is, logged with the words it speaks), and a turn that asked for a voice message waits up to a minute for it and posts its own text only if the voice job failed. `image` runs inline inside the turn with up to 3 attempts per originating message; an attempt tries each `[media.images]` model in order, then MiniMax. Each failed attempt reports a `Media` diagnostic and returns a short neutral fact (never raw error text) with the attempts left so the model can try rephrased variations before replying to the channel; on a normal turn a finished image rides on the turn's final reply (or posts bare on `NO_REPLY`), and on a heartbeat turn it posts through `on_media`. Until a restart, the context shows an asking message whose job did not come out with a note, without the error.

**Model chain** (`ns_brain/chain.baml`). `Trusted` or `Benched{until}`: a first
model that fails is skipped until the bench runs out.

**Bot pair** (`ns_brain/guard.baml`). `Open{seen}` or `Paused{until}`, per other bot.

## Heartbeat

A timer in `main` beats every `heartbeat.every_hours`, counted from the start of the last
beat (the mtime of `index/heartbeat`, so restarts do not reset it; none on
record means a full interval); a restart that catches up on missed messages beats once right away. Before running the beat, the bot refreshes each configured channel's rolling summary and Theory of Mind (including observing whether a prior proactive drop went unanswered). The beat is a turn with no channel: the model reads the current time, `prompts/heartbeat.md`, and for each configured channel its Theory of Mind, rolling summary, and last messages; its final text is discarded, and it posts only by calling `say(channel, text)` (capped at 3 posts per beat across configured channels) or a media tool. A beat writes `heartbeat: start` and `heartbeat: end after Ns` to stderr, since a silent beat leaves nothing else. Having no channel, its
`recall` reaches every channel's log.

## A turn

1. Append the message to the channel log; one already there is a replay and is dropped. Attachments are saved under `media/` beside this, because their URLs expire; the model sees each as a `[file: path]` marker, and up to 2 raster images (`image/png`, `image/jpeg`, `image/gif`, `image/webp`, at most 3.75 MB each) on the incoming turn, directly replied-to recent messages, or the bot's own latest post are sent natively. The bot's own uploads are logged with the local file as their path, so it can see them.
2. Build context ordered stable to volatile for provider prompt caching: the `system` message holds only the system prompt, rolling summary, and rendered per-channel Theory of Mind (active people plus anyone speaking in the current turn); older recent messages follow as text in a window budgeted against that stable prefix and anchored per channel in 20-message steps; the final user message carries the current time, automatic recall hits, the incoming turn, and any native turn images. Prompt files are read every turn, so an edit needs no restart. The bot's own past replies are shown cut at 40 words with an ellipsis — a model copies the examples in front of it, so its old long turns must not teach it to write new ones. The log keeps every word.
3. Run the agent loop with the model chain: each model gets `limits.model_timeout_seconds`; a failing first model is skipped for `limits.primary_skip_seconds`, and every model that fails before a later one answers is reported. If a normal turn exhausts `limits.max_steps`, it reports a diagnostic and makes one final tool-less call carrying only the factual outputs of completed tools (never error text) so the persona can still answer. "Typing" starts immediately as soon as a turn begins (before context and recall) and refreshes every 8 seconds until the turn ends. Besides its tools, a turn can call `say(text)` (bound to its own channel, with no channel parameter) to post up to 2 messages ahead of its final reply — a burst, the way a person double-texts.
4. `PersonaReply.from_model(final_text)`. Null means the model stayed silent, or the text names a file (a `[file: …]` marker or near variant, or a media file name outside a link): the model copies the markers on its own past posts, and such text claims a file it may not carry, so the whole reply is withheld with a `Model` diagnostic. A caption on a real file that names a file is dropped and the file goes bare.
5. Post and append the reply to the log.
6. Once the channel is idle, refresh the rolling summary if the unsummarized tail outgrows the window or holds more messages than a turn reads, refresh the channel's Theory of Mind once enough new human messages have accumulated, then embed what is new. If a deletion occurs in the channel while either refresh is in flight, the stale output is discarded without writing.

Older history given to the model is text; native raster images are attached only for the current turn. Tool calls live only inside the turn that made them.
A message sent as a reply quotes the start of the message it answers, when
that one is among the recent messages.

## Memory

- **Log:** `log/<channel>.jsonl`, one `Message` per line, appended to. An import or a deletion rewrites it whole, atomically.
- **Notes:** `notes/<day>.md`, written by `remember`, with the day and time in `time_zone`.
- **Times:** the log keeps UTC. Every time the model reads (the current time, recall hits, the heartbeat's channel lines) is in `time_zone`, UTC when unset, labelled with the offset in force then, such as `UTC-05:00`, so the label follows daylight saving.
- **Index** (derived): a BM25 inverted index, rebuilt in memory at startup, and one binary-quantized vector per message or note chunk. `index/` keeps the vectors, because rebuilding them needs the embeddings endpoint, each channel's rolling summary (`<channel>.summary.json`), and each channel's Theory of Mind (`<channel>.mind.json`).
- **Theory of Mind:** `index/<channel>.mind.json`, derived from `log/<channel>.jsonl` and safe to delete or rebuild (`baml run refresh_mind`). Identity, aliases, last-seen dates, message counts, and proactive-drop silence markers are computed deterministically in code from the log; a separate non-persona pass (`prompts/mind.md`) updates each person's interests, open threads, hits, misses, and style strictly from observed messages. Updated in batches on idle (preserving prompt caching) and refreshed before each heartbeat.
- **Search:** BM25 top-k over the eight rarest words of the query and Hamming top-k, fused by reciprocal rank (k=60). With the embeddings endpoint down, BM25 alone. Recall, automatic or by the tool, excludes the messages the turn already reads before candidate selection so shown messages cannot crowd out older matches. Automatic recall skips short non-reply turns (fewer than 3 non-mention words), enriches the query with the replied-to message or the previous message on short follow-ups, and drops unrelated vector-only hits past a Hamming distance floor; explicit `recall` tool searches stay unthrottled. Note hits carry their `notes/<day>.md` path and allow longer excerpts than message hits.
- **Guild bound:** recall from a channel reaches the notes, that channel's log, and the logs of channels the gateway's `GUILD_CREATE` lists in the same guild. A channel no guild lists (a thread, or one made since the bot connected) reaches only its own log, and no other channel reaches it. The channel-to-guild map is kept in memory only.
- **Deletion:** a message deleted on Discord, the bot's own included, leaves the log, the index, `index/vectors.jsonl`, and the files saved under `media/` with it. A rolling summary or Theory of Mind that covers it is deleted, any in-flight refresh for that channel is discarded instead of written back, and both rebuild from the log once due.
- **Mentions:** a user mention arrives as a name. One logged as an id (`<@id>`, from older history) reads as that author's name as last logged; an id that never posted stays as it is.
- **Rewording:** `transforms.json` holds rules, each a pattern and one or more weighted replacements. A pattern of only letters, digits, spaces and apostrophes matches that word or phrase whole, ignoring case; any other is a regular expression as written. A match inside a link (`http://` or `https://` up to the next space) is left alone, and a match that starts with a capital gets a capitalised replacement. They are applied when the past is read (recent messages, the summary, recall, search results), never to the log and never to the messages a turn is answering. A rule rewords the bot's own messages unless it says everyone's. Which replacement a match gets is drawn from a hash of the message, so it follows the weights and never changes. Compiled rules are cached by the file's mtime and size, so edits or deletions take effect on the next use without re-reading on steady-state turns.
- **Omission:** `omissions.json` holds rules, each a pattern in the same language as the rewording rules and an `everyone` flag. A matching message is left out of everything the model reads (recent messages, the summary, recall, search results, heartbeat lines, caption context) and is not sent to the embeddings endpoint; notes are never omitted. They are applied when the past is read, never to the log and never to the messages a turn is answering, so deleting a rule restores the message exactly. A rule omits the bot's own messages unless it says everyone's. A file that cannot be read as rules is reported and omits nothing. Compiled rules are cached by the file's mtime and size. Rolling summaries written before a rule was added may still paraphrase what it omits; they are derived from the log, so deleting `index/*.summary.json` rebuilds them from the filtered view.
- **Rules page:** with `[dashboard]` configured, the bot serves a page on loopback that edits `transforms.json` and `omissions.json`, previews a rule against the log, invalidates the rule caches on save, and offers a read-only Theory of Mind tab (`GET /mind`) over `index/*.mind.json`. It warns before leaving with unsaved edits. It has no login; whatever publishes it does the gatekeeping.
- **Import:** `import_channel` in `main` reads a text archive and pages a channel's history from Discord into the log.

## Who may trigger a turn

Messages in `discord.channels` from anyone, including other bots when
`discord.allow_bots` is set, never the bot itself, never direct messages, and
never a message with no text and no file (a sticker alone), which is only
logged. A pair guard stops bot-to-bot loops: more than 20 exchanges in ten
minutes pauses that pair for ten minutes.
