// A simulated Discord for offline tests (docs/sim-discord.md). Point a real
// `Client` at it through `discord.api_base = sim.api_base`.
//
//   let sim = root.discord.Sim.start();
//   defer { sim.stop(); }

const SIM_BOT_ID = "300000000000000001";
const SIM_GUILD = "900000000000000001";
/// Short, so tests exercise heartbeats.
const SIM_HEARTBEAT_MS = 200;

class SimFailure {
    route: string,
    status: int,
    retry_after: float,
}

/// One REST call the simulator received, for tests to inspect.
class SimRequest {
    method: string,
    path: string,
    body: string,
}

class Sim {
    server: baml.http.Server,
    stopper: baml.spawn.CancelToken,
    api_base: string,
    session: string,
    /// Dispatch frames of the current session; frame i carries seq i + 1.
    frames: string[],
    socket: baml.ws.WebSocket?,
    /// The identified connection, 0 when none.
    live: int,
    connections: int,
    /// Frames already written to the live socket.
    sent: int,
    seeded: map<string, root.core.Message[]>,
    created: root.core.Message[],
    requests: SimRequest[],
    failures: SimFailure[],
    files: map<string, string>,
    /// Wire fields that override the plain ones, by message id: `type`,
    /// `mentions`, `member`.
    extras: map<string, map<string, json>>,
    /// Each guild's channels, listed in GUILD_CREATE on every identify. A
    /// channel in none still sends messages as part of `SIM_GUILD`.
    guilds: map<string, string[]>,
    ids: int,

    function start(addr: string = "127.0.0.1:0") -> Sim {
        let server = baml.http.Server.bind(addr);
        let sim = Sim {
            server: server,
            stopper: baml.spawn.CancelToken.new(),
            api_base: `http://${server.addr()}`,
            session: "",
            frames: [],
            socket: null,
            live: 0,
            connections: 0,
            sent: 0,
            seeded: {},
            created: [],
            requests: [],
            failures: [],
            files: {},
            extras: {},
            guilds: { SIM_GUILD: [TEST_CHANNEL, TEST_DEBUG] },
            ids: 0,
        };
        spawn with sim.stopper {
            server.serve((req) -> { sim.handle(req) }, websocket = (req) -> {
                sim.accept()
            })
        };
        sim
    }

    function stop(self) -> void {
        self.stopper.cancel();
    }

    /// Emits a MESSAGE_CREATE from someone in a guild channel.
    function say(
        self,
        channel: string,
        author: string,
        text: string,
        is_bot: bool,
        files: map<string, string> = {},
        extra: map<string, json> = {},
    ) -> root.core.Message {
        let id = self.next_id();
        self.extras.set(id, extra);
        let attachments = files.keys().map((name) -> {
            let url = `${self.api_base}/files/${id}/${name}`;
            self.files.set(url, files.get(name) ?? "");
            root.core.Attachment {
                filename: name,
                url: url,
                content_type: null,
                path: null,
            }
        });
        let message = root.core.Message {
            id: id,
            channel_id: channel,
            author_id: author,
            author_name: author,
            is_bot: is_bot,
            is_self: false,
            at: baml.time.Instant.now().to_string(),
            text: text,
            reply_to: null,
            attachments: attachments,
        };
        self.dispatch("MESSAGE_CREATE", self.wire(message));
        message
    }

    /// Lists `channels` in `guild` and emits its GUILD_CREATE, as Discord does
    /// when the bot joins a guild or a guild comes back from an outage.
    function join(self, guild: string, channels: string[]) -> void {
        self.guilds.set(guild, channels);
        self.dispatch("GUILD_CREATE", self.guild(guild));
    }

    /// Emits the deletion of `ids` in `channel`: MESSAGE_DELETE for one,
    /// MESSAGE_DELETE_BULK for several.
    function delete(self, channel: string, ids: string[]) -> void {
        let data: map<string, json> = { "channel_id": channel, "guild_id": self.guild_of(channel) };
        if (ids.length() == 1) {
            data.set("id", ids[0]);
            self.dispatch("MESSAGE_DELETE", data);
        } else {
            data.set("ids", baml.json.from(ids));
            self.dispatch("MESSAGE_DELETE_BULK", data);
        }
    }

    function guild(self, guild: string) -> json {
        let channels = (self.guilds.get(guild) ?? []).map((id) -> {
            let channel: json = { "id": id, "type": 0 };
            channel
        });
        { "id": guild, "channels": channels }
    }

    function guild_of(self, channel: string) -> string {
        self.guilds.keys().find((g) -> {
            (self.guilds.get(g) ?? []).includes(channel)
        }) ?? SIM_GUILD
    }

    /// What the bot posted to `channel`, in order.
    function posts(self, channel: string) -> root.core.Message[] {
        self.created.filter((m) -> { m.channel_id == channel })
    }

    /// Closes the gateway socket from the server side.
    function drop_socket(self, code: int = CLOSE_RESUMABLE) -> void {
        baml.sync.atomic(self, () -> {
            let socket = self.socket;
            if (socket) {
                socket.close(code, "dropped by test") catch_all (e) {
                    _ => null,
                };
            }
            self.socket = null;
            self.live = 0;
        });
    }

    /// Fails the next request to `route` ("POST /channels/1/messages").
    function fail_next(self, route: string, status: int, retry_after: float = 0.0) -> void {
        self.failures.push(SimFailure {
            route: route,
            status: status,
            retry_after: retry_after,
        });
    }

    function seed(self, channel: string, messages: root.core.Message[]) -> void {
        self.seeded.set(channel, (self.seeded.get(channel) ?? []).concat(messages));
    }

    /// True once a client has identified or resumed on the open socket.
    function connected(self) -> bool {
        self.live != 0
    }

    function next_id(self) -> string {
        self.ids += 1;
        `${400000000000000000 + self.ids}`
    }

    function dispatch(self, name: string, data: json) -> void {
        baml.sync.atomic(self, () -> {
            self.frames.push(baml.json.stringify({
                "op": 0,
                "s": self.frames.length() + 1,
                "t": name,
                "d": data,
            }));
            self.flush();
        });
    }

    /// Writes every frame the live socket has not seen yet.
    function flush(self) -> void {
        let socket = self.socket;
        if (!socket || !self.live) {
            return;
        }
        while (self.sent < self.frames.length()) {
            socket.send(self.frames.at(self.sent) ?? "") catch_all (e) {
                _ => return,
            };
            self.sent += 1;
        }
    }

    function accept(self) -> baml.http.WsAccept {
        (socket) -> {
            let id = baml.sync.atomic(self, () -> {
                self.connections += 1;
                self.connections
            });
            socket.send(`{"op":10,"d":{"heartbeat_interval":${SIM_HEARTBEAT_MS}}}`) catch_all (e) {
                _ => return,
            };
            while (true) {
                let text = match (
                    socket.next() catch_all (e) {
                        _ => null,
                    }
                ) {
                    let s: string => s,
                    _ => {
                        break;
                    },
                };
                self.on_frame(id, socket, text) catch_all (e) {
                    _ => null,
                };
            }
            baml.sync.atomic(self, () -> {
                if (self.live == id) {
                    self.socket = null;
                    self.live = 0;
                }
            });
        }
    }

    function on_frame(self, id: int, socket: baml.ws.WebSocket, text: string) -> void {
        let frame = baml.json.decode<Frame>(text) catch_all (e) {
            _ => return,
        };
        match (frame.op) {
            1 => {
                socket.send(`{"op":11}`) catch_all (e) {
                    _ => null,
                };
            },
            2 => baml.sync.atomic(self, () -> {
                self.session = `session-${id}`;
                self.frames = [];
                self.socket = socket;
                self.live = id;
                self.sent = 0;
                self.dispatch("READY", {
                    "session_id": self.session,
                    "resume_gateway_url": `ws://${self.server.addr()}`,
                    "user": wire_user(SIM_BOT_ID, "bot", true),
                });
                for (let guild in self.guilds.keys()) {
                    self.dispatch("GUILD_CREATE", self.guild(guild));
                }
            }),
            6 => baml.sync.atomic(self, () -> {
                let session = baml.json.path_or<string>(frame.d, ".session_id", "");
                let seq = baml.json.path_or<int>(frame.d, ".seq", -1);
                if (session != self.session || seq < 0 || seq > self.frames.length()) {
                    socket.send(`{"op":9,"d":false}`) catch_all (e) {
                        _ => null,
                    };
                    return;
                }
                self.socket = socket;
                self.live = id;
                self.sent = seq;
                self.dispatch("RESUMED", {});
            }),
            _ => {},
        }
    }

    function handle(self, req: baml.http.ServerRequest) -> baml.http.Response {
        (() -> {
            let path = req.url.split("?").at(0) ?? req.url;
            self.requests.push(SimRequest {
                method: req.method,
                path: path,
                body: req.body,
            });
            let route = `${req.method} ${path}`;
            let index = self.failures.find_index((f) -> { f.route == route });
            let failure = if (index != null) {
                self.failures.remove_at(index)
            } else {
                null
            };
            if (failure) {
                return sim_json(
                    failure.status,
                    baml.json.stringify({
                        "message": "simulated failure",
                        "retry_after": failure.retry_after,
                        "global": false,
                    }),
                );
            }
            self.route(req.method, path, query(req.url), req.body)
        })() catch_all (e) {
            _ => sim_json(500, `{"message":"simulator error"}`),
        }
    }

    function route(
        self,
        method: string,
        path: string,
        q: map<string, string>,
        body: string,
    ) -> baml.http.Response {
        let channel = path.split("/").at(2) ?? "";
        // Ids and the emoji become "_": "PUT /channels/_/messages/_/reactions/_/@me".
        let shape = path
            .replace_all(baml.regex.new(`/reactions/[^/]+/`), "/reactions/_/")
            .replace_all(baml.regex.new(`/[0-9]+`), "/_");
        let empty = baml.http.Response.new(204, {}, "".to_utf8());
        match (`${method} ${shape}`) {
            "GET /gateway/bot" => sim_json(
                200,
                baml.json.stringify({ "url": `ws://${self.server.addr()}` }),
            ),
            "GET /users/@me" =>
                sim_json(200, baml.json.stringify(wire_user(SIM_BOT_ID, "bot", true))),
            "POST /channels/_/messages" => self.create(channel, body),
            "GET /channels/_/messages" => sim_json(
                200,
                baml.json.stringify(self.page(channel, q).map((m) -> { self.wire(m) })),
            ),
            "POST /channels/_/attachments" => self.slot(),
            "PUT /upload/_"
            | "PUT /channels/_/messages/_/reactions/_/@me"
            | "POST /channels/_/typing" => empty,
            let r if r.starts_with("GET /files/") => match (
                self.files.get(`${self.api_base}${path}`)
            ) {
                let file: string => baml.http.Response.new(200, {}, file.to_utf8()),
                null => sim_json(404, "{}"),
            },
            _ => sim_json(404, `{"message":"unknown route"}`),
        }
    }

    function slot(self) -> baml.http.Response {
        let n = self.requests.length();
        sim_json(
            200,
            baml.json.stringify({
                "attachments": [
                    {
                        "id": 0,
                        "upload_url": `${self.api_base}/upload/${n}`,
                        "upload_filename": `uploads/${n}`,
                    },
                ],
            }),
        )
    }

    /// Records a bot post and echoes it on the gateway, as Discord does.
    function create(self, channel: string, body: string) -> baml.http.Response {
        let sent = baml.json.decode<SimPost>(body);
        let message = root.core.Message {
            id: self.next_id(),
            channel_id: channel,
            author_id: SIM_BOT_ID,
            author_name: "bot",
            is_bot: true,
            is_self: true,
            at: baml.time.Instant.now().to_string(),
            text: sent.content ?? "",
            reply_to: sent.message_reference?.message_id,
            attachments: (sent.attachments ?? []).map((a) -> {
                root.core.Attachment {
                    filename: a.filename,
                    url: `${self.api_base}/${a.uploaded_filename}`,
                    // Discord types an upload; the tests need only images.
                    content_type: if (a.filename.ends_with(".png")) {
                        "image/png"
                    } else {
                        null
                    },
                    path: null,
                }
            }),
        };
        self.created.push(message);
        self.dispatch("MESSAGE_CREATE", self.wire(message));
        sim_json(200, baml.json.stringify(self.wire(message)))
    }

    /// Seeded history, newest first: the page just older than `before`, or
    /// just newer than `after`.
    function page(self, channel: string, q: map<string, string>) -> root.core.Message[] {
        let before = snowflake(q.get("before") ?? "0");
        let after = snowflake(q.get("after") ?? "0");
        let limit = int.parse(q.get("limit") ?? "50") catch_all (e) {
            _ => 50,
        };
        let rows = (self.seeded.get(channel) ?? []).filter((m) -> {
            (!before || snowflake(m.id) < before) && snowflake(m.id) > after
        });
        let nearest = if (after) {
            rows.sort_by_key((m) -> { snowflake(m.id) }).slice(0, limit)
        } else {
            rows
                .sort_by_key((m) -> { 0 - snowflake(m.id) })
                .slice(0, limit)
        };
        nearest.sort_by_key((m) -> { 0 - snowflake(m.id) })
    }

    function wire(self, m: root.core.Message) -> map<string, json> {
        let out: map<string, json> = {
            "id": m.id,
            "channel_id": m.channel_id,
            "guild_id": self.guild_of(m.channel_id),
            "type": 0,
            "author": wire_user(m.author_id, m.author_name, m.is_bot),
            "content": m.text,
            "mentions": [],
            "timestamp": m.at,
            "message_reference": { "message_id": m.reply_to },
            "attachments": m.attachments.map((a) -> {
                let entry: json = {
                    "filename": a.filename,
                    "url": a.url,
                    "content_type": a.content_type,
                };
                entry
            }),
        };
        let extra = self.extras.get(m.id) ?? {};
        for (let key in extra.keys()) {
            out.set(key, extra.get(key));
        }
        out
    }
}

/// The simulator as a program, for running the bot with no Discord: point
/// `discord.api_base` at `http://<addr>`. Someone speaks in `channel` every
/// `every_seconds`.
function simulate(addr: string, channel: string, every_seconds: int) -> void {
    let sim = Sim.start(addr = addr);
    defer {
        sim.stop();
    }
    let n = 0;
    while (true) {
        baml.sys.sleep(baml.time.Duration.from_seconds(every_seconds));
        if (sim.connected()) {
            n += 1;
            sim.say(channel, "someone", `message ${n}`, false);
            baml.io.eprintln(`said ${n}; the bot has posted ${sim.created.length()}`);
        }
    }
}

class SimAttachment {
    filename: string,
    uploaded_filename: string,
}

class SimPost {
    content: string?,
    message_reference: WireReference?,
    attachments: SimAttachment[]?,
}

function snowflake(id: string) -> int {
    int.parse(id) catch_all (e) {
        _ => 0,
    }
}

function query(url: string) -> map<string, string> {
    let out: map<string, string> = {};
    for (let pair in (url.split("?").at(1) ?? "").split("&")) {
        let kv = pair.split("=");
        out.set(kv.at(0) ?? "", kv.at(1) ?? "");
    }
    out
}

function sim_json(status: int, body: string) -> baml.http.Response {
    baml.http.Response.new(
        status,
        { "content-type": "application/json" },
        body.to_utf8(),
    )
}

function wire_user(id: string, name: string, bot: bool) -> json {
    { "id": id, "username": name, "bot": bot }
}
