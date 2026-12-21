// The tools a model can call during a turn. Each is a closure over its Turn.
//
// A tool never throws and never hands error text to the model, which might
// repeat it in a channel. A failure becomes a short neutral result here and a
// Diagnostic for the debug channel (AGENTS.md rule 8).

const MAX_OUTPUT = 4000;
const TOOL_TIMEOUT = baml.time.Duration.from_seconds(60);
const SEARCH_RESULTS = 5;

/// Everything a tool needs from the turn it belongs to.
class Turn {
    home: root.core.Home,
    config: root.core.Config,
    reporter: root.core.Reporter,
    door: root.core.Door,
    /// The message the turn answers. Null on a heartbeat turn.
    message: root.core.Message?,
    /// Shared by every turn of the process, so a message gets one media job of
    /// each kind even across the turns that mention it.
    jobs: Jobs,
    /// Receives each finished media job; the caller captions and posts it.
    on_media: (MediaDone) -> void throws never,

    function configured(self, channel_id: string) -> bool {
        self.config.discord.channels.includes(channel_id)
    }

    /// Relative paths are relative to the home, like the shell's working directory.
    function path(self, path: string) -> string throws baml.errors.Io {
        baml.path.absolute(path, base = self.home.root)
    }
}

/// A failure whose detail belongs in a Diagnostic, never in a tool result.
class ToolFailure {
    detail: string,

    implements baml.ToString {
        function to_string(self) -> string {
            self.detail
        }
    }
}

/// The tools for one turn. A normal turn answers in its own channel: it
/// reacts, and `say` posts ahead of its final reply, so the persona can
/// double-text like a person. A heartbeat turn has no channel, so it names a
/// configured channel for each `say` and media job.
function for_turn(turn: Turn) -> ai.tools.Tool[]
    throws baml.errors.InvalidArgument | baml.errors.Unsupported | baml.json.DecodeError
{
    let common = [
        ai.tools.tool(
            (command: string) -> string {
                guard(turn, "shell", () -> { run_shell(turn, command) })
            },
            name = "shell",
            description = "Runs a shell command in the home directory. Returns the exit code and output.",
        ),
        ai.tools.tool(
            (path: string) -> string {
                guard(turn, "read_file", () -> {
                    clip(baml.fs.read(turn.path(path)))
                })
            },
            name = "read_file",
            description = "Returns the text of a file. Relative paths start at the home directory.",
        ),
        ai.tools.tool(
            (path: string, content: string) -> string {
                guard(turn, "write_file", () -> {
                    write_file(turn, path, content)
                })
            },
            name = "write_file",
            description = "Writes text to a file, replacing it. Relative paths start at the home directory.",
        ),
        ai.tools.tool(
            (url: string) -> string { guard(turn, "web_fetch", () -> { fetch_text(turn, url) }) },
            name = "web_fetch",
            description = "Fetches a URL with a plain GET and returns the body as text; an HTML page comes back as its readable text.",
        ),
        ai.tools.tool(
            (query: string) -> string { guard(turn, "web_search", () -> { search(turn, query) }) },
            name = "web_search",
            description = "Searches the web. Returns titles, URLs, and snippets.",
        ),
    ];
    let own = if let message: root.core.Message = turn.message {
        [react_tool(turn, message), say_tool(turn)]
    } else {
        [say_tool(turn)]
    };
    // No music models configured means no music tool: the model must not offer
    // what cannot be made.
    let can_music = turn.config.media.music_models.length() > 0;
    common.concat(own).concat(
        media_tools(turn).filter((t) -> { t.name != "music" || can_music }),
    )
}

/// Runs a tool body. Anything it throws is reported and becomes a neutral result.
function guard(turn: Turn, name: string, work: () -> string throws unknown) -> string {
    work() catch_all (e) {
        _ => {
            turn.reporter.report(root.core.DiagKind.Tool, name, `${e}`);
            if (e is baml.errors.Timeout) {
                `${name} timed out`
            } else {
                `${name} failed`
            }
        },
    }
}

function clip(text: string) -> string {
    if (text.char_count() <= MAX_OUTPUT) {
        return text;
    }
    `${text.slice(0, MAX_OUTPUT)}\n[truncated]`
}

function run_shell(turn: Turn, command: string) -> string {
    let out = baml.sys.shell(
        command,
        cwd = turn.home.root,
        // Anyone in a channel can run a command, so the bot's secrets stay
        // out of the command's environment.
        env = {
            "PATH": baml.env.get("PATH"),
            "HOME": baml.env.get("HOME"),
            "LANG": baml.env.get("LANG"),
        },
        inherit_env = false,
        timeout = TOOL_TIMEOUT,
        capture_output = true,
    );
    clip(
        `exit ${out.exit_code}\n${out.stdout.to_string()}${out.stderr.to_string()}`,
    )
}

function write_file(turn: Turn, path: string, content: string) -> string {
    let full = turn.path(path);
    let dir = baml.path.parent(full);
    if (dir) {
        baml.fs.mkdir(dir, baml.fs.MkdirOptions { recursive: true });
    }
    baml.fs.write(full, content);
    `wrote ${content.char_count()} characters`
}

/// A non-2xx status is a fact about the page, so the model gets the status
/// itself; the body stays out, since an error page can hold anything.
function fetch_text(turn: Turn, url: string) -> string {
    let response = baml.http.fetch(url, timeout = TOOL_TIMEOUT);
    let status = `HTTP ${response.status_code}`;
    if (!response.ok()) {
        turn.reporter.report(
            root.core.DiagKind.Tool,
            "web_fetch",
            `GET ${url}: ${status}`,
        );
        return status;
    }
    if ((response.headers.get("content-type") ?? "").includes("html")) {
        clip(page_text(response.text()))
    } else {
        clip(response.text())
    }
}

/// The readable text of an HTML page. The head, scripts and styles would
/// otherwise fill the whole clip before any of the page's words.
function page_text(html: string) -> string {
    html
        .replace_all(
            baml.regex.new(`(?is)<(script|style)\\b.*?</(script|style)\\s*>`),
            " ",
        )
        .replace_all(baml.regex.new(`<[^>]*>`), " ")
        .replace_all("&nbsp;", " ")
        .replace_all("&lt;", "<")
        .replace_all("&gt;", ">")
        .replace_all("&quot;", "\"")
        .replace_all("&#39;", "'")
        // Last, so an escaped entity like `&amp;lt;` stays literal text.
        .replace_all("&amp;", "&")
        .replace_all(baml.regex.new(`\\s+`), " ")
        .trim()
}

/// POSTs JSON and returns the response body. A non-2xx status throws, so the
/// status and body reach a Diagnostic and never the model.
function post_json(
    url: string,
    headers: map<string, string>,
    body: string,
    timeout: baml.time.Duration,
) -> string {
    headers.set("content-type", "application/json");
    let response = baml.http.send(
        baml.http.Request.from_url(url)
            .set_method("POST")
            .set_headers(headers)
            .set_body(body),
        timeout = timeout,
    );
    if (!response.ok()) {
        throw ToolFailure {
            detail: `POST ${url}: HTTP ${response.status_code} ${clip(response.text())}`,
        };
    }
    response.text()
}

/// The secret named by a `*_env` config key. Unset sends an empty key, and the
/// provider's refusal becomes the diagnostic.
function secret(env_name: string) -> string {
    baml.env.get(env_name) ?? ""
}

// The router's response; only the fields read here, all optional, because the
// shape varies by search provider.
class SearchHit {
    title: string?,
    url: string?,
    snippet: string?,
}

class SearchReply {
    answer: string?,
    results: SearchHit[]?,
}

function search(turn: Turn, query: string) -> string {
    let web = turn.config.web;
    let body = baml.json.stringify({
        "model": baml.json.from(web.search_model),
        "query": baml.json.from(query),
        "max_results": baml.json.from(SEARCH_RESULTS),
    });
    let reply = baml.json.decode<SearchReply>(post_json(
        web.search_url,
        { "authorization": `Bearer ${secret(web.key_env)}` },
        body,
        TOOL_TIMEOUT,
    ));
    let hits = (reply.results ?? []).map((hit) -> {
        [hit.title ?? "", hit.url ?? "", hit.snippet ?? ""]
            .filter((line) -> { line != "" })
            .join("\n")
    });
    let text = [reply.answer ?? ""]
        .concat(hits)
        .filter((part) -> { part != "" })
        .join("\n\n");
    if (text) {
        clip(text)
    } else {
        "no results"
    }
}

function react_tool(turn: Turn, message: root.core.Message) -> ai.tools.Tool
    throws baml.errors.InvalidArgument | baml.errors.Unsupported | baml.json.DecodeError
{
    ai.tools.tool(
        (emoji: string) -> string {
            // The door reports its own failures.
            if (turn.door.react(message.channel_id, message.id, emoji)) {
                "reacted"
            } else {
                "reaction not added"
            }
        },
        name = "react",
        description = "Adds an emoji reaction to the message being answered. The emoji is a Unicode emoji character such as 👍, not a name or :shortcode:.",
    )
}

// How often a turn may post through `say` before its final reply. A person
// double-texts; they do not machine-gun.
const TURN_SAYS = 2;
// How often one heartbeat may post through `say`.
const BEAT_SAYS = 3;

function say_tool(turn: Turn) -> ai.tools.Tool
    throws baml.errors.InvalidArgument | baml.errors.Unsupported | baml.json.DecodeError
{
    let said = [0];
    let post = (channel: string, text: string, limit: int, capped: string) -> string {
        if (!turn.configured(channel)) {
            return refuse_channel(turn, "say", channel);
        }
        let reply = root.core.PersonaReply.from_model(channel, text) ?? return "nothing to post";
        // Tool calls run in parallel; reserve a slot before posting.
        let allowed = baml.sync.atomic(turn, () -> {
            if (said[0] >= limit) {
                return false;
            }
            said[0] += 1;
            true
        });
        if (!allowed) {
            return capped;
        }
        if (turn.door.post(reply)) {
            "posted"
        } else {
            baml.sync.atomic(turn, () -> {
                said[0] -= 1;
            });
            "not posted"
        }
    };
    if let message: root.core.Message = turn.message {
        let here = message.channel_id;
        return ai.tools.tool(
            (text: string) -> string {
                post(
                    here,
                    text,
                    TURN_SAYS,
                    "enough posted this turn; put the rest in the reply",
                )
            },
            name = "say",
            description = `Posts a message to this channel before the final reply, at most ${TURN_SAYS} times per turn.`,
        );
    }
    ai.tools.tool(
        (channel: string, text: string) -> string {
            post(channel, text, BEAT_SAYS, "enough posted this heartbeat")
        },
        name = "say",
        description = `Posts a message to a channel, given its id, at most ${BEAT_SAYS} times per heartbeat.`,
    )
}

function refuse_channel(turn: Turn, name: string, channel: string) -> string {
    turn.reporter.report(
        root.core.DiagKind.Tool,
        name,
        `refused unconfigured channel ${channel}`,
    );
    "that channel is not available"
}

// Test rig: a temporary home, a local fake provider, and a Probe that stands
// in for Discord and collects diagnostics and finished media jobs.

const TEST_CHANNEL = "100000000000000001";

class Probe {
    diags: root.core.Diagnostic[],
    done: MediaDone[],
    posts: root.core.PersonaReply[],
    reactions: string[],
    requests: baml.http.ServerRequest[],

    implements root.core.Door {
        function post(self, reply: root.core.PersonaReply) -> root.core.Message[] {
            self.posts.push(reply);
            [root.core.test_message(`posted-${self.posts.length()}`)]
        }

        function react(self, channel_id: string, message_id: string, emoji: string) -> bool {
            self.reactions.push(`${channel_id}/${message_id}/${emoji}`);
            true
        }

        function history(
            self,
            channel_id: string,
            before: string?,
            limit: int,
        ) -> root.core.Message[]? {
            []
        }
    }
}

class Rig {
    dir: string,
    token: baml.spawn.CancelToken,
    url: string,
    probe: Probe,
    turn: Turn,
    /// Built once, as the integration does for each turn.
    tools: ai.tools.Tool[],

    function call(self, name: string, args: map<string, unknown>) -> string {
        let tool = self.tools.find((t) -> { t.name == name })
            ?? throw ToolFailure {
                detail: `no tool ${name}`,
            };
        baml.json.decode<string>(tool.call(args))
    }

    function names(self) -> string[] {
        self.tools.map((t) -> { t.name })
    }

    function cleanup(self) -> void {
        self.turn.jobs.wait();
        self.token.cancel();
        baml.fs.remove_dir_all(self.dir);
    }
}

/// A null `message_id` makes a heartbeat turn. The handler plays every provider.
function rig(
    handler: (baml.http.ServerRequest) -> baml.http.Response throws never,
    message_id: string?,
) -> Rig {
    let probe = Probe {
        diags: [],
        done: [],
        posts: [],
        reactions: [],
        requests: [],
    };
    let token = baml.spawn.CancelToken.new();
    let server = baml.http.Server.bind("127.0.0.1:0");
    spawn with token {
        server.serve((req) -> {
            probe.requests.push(req);
            handler(req)
        })
    };
    let url = `http://${server.addr()}`;
    let config = root.core.Config.load(root.core.Home {
        root: "example-home",
    });
    config.web.search_url = `${url}/search`;
    // Always set, so the key headers are checkable without a secret.
    config.web.key_env = "HOME";
    config.media.minimax_key_env = "HOME";
    config.media.google_key_env = "HOME";
    config.media.minimax_base_url = `${url}/v1`;
    config.media.google_base_url = `${url}/v1beta`;
    config.media.music_models = ["music-a", "music-b"];
    let dir = root.core.temp_home().root;
    let message = if (message_id) {
        let m = root.core.test_message(message_id);
        m.channel_id = TEST_CHANNEL;
        m
    } else {
        null
    };
    let turn = Turn {
        home: root.core.Home { root: dir },
        config: config,
        reporter: root.core.Reporter {
            sink: (d) -> {
                probe.diags.push(d);
            },
        },
        door: probe,
        message: message,
        jobs: Jobs.new(),
        on_media: (done) -> {
            probe.done.push(done);
        },
    };
    Rig {
        dir: dir,
        token: token,
        url: url,
        probe: probe,
        turn: turn,
        tools: for_turn(turn),
    }
}

test "no music models means no music tool" {
    let r = rig((req) -> { no_provider(req) }, null);
    defer {
        r.cleanup();
    }
    let names = () -> string[] { for_turn(r.turn).map((t) -> { t.name }) };
    assert.is_true(names().includes("music"));
    r.turn.config.media.music_models = [];
    assert.is_true(!names().includes("music"));
    assert.is_true(names().includes("image"))
}

function reply(status: int, body: string) -> baml.http.Response {
    baml.http.Response.new(
        status,
        { "content-type": "application/json" },
        body.to_utf8(),
    )
}

function no_provider(req: baml.http.ServerRequest) -> baml.http.Response {
    reply(404, `{"error":"no such route"}`)
}

test "shell sees none of the bot's environment but PATH, HOME and LANG" {
    let r = rig(no_provider, "m1");
    defer {
        r.cleanup();
    }
    assert.is_true((baml.env.get("USER") ?? "") != "");
    assert.equal(
        r.call("shell", {
            "command": "echo \"[$USER]\"; test -n \"$HOME\"",
        }),
        "exit 0\n[]\n",
    )
}

test "shell runs in the home and bounds its output" {
    let r = rig(no_provider, "m1");
    defer {
        r.cleanup();
    }
    let out = r.call("shell", {
        "command": "pwd; head -c 9000 /dev/zero | tr '\\0' x; exit 3",
    });
    assert.is_true(out.starts_with("exit 3\n"));
    assert.is_true(out.includes(r.dir.split("/").at(-1) ?? "?"));
    assert.is_true(out.ends_with("[truncated]"))
}

test "files round trip under the home and a failure carries no error text" {
    let r = rig(no_provider, "m1");
    defer {
        r.cleanup();
    }
    assert.equal(
        r.call("write_file", { "path": "notes/a.txt", "content": "hello" }),
        "wrote 5 characters",
    );
    assert.equal(r.call("read_file", { "path": "notes/a.txt" }), "hello");
    assert.equal(
        r.call("read_file", { "path": "missing.txt" }),
        "read_file failed",
    );
    assert.equal(r.probe.diags.length(), 1);
    assert.equal(r.probe.diags.at(0)?.kind, root.core.DiagKind.Tool)
}

test "web_fetch returns a page's text and only the status of an error" {
    let r = rig(
        (req) -> {
            match (req.url) {
                "/plain" => baml.http.Response.new(200, {}, "plain <b>page</b>".to_utf8()),
                "/page" =>
                    baml.http.Response.new(200, { "content-type": "text/html; charset=utf-8" }, `
                        <html><head><title>T</title><style>p { color: red }</style>
                        <script type="x">if (a < b) { go() }</script></head>
                        <body><p>Fish &amp; chips&nbsp;&lt;3</p>
                        <p>&quot;ok&quot; it&#39;s &amp;lt;</p></body></html>
                    `.to_utf8()),
                _ => reply(500, `{"error":"internal secret trace"}`),
            }
        },
        "m1",
    );
    defer {
        r.cleanup();
    }
    assert.equal(
        r.call("web_fetch", { "url": `${r.url}/plain` }),
        "plain <b>page</b>",
    );
    assert.equal(
        r.call("web_fetch", { "url": `${r.url}/page` }),
        "T Fish & chips <3 \"ok\" it's &lt;",
    );
    assert.equal(
        r.call("web_fetch", { "url": `${r.url}/broken` }),
        "HTTP 500",
    );
    assert.equal(
        r.call("web_fetch", { "url": "http://127.0.0.1:1/refused" }),
        "web_fetch failed",
    );
    assert.equal(r.probe.diags.map((d) -> { d.where }), [
        "web_fetch",
        "web_fetch",
    ]);
    assert.is_true(!(r.probe.diags.at(0)?.detail ?? "").includes("secret"))
}

test "web_search posts the router request and lists the hits" {
    let r = rig(
        (req) -> {
            reply(
                200,
                `{"provider":"p","query":"q","results":[{"title":"First","url":"https://a.example","snippet":"one","position":1,"metadata":{}},{"title":"Second","url":"https://b.example","snippet":"two","content":{"format":"text","length":3,"text":"two"}}],"answer":null,"errors":[]}`,
            )
        },
        "m1",
    );
    defer {
        r.cleanup();
    }
    let out = r.call("web_search", { "query": "what is new" });
    assert.equal(
        out,
        "First\nhttps://a.example\none\n\nSecond\nhttps://b.example\ntwo",
    );
    let sent = r.probe.requests.at(0)
        ?? throw ToolFailure {
            detail: "no request",
        };
    assert.equal(sent.url, "/search");
    assert.is_true(
        (sent.headers.get("authorization") ?? "").starts_with("Bearer /"),
    );
    assert.equal(baml.json.decode<map<string, unknown>>(sent.body), {
        "model": "your-search-model",
        "query": "what is new",
        "max_results": 5,
    })
}

test "react marks the message being answered" {
    let r = rig(no_provider, "m1");
    defer {
        r.cleanup();
    }
    assert.equal(r.call("react", { "emoji": "👍" }), "reacted");
    assert.equal(r.probe.reactions, [`${TEST_CHANNEL}/m1/👍`])
}

test "a turn's say posts in its channel without a channel parameter and bursts at most twice" {
    let r = rig(no_provider, "m1");
    defer {
        r.cleanup();
    }
    assert.is_true(r.names().includes("react"));
    assert.is_true(r.names().includes("say"));
    let say = r.tools.find((t) -> { t.name == "say" });
    assert.is_true(
        !baml.json
            .stringify(say?.input_schema)
            .includes("\"channel\""),
    );
    assert.equal(r.call("say", { "text": "   " }), "nothing to post");
    assert.equal(r.call("say", { "text": "one" }), "posted");
    assert.equal(r.call("say", { "text": "two" }), "posted");
    assert.equal(
        r.call("say", { "text": "three" }),
        "enough posted this turn; put the rest in the reply",
    );
    assert.equal(r.probe.posts.map((p) -> { p.channel_id }), [
        TEST_CHANNEL,
        TEST_CHANNEL,
    ]);
    assert.equal(r.probe.posts.map((p) -> { p.text }), ["one", "two"]);
    assert.equal(r.probe.diags, [])
}

test "a heartbeat's say posts to any configured channel and caps at three" {
    let beat = rig(no_provider, null);
    defer {
        beat.cleanup();
    }
    assert.is_true(!beat.names().includes("react"));
    assert.equal(
        beat.call("say", { "channel": "999", "text": "hi" }),
        "that channel is not available",
    );
    let other = "100000000000000003";
    beat.turn.config.discord.channels.push(other);
    assert.equal(
        beat.call("say", { "channel": TEST_CHANNEL, "text": "one" }),
        "posted",
    );
    assert.equal(
        beat.call("say", { "channel": other, "text": "two" }),
        "posted",
    );
    assert.equal(
        beat.call("say", { "channel": TEST_CHANNEL, "text": "three" }),
        "posted",
    );
    assert.equal(
        beat.call("say", { "channel": other, "text": "four" }),
        "enough posted this heartbeat",
    );
    assert.equal(beat.probe.posts.map((p) -> { p.channel_id }), [
        TEST_CHANNEL,
        other,
        TEST_CHANNEL,
    ]);
    assert.equal(beat.probe.posts.map((p) -> { p.text }), [
        "one",
        "two",
        "three",
    ]);
    assert.equal(beat.probe.diags.map((d) -> { d.where }), ["say"])
}
