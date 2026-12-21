// The one door to Discord: REST calls, the two ways out (`post`, `debug`), and
// the gateway entry point `listen`. Nothing here throws to a caller. A failed
// call reports a `Discord` diagnostic and returns the plain fact.

const MESSAGE_LIMIT = 2000;
/// Discord marks a message as a voice message with this flag.
const VOICE_FLAG = 8192;
/// A 429 asking for a longer wait than this is not retried.
const MAX_RETRY_WAIT_MS = 30000n;
const SECRET_MIN_CHARS = 8;
const DOWNLOAD_TIMEOUT_SECONDS = 20;
// The standard library waits five minutes; a turn should not.
const REST_TIMEOUT_SECONDS = 15;
const UPLOAD_TIMEOUT_SECONDS = 120;
/// The most messages Discord returns in one history page.
const HISTORY_PAGE = 100;
/// Discord draws a voice message from at most this many amplitude samples.
const WAVEFORM_POINTS = 256;

class RestFailed {
    route: string,
    status: int,
    body: string,

    implements baml.ToString {
        function to_string(self) -> string {
            `${self.route} -> ${self.status} ${self.body.slice(0, 200)}`
        }
    }
}

/// Discord's message types for a plain message and a reply; the rest are
/// system notices (pins, joins, boosts, new threads) that nobody said.
const CHAT_TYPES = [0, 19];

class WireMember {
    nick: string?,
}

class WireUser {
    id: string,
    username: string,
    global_name: string?,
    bot: bool?,
    /// Set on a mention in a guild message.
    member: WireMember?,

    /// The name the server shows: the nickname, then the display name.
    function name(self, member: WireMember?) -> string {
        member?.nick ?? self.global_name ?? self.username
    }
}

class WireAttachment {
    filename: string,
    url: string,
    content_type: string?,
}

class WireReference {
    message_id: string?,
}

/// A message as Discord's API and gateway send it.
class WireMessage {
    id: string,
    channel_id: string,
    guild_id: string?,
    /// Optional like `mentions`: a payload without them must still decode.
    kind: int? @json.rename("type"),
    author: WireUser,
    /// The author's server profile; the gateway sends it, REST history does not.
    member: WireMember?,
    content: string,
    mentions: WireUser[]?,
    timestamp: string,
    message_reference: WireReference?,
    attachments: WireAttachment[],

    function is_chat(self) -> bool {
        CHAT_TYPES.includes(self.kind ?? 0)
    }

    function to_message(self, self_id: string) -> root.core.Message {
        root.core.Message {
            id: self.id,
            channel_id: self.channel_id,
            author_id: self.author.id,
            author_name: self.author.name(self.member),
            is_bot: self.author.bot ?? false,
            is_self: self.author.id == self_id,
            at: self.timestamp,
            // The model cannot read `<@id>`; it reads who was addressed.
            text: (self.mentions ?? []).reduce(
                (text, u) -> {
                    let at = `@${u.name(u.member)}`;
                    text
                        .replace_all(`<@${u.id}>`, at)
                        .replace_all(`<@!${u.id}>`, at)
                },
                self.content,
            ),
            reply_to: self.message_reference?.message_id,
            attachments: self.attachments.map((a) -> {
                root.core.Attachment {
                    filename: a.filename,
                    url: a.url,
                    content_type: a.content_type,
                    path: null,
                }
            }),
        }
    }
}

class UploadSlot {
    upload_url: string,
    upload_filename: string,
}

class UploadSlots {
    attachments: UploadSlot[],
}

class Client {
    config: root.core.DiscordConfig,
    home: root.core.Home,
    reporter: root.core.Reporter,
    /// The bot's own user id, fetched once.
    user: string,
    /// Earliest time each route may be called again, set when its bucket runs dry.
    resets: map<string, baml.time.Instant>,
    /// Names of the environment variables whose values are never sent.
    secret_envs: string[],

    function new(
        config: root.core.Config,
        home: root.core.Home,
        reporter: root.core.Reporter,
    ) -> Self {
        Client {
            config: config.discord,
            home: home,
            reporter: reporter,
            user: "",
            resets: {},
            secret_envs: config.secret_envs(),
        }
    }

    /// Connects to the gateway and hands each accepted message to `on_message`,
    /// each deletion to `on_delete` and each guild's channels to `on_guild`,
    /// reconnecting until Discord refuses the bot for good. `catch_up` runs
    /// when a new session is ready, before any message of it is handed on.
    /// Cancel the spawning task to stop it.
    function listen(
        self,
        on_message: (root.core.Message) -> void throws never,
        catch_up: () -> void throws never = () -> {},
        on_delete: (string, string[]) -> void throws never = (channel_id, ids) -> {},
        on_guild: (string, string[]) -> void throws never = (guild_id, channel_ids) -> {},
    ) -> void {
        Gateway {
            client: self,
            on_message: on_message,
            catch_up: catch_up,
            on_delete: on_delete,
            on_guild: on_guild,
            state: Disconnected { attempt: 0 },
            down: false,
        }
        .run();
    }

    /// The messages people wrote in a channel after the one with id `after`,
    /// oldest first, attachments saved as at receipt. A failed page is
    /// reported and ends the list there.
    function newer(self, channel_id: string, after: string) -> root.core.Message[] {
        let found: root.core.Message[] = [];
        (() -> {
            let me = self.user_id();
            let cursor = after;
            while (true) {
                // Discord answers with the page just after `cursor`, newest first.
                let page = baml.json.decode<WireMessage[]>(self.call(
                    "GET",
                    `/channels/${channel_id}/messages?limit=${HISTORY_PAGE}&after=${cursor}`,
                ));
                cursor = page.at(0)?.id ?? return;
                for (let wire in page.reverse().filter((w) -> { w.is_chat() })) {
                    let message = wire.to_message(me);
                    let attachments = message.attachments.map((a) -> { self.place(message.id, a) });
                    for (let a in attachments) {
                        self.download(a);
                    }
                    found.push(root.core.Message {
                        ...message,
                        attachments: attachments,
                    });
                }
            }
        })() catch_all (e) {
            _ => self.reporter.report(root.core.DiagKind.Discord, "history", `${e}`),
        };
        found
    }

    implements root.core.Door {
        function post(self, reply: root.core.PersonaReply) -> root.core.Message[] {
            let created: root.core.Message[] = [];
            (() -> {
                self.withhold(reply.channel_id, reply.text);
                for (let body in self.bodies(reply)) {
                    created.push(self.create(reply.channel_id, body));
                }
            })() catch_all (e) {
                _ => self.reporter.report(root.core.DiagKind.Discord, "post", `${e}`),
            };
            created
        }

        function react(self, channel_id: string, message_id: string, emoji: string) -> bool {
            (() -> {
                self.call(
                    "PUT",
                    `/channels/${channel_id}/messages/${message_id}/reactions/${percent_encode(emoji)}/@me`,
                );
                true
            })() catch_all (e) {
                _ => {
                    self.reporter.report(root.core.DiagKind.Discord, "react", `${e}`);
                    false
                },
            }
        }

        function history(
            self,
            channel_id: string,
            before: string?,
            limit: int,
        ) -> root.core.Message[]? {
            (() -> {
                let me = self.user_id();
                let cursor = before;
                // A page of system notices alone is not the start of the
                // channel, which an empty page means: read on past it.
                while (true) {
                    let older = if (cursor) { `&before=${cursor}` } else { "" };
                    let page = baml.json.decode<WireMessage[]>(self.call(
                        "GET",
                        `/channels/${channel_id}/messages?limit=${limit}${older}`,
                    ));
                    let chat = page.filter((w) -> { w.is_chat() });
                    if (chat || !page) {
                        return chat.map((w) -> { w.to_message(me) });
                    }
                    cursor = page.at(-1)?.id;
                }
            })() catch_all (e) {
                _ => {
                    self.reporter.report(root.core.DiagKind.Discord, "history", `${e}`);
                    null
                },
            }
        }
    }

    /// Sends one diagnostic line to the debug channel. A failure here goes only
    /// to the local log: reporting it would loop back into this function.
    function debug(self, d: root.core.Diagnostic) -> void {
        (() -> {
            self.withhold(self.config.debug_channel, d.line());
            for (let text in chunks(d.line())) {
                self.create(self.config.debug_channel, { "content": text });
            }
        })() catch_all (e) {
            _ => baml.io.eprintln(`debug channel unreachable (${e}); dropped: ${d.line()}`),
        };
    }

    function typing(self, channel_id: string) -> void {
        self.call("POST", `/channels/${channel_id}/typing`) catch_all (e) {
            _ => self.reporter.report(root.core.DiagKind.Discord, "typing", `${e}`),
        };
    }

    /// Names where an attachment is kept under `media/`.
    function place(self, message_id: string, a: root.core.Attachment) -> root.core.Attachment {
        // A Discord filename is user input; keep it from naming another directory.
        let name = a.filename.replace_all(baml.regex.new(`[^A-Za-z0-9._-]`), "_");
        root.core.Attachment {
            ...a,
            path: baml.path.join([self.home.media_dir(), `${message_id}-${name}`]),
        }
    }

    /// Saves a placed attachment now, because Discord's URLs expire.
    function download(self, a: root.core.Attachment) -> void {
        (() -> {
            let path = a.path ?? return;
            let resp = baml.http.send(
                baml.http.Request.from_url(a.url).set_method("GET"),
                timeout = baml.time.Duration.from_seconds(DOWNLOAD_TIMEOUT_SECONDS),
            );
            if (!resp.ok()) {
                throw RestFailed {
                    route: `GET ${a.url}`,
                    status: resp.status_code,
                    body: "",
                };
            }
            baml.fs.mkdir(self.home.media_dir(), baml.fs.MkdirOptions {
                recursive: true,
            });
            baml.fs.write_bytes(path, resp.bytes());
        })() catch_all (e) {
            _ => self.reporter.report(root.core.DiagKind.Discord, "download", `${e}`),
        };
    }

    function user_id(self) -> string {
        if (!self.user) {
            self.user = baml.json.decode<WireUser>(self.call("GET", "/users/@me")).id;
        }
        self.user
    }

    /// The message bodies for a reply, in send order: the text in chunks with
    /// images and audio on the first, then each voice clip on its own, since
    /// Discord allows no text on a voice message.
    function bodies(self, reply: root.core.PersonaReply) -> map<string, json>[] {
        let files = reply.media.filter((m) -> { m.kind != root.core.MediaKind.Voice });
        let voices = reply.media.filter((m) -> { m.kind == root.core.MediaKind.Voice });
        let texts = chunks(reply.text);
        if (!texts && files) {
            texts = [""];
        }
        let bodies: map<string, json>[] = texts.map((t) -> {
            let body: map<string, json> = { "content": t };
            body
        });
        if (files) {
            bodies[0].set(
                "attachments",
                files.map((m) -> {
                    let attachment: json = self.upload(reply.channel_id, m.path);
                    attachment
                }),
            );
        }
        for (let v in voices) {
            let attachment = self.upload(reply.channel_id, v.path);
            let (let duration, let waveform) = voice_meta(v.path);
            attachment.set("duration_secs", duration);
            attachment.set("waveform", waveform);
            bodies.push({ "flags": VOICE_FLAG, "attachments": [attachment] });
        }
        if (reply.reply_to && bodies) {
            bodies[0].set("message_reference", {
                "message_id": reply.reply_to,
                "fail_if_not_exists": false,
            });
        }
        bodies
    }

    /// Uploads one file through Discord's attachment slot and returns the
    /// attachment entry for the message body.
    function upload(self, channel_id: string, path: string) -> map<string, json> {
        let filename = path.split("/").pop() ?? path;
        let slot = baml.json
            .decode<UploadSlots>(self.call(
                "POST",
                `/channels/${channel_id}/attachments`,
                body = baml.json.stringify({
                    "files": [
                        {
                            "id": "0",
                            "filename": filename,
                            "file_size": baml.fs.size(path),
                        },
                    ],
                }),
            ))
            .attachments.at(0)
            ?? throw RestFailed {
                route: "POST attachments",
                status: 200,
                body: "no upload slot",
            };
        // curl, because a BAML HTTP body is a string and would corrupt the bytes.
        let put = baml.sys.run(
            "curl",
            args = ["-sS", "-f", "-X", "PUT", "-T", path, slot.upload_url],
            capture_output = true,
            timeout = baml.time.Duration.from_seconds(UPLOAD_TIMEOUT_SECONDS),
        );
        if (put.exit_code != 0) {
            throw RestFailed {
                route: "curl PUT upload",
                status: put.exit_code,
                body: put.stderr.to_string(),
            };
        }
        {
            "id": "0",
            "filename": filename,
            "uploaded_filename": slot.upload_filename,
        }
    }

    /// Posts one message body and returns the created message.
    function create(self, channel_id: string, body: map<string, json>) -> root.core.Message {
        if let content: string = body.get("content") {
            self.withhold(channel_id, content);
        }
        // Users may be mentioned; @everyone, @here and roles never ping.
        body.set("allowed_mentions", { "parse": ["users"] });
        let created = baml.json.decode<WireMessage>(self.call(
            "POST",
            `/channels/${channel_id}/messages`,
            body = baml.json.stringify(body),
        ));
        root.core.Message {
            ...created.to_message(""),
            is_self: true,
        }
    }

    /// The shell is open to the channel, so the model can be talked into
    /// digging a secret up. It still does not leave in a message. Callers
    /// check the whole text first: a secret may straddle two chunks.
    function withhold(self, channel_id: string, text: string) -> void {
        if (self.leaks(text)) {
            throw RestFailed {
                route: `POST /channels/${channel_id}/messages`,
                status: 0,
                body: "withheld: the text held a secret",
            };
        }
    }

    function leaks(self, text: string) -> bool {
        self.secret_envs.some((name) -> {
            let value = baml.env.get(name) ?? "";
            // An unset or tiny value would match ordinary text.
            value.length() >= SECRET_MIN_CHARS && text.includes(value)
        })
    }

    /// One REST call with Discord's rate limits honored: waits out a bucket
    /// the last response emptied, and retries a 429 once after `retry_after`.
    function call(self, method: "GET" | "POST" | "PUT", path: string, body: string = "") -> string {
        let route = `${method} ${path.split("?").at(0) ?? path}`;
        let reset = self.resets.delete(route);
        if (reset) {
            let now = baml.time.Instant.now();
            baml.sys.sleep(reset.max(now).abs_diff(now));
        }
        let resp = self.send(method, path, body);
        if (resp.status_code == 429) {
            let wait = retry_after(resp);
            if (wait.to_milliseconds() <= MAX_RETRY_WAIT_MS) {
                baml.sys.sleep(wait);
                resp = self.send(method, path, body);
            }
        }
        // An emptied bucket names how long until it refills.
        if (resp.headers.get("x-ratelimit-remaining") == "0") {
            let after = float.parse(resp.headers.get("x-ratelimit-reset-after") ?? "0") catch (e) {
                baml.errors.ParseError => 0.0,
            };
            self.resets.set(route, baml.time.Instant.now() + seconds(after));
        }
        if (!resp.ok()) {
            throw RestFailed {
                route: route,
                status: resp.status_code,
                body: resp.text(),
            };
        }
        resp.text()
    }

    function send(self, method: string, path: string, body: string) -> baml.http.Response {
        let token = baml.env.get(self.config.token_env) ?? "";
        baml.http.send(
            baml.http.Request.from_url(`${self.config.api_base}${path}`)
                .set_method(method)
                .set_headers({
                    "authorization": `Bot ${token}`,
                    "content-type": "application/json",
                })
                .set_body(body),
            timeout = baml.time.Duration.from_seconds(REST_TIMEOUT_SECONDS),
        )
    }
}

function seconds(s: float) -> baml.time.Duration {
    baml.time.Duration.from_milliseconds(
        (s * 1000.0).iceil() catch (e) {
            baml.errors.InvalidArgument => 0,
        },
    )
}

class RateLimited {
    retry_after: float,
}

function retry_after(resp: baml.http.Response) -> baml.time.Duration {
    let body = baml.json.decode<RateLimited>(resp.text()) catch_all (e) {
        _ => null,
    };
    let header = float.parse(resp.headers.get("retry-after") ?? "1") catch (e) {
        baml.errors.ParseError => 1.0,
    };
    seconds(body?.retry_after ?? header)
}

/// Splits text into messages Discord accepts. Breaks fall between lines where
/// possible, and a code block cut by a break is closed and reopened so each
/// message renders on its own.
function chunks(text: string) -> string[] {
    let fence_close = "\n```";
    // Room left for the closing and reopening fence lines around a long line.
    let lines = text.trim_end().split("\n").flat_map((line) -> {
        split_every(line, MESSAGE_LIMIT - 100)
    });
    let out: string[] = [];
    let current = "";
    let fence: string? = null;
    for (let line in lines) {
        let toggles = line.trim_start().starts_with("```");
        let fence_after = if (!toggles) {
            fence
        } else if (fence) {
            null
        } else {
            line.trim()
        };
        let candidate = if (current) {
            `${current}\n${line}`
        } else {
            line
        };
        let reserve = if (fence_after) {
            fence_close.length()
        } else {
            0
        };
        if (!current || candidate.length() + reserve <= MESSAGE_LIMIT) {
            current = candidate;
        } else {
            out.push(if (fence) {
                `${current}${fence_close}`
            } else {
                current
            });
            current = if (fence) { `${fence}\n${line}` } else { line };
        }
        fence = fence_after;
    }
    if (current.trim()) {
        out.push(current);
    }
    out
}

function split_every(line: string, size: int) -> string[] {
    let parts: string[] = [];
    let rest = line;
    while (rest.length() > size) {
        parts.push(rest.slice(0, size));
        rest = rest.slice(size, rest.length());
    }
    parts.push(rest);
    parts
}

/// Percent-encodes an emoji for a URL path, as Discord's reaction route needs.
function percent_encode(text: string) -> string {
    text
        .to_utf8()
        .to_array()
        .map((b) -> {
            let c = string.from_code_points([b]) catch (e) {
                baml.errors.InvalidArgument => "",
            };
            if (b < 128 && (c.is_ascii_alphanumeric() || "-_.~:".includes(c))) {
                c
            } else {
                `%${uint8array.from_array([b]).to_hex().to_upper_case()}`
            }
        })
        .join("")
}

/// Duration in seconds and waveform for a voice message. Discord draws the
/// waveform from up to 256 amplitude bytes, base64-encoded.
function voice_meta(path: string) -> (float, string) {
    let probe = baml.sys.run(
        "ffprobe",
        args = [
            "-v",
            "error",
            "-show_entries",
            "format=duration",
            "-of",
            "csv=p=0",
            path,
        ],
        capture_output = true,
        timeout = baml.time.Duration.from_seconds(30),
    );
    let duration = float.parse(probe.stdout.to_string().trim());
    // Mono unsigned 8-bit samples: 128 is silence.
    let pcm = baml.sys
        .run(
            "ffmpeg",
            args = [
                "-v",
                "error",
                "-i",
                path,
                "-ac",
                "1",
                "-ar",
                "2000",
                "-f",
                "u8",
                "-",
            ],
            capture_output = true,
            timeout = baml.time.Duration.from_seconds(60),
        )
        .stdout.to_array();
    let points = if (pcm.length() < WAVEFORM_POINTS) {
        pcm.length()
    } else {
        WAVEFORM_POINTS
    };
    let step = if (points) { pcm.length() / points } else { 1 };
    let peaks = baml.Array.generate(points, (i) -> {
        let peak = pcm.slice(i * step, (i + 1) * step).reduce(
            (m, s) -> {
                let level = (s - 128).abs() * 2;
                if (level > m) {
                    level
                } else {
                    m
                }
            },
            0,
        );
        if (peak > 255) {
            255
        } else {
            peak
        }
    });
    (duration, uint8array.from_array(peaks).to_base64())
}

const TEST_CHANNEL = "100000000000000001";
const TEST_DEBUG = "100000000000000002";

class TestRig {
    sim: Sim,
    client: Client,
    home: root.core.Home,
    diags: root.core.Diagnostic[],
    received: root.core.Message[],
    listener: baml.spawn.CancelToken,

    /// A real client pointed at a fresh simulator, with diagnostics collected.
    function start(allow_bots: bool = true) -> Self {
        let sim = Sim.start();
        let base = root.core.Config.load(root.core.Home {
            root: "example-home",
        });
        let diags: root.core.Diagnostic[] = [];
        let config = root.core.Config {
            ...base,
            discord: root.core.DiscordConfig {
                ...base.discord,
                api_base: sim.api_base,
                allow_bots: allow_bots,
            },
        };
        let home = root.core.temp_home();
        TestRig {
            sim: sim,
            home: home,
            client: Client.new(config, home, root.core.Reporter {
                sink: (d) -> {
                    diags.push(d);
                },
            }),
            diags: diags,
            received: [],
            listener: baml.spawn.CancelToken.new(),
        }
    }

    /// Connects the gateway; each accepted message is recorded, then given to `reply`.
    function listen(self, reply: (root.core.Message) -> void throws never = (m) -> {}) -> void {
        spawn with self.listener {
            self.client.listen((m) -> {
                self.received.push(m);
                reply(m);
            })
        };
        assert.is_true(eventually(() -> { self.sim.connected() }));
    }

    function stop(self) -> void {
        self.listener.cancel();
        self.sim.stop();
        baml.fs.remove_dir_all(self.home.root);
    }
}

/// Polls until `check` holds, for up to five seconds.
function eventually(check: () -> bool throws never) -> bool {
    let started = baml.time.Instant.now();
    while (!check()) {
        if (started.elapsed().to_seconds() >= 5n) {
            return false;
        }
        baml.sys.sleep(baml.time.Duration.from_milliseconds(10));
    }
    true
}

function settle() -> void {
    baml.sys.sleep(baml.time.Duration.from_milliseconds(300));
}

test "a simulated message produces a recorded post through the real client" {
    let rig = TestRig.start(allow_bots = false);
    defer {
        rig.stop();
    }
    rig.listen(reply = (m) -> {
        let reply =
            root.core.PersonaReply.from_model(m.channel_id, `echo ${m.text}`, reply_to = m.id);
        if (reply) {
            rig.client.post(reply);
        }
    });
    rig.sim.say("100000000000000099", "someone", "elsewhere", false);
    rig.sim.say(TEST_CHANNEL, "otherbot", "beep", true);
    let hi = rig.sim.say(TEST_CHANNEL, "someone", "hi", false);
    assert.is_true(
        eventually(() -> { rig.sim.posts(TEST_CHANNEL).length() == 1 }),
    );
    // The bot's own post comes back on the gateway; it must not start another turn.
    settle();
    let posts = rig.sim.posts(TEST_CHANNEL);
    assert.equal(posts.map((p) -> { p.text }), ["echo hi"]);
    assert.equal(posts.at(0)?.reply_to, hi.id);
    assert.equal(rig.received.map((m) -> { m.id }), [hi.id]);
    assert.equal(rig.diags, [])
}

test "a dropped socket resumes with no duplicate and no lost delivery" {
    let rig = TestRig.start();
    defer {
        rig.stop();
    }
    rig.listen();
    let said = [
        rig.sim.say(TEST_CHANNEL, "a", "one", false),
        rig.sim.say(TEST_CHANNEL, "a", "two", false),
    ];
    assert.is_true(eventually(() -> { rig.received.length() == 2 }));
    rig.sim.drop_socket();
    said.push(rig.sim.say(TEST_CHANNEL, "a", "while away", false));
    assert.is_true(
        eventually(() -> { rig.received.length() == 3 && rig.sim.connected() }),
    );
    said.push(rig.sim.say(TEST_CHANNEL, "a", "after", false));
    assert.is_true(eventually(() -> { rig.received.length() == 4 }));
    settle();
    assert.equal(rig.received.map((m) -> { m.id }), said.map((m) -> { m.id }));
    // Resumed, not re-identified.
    assert.equal(rig.sim.session, "session-1")
}

test "a close Discord means for good ends listening with one diagnostic" {
    let rig = TestRig.start();
    defer {
        rig.stop();
    }
    rig.listen();
    rig.sim.drop_socket(code = 4014);
    assert.is_true(eventually(() -> { rig.diags.length() == 1 }));
    settle();
    assert.equal(rig.sim.connections, 1);
    assert.is_true(rig.diags.at(0)?.detail?.includes("4014") ?? false)
}

test "a 429 is retried once, and a second one reports instead of posting" {
    let rig = TestRig.start();
    defer {
        rig.stop();
    }
    let route = `POST /channels/${TEST_CHANNEL}/messages`;
    rig.sim.fail_next(route, 429, retry_after = 0.05);
    let first = rig.client.post(
        root.core.PersonaReply.from_model(TEST_CHANNEL, "once") ?? throw "no reply",
    );
    assert.equal(first.map((m) -> { m.text }), ["once"]);
    assert.equal(rig.diags, []);
    rig.sim.fail_next(route, 429, retry_after = 0.05);
    rig.sim.fail_next(route, 429, retry_after = 0.05);
    let second = rig.client.post(
        root.core.PersonaReply.from_model(TEST_CHANNEL, "twice") ?? throw "no reply",
    );
    assert.equal(second, []);
    assert.equal(rig.sim.posts(TEST_CHANNEL).map((m) -> { m.text }), ["once"]);
    assert.equal(rig.diags.map((d) -> { d.kind }), [
        root.core.DiagKind.Discord,
    ])
}

test "long text is chunked at 2000 characters and code blocks reopen" {
    let rig = TestRig.start();
    defer {
        rig.stop();
    }
    let code = "x = 1\n".repeat(400);
    let text = `intro\n\`\`\`py\n${code}\`\`\`\noutro`;
    let created = rig.client.post(
        root.core.PersonaReply.from_model(TEST_CHANNEL, text) ?? throw "no reply",
    );
    let posts = rig.sim.posts(TEST_CHANNEL).map((m) -> { m.text });
    assert.equal(created.map((m) -> { m.text }), posts);
    assert.is_true(created.every((m) -> { m.is_self }));
    assert.equal(posts.length(), 2);
    assert.is_true(posts.every((p) -> { p.length() <= MESSAGE_LIMIT }));
    assert.is_true((posts.at(0) ?? "").ends_with("\n```"));
    assert.is_true((posts.at(1) ?? "").starts_with("```py\n"));
    assert.equal(posts.join("\n").replace_all("\n```\n```py\n", "\n"), text);
    // Mentions of everyone never ping.
    let body = rig.sim.requests.find((r) -> { r.method == "POST" })?.body ?? "";
    assert.is_true(body.includes(`"allowed_mentions":{"parse":["users"]}`))
}

test "media is uploaded, and a voice clip is sent as a voice message" {
    let rig = TestRig.start();
    defer {
        rig.stop();
    }
    let dir = rig.home.media_dir();
    baml.fs.mkdir(dir, baml.fs.MkdirOptions { recursive: true });
    let image = baml.path.join([dir, "picture.png"]);
    baml.fs.write_bytes(image, uint8array.from_array([137, 80, 78, 71, 0, 255]));
    let clip = baml.path.join([dir, "clip.ogg"]);
    baml.sys.run("ffmpeg", args = [
        "-v",
        "error",
        "-y",
        "-f",
        "lavfi",
        "-i",
        "sine=duration=1",
        "-c:a",
        "libopus",
        clip,
    ]);
    let with_image = rig.client.post(root.core.PersonaReply.from_media(
        TEST_CHANNEL,
        root.core.Media {
            kind: root.core.MediaKind.Image,
            path: image,
        },
        caption = "look",
    ));
    let voice = rig.client.post(root.core.PersonaReply.from_media(TEST_CHANNEL, root.core.Media {
        kind: root.core.MediaKind.Voice,
        path: clip,
    }));
    assert.equal(rig.diags, []);
    assert.equal(with_image.map((m) -> { m.text }), ["look"]);
    assert.equal(with_image.at(0)?.attachments?.map((a) -> { a.filename }), [
        "picture.png",
    ]);
    assert.equal(voice.at(0)?.attachments?.map((a) -> { a.filename }), [
        "clip.ogg",
    ]);
    assert.equal(
        rig.sim.requests
            .filter((r) -> { r.method == "PUT" })
            .length(),
        2,
    );
    let voice_body = baml.json.parse(
        rig.sim.requests
            .filter((r) -> { r.method == "POST" })
            .at(-1)
            ?.body
            ?? "{}",
    );
    assert.equal(baml.json.path<int>(voice_body, ".flags"), VOICE_FLAG);
    assert.approx_equal(
        baml.json.path<float>(voice_body, ".attachments[0].duration_secs"),
        1.0,
        0.1,
    );
    assert.is_true(
        baml.json
            .path<string>(voice_body, ".attachments[0].waveform")
            .length()
            > 100,
    )
}

test "reactions, typing and history pages go through the real client" {
    let rig = TestRig.start();
    defer {
        rig.stop();
    }
    assert.is_true(rig.client.react(TEST_CHANNEL, "400000000000000009", "👍"));
    rig.client.typing(TEST_CHANNEL);
    let paths = rig.sim.requests.map((r) -> { `${r.method} ${r.path}` });
    assert.is_true(paths.includes(
        `PUT /channels/${TEST_CHANNEL}/messages/400000000000000009/reactions/%F0%9F%91%8D/@me`,
    ));
    assert.is_true(paths.includes(`POST /channels/${TEST_CHANNEL}/typing`));
    let seeded = ["11", "12", "13", "14", "15"].map((n) -> {
        root.core.Message {
            id: `5000000000000000${n}`,
            channel_id: TEST_CHANNEL,
            author_id: if (n == "13") { SIM_BOT_ID } else { "7" },
            author_name: "someone",
            is_bot: false,
            is_self: false,
            at: "2026-01-01T00:00:00Z",
            text: `old ${n}`,
            reply_to: null,
            attachments: [],
        }
    });
    rig.sim.seed(TEST_CHANNEL, seeded);
    let first = rig.client.history(TEST_CHANNEL, null, 2) ?? [];
    assert.equal(first.map((m) -> { m.text }), ["old 15", "old 14"]);
    let second = rig.client.history(TEST_CHANNEL, first.at(-1)?.id, 2) ?? [];
    assert.equal(second.map((m) -> { m.text }), ["old 13", "old 12"]);
    assert.equal(second.map((m) -> { m.is_self }), [true, false]);
    let third = rig.client.history(TEST_CHANNEL, second.at(-1)?.id, 2) ?? [];
    assert.equal(third.map((m) -> { m.text }), ["old 11"]);
    assert.equal(rig.client.history(TEST_CHANNEL, third.at(-1)?.id, 2), []);
    rig.sim.fail_next(`GET /channels/${TEST_CHANNEL}/messages`, 500);
    assert.equal(rig.client.history(TEST_CHANNEL, null, 2), null);
    assert.equal(rig.diags.length(), 1)
}

test "newer messages are paged forward to the end and come oldest first" {
    let rig = TestRig.start();
    defer {
        rig.stop();
    }
    let seeded = baml.Array.generate(230, (i) -> {
        root.core.Message {
            ...root.core.test_message(`${600000000000000000 + i}`),
            channel_id: TEST_CHANNEL,
            text: `${i}`,
        }
    });
    rig.sim.seed(TEST_CHANNEL, seeded);
    let newer = rig.client.newer(TEST_CHANNEL, "600000000000000004");
    assert.equal(
        newer.map((m) -> { m.text }),
        seeded.slice(5, 230).map((m) -> { m.text }),
    );
    assert.equal(
        rig.sim.requests
            .filter((r) -> { r.path.ends_with("/messages") })
            .length(),
        4,
    );
    assert.equal(rig.diags, [])
}

test "debug lines go to the debug channel, and a failed one only to the log" {
    let rig = TestRig.start();
    defer {
        rig.stop();
    }
    let d = root.core.Diagnostic {
        kind: root.core.DiagKind.Tool,
        where: "web_fetch",
        detail: "timeout after 30s",
    };
    rig.client.debug(d);
    assert.equal(rig.sim.posts(TEST_DEBUG).map((m) -> { m.text }), [d.line()]);
    rig.sim.fail_next(`POST /channels/${TEST_DEBUG}/messages`, 500);
    rig.client.debug(d);
    assert.equal(rig.sim.posts(TEST_DEBUG).length(), 1);
    assert.equal(rig.sim.posts(TEST_CHANNEL), []);
    assert.equal(rig.diags, [])
}

test "attachments are saved at receipt" {
    let rig = TestRig.start();
    defer {
        rig.stop();
    }
    rig.listen();
    let said = rig.sim.say(TEST_CHANNEL, "someone", "see file", false, files = {
        "note+1.txt": "hello",
    });
    assert.is_true(eventually(() -> { rig.received.length() == 1 }));
    let path = rig.received.at(0)?.attachments?.at(0)?.path ?? "";
    assert.equal(
        path,
        baml.path.join([rig.home.media_dir(), `${said.id}-note_1.txt`]),
    );
    // The download runs beside the delivery.
    assert.is_true(eventually(() -> {
        baml.fs.exists(path) catch_all (e) {
            _ => false,
        }
    }));
    assert.equal(baml.fs.read(path), "hello")
}

test "mentions read as names, nicknames win, and system notices are not delivered" {
    let rig = TestRig.start();
    defer {
        rig.stop();
    }
    rig.listen();
    let ann: json = {
        "id": "222",
        "username": "ann_u",
        "global_name": "Ann",
        "member": { "nick": "Annie" },
    };
    rig.sim.say(TEST_CHANNEL, "pinner", "", false, extra = { "type": 6 });
    rig.sim.say(
        TEST_CHANNEL,
        "333",
        `hey <@${SIM_BOT_ID}> what of <@!222> and <@444>?`,
        false,
        extra = {
            "type": 19,
            "member": { "nick": "Nick" },
            "mentions": [wire_user(SIM_BOT_ID, "bot", true), ann],
        },
    );
    assert.is_true(eventually(() -> { rig.received.length() == 1 }));
    settle();
    assert.equal(rig.received.map((m) -> { (m.author_name, m.text) }), [
        ("Nick", "hey @bot what of @Annie and <@444>?"),
    ]);
    // History carries no member for the author, and a page of notices
    // alone is read past rather than taken for the start of the channel.
    let said = root.core.Message {
        ...rig.received.at(0) ?? throw "none",
        id: "500000000000000001",
        author_name: "333",
        text: "<@222> old",
    };
    let notices = ["500000000000000002", "500000000000000003"].map((id) -> {
        rig.sim.extras.set(id, { "type": 7 });
        root.core.Message {
            ...said,
            id: id,
            text: "joined",
        }
    });
    rig.sim.extras.set(said.id, { "mentions": [ann] });
    rig.sim.seed(TEST_CHANNEL, [said].concat(notices));
    let page = rig.client.history(TEST_CHANNEL, null, 2) ?? [];
    assert.equal(page.map((m) -> { (m.author_name, m.text) }), [
        ("333", "@Annie old"),
    ]);
    assert.equal(rig.diags, [])
}

test "a token Discord refuses stops the gateway with one diagnostic" {
    let rig = TestRig.start();
    defer {
        rig.stop();
    }
    rig.sim.fail_next("GET /users/@me", 401);
    let ended = [false];
    spawn with rig.listener {
        rig.client.listen((m) -> {});
        ended[0] = true;
    };
    assert.is_true(eventually(() -> { ended[0] }));
    assert.equal(rig.sim.connections, 0);
    assert.equal(rig.diags.length(), 1);
    assert.is_true(
        rig.diags.at(0)?.detail?.includes("discord.token_env") ?? false,
    )
}

test "a server error fetching the bot's own user is retried" {
    let rig = TestRig.start();
    defer {
        rig.stop();
    }
    rig.sim.fail_next("GET /users/@me", 503);
    rig.listen();
    assert.equal(rig.diags.length(), 1)
}
