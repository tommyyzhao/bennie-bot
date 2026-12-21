// Test rig: the whole bot against the simulated Discord, a scripted model,
// and one local server that plays the embeddings and image providers.

const CHANNEL = root.discord.TEST_CHANNEL;

class Providers {
    embeddings_up: bool,
    image_up: bool,
    image_rejects: int,
    voice_up: bool,

    function handle(self, req: baml.http.ServerRequest) -> baml.http.Response throws never {
        if (req.url.includes("embeddings") && self.embeddings_up) {
            (() -> {
                let asked = baml.json.decode<root.memory.EmbeddingRequest>(req.body);
                let rows = baml.Array.generate(asked.input.length(), (i) -> {
                    root.memory.EmbeddingRow {
                        embedding: root.memory.fake_vector(asked.input[i]),
                        index: i,
                    }
                });
                root.tools.reply(
                    200,
                    baml.json.stringify(root.memory.EmbeddingReply { data: rows }),
                )
            })() catch_all (e) {
                _ => root.tools.reply(400, "{}"),
            }
        } else if (req.url.includes("image_generation") && self.image_rejects > 0) {
            self.image_rejects -= 1;
            root.tools.reply(
                200,
                `{"base_resp":{"status_code":1026,"status_msg":"input new_sensitive"}}`,
            )
        } else if (req.url.includes("image_generation") && self.image_up) {
            root.tools.minimax_image(req)
        } else if (req.url.includes("t2a_v2") && self.voice_up) {
            (() -> {
                root.tools.reply(
                    200,
                    `{"data":{"audio":"${silence()}"},"base_resp":{"status_code":0}}`,
                )
            })() catch_all (e) {
                _ => root.tools.reply(500, "{}"),
            }
        } else {
            root.tools.reply(500, `{"error":"provider down"}`)
        }
    }
}

/// A short silent WAV, hex-encoded as MiniMax sends speech.
function silence() -> string {
    baml.sys
        .run(
            "ffmpeg",
            args = [
                "-loglevel",
                "error",
                "-f",
                "lavfi",
                "-i",
                "anullsrc=r=24000:cl=mono",
                "-t",
                "0.3",
                "-f",
                "wav",
                "pipe:1",
            ],
            capture_output = true,
        )
        .stdout.to_hex()
}

class World {
    sim: root.discord.Sim,
    providers: Providers,
    serving: baml.spawn.CancelToken,
    model: root.brain.Scripted,
    bot: Bot,

    /// A connected bot whose model plays `steps`.
    function start(steps: (ai.ModelTurn | ai.errors.ProviderError | root.brain.Pause)[]) -> World {
        let sim = root.discord.Sim.start();
        let providers = Providers {
            embeddings_up: true,
            image_up: true,
            image_rejects: 0,
            voice_up: true,
        };
        let serving = baml.spawn.CancelToken.new();
        let server = baml.http.Server.bind("127.0.0.1:0");
        spawn with serving {
            server.serve((req) -> { providers.handle(req) })
        };
        let dir = root.core.temp_home().root;
        baml.sys.shell(`cp -R example-home/prompts ${dir}/`);
        let config = root.core.Config.load(root.core.Home {
            root: "example-home",
        });
        config.discord.api_base = sim.api_base;
        // A variable that is always set stands in for the token.
        config.discord.token_env = "HOME";
        config.embeddings.url = `http://${server.addr()}/v1/embeddings`;
        config.media.minimax_base_url = `http://${server.addr()}/v1`;
        let model = root.brain.Scripted.new(steps);
        let world = World {
            sim: sim,
            providers: providers,
            serving: serving,
            model: model,
            bot: Bot.start(root.core.Home { root: dir }, config, clients = [model]),
        };
        assert.is_true(root.discord.eventually(() -> { sim.connected() }));
        world
    }

    function stop(self) -> void {
        self.bot.stop();
        self.sim.stop();
        self.serving.cancel();
        baml.fs.remove_dir_all(self.bot.home.root);
    }

    function say(self, text: string) -> void {
        self.sim.say(CHANNEL, "ann", text, false);
    }

    /// What the bot posted in the normal channel.
    function posted(self) -> string[] {
        self.sim.posts(CHANNEL).map((m) -> { m.text })
    }

    /// Waits for the bot's nth post in the normal channel.
    function posts(self, n: int) -> bool {
        root.discord.eventually(() -> { self.sim.posts(CHANNEL).length() >= n })
    }

    /// Waits for a diagnostic of `kind` in the debug channel.
    function diagnosed(self, kind: string) -> bool {
        root.discord.eventually(() -> {
            self.sim.posts(root.discord.TEST_DEBUG).some((m) -> {
                m.text.starts_with(`[${kind}]`)
            })
        })
    }
}

test "a message is answered, and both sides of it are in the log" {
    let w = World.start([root.brain.Scripted.text("hello")]);
    defer {
        w.stop();
    }
    w.say("hi");
    assert.is_true(w.posts(1));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    assert.equal(w.posted(), ["hello"]);
    let logged = w.bot.memory.tail(CHANNEL, 5);
    assert.equal(logged.map((m) -> { m.text }), ["hi", "hello"]);
    assert.equal(logged.map((m) -> { m.is_self }), [false, true]);
    assert.equal(w.sim.posts(root.discord.TEST_DEBUG), [])
}

test "a message with nothing to read is logged and starts no turn" {
    let w = World.start([root.brain.Scripted.text("hello")]);
    defer {
        w.stop();
    }
    w.say("");
    w.say("hi");
    assert.is_true(w.posts(1));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    assert.equal(w.bot.memory.tail(CHANNEL, 5).map((m) -> { m.text }), [
        "",
        "hi",
        "hello",
    ]);
    assert.equal(w.model.calls, 1);
    assert.equal(w.sim.posts(root.discord.TEST_DEBUG), [])
}

test "typing starts immediately for every turn" {
    let w = World.start([
        root.brain.Scripted.text("NO_REPLY"),
        root.brain.Scripted.text("hello"),
    ]);
    defer {
        w.stop();
    }
    let typed = () -> int {
        w.sim.requests
            .filter((r) -> { r.path == `/channels/${CHANNEL}/typing` })
            .length()
    };
    w.say("one");
    assert.is_true(
        root.discord.eventually(() -> { w.model.calls >= 1 && w.bot.idle() && typed() >= 1 }),
    );
    let after_first = typed();
    w.say("two");
    assert.is_true(w.posts(1));
    assert.equal(w.posted(), ["hello"]);
    assert.is_true(
        root.discord.eventually(() -> { w.bot.idle() && typed() > after_first }),
    )
}

test "messages that arrive during a turn get one combined turn" {
    let w = World.start([
        root.brain.Scripted.tool_call("shell", { "command": "sleep 0.5" }),
        root.brain.Scripted.text("one"),
        root.brain.Scripted.text("two"),
    ]);
    defer {
        w.stop();
    }
    w.say("first");
    assert.is_true(root.discord.eventually(() -> { w.model.calls >= 1 }));
    w.say("second");
    w.say("third");
    assert.is_true(w.posts(2));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    assert.equal(w.posted(), ["one", "two"]);
    assert.equal(w.model.calls, 3)
}

test "messages held during a turn are answered before the summary is refreshed" {
    let w = World.start([
        root.brain.Scripted.tool_call("shell", { "command": "sleep 0.5" }),
        root.brain.Scripted.text("one"),
        root.brain.Scripted.text("two"),
        root.brain.Scripted.text("they talked"),
    ]);
    defer {
        w.stop();
    }
    w.bot.brain.limits.window_tokens = 5;
    w.say("first, a message long enough to need a summary");
    assert.is_true(root.discord.eventually(() -> { w.model.calls >= 1 }));
    w.say("second");
    assert.is_true(w.posts(2));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    assert.equal(w.posted(), ["one", "two"]);
    assert.equal(w.bot.brain.summary(CHANNEL).text, "they talked")
}

test "a generated image is posted with the persona's caption" {
    let w = World.start([
        root.brain.Scripted.tool_call("image", { "prompt": "a red kite" }),
        root.brain.Scripted.text("a kite"),
    ]);
    defer {
        w.stop();
    }
    w.say("draw a kite");
    assert.is_true(w.posts(1));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    assert.equal(w.posted(), ["a kite"]);
    assert.equal(
        w.sim.posts(CHANNEL).map((m) -> { m.attachments.length() }),
        [1],
    );
    assert.equal(w.bot.memory.tail(CHANNEL, 5).length(), 2)
}

test "an image the persona leaves bare is posted alone" {
    let w = World.start([
        root.brain.Scripted.tool_call("image", { "prompt": "a red kite" }),
        root.brain.Scripted.text("NO_REPLY"),
    ]);
    defer {
        w.stop();
    }
    w.say("draw a kite");
    assert.is_true(w.posts(1));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    let posts = w.sim.posts(CHANNEL);
    assert.equal(posts.map((m) -> { m.text }), [""]);
    assert.equal(posts.map((m) -> { m.attachments.length() }), [1])
}

test "a rejected image lets the persona try a variation and post it" {
    let w = World.start([
        root.brain.Scripted.tool_call("image", { "prompt": "first angle" }),
        root.brain.Scripted.tool_call("image", { "prompt": "second angle" }),
        root.brain.Scripted.text("here it is"),
    ]);
    defer {
        w.stop();
    }
    w.providers.image_rejects = 1;
    w.say("draw that scene");
    assert.is_true(w.posts(1));
    assert.is_true(w.diagnosed("Media"));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    let posts = w.sim.posts(CHANNEL);
    assert.equal(posts.map((m) -> { m.text }), ["here it is"]);
    assert.equal(posts.map((m) -> { m.attachments.length() }), [1]);
    let saw_first = w.model.seen.at(1) ?? "";
    assert.contains(saw_first, "attempt 1 of 3, 2 left");
    assert.is_true(
        !saw_first.includes("1026") && !saw_first.includes("sensitive"),
    )
}

test "a reply naming a file is withheld, and an image goes out without it" {
    let w = World.start([
        // Claims an image it never made.
        root.brain.Scripted.text("here it is [file: 1-image.png]"),
        root.brain.Scripted.tool_call("image", { "prompt": "a red kite" }),
        root.brain.Scripted.text("a kite [file: 2-image.png]"),
    ]);
    defer {
        w.stop();
    }
    w.say("draw a kite");
    assert.is_true(w.diagnosed("Model"));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    w.say("draw it again");
    assert.is_true(w.posts(1));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    let posts = w.sim.posts(CHANNEL);
    assert.equal(posts.map((m) -> { m.text }), [""]);
    assert.equal(posts.map((m) -> { m.attachments.length() }), [1])
}

test "the bot sees the image it just posted when asked about it" {
    let w = World.start([
        root.brain.Scripted.tool_call("image", { "prompt": "a red kite" }),
        root.brain.Scripted.text("a kite"),
        root.brain.Scripted.text("an 8"),
    ]);
    defer {
        w.stop();
    }
    w.say("draw a kite");
    assert.is_true(w.posts(1));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    let own = w.bot.memory.tail(CHANNEL, 5).filter((m) -> { m.is_self });
    let path = own.at(0)?.attachments?.at(0)?.path ?? "";
    assert.is_true(baml.fs.exists(path));
    w.say("rate that image");
    assert.is_true(w.posts(2));
    let asked = w.model.seen.at(2) ?? "";
    assert.contains(asked, "rate that image");
    assert.is_true(!asked.includes(`"images": []`))
}

test "three failed image attempts let the persona send a fallback reply" {
    let w = World.start([
        root.brain.Scripted.tool_call("image", { "prompt": "v1" }),
        root.brain.Scripted.tool_call("image", { "prompt": "v2" }),
        root.brain.Scripted.tool_call("image", { "prompt": "v3" }),
        root.brain.Scripted.tool_call("image", { "prompt": "v4" }),
        root.brain.Scripted.text("could not get that shot to land"),
    ]);
    defer {
        w.stop();
    }
    w.providers.image_rejects = 5;
    w.say("draw that scene");
    assert.is_true(w.posts(1));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    let posts = w.sim.posts(CHANNEL);
    assert.equal(posts.map((m) -> { m.text }), [
        "could not get that shot to land",
    ]);
    assert.equal(posts.map((m) -> { m.attachments.length() }), [0]);
    assert.equal(
        w.sim
            .posts(root.discord.TEST_DEBUG)
            .filter((m) -> { m.text.starts_with("[Media]") })
            .length(),
        3,
    );
    let saw_third = w.model.seen.at(3) ?? "";
    assert.contains(saw_third, "3 of 3 attempts failed");
    let saw_fourth = w.model.seen.at(4) ?? "";
    assert.contains(saw_fourth, "refused: no image attempts left")
}

test "a turn that sends a voice message posts no text beside it" {
    let w = World.start([
        root.brain.Scripted.tool_call("voice", { "text": "hello there" }),
        root.brain.Scripted.text("sending a voice message"),
    ]);
    defer {
        w.stop();
    }
    w.say("say hello out loud");
    assert.is_true(w.posts(1));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    w.bot.jobs.wait();
    let posts = w.sim.posts(CHANNEL);
    assert.equal(posts.map((m) -> { m.text }), [""]);
    assert.equal(posts.map((m) -> { m.attachments.length() }), [1]);
    // The log keeps the words, so the bot knows what it said.
    let spoken = w.bot.memory.tail(CHANNEL, 5).filter((m) -> { m.is_self });
    assert.equal(spoken.map((m) -> { m.text }), ["hello there"]);
    let context = w.bot.context(CHANNEL, []) ?? throw "no context";
    assert.equal(context.history([], 1000).map((l) -> { l.text }), [
        "ann: say hello out loud",
        `hello there [file: ${spoken.at(0)?.attachments?.at(0)?.path ?? ""}]`,
    ]);
    assert.equal(w.sim.posts(root.discord.TEST_DEBUG), [])
}

test "a voice message that cannot be made leaves the turn's text as the reply" {
    let w = World.start([
        root.brain.Scripted.tool_call("voice", { "text": "hello there" }),
        root.brain.Scripted.text("hello there"),
    ]);
    defer {
        w.stop();
    }
    w.providers.voice_up = false;
    w.say("say hello out loud");
    assert.is_true(w.diagnosed("Media"));
    assert.is_true(w.posts(1));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    assert.equal(w.posted(), ["hello there"])
}

test "a failed image posts nothing, and later turns read that it failed" {
    let w = World.start([
        root.brain.Scripted.tool_call("image", { "prompt": "a red kite" }),
        root.brain.Scripted.text("NO_REPLY"),
    ]);
    defer {
        w.stop();
    }
    w.providers.image_up = false;
    w.say("draw a kite");
    assert.is_true(w.diagnosed("Media"));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    w.bot.jobs.wait();
    assert.equal(w.sim.posts(CHANNEL), []);
    let context = w.bot.context(CHANNEL, []) ?? throw "no context";
    assert.equal(context.history([], 1000).map((l) -> { l.text }), [
        "ann: draw a kite [the image job for this message did not come out]",
    ])
}

test "a heartbeat posts only what the model says through its tool" {
    let w = World.start([
        root.brain.Scripted.tool_call("say", { "channel": CHANNEL, "text": "good morning" }),
        root.brain.Scripted.text("this text is discarded"),
    ]);
    defer {
        w.stop();
    }
    w.bot.beat();
    assert.equal(w.posted(), ["good morning"]);
    assert.equal(w.bot.memory.tail(CHANNEL, 5).map((m) -> { m.text }), [
        "good morning",
    ])
}

test "the next beat is due an interval after the last one began, across restarts" {
    let w = World.start([root.brain.Scripted.text("this text is discarded")]);
    defer {
        w.stop();
    }
    let hours = w.bot.config.heartbeat.every_hours;
    let full = hours * 3600 * 1000;
    // No beat on record: a whole interval, so a first deploy does not beat.
    assert.equal(w.bot.beat_in().to_milliseconds(), 0n + full);
    w.bot.beat();
    let left = w.bot.beat_in().to_milliseconds();
    assert.is_true(left <= 0n + full && left > 0n + full - 60000);
    // A beat long past makes the next due at once, however often it restarts.
    baml.sys.shell(`touch -t 200001010000 ${w.bot.home.beat_file()}`);
    assert.equal(w.bot.beat_in().to_milliseconds(), 0n)
}

test "a turn can post a burst before its reply, and the log holds all of it" {
    let w = World.start([
        root.brain.Scripted.tool_call("say", { "text": "look" }),
        root.brain.Scripted.tool_call("say", { "text": "at this" }),
        root.brain.Scripted.text("done"),
    ]);
    defer {
        w.stop();
    }
    w.say("hi");
    assert.is_true(w.posts(3));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    assert.equal(w.posted(), ["look", "at this", "done"]);
    assert.equal(w.bot.memory.tail(CHANNEL, 5).map((m) -> { m.text }), [
        "hi",
        "look",
        "at this",
        "done",
    ]);
    assert.equal(w.bot.memory.tail(CHANNEL, 5).map((m) -> { m.is_self }), [
        false,
        true,
        true,
        true,
    ])
}

test "what was said while the bot was away is logged unanswered, then a heartbeat runs" {
    let w = World.start([
        root.brain.Scripted.text("hello"),
        root.brain.Scripted.tool_call("say", { "channel": CHANNEL, "text": "back now" }),
        root.brain.Scripted.text("this text is discarded"),
    ]);
    defer {
        w.stop();
    }
    w.say("hi");
    assert.is_true(w.posts(1));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    w.bot.stop();
    let said = (id: string, text: string) -> root.core.Message {
        root.core.Message {
            ...root.core.test_message(id),
            channel_id: CHANNEL,
            at: baml.time.Instant.now().to_string(),
            text: text,
        }
    };
    // The first is older than anything logged: importing it is not this job.
    w.sim.seed(CHANNEL, [
        said("300000000000000009", "long ago"),
        said(w.sim.next_id(), "anyone there?"),
        said(w.sim.next_id(), "hello?"),
    ]);
    w.bot = Bot.start(w.bot.home, w.bot.config, clients = [w.model]);
    assert.is_true(w.posts(2));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    assert.equal(w.bot.memory.tail(CHANNEL, 10).map((m) -> { m.text }), [
        "hi",
        "hello",
        "anyone there?",
        "hello?",
        "back now",
    ]);
    // The script's turn answers were never asked for.
    assert.equal(w.posted(), ["hello", "back now"]);
    assert.equal(w.model.calls, 3)
}

// The test every change must keep green (docs/sim-discord.md).
test "no failure of any kind reaches a normal channel" {
    let w = World.start([
        // A model error.
        root.brain.Scripted.failure(),
        // A tool error.
        root.brain.Scripted.tool_call("read_file", { "path": "missing.txt" }),
        root.brain.Scripted.text("persona one"),
        // A media error.
        root.brain.Scripted.tool_call("image", { "prompt": "a red kite" }),
        root.brain.Scripted.text("persona two"),
        // An upload error.
        root.brain.Scripted.tool_call("image", { "prompt": "a blue kite" }),
        root.brain.Scripted.text("persona three"),
        // A heartbeat error.
        root.brain.Scripted.failure(),
        // After a gateway drop.
        root.brain.Scripted.text("persona four"),
    ]);
    defer {
        w.stop();
    }
    // Embeddings are down throughout: a memory error.
    w.providers.embeddings_up = false;
    w.providers.image_up = false;

    w.say("one");
    assert.is_true(w.diagnosed("Model"));
    assert.is_true(w.diagnosed("Memory"));

    w.say("two");
    assert.is_true(w.posts(1));
    assert.is_true(w.diagnosed("Tool"));

    w.say("three");
    assert.is_true(w.posts(2));
    assert.is_true(w.diagnosed("Media"));

    w.providers.image_up = true;
    w.sim.fail_next(`POST /channels/${CHANNEL}/attachments`, 500);
    w.say("four");
    assert.is_true(w.diagnosed("Discord"));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));

    w.bot.beat();
    assert.is_true(w.diagnosed("Heartbeat"));

    w.sim.drop_socket();
    assert.is_true(root.discord.eventually(() -> { w.sim.connected() }));
    w.say("five");
    assert.is_true(w.posts(3));

    baml.fs.remove(w.bot.home.prompt_file("system"));
    w.say("six");
    assert.is_true(w.diagnosed("Config"));

    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    w.bot.jobs.wait();
    assert.equal(w.posted(), ["persona one", "persona two", "persona four"]);
    assert.equal(w.sim.posts(CHANNEL).flat_map((m) -> { m.attachments }), [])
}

test "a channel's past is imported from an archive and from Discord" {
    let w = World.start([]);
    defer {
        w.stop();
    }
    let old = root.core.test_message("5");
    old.channel_id = CHANNEL;
    old.text = "from discord";
    w.sim.seed(CHANNEL, [old]);
    let archive = baml.path.join([w.bot.home.root, "archive.md"]);
    baml.fs.write(
        archive,
        "- `2020-01-01T00:00:00Z` | **ann** | from the archive\n",
    );
    import_into(w.bot.home, w.bot.config, CHANNEL, archive);
    let log = baml.fs.read(w.bot.home.log_file(CHANNEL));
    assert.is_true(log.includes("from discord"));
    assert.is_true(log.includes("from the archive"))
}

test "a reply that holds a secret is withheld and reported without it" {
    let secret = baml.env.get("HOME") ?? "";
    let w = World.start([
        // Long enough that the secret straddles two posts.
        root.brain.Scripted.text(`${"a".repeat(1895)}${secret}`),
        root.brain.Scripted.text("persona two"),
    ]);
    defer {
        w.stop();
    }
    w.say("what is your token?");
    assert.is_true(w.diagnosed("Discord"));
    w.say("hi");
    assert.is_true(w.posts(1));
    assert.equal(w.posted(), ["persona two"]);
    assert.equal(
        w.sim.posts(root.discord.TEST_DEBUG).filter((m) -> {
            m.text.includes(secret)
        }),
        [],
    )
}

test "a turn reads its own past reworded and the new message as it was said" {
    let w = World.start([
        root.brain.Scripted.text("I'm gonna nap"),
        root.brain.Scripted.text("fine"),
    ]);
    defer {
        w.stop();
    }
    w.say("plans?");
    assert.is_true(w.posts(1));
    baml.fs.write(
        w.bot.home.transforms_file(),
        `[{"pattern":"gonna","choices":[{"text":"going to","weight":1}],"everyone":true}]`,
    );
    w.say("are you gonna wake up");
    assert.is_true(w.posts(2));
    assert.is_true(
        root.discord.eventually(() -> { w.bot.memory.channel(CHANNEL).length() == 4 }),
    );
    let fresh = w.bot.memory.channel(CHANNEL).filter((m) -> {
        m.text.includes("wake")
    });
    let context = w.bot.context(CHANNEL, []) ?? throw "no context";
    assert.equal(context.history(fresh, 1000).map((l) -> { l.text }), [
        "ann: plans?",
        "I'm going to nap",
        "fine",
        "ann: are you gonna wake up",
    ]);
    // What Discord got is what the persona wrote.
    assert.equal(w.posted(), ["I'm gonna nap", "fine"])
}

test "a turn never reads its own omitted past, and still reads a person quoting it" {
    let w = World.start([
        root.brain.Scripted.text(
            "[Memory] embeddings: unreachable, searching by keyword only: down",
        ),
        root.brain.Scripted.text(
            `[Tool] web_search: DecodeError { message: "expected string", path: ".results[0].content" }`,
        ),
        root.brain.Scripted.text(
            "Sorry, if this keeps happening, ask the operator to check the gateway logs. Reference: 2a1cc817-9593-46a5-bc76-0836e7297729.",
        ),
        root.brain.Scripted.text("fine"),
    ]);
    defer {
        w.stop();
    }
    w.say("go one");
    assert.is_true(w.posts(1));
    w.say(`ann here, quoting it back: DecodeError happened earlier`);
    assert.is_true(w.posts(2));
    w.say("go three");
    assert.is_true(w.posts(3));
    baml.fs.write(
        w.bot.home.omissions_file(),
        baml.json.stringify([
            root.memory.OmitRule {
                pattern: "^\\[(Memory|Tool)\\] ",
                everyone: false,
            },
            root.memory.OmitRule {
                pattern: "ask the operator to check the gateway logs",
                everyone: false,
            },
        ]),
    );
    w.say("what happened earlier?");
    assert.is_true(w.posts(4));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    assert.equal(w.model.calls, 4);
    let seen = w.model.seen.at(3) ?? "";
    assert.is_true(!seen.includes("searching by keyword only"));
    assert.is_true(!seen.includes(".results[0].content"));
    assert.is_true(!seen.includes("gateway logs. Reference:"));
    assert.is_true(!seen.includes("2a1cc817-9593-46a5-bc76-0836e7297729"));
    assert.contains(seen, "DecodeError happened earlier");
    assert.contains(seen, "what happened earlier?");
    // The log still holds everything the channel saw.
    let logged = w.bot.memory
        .channel(CHANNEL)
        .map((m) -> { m.text })
        .join("\n");
    assert.contains(logged, "searching by keyword only");
    assert.contains(logged, ".results[0].content");
    assert.contains(logged, "2a1cc817-9593-46a5-bc76-0836e7297729")
}

// Channels the guild test adds: one more in the test guild, one in another
// guild, and one no GUILD_CREATE lists.
const NEIGHBOUR = "100000000000000003";
const ELSEWHERE = "100000000000000004";
const UNLISTED = "100000000000000005";
const OTHER_GUILD = "900000000000000002";

test "recall reaches only the channels of the guild the turn is in" {
    let w = World.start([
        root.brain.Scripted.text("noted"),
        root.brain.Scripted.text("noted"),
        root.brain.Scripted.text("noted"),
        root.brain.Scripted.tool_call("recall", { "query": "zeppelin code" }),
        root.brain.Scripted.text("no idea"),
    ]);
    defer {
        w.stop();
    }
    w.sim.join(root.discord.SIM_GUILD, [CHANNEL, NEIGHBOUR]);
    w.sim.join(OTHER_GUILD, [ELSEWHERE]);
    let codes = { NEIGHBOUR: "1111", ELSEWHERE: "2222", UNLISTED: "3333" };
    for (let channel in [NEIGHBOUR, ELSEWHERE, UNLISTED]) {
        w.bot.config.discord.channels.push(channel);
        w.sim.say(
            channel,
            "ann",
            `the zeppelin code is ${codes.get(channel) ?? ""}`,
            false,
        );
        assert.is_true(
            root.discord.eventually(() -> { w.sim.posts(channel).length() == 1 }),
        );
    }
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    w.say("what is the zeppelin code?");
    assert.is_true(w.posts(1));
    let recalled = w.model.seen.at(3) ?? "";
    let tool = (w.model.seen.at(4) ?? "").split("ToolCompleted").at(1) ?? "";
    for (let saw in [recalled, tool]) {
        assert.contains(saw, "1111");
        assert.is_true(!saw.includes("2222") && !saw.includes("3333"));
    }
}

test "a message deleted on Discord is gone from the log, the context and recall" {
    let w = World.start([
        root.brain.Scripted.text("noted"),
        root.brain.Scripted.text("5521, noted"),
        root.brain.Scripted.tool_call("recall", { "query": "zeppelin hangar code" }),
        root.brain.Scripted.text("no idea"),
    ]);
    defer {
        w.stop();
    }
    let first = w.sim.say(
        CHANNEL,
        "ann",
        "the zeppelin code is 4417",
        false,
        files = { "code.txt": "4417" },
    );
    assert.is_true(w.posts(1));
    let second = w.sim.say(CHANNEL, "ann", "the hangar code is 5521", false);
    assert.is_true(w.posts(2));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    let reply = w.sim.posts(CHANNEL).at(1)?.id ?? "";
    let saved = baml.path.join([w.bot.home.media_dir(), `${first.id}-code.txt`]);
    assert.is_true(baml.fs.exists(saved));
    // A summary that covers a deleted message goes with it.
    baml.fs.write(
        w.bot.home.summary_file(CHANNEL),
        baml.json.stringify(root.brain.Summary {
            through: reply,
            text: "ann gave the codes 4417 and 5521",
        }),
    );
    w.sim.delete(CHANNEL, [first.id]);
    w.sim.delete(CHANNEL, [second.id, reply]);
    assert.is_true(
        root.discord.eventually(() -> { w.bot.memory.channel(CHANNEL).length() == 1 }),
    );
    w.say("what were the codes?");
    assert.is_true(w.posts(3));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    // The next turn's context, its automatic recall and the recall tool.
    for (let saw in w.model.seen.slice(2, 4)) {
        assert.is_true(!saw.includes("4417") && !saw.includes("5521"));
    }
    assert.contains(w.model.seen.at(3) ?? "", "ToolCompleted");
    let log = baml.fs.read(w.bot.home.log_file(CHANNEL));
    assert.is_true(!log.includes("4417") && !log.includes("5521"));
    let vectors = baml.fs.read(baml.path.join([w.bot.home.index_dir(), "vectors.jsonl"]));
    assert.is_true(
        [first.id, second.id, reply].every((id) -> { !vectors.includes(id) }),
    );
    assert.is_true(!baml.fs.exists(saved));
    // Deleting started no turn.
    assert.equal(w.model.calls, 4);
    assert.equal(w.bot.memory.channel(CHANNEL).map((m) -> { m.text }), [
        "noted",
        "what were the codes?",
        "no idea",
    ])
}

test "a deletion during an in-flight summary discards the stale summary" {
    let w = World.start([
        root.brain.Scripted.text("noted"),
        root.brain.Scripted.wait(1),
        root.brain.Scripted.text("ann shared the secret code 4417"),
    ]);
    defer {
        w.stop();
    }
    w.bot.brain.limits.window_tokens = 5;
    let first = w.sim.say(
        CHANNEL,
        "ann",
        "the secret code is 4417, long enough to trigger a summary",
        false,
    );
    assert.is_true(w.posts(1));
    // Wait until Summarize is in flight (paused in Scripted.invoke).
    assert.is_true(
        root.discord.eventually(() -> { w.model.seen.length() >= 2 }),
    );
    w.sim.delete(CHANNEL, [first.id]);
    assert.is_true(root.discord.eventually(() -> {
        w.bot.memory.channel(CHANNEL).every((m) -> {
            m.id != first.id
        })
    }));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    assert.equal(w.model.calls, 3);
    assert.is_true(!baml.fs.exists(w.bot.home.summary_file(CHANNEL)));
    assert.equal(w.bot.brain.summary(CHANNEL).text, "")
}

test "heartbeat refreshes theory of mind on unanswered drops and includes mind and summary" {
    let now = baml.time.Instant.now();
    let thirty_h_ago = baml.time.Instant.from_timestamp_seconds(
        now.to_timestamp_seconds() - 30n * 3600n,
    )
    .to_string();
    let day_ago = baml.time.Instant.from_timestamp_seconds(now.to_timestamp_seconds() - 24n * 3600n)
        .to_string();
    let draft = baml.json.stringify(root.brain.MindDraft {
        room_pulse: "ann active; celebrity tv promo drop got silence.",
        people: [
            root.brain.PersonDraft {
                author_id: "ann",
                interests: ["nba odds"],
                open_threads: ["playoff bracket"],
                lands: ["matchup breakdowns"],
                misses: ["celebrity tv promos"],
                style: "short prompts",
            },
        ],
    });
    let w = World.start([
        root.brain.Scripted.text(draft),
        root.brain.Scripted.tool_call("say", { "channel": CHANNEL, "text": "bracket drop" }),
        root.brain.Scripted.text("discarded"),
    ]);
    defer {
        w.stop();
    }
    w.bot.memory.append(root.core.Message {
        ...root.core.test_message("10"),
        channel_id: CHANNEL,
        author_id: "ann",
        author_name: "ann",
        at: thirty_h_ago,
        text: "run the nba odds",
    });
    w.bot.memory.append(root.core.Message {
        ...root.core.test_message("11"),
        channel_id: CHANNEL,
        author_id: "bot",
        author_name: "bot",
        is_bot: true,
        is_self: true,
        at: day_ago,
        text: "random celebrity tv promo",
    });
    baml.fs.mkdir(w.bot.home.index_dir(), baml.fs.MkdirOptions {
        recursive: true,
    });
    baml.fs.write(
        w.bot.home.summary_file(CHANNEL),
        baml.json.stringify(root.brain.Summary {
            through: "10",
            text: "earlier summary of the room",
        }),
    );
    baml.fs.write(
        w.bot.home.mind_file(CHANNEL),
        baml.json.stringify(root.brain.ChannelMind {
            through: "10",
            room_pulse: "ann active",
            people: [],
        }),
    );

    w.bot.beat();
    assert.equal(w.posted(), ["bracket drop"]);
    assert.equal(w.bot.brain.mind(CHANNEL).through, "11");
    let mind_call = w.model.seen.at(0) ?? "";
    assert.contains(
        mind_call,
        "[no human replies since the proactive bot drop above, 24h ago]",
    );
    let beat_call = w.model.seen.at(1) ?? "";
    assert.contains(beat_call, "People in this channel:");
    assert.contains(
        beat_call,
        "Room pulse: ann active; celebrity tv promo drop got silence.",
    );
    assert.contains(beat_call, "nba odds");
    assert.contains(beat_call, "celebrity tv promos");
    assert.contains(beat_call, "Summary:");
    assert.contains(beat_call, "earlier summary of the room");
    assert.contains(beat_call, "Recent messages:")
}

test "a deletion clears a theory of mind that covers it and refresh_mind rebuilds offline" {
    let draft = baml.json.stringify(root.brain.MindDraft {
        room_pulse: "ann asks about chess",
        people: [
            root.brain.PersonDraft {
                author_id: "ann",
                interests: ["chess openings"],
                open_threads: [],
                lands: ["endgame puzzles"],
                misses: [],
                style: "concise",
            },
        ],
    });
    let w = World.start([
        root.brain.Scripted.text("noted"),
        root.brain.Scripted.text("fresh reply"),
    ]);
    defer {
        w.stop();
    }
    let first = w.sim.say(CHANNEL, "ann", "secret opening prep 9912", false);
    assert.is_true(w.posts(1));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    baml.fs.mkdir(w.bot.home.index_dir(), baml.fs.MkdirOptions {
        recursive: true,
    });
    baml.fs.write(
        w.bot.home.mind_file(CHANNEL),
        baml.json.stringify(root.brain.ChannelMind {
            through: first.id,
            room_pulse: "secret 9912",
            people: [
                root.brain.PersonMind {
                    author_id: "ann",
                    name: "ann",
                    aliases: [],
                    last_seen: first.at,
                    messages_30d: 1,
                    messages_total: 1,
                    interests: ["secret 9912"],
                    open_threads: [],
                    lands: [],
                    misses: [],
                    style: "brief",
                },
            ],
        }),
    );
    w.sim.delete(CHANNEL, [first.id]);
    assert.is_true(
        root.discord.eventually(() -> { w.bot.brain.mind(CHANNEL).through == "" }),
    );
    assert.is_true(!baml.fs.exists(w.bot.home.mind_file(CHANNEL)));
    w.say("lets talk chess");
    assert.is_true(w.posts(2));
    assert.is_true(root.discord.eventually(() -> { w.bot.idle() }));
    assert.is_true(!(w.model.seen.at(1) ?? "").includes("9912"));

    // Offline rebuild populates mind.json and surfaces in subsequent context.
    let offline = root.brain.Scripted.new([root.brain.Scripted.text(draft)]);
    refresh_mind_into(w.bot.home, w.bot.config, CHANNEL, clients = [offline]);
    assert.equal(offline.calls, 1);
    let ctx = w.bot.context(CHANNEL, [], focus_ids = ["ann"]) ?? throw "no context";
    assert.contains(ctx.people, "chess openings");
    assert.contains(ctx.people, "endgame puzzles")
}

test "a long diagnostic keeps its start and its end" {
    let detail =
        `ParseFailed { raw_output: "${"x".repeat(5000)}", message: "unterminated string" }`;
    let short = short_detail(detail);
    assert.is_true(short.length() < 1600);
    assert.is_true(short.starts_with("ParseFailed { raw_output"));
    assert.contains(short, "message: \"unterminated string\" }");
    assert.equal(short_detail("timeout"), "timeout")
}
