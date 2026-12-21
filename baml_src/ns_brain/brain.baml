// Running the model. Nothing here knows Discord, the log, or concrete tools:
// the caller gathers those, and gets back a reply or nothing. Every model
// failure becomes a Diagnostic; no error text is ever returned as reply text
// or handed to the model.

/// A channel's rolling summary, derived from the log and safe to delete.
class Summary {
    /// Id of the last message the text covers; empty when nothing is covered.
    through: string,
    text: string,
}

class Brain {
    home: root.core.Home,
    limits: root.core.Limits,
    /// Kept across turns: it remembers a benched first model.
    chain: Chain,
    reporter: root.core.Reporter,
    /// Per-channel oldest message id kept across turns for KV cache stability.
    anchors: map<string, string>,

    /// `clients` replaces the configured models, for tests.
    function new(
        home: root.core.Home,
        config: root.core.Config,
        reporter: root.core.Reporter,
        clients: ai.Client[]? = null,
    ) -> Brain throws baml.errors.InvalidArgument {
        Brain {
            home: home,
            limits: config.limits,
            chain: Chain.new(
                clients ?? Chain.clients(config),
                config.limits.primary_skip_seconds,
                reporter,
            ),
            reporter: reporter,
            anchors: {},
        }
    }

    function older_history(
        self,
        channel_id: string,
        context: Context,
        messages: root.core.Message[],
    ) -> Line[] {
        let anchor = baml.sync.atomic(self, () -> { self.anchors.get(channel_id) });
        let window = context.older_window(messages, self.limits.window_tokens, anchor = anchor);
        if let first: root.core.Message = window.at(0) {
            baml.sync.atomic(self, () -> {
                self.anchors.set(channel_id, first.id);
            });
        }
        window.map((m) -> { context.line(m) })
    }

    /// A channel turn on the new messages. Null when the model stayed silent
    /// or failed.
    function run_turn(
        self,
        channel_id: string,
        messages: root.core.Message[],
        context: Context,
        tools: ai.tools.Tool[],
    ) -> root.core.PersonaReply? throws never {
        let history = self.older_history(channel_id, context, messages);
        let turn = messages.map((m) -> { context.line(m).text });
        let images = context.turn_images(messages);
        let text = self.run(
            root.core.DiagKind.Model,
            "run_turn",
            tools,
            () -> {
                Chat@spec(
                    context.system,
                    context.summary,
                    history,
                    context.now,
                    context.recall,
                    turn,
                    images = images,
                    people = context.people,
                )
            },
            land = (notes) -> {
                Chat@spec(
                    context.system,
                    context.summary,
                    history,
                    context.now,
                    context.recall,
                    turn,
                    images = images,
                    notes = notes,
                    people = context.people,
                )
            },
        ) ?? return null;
        if (root.core.names_file(text)) {
            self.reporter.report(
                root.core.DiagKind.Model,
                "run_turn",
                `reply withheld for naming a file: ${text}`,
            );
        }
        root.core.PersonaReply.from_model(channel_id, text)
    }

    /// The unprompted turn. Its final text is discarded; the model acts only
    /// through its tools.
    function heartbeat(
        self,
        system: string,
        now: string,
        beat: string,
        tools: ai.tools.Tool[],
    ) -> void throws never {
        self.run(root.core.DiagKind.Heartbeat, "heartbeat", tools, () -> {
            Chat@spec(system, "", [], now, [], [beat])
        });
    }

    /// A reply carrying a finished media file, captioned by the model in
    /// answer to `note`. A failed caption leaves the caption empty.
    function caption(
        self,
        channel_id: string,
        media: root.core.Media,
        context: Context,
        note: string,
        reply_to: string? = null,
    ) -> root.core.PersonaReply throws never {
        let history = self.older_history(channel_id, context, []);
        let text = self.run(root.core.DiagKind.Model, "caption", [], () -> {
            Chat@spec(
                context.system,
                context.summary,
                history,
                context.now,
                context.recall,
                [note],
                people = context.people,
            )
        }) ?? "";
        if (root.core.names_file(text)) {
            self.reporter.report(
                root.core.DiagKind.Model,
                "caption",
                `caption dropped for naming a file: ${text}`,
            );
        }
        root.core.PersonaReply.from_media(channel_id, media, caption = text, reply_to = reply_to)
    }

    /// The channel's summary; an empty one when there is none or it is unreadable.
    function summary(self, channel_id: string) -> Summary throws never {
        baml.json.decode<Summary>(baml.fs.read(self.home.summary_file(channel_id))) catch_all (e) {
            _ => Summary {
                through: "",
                text: "",
            },
        }
    }

    /// Folds `tail`, the messages after the summary's `through`, into the
    /// summary once the tail outgrows the window or holds more than `shown`
    /// messages, the most a turn reads; either way the oldest of the tail
    /// would otherwise be in neither the summary nor the context. Returns the
    /// summary in effect; a failed refresh keeps the old one, and `still_valid`
    /// lets the caller abort the write if a deletion invalidated `tail` while
    /// the model was running.
    function summarize(
        self,
        channel_id: string,
        tail: root.core.Message[],
        instruction: string,
        shown: int,
        still_valid: () -> bool throws never = () -> { true },
    ) -> Summary throws never {
        let current = self.summary(channel_id);
        let transcript = tail.map((m) -> { `${m.author_name}: ${m.text}` });
        let size = transcript.reduce((sum, text) -> { sum + tokens(text) }, 0);
        let last = tail.at(tail.length() - 1);
        if ((size <= self.limits.window_tokens && tail.length() <= shown) || !last) {
            return current;
        }
        // After a history import the first tail is the whole channel, more
        // than a model can read. The oldest part stays reachable by recall.
        let skip = 0;
        while (size > 2 * self.limits.window_tokens) {
            size -= tokens(transcript[skip]);
            skip += 1;
        }
        let newest = transcript.slice(skip, transcript.length());
        let text = self.run(root.core.DiagKind.Model, "summarize", [], () -> {
            Summarize@spec(instruction, current.text, newest)
        }) ?? return current;
        let trimmed = text.trim();
        if (!trimmed) {
            return current;
        }
        if (!still_valid()) {
            return self.summary(channel_id);
        }
        let next = Summary {
            through: last.id,
            text: trimmed,
        };
        let path = self.home.summary_file(channel_id);
        (() -> {
            baml.fs.mkdir(self.home.index_dir(), baml.fs.MkdirOptions {
                recursive: true,
            });
            baml.fs.write_atomic(path, baml.json.stringify(next).to_utf8());
            next
        })() catch_all (e) {
            _ => {
                self.reporter.report(root.core.DiagKind.Memory, "summarize", `${path}: ${e}`);
                current
            },
        }
    }

    /// The channel's Theory of Mind; empty when absent or unreadable.
    function mind(self, channel_id: string) -> ChannelMind throws never {
        baml.json.decode<ChannelMind>(baml.fs.read(self.home.mind_file(channel_id))) catch_all (e) {
            _ => empty_mind(),
        }
    }

    /// Refreshes the channel's Theory of Mind from `tail` (messages after
    /// `current.through`), using `all` for deterministic identity/recency stats
    /// and proactive-drop detection. A failed refresh keeps the previous state,
    /// and `still_valid` aborts the write if a deletion invalidated `tail`.
    function update_mind(
        self,
        channel_id: string,
        all: root.core.Message[],
        tail: root.core.Message[],
        instruction: string,
        zone: string,
        for_heartbeat: bool = false,
        force: bool = false,
        still_valid: () -> bool throws never = () -> { true },
    ) -> ChannelMind throws never {
        let current = self.mind(channel_id);
        let now = baml.time.Instant.now();
        let prev_human = last_human_before(all, current.through);
        if (
            !mind_due(
                current,
                tail,
                now,
                prev_human_at = prev_human,
                for_heartbeat = for_heartbeat,
                force = force,
            )
        ) {
            return current;
        }
        let last = tail.at(tail.length() - 1) ?? return current;
        let stats = author_stats(all, now);
        let roster = format_roster(stats, zone);
        let prior = format_current_mind(current, zone);
        let transcript = format_mind_transcript(
            tail,
            zone,
            now,
            prev_human_at = prev_human,
            max_tokens = 2 * self.limits.window_tokens,
        );
        let clock_now = clock(now, zone) catch_all (e) {
            _ => now.to_string(),
        };
        let draft = self.run_typed<MindDraft, unknown>(
            root.core.DiagKind.Model,
            "update_mind",
            () -> { UpdateMind@spec(instruction, clock_now, prior, roster, transcript) },
        ) ?? return current;
        if (!still_valid()) {
            return self.mind(channel_id);
        }
        let next = merge_mind(current, draft, stats, last.id);
        let path = self.home.mind_file(channel_id);
        (() -> {
            baml.fs.mkdir(self.home.index_dir(), baml.fs.MkdirOptions {
                recursive: true,
            });
            baml.fs.write_atomic(path, baml.json.stringify(next).to_utf8());
            next
        })() catch_all (e) {
            _ => {
                self.reporter.report(root.core.DiagKind.Memory, "update_mind", `${path}: ${e}`);
                current
            },
        }
    }

    // The one place a model runs. Tool errors fail the run rather than being
    // reported to the model, so no error text reaches it to relay.
    // Building a spec can throw too, so it happens inside the guard.
    function run<E>(
        self,
        kind: root.core.DiagKind,
        where: string,
        tools: ai.tools.Tool[],
        spec: () -> ai.FunctionSpec<string> throws E,
        land: ((string[]) -> ai.FunctionSpec<string> throws E)? = null,
    ) -> string? throws never {
        let requested: map<string, string> = {};
        let notes: string[] = [];
        let record = (event: ai.events.Event) -> void {
            match (event) {
                let req: ai.events.ToolRequested => {
                    requested.set(req.id, req.name);
                },
                let done: ai.events.ToolCompleted => {
                    let name = requested.get(done.id) ?? "tool";
                    let text = done.text().trim();
                    if (text) {
                        notes.push(`[${name}] ${text}`);
                    }
                },
                _ => {},
            }
        };
        (() -> {
            let agent = ai.Agent.new(
                client = self.chain,
                max_steps = self.limits.max_steps,
                tool_errors = ai.tools.ErrorMode.Raise,
                on_event = if (land) { record } else { null },
            );
            agent.run(ai.FunctionSpec<string> {
                ...spec(),
                toolbox: ai.tools.Toolbox.new(tools),
            }).value
        })() catch (e) {
            ai.errors.StepBudgetExceeded => {
                self.reporter.report(kind, where, `${e}`);
                if let build: (string[]) -> ai.FunctionSpec<string> throws E = land {
                    self.run_once(kind, where, () -> { build(notes) })
                } else {
                    null
                }
            },
        } catch_all (e) {
            _ => {
                self.reporter.report(kind, where, `${e}`);
                null
            },
        }
    }

    function run_once<E>(
        self,
        kind: root.core.DiagKind,
        where: string,
        spec: () -> ai.FunctionSpec<string> throws E,
    ) -> string? throws never {
        self.run_typed<string, E>(kind, where, spec)
    }

    function run_typed<T, E>(
        self,
        kind: root.core.DiagKind,
        where: string,
        spec: () -> ai.FunctionSpec<T> throws E,
    ) -> T? throws never {
        (() -> {
            let agent = ai.Agent.new(
                client = self.chain,
                max_steps = 1,
                schema_attempts = 2,
                tool_errors = ai.tools.ErrorMode.Raise,
            );
            agent.run(ai.FunctionSpec<T> {
                ...spec(),
                toolbox: ai.tools.Toolbox.new([]),
            }).value
        })() catch_all (e) {
            _ => {
                self.reporter.report(kind, where, `${e}`);
                null
            },
        }
    }
}

function test_brain(clients: ai.Client[], seen: root.core.Diagnostic[]) -> Brain {
    let home = root.core.temp_home();
    let config = root.core.Config.load(root.core.Home {
        root: "example-home",
    });
    let reporter = root.core.Reporter {
        sink: (d) -> {
            seen.push(d);
        },
    };
    Brain.new(home, config, reporter, clients = clients)
}

function test_context() -> Context {
    Context {
        system: "You are a test bot.",
        now: "",
        summary: "",
        people: "",
        recall: [],
        recent: [],
    }
}

test "a turn replies with the model's final text" {
    let seen: root.core.Diagnostic[] = [];
    let brain = test_brain([Scripted.new([Scripted.text("hello there")])], seen);
    let reply = brain.run_turn("1", [context_message("5", "ann", "hi")], test_context(), []);
    assert.equal(reply?.text, "hello there");
    assert.equal(reply?.channel_id, "1");
    assert.equal(seen, [])
}

test "a silent model produces no reply" {
    let seen: root.core.Diagnostic[] = [];
    let brain = test_brain([Scripted.new([Scripted.text("NO_REPLY")])], seen);
    assert.equal(
        brain.run_turn("1", [context_message("5", "ann", "hi")], test_context(), []),
        null,
    );
    assert.equal(seen, [])
}

test "a tool call runs the runtime tool, then the model answers" {
    let seen: root.core.Diagnostic[] = [];
    let sums: int[] = [];
    let add = ai.tools.tool(
        (a: int, b: int) -> int {
            sums.push(a + b);
            a + b
        },
        name = "add",
        description = "Add two numbers.",
    );
    let model = Scripted.new([
        Scripted.tool_call("add", { "a": 2, "b": 3 }),
        Scripted.text("it is 5"),
    ]);
    let brain = test_brain([model], seen);
    let reply = brain.run_turn(
        "1",
        [context_message("5", "ann", "2+3?")],
        test_context(),
        [add],
    );
    assert.equal(sums, [5]);
    assert.equal(reply?.text, "it is 5");
    assert.equal(model.calls, 2)
}

test "a tool that throws ends the turn without telling the model" {
    let seen: root.core.Diagnostic[] = [];
    let broken = ai.tools.tool(
        () -> string {
            throw baml.errors.Io {
                message: "secret detail",
            };
        },
        name = "broken",
        description = "Always fails.",
    );
    let model = Scripted.new([
        Scripted.tool_call("broken", {}),
        Scripted.text("unreachable"),
    ]);
    let brain = test_brain([model], seen);
    let reply = brain.run_turn("1", [context_message("5", "ann", "go")], test_context(), [
        broken,
    ]);
    assert.equal(reply, null);
    assert.equal(model.calls, 1);
    assert.equal(seen.map((d) -> { d.where }), ["run_turn"])
}

test "a model error yields a diagnostic and no reply" {
    let seen: root.core.Diagnostic[] = [];
    let first = Scripted.new([Scripted.failure()]);
    let second = Scripted.new([Scripted.failure()]);
    let brain = test_brain([first, second], seen);
    let messages = [context_message("5", "ann", "hi")];
    assert.equal(brain.run_turn("1", messages, test_context(), []), null);
    assert.equal(seen.map((d) -> { `${d.kind} ${d.where}` }), [
        "Model scripted",
        "Model run_turn",
    ]);
    // Running out of steps whose fallback also fails still yields no reply.
    let looping = test_brain([Scripted.new([Scripted.tool_call("add", {})])], seen);
    looping.limits.max_steps = 1;
    assert.equal(looping.run_turn("1", messages, test_context(), []), null);
    assert.equal(seen.length(), 4)
}

test "hitting the step budget in run_turn reports a diagnostic and lands with a tool-less reply" {
    let seen: root.core.Diagnostic[] = [];
    let lookup = ai.tools.tool(
        (q: string) -> string { `fact about ${q}` },
        name = "lookup",
        description = "Look up a fact.",
    );
    let model = Scripted.new([
        Scripted.tool_call("lookup", { "q": "pluto" }),
        Scripted.text("here is the answer about pluto"),
    ]);
    let brain = test_brain([model], seen);
    brain.limits.max_steps = 1;
    let reply = brain.run_turn(
        "1",
        [context_message("5", "ann", "tell me about pluto")],
        test_context(),
        [lookup],
    );
    assert.equal(reply?.text, "here is the answer about pluto");
    assert.equal(model.calls, 2);
    assert.equal(seen.map((d) -> { `${d.kind} ${d.where}` }), [
        "Model run_turn",
    ]);
    assert.contains(seen[0].detail, "StepBudgetExceeded");
    // The fallback synthesis call carries gathered tool facts and zero error text.
    let fallback_seen = model.seen.at(1) ?? "";
    assert.contains(fallback_seen, "[lookup]");
    assert.contains(fallback_seen, "fact about pluto");
    assert.is_true(!fallback_seen.includes("StepBudgetExceeded"));

    // Heartbeat discards final text, so it makes no extra synthesis call on StepBudgetExceeded.
    let beat_seen: root.core.Diagnostic[] = [];
    let beat_model = Scripted.new([
        Scripted.tool_call("lookup", { "q": "news" }),
        Scripted.text("unreachable"),
    ]);
    let beat_brain = test_brain([beat_model], beat_seen);
    beat_brain.limits.max_steps = 1;
    beat_brain.heartbeat("You are a test bot.", "", "Anything to say?", [lookup]);
    assert.equal(beat_model.calls, 1);
    assert.equal(beat_seen.map((d) -> { d.kind }), [
        root.core.DiagKind.Heartbeat,
    ])
}

test "a rolling recent window stays anchored across turns on the same channel" {
    let seen: root.core.Diagnostic[] = [];
    let model = Scripted.new([Scripted.text("one"), Scripted.text("two")]);
    let brain = test_brain([model], seen);
    brain.limits.window_tokens = 200;

    let make = (start: int, count: int) -> root.core.Message[] {
        baml.Array.generate(count, (offset) -> {
            let id = start + offset;
            let who = if (id % 2 == 0) { "ann" } else { "self" };
            context_message(`${id}`, who, `line ${id} padding words here`)
        })
    };
    let c1 = Context {
        system: "s",
        now: "10:00",
        summary: "sum",
        people: "",
        recall: ["hit a"],
        recent: make(100, 40),
    };
    let h1 = brain.older_history("1", c1, [context_message("140", "ann", "q1")]);

    // Simulate `tail(RECENT)` dropping the oldest 2 messages and adding 2 new ones.
    let c2 = Context {
        system: "s",
        now: "10:05",
        summary: "sum",
        people: "",
        recall: ["hit b", "hit c"],
        recent: make(102, 40),
    };
    let h2 = brain.older_history("1", c2, [context_message("142", "ann", "q2")]);

    assert.is_true(h1.length() > 0);
    assert.equal(h2.slice(0, h1.length()), h1)
}

test "a failed heartbeat is a heartbeat diagnostic" {
    let seen: root.core.Diagnostic[] = [];
    let brain = test_brain([Scripted.new([Scripted.failure()])], seen);
    brain.heartbeat("You are a test bot.", "", "Anything to say?", []);
    assert.equal(seen.map((d) -> { d.kind }), [root.core.DiagKind.Heartbeat])
}

test "a media caption comes from the model, and a failed one still posts the file" {
    let seen: root.core.Diagnostic[] = [];
    let image = root.core.Media {
        kind: root.core.MediaKind.Image,
        path: "media/a.png",
    };
    let brain = test_brain(
        [
            Scripted.new([Scripted.text("a picture"), Scripted.failure()]),
        ],
        seen,
    );
    let captioned = brain.caption("1", image, test_context(), "The image is ready.");
    assert.equal(captioned.text, "a picture");
    let bare = brain.caption("1", image, test_context(), "The image is ready.");
    assert.equal(bare.text, "");
    assert.equal(bare.media, [image]);
    assert.equal(seen.map((d) -> { d.where }), ["caption"])
}

test "the summary refreshes when the tail outgrows the window and survives a failed refresh" {
    let seen: root.core.Diagnostic[] = [];
    let model = Scripted.new([Scripted.text("they said hello"), Scripted.failure()]);
    let brain = test_brain([model], seen);
    defer {
        baml.fs.remove_dir_all(brain.home.root);
    }
    brain.limits.window_tokens = 10;
    let short = [context_message("1", "ann", "hi")];
    assert.equal(brain.summarize("1", short, "Summarize.", 100).text, "");
    assert.equal(model.calls, 0);
    let long = [
        context_message("1", "ann", "hello, this is a long enough message"),
        context_message("2", "bob", "and a reply to it"),
    ];
    let first = brain.summarize("1", long, "Summarize.", 100);
    assert.equal(first.through, "2");
    assert.equal(brain.summary("1"), first);
    let after = brain.summarize(
        "1",
        long.concat([context_message("3", "ann", "more")]),
        "Summarize.",
        100,
    );
    assert.equal(after, first);
    assert.equal(brain.summary("1").text, "they said hello");
    assert.equal(seen.map((d) -> { d.where }), ["summarize"])
}

test "the summary refreshes when the tail holds more messages than a turn reads" {
    let seen: root.core.Diagnostic[] = [];
    let brain = test_brain([Scripted.new([Scripted.text("they chatted")])], seen);
    defer {
        baml.fs.remove_dir_all(brain.home.root);
    }
    let tail = [
        context_message("1", "ann", "hi"),
        context_message("2", "bob", "yo"),
    ];
    assert.equal(brain.summarize("1", tail, "Summarize.", 2).text, "");
    assert.equal(
        brain.summarize("1", tail, "Summarize.", 1).text,
        "they chatted",
    )
}

test "summarize skips writing when still_valid returns false" {
    let seen: root.core.Diagnostic[] = [];
    let model = Scripted.new([Scripted.text("stale summary that must not be saved")]);
    let brain = test_brain([model], seen);
    defer {
        baml.fs.remove_dir_all(brain.home.root);
    }
    let tail = [
        context_message("1", "ann", "hi"),
        context_message("2", "bob", "yo"),
    ];
    let result = brain.summarize("1", tail, "Summarize.", 1, still_valid = () -> { false });
    assert.equal(model.calls, 1);
    assert.equal(result.text, "");
    assert.equal(result.through, "");
    assert.equal(brain.summary("1").text, "");
    assert.is_true(!baml.fs.exists(brain.home.summary_file("1")))
}

test "update_mind saves grounded profiles, survives failures, and aborts when invalidated" {
    let seen: root.core.Diagnostic[] = [];
    let good = baml.json.stringify(MindDraft {
        room_pulse: "ann is active.",
        people: [
            PersonDraft {
                author_id: "u1",
                interests: ["nba matchups"],
                open_threads: ["playoff bracket"],
                lands: ["odds boards"],
                misses: ["celebrity promos"],
                style: "short prompts",
            },
            PersonDraft {
                author_id: "ghost",
                interests: ["invented"],
                open_threads: [],
                lands: [],
                misses: [],
                style: "not real",
            },
        ],
    });
    let model = Scripted.new([
        Scripted.text(good),
        Scripted.failure(),
        Scripted.text(good),
    ]);
    let brain = test_brain([model], seen);
    defer {
        baml.fs.remove_dir_all(brain.home.root);
    }
    let batch = baml.Array.generate(MIND_BATCH, (i) -> {
        mind_msg(`${i + 1}`, "u1", "ann", "2026-12-09T10:00:00Z", `line ${i}`)
    });
    let saved = brain.update_mind("1", batch, batch, "Track people.", "UTC");
    assert.equal(saved.through, `${MIND_BATCH}`);
    assert.equal(saved.people.map((p) -> { p.author_id }), ["u1"]);
    assert.equal(saved.people[0].interests, ["nba matchups"]);
    assert.equal(brain.mind("1"), saved);

    // A failed refresh keeps the previous mind and logs a diagnostic.
    let extra = [
        mind_msg(
            `${MIND_BATCH + 1}`,
            "u1",
            "ann",
            "2026-12-10T10:00:00Z",
            "more",
        ),
    ];
    let kept = brain.update_mind(
        "1",
        batch.concat(extra),
        extra,
        "Track people.",
        "UTC",
        for_heartbeat = true,
    );
    assert.equal(kept, saved);
    assert.equal(seen.map((d) -> { d.where }), ["update_mind"]);

    // An invalidated write does not overwrite disk.
    baml.fs.remove(brain.home.mind_file("1"));
    let aborted = brain.update_mind(
        "1",
        batch,
        batch,
        "Track people.",
        "UTC",
        force = true,
        still_valid = () -> { false },
    );
    assert.equal(aborted.through, "");
    assert.is_true(!baml.fs.exists(brain.home.mind_file("1")))
}
