// The owner's page for the rewording and omission rules. It is served on
// loopback only and has no login: whatever publishes it decides who can reach
// it. It reads the log and writes only the rules files, and never touches
// Discord.

const SAMPLES = 8;

class Sample {
    who: string,
    at: string,
    before: string,
    after: string,
}

class Preview {
    /// Messages the rule would change, and up to `SAMPLES` of the newest.
    changed: int,
    samples: Sample[],
}

class Dash {
    memory: root.memory.Memory,

    function handle(self, req: baml.http.ServerRequest) -> baml.http.Response throws never {
        let path = req.url.split("?").at(0) ?? "";
        // A page on another site can send a form but not JSON, so asking for
        // JSON keeps a stray browser tab from changing the rules.
        let json = (req.headers.get("content-type") ?? "").includes("application/json");
        (() -> {
            match (`${req.method} ${path}`) {
                let r if r.ends_with("GET /") => send(200, "text/html; charset=utf-8", PAGE),
                let r if r.ends_with("GET /rules") => send(
                    200,
                    "application/json",
                    baml.json.stringify(self.memory.rules()),
                ),
                let r if r.ends_with("GET /omissions") => send(
                    200,
                    "application/json",
                    baml.json.stringify(self.memory.omit_rules()),
                ),
                let r if r.ends_with("GET /mind") =>
                    send(200, "application/json", baml.json.stringify(self.minds())),
                let r if r.ends_with("PUT /rules") && json => {
                    let rules = baml.json.decode<root.memory.Rule[]>(req.body);
                    let fault = root.memory.rules_fault(rules);
                    if (fault) {
                        return send(400, "text/plain", fault);
                    }
                    baml.fs.write_atomic(
                        self.memory.home.transforms_file(),
                        baml.json.stringify(rules).to_utf8(),
                    );
                    self.memory.transforms_cache.invalidate();
                    send(200, "application/json", "{}")
                },
                let r if r.ends_with("PUT /omissions") && json => {
                    let rules = baml.json.decode<root.memory.OmitRule[]>(req.body);
                    let fault = root.memory.omissions_fault(rules);
                    if (fault) {
                        return send(400, "text/plain", fault);
                    }
                    baml.fs.write_atomic(
                        self.memory.home.omissions_file(),
                        baml.json.stringify(rules).to_utf8(),
                    );
                    self.memory.omissions_cache.invalidate();
                    send(200, "application/json", "{}")
                },
                let r if r.ends_with("POST /preview") && json => {
                    let rule = baml.json.decode<root.memory.Rule>(req.body);
                    let fault = root.memory.rules_fault([rule]);
                    if (fault) {
                        return send(400, "text/plain", fault);
                    }
                    send(
                        200,
                        "application/json",
                        baml.json.stringify(self.preview(rule)),
                    )
                },
                _ => send(404, "text/plain", "no such page"),
            }
        })() catch_all (e) {
            _ => send(400, "text/plain", `${e}`),
        }
    }

    /// What one rule would do to every channel's log as it stands.
    function preview(self, rule: root.memory.Rule) -> Preview {
        let rules = root.memory.compile([rule]);
        let samples: Sample[] = [];
        let changed = 0;
        for (let channel in self.memory.channels.keys()) {
            for (let m in self.memory.channel(channel)) {
                let after = root.memory.reworded(rules, m).text;
                if (after != m.text) {
                    changed += 1;
                    samples.push(Sample {
                        who: m.author_name,
                        at: m.at,
                        before: m.text,
                        after: after,
                    });
                }
            }
        }
        let newest = samples.sort_by_key((s) -> { s.at });
        Preview {
            changed: changed,
            samples: newest
                .slice(0.max(newest.length() - SAMPLES), newest.length())
                .reverse(),
        }
    }

    /// Read-only view of each channel's `index/<channel>.mind.json`.
    function minds(self) -> map<string, json> {
        let dir = self.memory.home.index_dir();
        let out: map<string, json> = {};
        if (!baml.fs.exists(dir)) {
            return out;
        }
        for (let entry in baml.fs.read_dir(dir)) {
            if (!entry.name.ends_with(".mind.json")) {
                continue;
            }
            let channel = entry.name.replace(".mind.json", "");
            let parsed = baml.json.parse(
                baml.fs.read(baml.path.join([dir, entry.name])),
            ) catch_all (e) {
                _ => null,
            };
            if (parsed != null) {
                out.set(channel, parsed);
            }
        }
        out
    }
}

function send(status: int, kind: string, body: string) -> baml.http.Response {
    baml.http.Response.new(status, { "content-type": kind }, body.to_utf8())
}

class DashRig {
    memory: root.memory.Memory,
    base: string,
    serving: baml.spawn.CancelToken,

    function start() -> Self {
        let home = root.core.temp_home();
        let config = root.core.Config.load(root.core.Home {
            root: "example-home",
        });
        let memory = root.memory.Memory.open(home, config, root.core.Reporter { sink: (d) -> {} });
        let server = baml.http.Server.bind("127.0.0.1:0");
        let serving = baml.spawn.CancelToken.new();
        let dash = Dash { memory: memory };
        spawn with serving {
            server.serve((req) -> { dash.handle(req) })
        };
        DashRig {
            memory: memory,
            base: `http://${server.addr()}`,
            serving: serving,
        }
    }

    function stop(self) -> void {
        self.serving.cancel();
        baml.fs.remove_dir_all(self.memory.home.root);
    }

    function ask(
        self,
        method: string,
        path: string,
        body: string,
        kind: string,
    ) -> baml.http.Response {
        baml.http.send(
            baml.http.Request.from_url(`${self.base}${path}`)
                .set_method(method)
                .set_headers({ "content-type": kind })
                .set_body(body),
        )
    }

    function said(self, id: string, text: string, is_self: bool) -> void {
        self.memory.append(root.core.Message {
            id: id,
            channel_id: "1",
            author_id: if (is_self) { "bot" } else { "ann" },
            author_name: if (is_self) { "bot" } else { "ann" },
            is_bot: is_self,
            is_self: is_self,
            at: `2025-01-01T00:00:0${id}Z`,
            text: text,
            reply_to: null,
            attachments: [],
        });
    }
}

const GONNA = `[{"pattern":"(?i)\\\\bgonna\\\\b","choices":[{"text":"going to","weight":1}],"everyone":false}]`;

test "a saved rule rewords the bot's own past and nobody else's, until it is removed" {
    let rig = DashRig.start();
    defer {
        rig.stop();
    }
    rig.said("1", "I'm gonna nap", true);
    rig.said("2", "you're gonna what", false);
    assert.contains(rig.ask("GET", "/", "", "text/plain").text(), "<html");
    assert.equal(
        rig.ask("PUT", "/rules", GONNA, "application/json").status_code,
        200,
    );
    assert.equal(rig.memory.tail("1", 5).map((m) -> { m.text }), [
        "I'm going to nap",
        "you're gonna what",
    ]);
    assert.contains(
        rig.ask("GET", "/rules", "", "text/plain").text(),
        "going to",
    );
    // The log itself is untouched.
    assert.contains(baml.fs.read(rig.memory.home.log_file("1")), "I'm gonna nap");
    let everyone = GONNA.replace("false", "true");
    assert.equal(
        rig.ask("PUT", "/rules", everyone, "application/json").status_code,
        200,
    );
    assert.equal(rig.memory.tail("1", 5).map((m) -> { m.text }), [
        "I'm going to nap",
        "you're going to what",
    ]);
    assert.equal(
        rig.ask("PUT", "/rules", "[]", "application/json").status_code,
        200,
    );
    assert.equal(rig.memory.tail("1", 5).map((m) -> { m.text }), [
        "I'm gonna nap",
        "you're gonna what",
    ])
}

test "a preview counts and samples without saving, and a bad rule or a form post is refused" {
    let rig = DashRig.start();
    defer {
        rig.stop();
    }
    rig.said("1", "I'm gonna nap", true);
    rig.said("2", "you're gonna what", false);
    let rule = GONNA.slice(1, GONNA.length() - 1);
    let preview =
        baml.json.decode<Preview>(rig.ask("POST", "/preview", rule, "application/json").text());
    assert.equal(preview.changed, 1);
    assert.equal(preview.samples.map((s) -> { s.after }), [
        "I'm going to nap",
    ]);
    assert.equal(rig.memory.rules(), []);
    let broken = GONNA.replace("(?i)", "(");
    assert.equal(
        rig.ask("PUT", "/rules", broken, "application/json").status_code,
        400,
    );
    assert.equal(
        rig.ask("PUT", "/rules", GONNA, "application/x-www-form-urlencoded").status_code,
        404,
    );
    assert.equal(rig.memory.rules(), [])
}

test "a typed word is matched whole in any case, and the past keeps its capitals and links" {
    let rig = DashRig.start();
    defer {
        rig.stop();
    }
    rig.said("1", "Gonna nap, gonnabe, see https://ex.com/gonna-go", true);
    let word = `{"pattern":"gonna","choices":[{"text":"going to","weight":1}],"everyone":false}`;
    let preview =
        baml.json.decode<Preview>(rig.ask("POST", "/preview", word, "application/json").text());
    let expected = "Going to nap, gonnabe, see https://ex.com/gonna-go";
    assert.equal(preview.samples.map((s) -> { s.after }), [expected]);
    assert.equal(
        rig.ask("PUT", "/rules", `[${word}]`, "application/json").status_code,
        200,
    );
    assert.equal(rig.memory.tail("1", 5).map((m) -> { m.text }), [expected])
}

test "saved omission rules take effect immediately and clear when emptied" {
    let rig = DashRig.start();
    defer {
        rig.stop();
    }
    rig.said("1", "[Memory] down", true);
    rig.said("2", "hello there", false);
    let omit = `[{"pattern":"^\\\\[Memory\\\\] ","everyone":false}]`;
    assert.equal(
        rig.ask("PUT", "/omissions", omit, "application/json").status_code,
        200,
    );
    assert.equal(rig.memory.tail("1", 5).map((m) -> { m.id }), ["2"]);
    assert.contains(
        rig.ask("GET", "/omissions", "", "text/plain").text(),
        "Memory",
    );
    assert.equal(
        rig.ask("PUT", "/omissions", "[]", "application/json").status_code,
        200,
    );
    assert.equal(rig.memory.tail("1", 5).map((m) -> { m.id }), ["1", "2"])
}

test "the dashboard serves per-channel theory of mind read-only" {
    let rig = DashRig.start();
    defer {
        rig.stop();
    }
    assert.equal(rig.ask("GET", "/mind", "", "text/plain").text(), "{}");
    assert.equal(
        rig.ask("PUT", "/mind", "{}", "application/json").status_code,
        404,
    );
    baml.fs.mkdir(rig.memory.home.index_dir(), baml.fs.MkdirOptions {
        recursive: true,
    });
    baml.fs.write(
        rig.memory.home.mind_file("1"),
        `{"through":"42","room_pulse":"ann active","people":[{"author_id":"u1","name":"ann","aliases":[],"last_seen":"2026-12-09T10:00:00Z","messages_30d":3,"messages_total":9,"interests":["chess"],"open_threads":[],"lands":["puzzles"],"misses":[],"style":"brief"}]}`,
    );
    let body = rig.ask("GET", "/mind", "", "text/plain").text();
    assert.contains(body, `"through":"42"`);
    assert.contains(body, `"room_pulse":"ann active"`);
    assert.contains(body, `"chess"`)
}
