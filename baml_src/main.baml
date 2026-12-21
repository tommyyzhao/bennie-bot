// The wiring. Each namespace does one job and knows none of the others; this
// file reads the log, gathers the tools, runs the model, and posts the result.

// How many log messages a turn reads; the brain keeps the newest that fit.
const RECENT = 400;

// What the heartbeat is shown of each channel.
const BEAT_TAIL = 20;

// A provider can answer with a page of HTML; the debug channel needs a line.
const DETAIL_LIMIT = 1500;
// Kept from the end of a long detail: an error's own message often follows
// the model output it quotes.
const DETAIL_TAIL = 400;

function short_detail(detail: string) -> string {
    if (detail.length() <= DETAIL_LIMIT) {
        return detail;
    }
    let head = detail.slice(0, DETAIL_LIMIT - DETAIL_TAIL);
    `${head} … ${detail.slice(detail.length() - DETAIL_TAIL, detail.length())}`
}

// How long shutdown waits for running turns.
const DRAIN_SECONDS = 30n;

// Discord shows "typing" for about ten seconds after each request.
const TYPING_EVERY = baml.time.Duration.from_seconds(8);

// How long a turn waits to learn whether its voice message was made. Speech
// takes seconds; one still running after this is most likely still coming.
const VOICE_WAIT = baml.time.Duration.from_seconds(60);

/// The door every other namespace is given. What the bot posts is logged
/// here, because the gateway drops the bot's own messages.
class LoggedDoor {
    client: root.discord.Client,
    memory: root.memory.Memory,

    /// Posts `reply` and logs it. `said` is logged as the text of a voice
    /// message, which reaches Discord without its words.
    function post_said(self, reply: root.core.PersonaReply, said: string?) -> root.core.Message[] {
        // An upload is named after its local file; logging that file as the
        // attachment's path lets the bot see its own images later.
        let posted = self.client.post(reply).map((m) -> {
            root.core.Message {
                ...m,
                attachments: m.attachments.map((a) -> {
                    root.core.Attachment {
                        ...a,
                        path: reply.media.find((f) -> {
                            (f.path.split("/").pop() ?? "") == a.filename
                        })?.path,
                    }
                }),
            }
        });
        for (let message in posted) {
            let logged = if (said) {
                root.core.Message {
                    ...message,
                    text: said,
                }
            } else {
                message
            };
            self.memory.append(logged) catch_all (e) {
                _ => {
                    self.memory.reporter.report(root.core.DiagKind.Memory, "append", `${e}`);
                    false
                },
            };
        }
        posted
    }

    implements root.core.Door {
        function post(self, reply: root.core.PersonaReply) -> root.core.Message[] {
            self.post_said(reply, null)
        }

        function react(self, channel_id: string, message_id: string, emoji: string) -> bool {
            self.client.react(channel_id, message_id, emoji)
        }

        function history(
            self,
            channel_id: string,
            before: string?,
            limit: int,
        ) -> root.core.Message[]? {
            self.client.history(channel_id, before, limit)
        }
    }
}

class Bot {
    home: root.core.Home,
    config: root.core.Config,
    reporter: root.core.Reporter,
    discord: root.discord.Client,
    door: LoggedDoor,
    memory: root.memory.Memory,
    brain: root.brain.Brain,
    guard: root.brain.PairGuard,
    jobs: root.tools.Jobs,
    turns: map<string, root.core.TurnState>,
    /// Per-channel deletion count, incremented on forget so an in-flight
    /// summary never writes back over a deletion.
    deletes: map<string, int>,
    /// Turn and catch-up heartbeat tasks still running.
    busy: int,
    /// The gateway task, once started.
    listening: baml.future.Future<void, never>[],

    /// Opens the home and connects. `clients` replaces the configured models, for tests.
    function start(
        home: root.core.Home,
        config: root.core.Config,
        clients: ai.Client[]? = null,
    ) -> Bot {
        // The sink needs the client and the client needs the sink.
        let debug: root.discord.Client[] = [];
        let reporter = root.core.Reporter {
            sink: (d) -> {
                let short = root.core.Diagnostic {
                    ...d,
                    detail: short_detail(d.detail),
                };
                // Not `log.warn`: a packed binary prints nothing for `log.*`.
                baml.io.eprintln(short.line());
                debug.at(0)?.debug(short);
            },
        };
        let discord = root.discord.Client.new(config, home, reporter);
        debug.push(discord);
        let memory = root.memory.Memory.open(home, config, reporter);
        let bot = Bot {
            home: home,
            config: config,
            reporter: reporter,
            discord: discord,
            door: LoggedDoor {
                client: discord,
                memory: memory,
            },
            memory: memory,
            brain: root.brain.Brain.new(home, config, reporter, clients = clients),
            guard: root.brain.PairGuard.new(),
            jobs: root.tools.Jobs.new(),
            turns: {},
            deletes: {},
            busy: 0,
            listening: [],
        };
        bot.listening.push(spawn {
            discord.listen(
                (message) -> { bot.on_message(message) },
                catch_up = () -> { bot.catch_up() },
                on_delete = (channel_id, ids) -> { bot.on_delete(channel_id, ids) },
                on_guild = (guild_id, channel_ids) -> { memory.place(guild_id, channel_ids) },
            )
        });
        bot
    }

    /// Beats on the timer for as long as the gateway listens. Returns when
    /// Discord refuses the bot for good, and panics when the gateway task dies,
    /// so a supervisor restarts the second and not the first.
    function run(self) -> void {
        let every = baml.time.Duration.from_seconds(self.config.heartbeat.every_hours * 3600);
        let beating = baml.spawn.CancelToken.new();
        defer {
            beating.cancel();
        }
        spawn with beating {
            let wait = self.beat_in();
            while (true) {
                baml.sys.sleep(wait);
                self.beat();
                wait = every;
            }
        };
        if let dashboard: root.core.DashboardConfig = self.config.dashboard {
            spawn with beating {
                self.serve_dashboard(dashboard.addr)
            };
        }
        for (let ended in await baml.future.all_settled(self.listening)) {
            if (ended is baml.future.Panicked) {
                baml.sys.panic("the gateway task died");
            }
        }
    }

    /// How long until the next beat is due. A beat counts from the last one
    /// that began, not from process start: each deploy restarts the process,
    /// and a timer that restarts with it never fires when deploys come more
    /// often than the interval. A full interval when no beat is on record.
    function beat_in(self) -> baml.time.Duration {
        let every = baml.time.Duration.from_seconds(self.config.heartbeat.every_hours * 3600);
        let last = (() -> { baml.fs.metadata(self.home.beat_file()).modified_ms })() catch_all (e) {
            _ => null,
        } ?? return every;
        let due = every.to_milliseconds()
            - (baml.time.Instant.now().to_timestamp_milliseconds() - (0n + last));
        baml.time.Duration.from_milliseconds(if (due < 0n) { 0n } else { due })
    }

    /// Serves the rules page until cancelled. A port that cannot be had costs
    /// the page, not the bot.
    function serve_dashboard(self, addr: string) -> void throws never {
        let dash = root.dash.Dash {
            memory: self.memory,
        };
        (() -> {
            baml.http.Server.bind(addr).serve((req) -> { dash.handle(req) });
        })() catch_all (e) {
            _ => self.reporter.report(root.core.DiagKind.Config, "dashboard", `${e}`),
        };
    }

    /// Stops listening, then lets running turns and media jobs finish.
    function stop(self) -> void {
        for (let listening in self.listening) {
            listening.cancel();
        }
        let started = baml.time.Instant.now();
        while (!self.idle() && started.elapsed().to_seconds() < DRAIN_SECONDS) {
            baml.sys.sleep(baml.time.Duration.from_milliseconds(50));
        }
        self.jobs.wait();
    }

    function idle(self) -> bool {
        self.busy == 0
    }

    function step(self, channel_id: string, event: root.core.TurnEvent) -> root.core.Message[] {
        baml.sync.atomic(self, () -> {
            let step = root.core.turn_step(self.turns.get(channel_id) ?? root.core.Idle {}, event);
            self.turns.set(channel_id, step.state);
            step.start
        })
    }

    /// Logs a message and starts or extends its channel's turn. Runs on the
    /// gateway's task, so the turn itself is spawned.
    function on_message(self, message: root.core.Message) -> void throws never {
        // A message already logged is a gateway replay.
        let fresh = self.memory.append(message) catch_all (e) {
            _ => {
                self.reporter.report(root.core.DiagKind.Memory, "append", `${e}`);
                true
            },
        };
        // A message with nothing to read, such as a sticker alone, is kept
        // in the log but answered by nothing.
        if (!fresh || !message.said() || !self.guard.allow(message, baml.time.Instant.now())) {
            return;
        }
        let start = self.step(message.channel_id, root.core.Arrived { message: message });
        if (start) {
            baml.sync.atomic(self, () -> {
                self.busy += 1;
            });
            // Detached, so shutdown can let it finish.
            spawn with baml.spawn.Root.new() {
                self.run_turns(message.channel_id, start)
            };
        }
    }

    /// Logs, answering none of it, what each channel heard after its newest
    /// logged message while no session was open, then lets one heartbeat
    /// decide whether any of it deserves an answer. A channel with nothing
    /// logged is left to `import_channel`.
    function catch_up(self) -> void throws never {
        let missed = self.config.discord.channels.flat_map((id) -> {
            let after = root.memory.newest_api_id(self.memory.channel(id)) ?? return [];
            self.discord.newer(id, after).filter((m) -> {
                self.memory.append(m) catch_all (e) {
                    _ => {
                        self.reporter.report(root.core.DiagKind.Memory, "append", `${e}`);
                        false
                    },
                }
            })
        });
        if (!missed) {
            return;
        }
        baml.sync.atomic(self, () -> {
            self.busy += 1;
        });
        // Detached: the gateway waits for this function, not for the model.
        spawn with baml.spawn.Root.new() {
            defer {
                baml.sync.atomic(self, () -> {
                    self.busy -= 1;
                });
            }
            self.beat()
        };
    }

    /// Forgets messages deleted on Discord. A rolling summary that covers one
    /// of them goes too, and is rebuilt from what the log still holds.
    /// Starts no turn.
    function on_delete(self, channel_id: string, ids: string[]) -> void throws never {
        (() -> {
            let gone = self.memory.forget(channel_id, ids);
            if (!gone) {
                return;
            }
            baml.sync.atomic(self, () -> {
                self.deletes.set(channel_id, (self.deletes.get(channel_id) ?? 0) + 1);
            });
            let through = self.brain.summary(channel_id).through;
            if (through && gone.some((m) -> { !root.memory.older_id(through, m.id) })) {
                baml.fs.remove(self.home.summary_file(channel_id));
            }
            let mind_through = self.brain.mind(channel_id).through;
            if (mind_through && gone.some((m) -> { !root.memory.older_id(mind_through, m.id) })) {
                baml.fs.remove(self.home.mind_file(channel_id));
            }
        })() catch_all (e) {
            _ => self.reporter.report(root.core.DiagKind.Memory, "forget", `${e}`),
        };
    }

    /// Takes turns in a channel until no message is held.
    function run_turns(self, channel_id: string, first: root.core.Message[]) -> void throws never {
        // A panic in a turn must not leave the channel running forever.
        let finished = [false];
        defer {
            baml.sync.atomic(self, () -> {
                if (!finished[0]) {
                    self.turns.set(channel_id, root.core.Idle {});
                }
                self.busy -= 1;
            });
        }
        let messages = first;
        while (messages) {
            self.turn(channel_id, messages) catch_all (e) {
                _ => self.reporter.report(root.core.DiagKind.Model, "turn", `${e}`),
            };
            messages = self.step(channel_id, root.core.Finished {});
        }
        finished[0] = true;
        // The channel is idle now, so a long summary or a slow embeddings
        // endpoint delays nobody.
        self.summarize(channel_id);
        self.refresh_mind(channel_id);
        self.memory.embed_pending() catch_all (e) {
            _ => {
                self.reporter.report(root.core.DiagKind.Memory, "embed", `${e}`);
                0
            },
        };
    }

    function turn(self, channel_id: string, messages: root.core.Message[]) -> void {
        let typing = baml.spawn.CancelToken.new();
        defer {
            typing.cancel();
        }
        self.type_until(channel_id, typing);
        let seen = self.memory.tail(channel_id, RECENT);
        let recall = self.memory.recall_for(messages, seen = seen);
        let focus = messages
            .filter((m) -> { !m.is_self && m.author_id != "" })
            .map((m) -> { m.author_id });
        let context = self.context(channel_id, recall, seen = seen, focus_ids = focus) ?? return;
        let origin = messages.at(messages.length() - 1);
        let reply = self.brain.run_turn(
            channel_id,
            messages,
            context,
            self.tools(origin, shown = messages.concat(seen)),
        );
        // A voice message is the reply; text beside it would say it twice.
        // The text stands in for a voice message that could not be made.
        let voiced = messages.some((m) -> { self.jobs.voiced(m.id, VOICE_WAIT) });
        let image = if (origin) {
            self.jobs.image_for(origin.id)
        } else {
            null
        };
        if (image) {
            self.door.post(root.core.PersonaReply.from_media(
                channel_id,
                image,
                caption = if (voiced) { "" } else { reply?.text ?? "" },
                reply_to = origin?.id,
            ));
        } else if (reply && !voiced) {
            self.door.post(reply);
        }
    }

    /// Shows "typing" immediately, then refreshes every few seconds until
    /// `typing` is cancelled. Detached: this call returns at once.
    function type_until(self, channel_id: string, typing: baml.spawn.CancelToken) -> void {
        spawn with baml.spawn.Root.new() {
            self.discord.typing(channel_id);
        };
        spawn with baml.spawn.Root.new(), typing {
            while (true) {
                baml.sys.sleep(TYPING_EVERY);
                self.discord.typing(channel_id);
            }
        };
    }

    /// Refreshes the channel's rolling summary when it has fallen behind.
    function summarize(self, channel_id: string) -> void throws never {
        let instruction = self.prompt("summary") ?? return;
        let gen = baml.sync.atomic(self, () -> { self.deletes.get(channel_id) ?? 0 });
        self.brain.summarize(
            channel_id,
            self.memory.after(channel_id, self.brain.summary(channel_id).through),
            instruction,
            RECENT,
            still_valid = () -> {
                baml.sync.atomic(self, () -> { (self.deletes.get(channel_id) ?? 0) == gen })
            },
        );
    }

    /// Refreshes the channel's Theory of Mind when enough new activity (or an
    /// unanswered proactive drop before a heartbeat) has accumulated.
    function refresh_mind(
        self,
        channel_id: string,
        for_heartbeat: bool = false,
        force: bool = false,
    ) -> void throws never {
        let instruction = self.prompt("mind") ?? return;
        let gen = baml.sync.atomic(self, () -> { self.deletes.get(channel_id) ?? 0 });
        let current = self.brain.mind(channel_id);
        let all = self.memory.after(channel_id, null);
        let tail = if (current.through) {
            self.memory.after(channel_id, current.through)
        } else {
            all
        };
        self.brain.update_mind(
            channel_id,
            all,
            tail,
            instruction,
            self.config.zone(),
            for_heartbeat = for_heartbeat,
            force = force,
            still_valid = () -> {
                baml.sync.atomic(self, () -> { (self.deletes.get(channel_id) ?? 0) == gen })
            },
        );
    }

    /// The unprompted turn. Refreshes each channel's summary and Theory of Mind
    /// first, then shows the model who is in each channel, its summary, and its
    /// recent lines; the model posts only through its tools.
    function beat(self) -> void throws never {
        // Staying silent is the usual outcome and leaves no other trace, so
        // these lines are the only proof a beat ran. Not `log.*`: see `start`.
        baml.io.eprintln("heartbeat: start");
        let started = baml.time.Instant.now();
        (() -> {
            // First, so a beat that fails or finds no prompt is not retried
            // at once by the next start.
            baml.fs.mkdir(self.home.index_dir(), baml.fs.MkdirOptions {
                recursive: true,
            });
            baml.fs.write_atomic(self.home.beat_file(), "".to_utf8());
            let system = self.prompt("system") ?? return;
            let beat = self.prompt("heartbeat") ?? return;
            let now = baml.time.Instant.now();
            let zone = self.config.zone();
            let channels = self.config.discord.channels.map((id) -> {
                self.summarize(id);
                self.refresh_mind(id, for_heartbeat = true);
                let parts: string[] = [`Channel ${id}:`];
                let people = self.memory.reword_own(
                    root.brain.render_mind(self.brain.mind(id), now, zone, include_pulse = true),
                    id,
                );
                if (people) {
                    parts.push(`People in this channel:\n${people}`);
                }
                let summary = self.memory.reword_own(self.brain.summary(id).text, id);
                if (summary) {
                    parts.push(`Summary:\n${summary}`);
                }
                let lines = self.memory.tail(id, BEAT_TAIL).map((m) -> {
                    root.memory.render(m, zone)
                });
                if (lines) {
                    parts.push(`Recent messages:\n${lines.join("\n")}`);
                }
                parts.join("\n\n")
            });
            self.brain.heartbeat(
                system,
                root.brain.clock(now, zone),
                [beat].concat(channels).join("\n\n"),
                self.tools(null),
            );
        })() catch_all (e) {
            _ => self.reporter.report(root.core.DiagKind.Heartbeat, "beat", `${e}`),
        };
        baml.io.eprintln(`heartbeat: end after ${started.elapsed().to_seconds()}s`);
    }

    /// Posts a finished media file. An image or a song gets a caption from
    /// the model; a voice message is the persona speaking already, and is
    /// logged with its words so the bot remembers what it said.
    function on_media(self, done: root.tools.MediaDone) -> void throws never {
        (() -> {
            let voice = done.media.kind == root.core.MediaKind.Voice;
            let reply = if (voice) { null } else { self.caption(done) };
            self.door.post_said(
                reply
                    ?? root.core.PersonaReply.from_media(
                        done.channel_id,
                        done.media,
                        reply_to = done.message_id,
                    ),
                if (voice) { done.prompt } else { null },
            );
        })() catch_all (e) {
            _ => self.reporter.report(root.core.DiagKind.Media, "post", `${e}`),
        };
    }

    function caption(self, done: root.tools.MediaDone) -> root.core.PersonaReply? {
        let context = self.context(done.channel_id, []) ?? return null;
        let note = self.prompt("caption") ?? return null;
        self.brain.caption(
            done.channel_id,
            done.media,
            context,
            `${note}\n\n${done.prompt}`,
            reply_to = done.message_id,
        )
    }

    function context(
        self,
        channel_id: string,
        recall: string[],
        seen: root.core.Message[]? = null,
        focus_ids: string[] = [],
    ) -> root.brain.Context? {
        let now = baml.time.Instant.now();
        let zone = self.config.zone();
        root.brain.Context {
            system: self.prompt("system") ?? return null,
            now: root.brain.clock(now, zone),
            summary: self.memory.reword_own(self.brain.summary(channel_id).text, channel_id),
            people: self.memory.reword_own(
                root.brain.render_mind(
                    self.brain.mind(channel_id),
                    now,
                    zone,
                    focus_ids = focus_ids,
                ),
                channel_id,
            ),
            recall: recall,
            recent: self.jobs.noted(seen ?? self.memory.tail(channel_id, RECENT)),
        }
    }

    /// A prompt file, read each time so an edit takes effect on the next turn.
    function prompt(self, name: string) -> string? throws never {
        baml.fs.read(self.home.prompt_file(name)) catch_all (e) {
            _ => {
                self.reporter.report(root.core.DiagKind.Config, `prompts/${name}.md`, `${e}`);
                null
            },
        }
    }

    /// The tools for a turn on `message`, or for a heartbeat when it is null.
    /// `shown` is what the model reads already, which `recall` leaves out.
    function tools(
        self,
        message: root.core.Message?,
        shown: root.core.Message[] = [],
    ) -> ai.tools.Tool[] {
        root.memory
            .tools(self.memory, message?.channel_id, shown = shown)
            .concat(root.tools.for_turn(root.tools.Turn {
                home: self.home,
                config: self.config,
                reporter: self.reporter,
                door: self.door,
                message: message,
                jobs: self.jobs,
                on_media: (done) -> { self.on_media(done) },
            }))
    }
}

/// Entry point. Runs until the process is told to stop.
function main() -> void {
    let home = root.core.Home.from_env();
    let bot = Bot.start(home, root.core.Config.load(home));
    defer {
        bot.stop();
    }
    bot.run();
}

/// Entry point for importing a channel's past, run while the bot is stopped:
/// `baml run import_channel -- --channel <id> --archive <file>`. Reading
/// history is the only thing it asks of Discord, and it is safe to run again.
function import_channel(channel: string, archive: string = "") -> void {
    let home = root.core.Home.from_env();
    import_into(home, root.core.Config.load(home), channel, archive);
}

function import_into(
    home: root.core.Home,
    config: root.core.Config,
    channel: string,
    archive: string,
) -> void {
    let reporter = root.core.Reporter {
        sink: (d) -> {
            baml.io.eprintln(d.line());
        },
    };
    let memory = root.memory.Memory.open(home, config, reporter);
    let complete = root.memory.import_history(
        memory,
        root.discord.Client.new(config, home, reporter),
        channel,
    );
    baml.io.eprintln(if (complete) {
        "history: reached the start of the channel"
    } else {
        "history: stopped early; run again to continue"
    });
    // After the history, so a line Discord also returned is never indexed.
    if (archive) {
        baml.io.eprintln(
            `archive: ${root.memory.import_archive(memory, channel, archive)} added`,
        );
    }
    baml.io.eprintln(
        `embedded ${memory.embed_pending()}; the log holds ${memory.channel(channel).length()}`,
    );
}

/// Entry point for bootstrapping or refreshing Theory of Mind offline from the
/// channel logs: `baml run refresh_mind` (or `-- --channel <id>`). Never talks
/// to Discord.
function refresh_mind(channel: string = "") -> void {
    let home = root.core.Home.from_env();
    refresh_mind_into(home, root.core.Config.load(home), channel);
}

function refresh_mind_into(
    home: root.core.Home,
    config: root.core.Config,
    channel: string,
    clients: ai.Client[]? = null,
) -> void {
    let reporter = root.core.Reporter {
        sink: (d) -> {
            baml.io.eprintln(d.line());
        },
    };
    let instruction = baml.fs.read(home.prompt_file("mind"));
    let memory = root.memory.Memory.open(home, config, reporter);
    let brain = root.brain.Brain.new(home, config, reporter, clients = clients);
    let targets = if (channel) {
        [channel]
    } else {
        config.discord.channels
    };
    for (let id in targets) {
        let current = brain.mind(id);
        let all = memory.after(id, null);
        let tail = if (current.through) {
            memory.after(id, current.through)
        } else {
            all
        };
        let updated = brain.update_mind(id, all, tail, instruction, config.zone(), force = true);
        baml.io.eprintln(
            `mind ${id}: ${updated.people.length()} people, through ${updated.through}`,
        );
    }
}
