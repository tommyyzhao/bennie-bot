// The gateway connection machine.
//
//   Disconnected --Hello--> Identifying          (send Identify)
//   Identifying --READY--> Ready                  (session, seq, resume URL; catch up)
//   Ready --Closed--> Resuming                    (reconnect at once)
//   Resuming --Hello--> Resuming                  (send Resume with session and seq)
//   Resuming --RESUMED--> Ready                   (missed events were replayed first)
//   any --InvalidSession(not resumable)--> Disconnected
//   Identifying, Disconnected, Resuming --Closed--> same, attempt + 1 (backoff)
//   Resuming --Closed(session gone, or third failure)--> Disconnected
//   any --Closed(fatal code)--> Stopped           (a restart cannot help)
//
// REST answering 401 before a socket opens is fed in as Closed(4004), the
// gateway's own bad-token close.
//
// While connected, each Tick sends a heartbeat if the last one was acked and
// closes the socket if it was not. The socket closes with a non-1000 code, so
// the session stays resumable.

/// GUILDS | GUILD_MESSAGES | MESSAGE_CONTENT.
const INTENTS = 33281;
/// Discord closes a resumable session with anything but these codes.
const CLOSE_RESUMABLE = 4000;
/// Discord allows 1000 identifies a day and resets the token past that.
const MAX_BACKOFF_SECONDS = 120;
/// Bad token, bad shard, bad API version, bad or disallowed intents.
/// Reconnecting gets the same answer.
const FATAL_CLOSES = [AUTH_FAILED, 4010, 4011, 4012, 4013, 4014];
/// Discord's close code for a refused token.
const AUTH_FAILED = 4004;
/// Bad sequence, session timed out: the session cannot be resumed.
const STALE_CLOSES = [4007, 4009];
const RESUME_ATTEMPTS = 3;
const CONNECT_TIMEOUT_SECONDS = 15;

class Disconnected {
    attempt: int,
}

class Identifying {
    attempt: int,
    acked: bool,
}

class Ready {
    session: string,
    seq: int,
    resume_url: string,
    acked: bool,
}

class Resuming {
    session: string,
    seq: int,
    resume_url: string,
    attempt: int,
    acked: bool,
}

class Stopped {
    code: int,
}

type GatewayState = Disconnected | Identifying | Ready | Resuming | Stopped;

class Hello {
    interval_ms: int,
}

class Dispatch {
    seq: int,
    name: string,
    data: json,
}

class HeartbeatAck {}

class HeartbeatRequest {}

class ReconnectRequest {}

class InvalidSession {
    resumable: bool,
}

class Closed {
    /// The close code, or 0 when the socket broke or was abandoned.
    code: int,
}

class Tick {}

type GatewayEvent = Hello
    | Dispatch
    | HeartbeatAck
    | HeartbeatRequest
    | ReconnectRequest
    | InvalidSession
    | Closed
    | Tick;

class GatewayStep {
    state: GatewayState,
    /// Frames to send now, built from the new state.
    send: ("identify" | "resume" | "heartbeat")[],
    close: bool,
    /// Start heartbeating at this interval.
    beat_ms: int?,
    /// A dispatch to hand on (see `HANDED_ON`).
    deliver: Dispatch?,
    /// A new session is ready. Nothing said while no session was open will
    /// be replayed, so it has to be fetched.
    catch_up: bool,
}

/// The dispatches the bot acts on: a message written or deleted, and a
/// guild's channel list, which arrives for every guild on each connect.
const HANDED_ON = [
    "MESSAGE_CREATE",
    "MESSAGE_DELETE",
    "MESSAGE_DELETE_BULK",
    "GUILD_CREATE",
];

function stay(state: GatewayState) -> GatewayStep {
    GatewayStep {
        state: state,
        send: [],
        close: false,
        beat_ms: null,
        deliver: null,
        catch_up: false,
    }
}

function gateway_step(state: GatewayState, event: GatewayEvent) -> GatewayStep {
    match (event) {
        let hello: Hello => match (state) {
            let d: Disconnected => GatewayStep {
                ...stay(Identifying {
                    attempt: d.attempt,
                    acked: true,
                }),
                send: ["identify"],
                beat_ms: hello.interval_ms,
            },
            let r: Resuming => GatewayStep {
                ...stay(Resuming { ...r, acked: true }),
                send: ["resume"],
                beat_ms: hello.interval_ms,
            },
            _ => stay(state),
        },
        let dispatch: Dispatch => on_dispatch(state, dispatch),
        HeartbeatAck => stay(with_ack(state, true)),
        HeartbeatRequest => GatewayStep {
            ...stay(state),
            send: ["heartbeat"],
        },
        Tick => match (state) {
            Disconnected => stay(state),
            Stopped => stay(state),
            _ => if (is_acked(state)) {
                GatewayStep {
                    ...stay(with_ack(state, false)),
                    send: ["heartbeat"],
                }
            } else {
                GatewayStep {
                    ...stay(state),
                    close: true,
                }
            },
        },
        ReconnectRequest => GatewayStep {
            ...stay(state),
            close: true,
        },
        let invalid: InvalidSession => GatewayStep {
            ...stay(match (state) {
                let ready: Ready if invalid.resumable => ready,
                let r: Resuming if invalid.resumable => r,
                let i: Identifying => Disconnected { attempt: i.attempt },
                let r: Resuming => Disconnected { attempt: r.attempt },
                let s: Stopped => s,
                _ => Disconnected { attempt: 0 },
            }),
            close: true,
        },
        let closed: Closed => stay(on_closed(state, closed.code)),
    }
}

function on_closed(state: GatewayState, code: int) -> GatewayState {
    if (FATAL_CLOSES.includes(code)) {
        return Stopped { code: code };
    }
    let stale = STALE_CLOSES.includes(code);
    match (state) {
        let d: Disconnected => Disconnected {
            attempt: d.attempt + 1,
        },
        let i: Identifying => Disconnected {
            attempt: i.attempt + 1,
        },
        Ready if stale => Disconnected { attempt: 1 },
        let ready: Ready => Resuming {
            session: ready.session,
            seq: ready.seq,
            resume_url: ready.resume_url,
            attempt: 0,
            acked: true,
        },
        let r: Resuming => if (stale || r.attempt + 1 >= RESUME_ATTEMPTS) {
            Disconnected {
                attempt: r.attempt + 1,
            }
        } else {
            Resuming {
                ...r,
                attempt: r.attempt + 1,
            }
        },
        let s: Stopped => s,
    }
}

class ReadyData {
    session_id: string,
    resume_gateway_url: string,
}

class WireChannel {
    id: string,
}

/// GUILD_CREATE, of which only the channel list is read. A guild in an outage
/// arrives without one.
class WireGuild {
    id: string,
    channels: WireChannel[]?,
}

/// MESSAGE_DELETE carries `id`, MESSAGE_DELETE_BULK `ids`.
class WireDeletion {
    channel_id: string,
    id: string?,
    ids: string[]?,
}

function on_dispatch(state: GatewayState, event: Dispatch) -> GatewayStep {
    let deliver = if (HANDED_ON.includes(event.name)) {
        event
    } else {
        null
    };
    match (state) {
        let i: Identifying if event.name == "READY" => {
            let ready = baml.json.to<ReadyData>(event.data) catch_all (e) {
                _ => null,
            };
            if (ready) {
                GatewayStep {
                    ...stay(Ready {
                        session: ready.session_id,
                        seq: event.seq,
                        resume_url: ready.resume_gateway_url,
                        acked: i.acked,
                    }),
                    catch_up: true,
                }
            } else {
                GatewayStep {
                    ...stay(Disconnected { attempt: i.attempt }),
                    close: true,
                }
            }
        },
        let ready: Ready => GatewayStep {
            ...stay(Ready {
                ...ready,
                seq: event.seq,
            }),
            deliver: deliver,
        },
        let r: Resuming if event.name == "RESUMED" => stay(Ready {
            session: r.session,
            seq: event.seq,
            resume_url: r.resume_url,
            acked: r.acked,
        }),
        // Events missed while away arrive before RESUMED.
        let r: Resuming => GatewayStep {
            ...stay(Resuming {
                ...r,
                seq: event.seq,
            }),
            deliver: deliver,
        },
        _ => stay(state),
    }
}

function is_acked(state: GatewayState) -> bool {
    match (state) {
        Disconnected => true,
        Stopped => true,
        let i: Identifying => i.acked,
        let ready: Ready => ready.acked,
        let r: Resuming => r.acked,
    }
}

function with_ack(state: GatewayState, acked: bool) -> GatewayState {
    match (state) {
        let d: Disconnected => d,
        let s: Stopped => s,
        let i: Identifying => Identifying { ...i, acked: acked },
        let ready: Ready => Ready {
            ...ready,
            acked: acked,
        },
        let r: Resuming => Resuming { ...r, acked: acked },
    }
}

function backoff(state: GatewayState) -> baml.time.Duration {
    let attempt = match (state) {
        let d: Disconnected => d.attempt,
        let r: Resuming => r.attempt,
        _ => 0,
    };
    let s = [0, 1, 2, 4, 8, 16, 32].at(attempt) ?? MAX_BACKOFF_SECONDS;
    baml.time.Duration.from_seconds(s)
}

class Frame {
    op: int,
    s: int?,
    t: string?,
    d: json?,
}

/// Reads one gateway frame as an event. A closed or broken socket is `Closed`;
/// a frame this client does not use is null.
function read_event(socket: baml.ws.WebSocket) -> GatewayEvent? {
    let raw = socket.next() catch (e) {
        baml.errors.Io => return Closed { code: 0 },
    };
    let text = match (raw) {
        let close: baml.ws.CloseEvent => return Closed { code: close.code },
        let s: string => s,
        uint8array => return null,
    };
    let frame = baml.json.decode<Frame>(text) catch_all (e) {
        _ => return null,
    };
    match (frame.op) {
        0 => Dispatch {
            seq: frame.s ?? 0,
            name: frame.t ?? "",
            data: frame.d,
        },
        1 => HeartbeatRequest {},
        7 => ReconnectRequest {},
        9 => InvalidSession {
            resumable: frame.d == true,
        },
        10 => Hello {
            interval_ms: baml.json.path_or<int>(frame.d, ".heartbeat_interval", 41250),
        },
        11 => HeartbeatAck {},
        _ => null,
    }
}

/// Runs the machine against a real socket. Transitions are serialized because
/// the reader and the heartbeat task both feed it events.
class Gateway {
    client: Client,
    on_message: (root.core.Message) -> void throws never,
    catch_up: () -> void throws never,
    /// A channel and the ids of messages deleted there.
    on_delete: (string, string[]) -> void throws never,
    /// A guild and the channels Discord lists in it.
    on_guild: (string, string[]) -> void throws never,
    state: GatewayState,
    /// Set while connecting fails, so one outage is one diagnostic.
    down: bool,

    /// Returns only when Discord refuses the bot for good.
    function run(self) -> void {
        while (true) {
            if let stopped: Stopped = self.state {
                self.client.reporter.report(
                    root.core.DiagKind.Discord,
                    "gateway",
                    if (stopped.code == AUTH_FAILED) {
                        "Discord refused the token; check the variable that discord.token_env names"
                    } else {
                        `closed for good with code ${stopped.code}; check the intents`
                    },
                );
                return;
            }
            baml.sys.sleep(backoff(self.state));
            self.connect();
        }
    }

    /// One socket, from connect to close.
    function connect(self) -> void {
        let opened = (() -> {
            let me = self.client.user_id();
            let url = match (self.state) {
                let r: Resuming => r.resume_url,
                _ => baml.json.decode<GatewayUrl>(self.client.call("GET", "/gateway/bot")).url,
            };
            // Discord's URLs come without a path; the query needs one.
            let root_url = if (url.ends_with("/")) { url } else { `${url}/` };
            let socket = baml.ws.connect(
                `${root_url}?v=10&encoding=json`,
                {},
                timeout = baml.time.Duration.from_seconds(CONNECT_TIMEOUT_SECONDS),
            );
            (me, socket)
        })() catch_all (e) {
            _ => {
                // REST refusing the token is the gateway's bad-token close
                // before a socket was opened: a retry gets the same answer.
                let refused = match (e) {
                    let failed: RestFailed => failed.status == 401,
                    _ => false,
                };
                if (refused) {
                    self.apply(Closed { code: AUTH_FAILED });
                    return;
                }
                if (!self.down) {
                    self.down = true;
                    self.client.reporter
                        .report(root.core.DiagKind.Discord, "gateway", `connect: ${e}`);
                }
                self.apply(Closed { code: 0 });
                return;
            },
        };
        self.down = false;
        let (let me, let socket) = opened;
        // Once this side closes, the socket is abandoned: a dead peer never
        // answers the close, and waiting for it would leave the bot deaf.
        let reading = baml.spawn.CancelToken.new();
        let code = [0];
        let beats: baml.future.Future<null, baml.json.SerializationError | baml.regex.Error>[] = [];
        let reader = spawn with reading {
            while (true) {
                let event = read_event(socket) ?? continue;
                if let closed: Closed = event {
                    code[0] = closed.code;
                    break;
                }
                let step = self.apply(event);
                self.perform(step, socket, me);
                if (step.close) {
                    break;
                }
                let beat_ms = step.beat_ms;
                if (beat_ms) {
                    let every = baml.time.Duration.from_milliseconds(beat_ms);
                    beats.push(spawn with reading {
                        while (true) {
                            baml.sys.sleep(every);
                            let tick = self.apply(Tick {});
                            self.perform(tick, socket, me);
                            if (tick.close) {
                                reading.cancel();
                                break;
                            }
                        }
                    });
                }
            }
        };
        defer {
            reading.cancel();
        }
        await baml.future.all_settled([reader]);
        // A late tick must not land on the state the close leaves behind.
        reading.cancel();
        await baml.future.all_settled(beats);
        self.apply(Closed { code: code[0] });
        // A reconnect leaves nothing else in the journal.
        baml.io.eprintln(`gateway: socket closed, code ${code[0]}`);
    }

    function apply(self, event: GatewayEvent) -> GatewayStep {
        baml.sync.atomic(self, () -> {
            let step = gateway_step(self.state, event);
            self.state = step.state;
            step
        })
    }

    function perform(self, step: GatewayStep, socket: baml.ws.WebSocket, me: string) -> void {
        let token = baml.env.get(self.client.config.token_env) catch_all (e) {
            _ => null,
        } ?? "";
        for (let op in step.send) {
            socket.send(frame(op, step.state, token)) catch (e) {
                // The reader sees the broken socket as Closed.
                baml.errors.Io => null,
            };
        }
        if (step.close) {
            socket.close(CLOSE_RESUMABLE, "reconnect") catch_all (e) {
                _ => null,
            };
        }
        if let dispatch: Dispatch = step.deliver {
            // The sequence number is already counted, so a resume will not
            // replay this event: cancelling the reader must not drop it.
            await spawn with baml.spawn.Root.new() { self.hand_on(dispatch, me) };
        }
        if (step.catch_up) {
            // Before reading on, so nothing newer is logged first; detached,
            // so a socket closed meanwhile does not cut it short.
            await spawn with baml.spawn.Root.new() { (self.catch_up)() };
        }
    }

    /// Hands on a dispatch from `HANDED_ON`. A deletion is handed on from any
    /// channel: the log may hold a channel's history without its turns.
    function hand_on(self, dispatch: Dispatch, me: string) -> void {
        let data = dispatch.data;
        (() -> {
            match (dispatch.name) {
                "GUILD_CREATE" => {
                    let guild = baml.json.to<WireGuild>(data);
                    (self.on_guild)(guild.id, (guild.channels ?? []).map((c) -> { c.id }));
                },
                "MESSAGE_DELETE" | "MESSAGE_DELETE_BULK" => {
                    let gone = baml.json.to<WireDeletion>(data);
                    (self.on_delete)(
                        gone.channel_id,
                        gone.ids ?? [gone.id].filter_map((id) -> { id }),
                    );
                },
                _ => self.deliver(data, me),
            }
        })() catch_all (e) {
            _ => self.client.reporter.report(
                root.core.DiagKind.Discord,
                "gateway",
                `bad ${dispatch.name}: ${e}`,
            ),
        };
    }

    /// Hands on a message someone wrote in a configured guild channel, not the
    /// bot's own, from another bot only when allowed. Attachments are saved on
    /// a task of their own, so a slow download holds up neither the log nor
    /// the heartbeat.
    function deliver(self, data: json, me: string) -> void {
        let wire = baml.json.to<WireMessage>(data) catch_all (e) {
            _ => {
                self.client.reporter
                    .report(root.core.DiagKind.Discord, "gateway", `bad message: ${e}`);
                return;
            },
        };
        let config = self.client.config;
        if (
            !wire.guild_id
                || !config.channels.includes(wire.channel_id)
                || wire.author.id == me
                || ((wire.author.bot ?? false) && !config.allow_bots)
                || !wire.is_chat()
        ) {
            return;
        }
        let message = wire.to_message(me);
        let attachments = message.attachments.map((a) -> { self.client.place(message.id, a) });
        if (attachments) {
            spawn with baml.spawn.Root.new() {
                for (let a in attachments) {
                    self.client.download(a);
                }
            };
        }
        (self.on_message)(root.core.Message {
            ...message,
            attachments: attachments,
        });
    }
}

class GatewayUrl {
    url: string,
}

function frame(
    op: "identify" | "resume" | "heartbeat",
    state: GatewayState,
    token: string,
) -> string {
    let identify: json = {
        "token": token,
        "intents": INTENTS,
        "properties": { "os": "linux", "browser": "bennie", "device": "bennie" },
    };
    let resume: json = {
        "token": token,
        "session_id": session_of(state),
        "seq": seq_of(state),
    };
    let body: (int, json) = match (op) {
        "identify" => (2, identify),
        "resume" => (6, resume),
        "heartbeat" => (1, seq_of(state)),
    };
    baml.json.stringify({ "op": body.0, "d": body.1 })
}

function seq_of(state: GatewayState) -> int? {
    match (state) {
        let ready: Ready => ready.seq,
        let r: Resuming => r.seq,
        _ => null,
    }
}

function session_of(state: GatewayState) -> string? {
    match (state) {
        let ready: Ready => ready.session,
        let r: Resuming => r.session,
        _ => null,
    }
}

function ready_state() -> GatewayState {
    Ready {
        session: "s",
        seq: 5,
        resume_url: "ws://resume",
        acked: true,
    }
}

test "hello identifies a new connection and resumes a dropped one" {
    let fresh = gateway_step(Disconnected { attempt: 2 }, Hello { interval_ms: 100 });
    assert.equal(fresh.send, ["identify"]);
    assert.equal(fresh.beat_ms, 100);
    let ready = gateway_step(fresh.state, Dispatch {
        seq: 1,
        name: "READY",
        data: { "session_id": "s", "resume_gateway_url": "ws://resume" },
    });
    assert.is_true(ready.catch_up);
    let dropped = gateway_step(ready_state(), Closed { code: 0 });
    assert.equal(dropped.state, Resuming {
        session: "s",
        seq: 5,
        resume_url: "ws://resume",
        attempt: 0,
        acked: true,
    });
    let resumed = gateway_step(dropped.state, Hello { interval_ms: 100 });
    assert.equal(resumed.send, ["resume"]);
    assert.equal(
        frame("resume", resumed.state, "t"),
        `{"op":6,"d":{"token":"t","session_id":"s","seq":5}}`,
    )
}

test "replayed events advance the sequence before RESUMED" {
    let resuming = gateway_step(ready_state(), Closed { code: 0 }).state;
    let replayed = gateway_step(resuming, Dispatch {
        seq: 6,
        name: "MESSAGE_CREATE",
        data: { "id": "1" },
    });
    assert.not_null(replayed.deliver);
    let done = gateway_step(replayed.state, Dispatch {
        seq: 7,
        name: "RESUMED",
        data: {},
    });
    assert.is_type<Ready>(done.state);
    // A resume replays what was missed; there is nothing to catch up on.
    assert.is_true(!done.catch_up);
    assert.equal(seq_of(done.state), 7)
}

test "a heartbeat with no ack before the next tick closes the socket" {
    let first = gateway_step(ready_state(), Tick {});
    assert.equal(first.send, ["heartbeat"]);
    assert.equal(frame("heartbeat", first.state, "t"), `{"op":1,"d":5}`);
    let missed = gateway_step(first.state, Tick {});
    assert.equal(missed.send, []);
    assert.is_true(missed.close);
    let acked = gateway_step(first.state, HeartbeatAck {});
    assert.equal(gateway_step(acked.state, Tick {}).send, ["heartbeat"])
}

test "an invalid session starts over with backoff" {
    let resuming = Resuming {
        session: "s",
        seq: 5,
        resume_url: "ws://resume",
        attempt: 3,
        acked: true,
    };
    let invalid = gateway_step(resuming, InvalidSession { resumable: false });
    assert.is_true(invalid.close);
    let closed = gateway_step(invalid.state, Closed { code: 0 });
    assert.equal(closed.state, Disconnected { attempt: 4 });
    assert.equal(backoff(closed.state).to_seconds(), 8n);
    assert.equal(backoff(Disconnected { attempt: 40 }).to_seconds(), 120n);
    assert.equal(
        backoff(Resuming {
            ...resuming,
            attempt: 0,
        })
        .to_seconds(),
        0n,
    )
}

test "a resume that keeps failing, or a session Discord has dropped, identifies afresh" {
    let state = gateway_step(ready_state(), Closed { code: 0 }).state;
    state = gateway_step(state, Closed { code: 0 }).state;
    assert.is_type<Resuming>(state);
    state = gateway_step(state, Closed { code: 0 }).state;
    state = gateway_step(state, Closed { code: 0 }).state;
    assert.equal(state, Disconnected { attempt: 3 });
    assert.equal(
        gateway_step(ready_state(), Closed { code: 4009 }).state,
        Disconnected { attempt: 1 },
    )
}

test "a fatal close code stops the gateway for good" {
    let stopped = gateway_step(
        Identifying {
            attempt: 0,
            acked: true,
        },
        Closed { code: 4014 },
    );
    assert.equal(stopped.state, Stopped { code: 4014 });
    assert.equal(
        gateway_step(stopped.state, Closed { code: 0 }).state,
        Stopped { code: 4014 },
    );
    assert.equal(
        gateway_step(stopped.state, Hello { interval_ms: 100 }).send,
        [],
    )
}

test "repeated connect failures emit one diagnostic per outage" {
    let rig = TestRig.start();
    defer {
        rig.stop();
    }
    let bot_calls = () -> int {
        rig.sim.requests
            .filter((r) -> { r.path == "/gateway/bot" })
            .length()
    };
    rig.sim.fail_next("GET /gateway/bot", 503);
    rig.sim.fail_next("GET /gateway/bot", 503);
    spawn with rig.listener {
        rig.client.listen((m) -> {})
    };
    assert.is_true(eventually(() -> { rig.sim.connected() }));
    assert.equal(bot_calls(), 3);
    assert.equal(rig.diags.length(), 1);
    assert.is_true((rig.diags.at(0)?.detail ?? "").starts_with("connect: "));

    // A fresh outage after recovery reports once, then suppresses repeats.
    rig.sim.fail_next("GET /gateway/bot", 503);
    rig.sim.fail_next("GET /gateway/bot", 503);
    rig.sim.drop_socket(code = 4009);
    assert.is_true(eventually(() -> { bot_calls() >= 5 }));
    settle();
    assert.equal(rig.diags.length(), 2);
    assert.is_true((rig.diags.at(1)?.detail ?? "").starts_with("connect: "))
}

test "a fatal stop still reports during an outage" {
    let rig = TestRig.start();
    defer {
        rig.stop();
    }
    rig.sim.fail_next("GET /gateway/bot", 503);
    rig.sim.fail_next("GET /gateway/bot", 401);
    spawn with rig.listener {
        rig.client.listen((m) -> {})
    };
    assert.is_true(eventually(() -> { rig.diags.length() == 2 }));
    assert.is_true((rig.diags.at(0)?.detail ?? "").starts_with("connect: "));
    assert.contains(rig.diags.at(1)?.detail ?? "", "refused the token")
}
