// What the model sees in a turn besides the new messages, and how much of the
// channel's past fits beside them.

// Token counts are estimated, not measured: about four characters a token for
// ordinary text. The window only has to be roughly right, and a tokenizer per
// provider would be a dependency for nothing.
const CHARS_PER_TOKEN = 4;

function tokens(text: string) -> int {
    (text.length() + CHARS_PER_TOKEN - 1) / CHARS_PER_TOKEN
}

// The older-history start boundary advances in chunks of this many messages so
// consecutive turns share an identical prefix for provider prompt caching.
const WINDOW_STEP = 20;

// At most this many incoming image attachments are sent natively per turn.
const MAX_TURN_IMAGES = 2;

// Anthropic caps base64 image payloads at 5 MB (~3.75 MB raw); skip larger
// Discord uploads before reading them so a big file cannot fail the turn.
const MAX_IMAGE_BYTES = 3750000;

// Enough of a replied-to message to know which one it is.
const QUOTE_CHARS = 80;

// The bot's own past turns are shown cut to this many words. A model copies
// the examples in front of it more than its instructions, so an old long
// reply in the history would teach it to write another one.
const OWN_WORDS = 40;

const SPACES = baml.regex.new("\\s+") catch (e) {
    baml.regex.Error => baml.sys.panic(`whitespace pattern: ${e}`),
};

const WEEKDAYS = [
    "Thursday",
    "Friday",
    "Saturday",
    "Sunday",
    "Monday",
    "Tuesday",
    "Wednesday",
];

/// `at` as the model reads the time: weekday, date, and minute in `zone`. A
/// model cannot work out the weekday from a date reliably.
function clock(at: baml.time.Instant, zone: string) -> string
    throws baml.time.UnknownTimezoneError
{
    let local = at + baml.time.TimeZoneOffset.from_timezone(zone, at).to_duration();
    // The epoch fell on a Thursday.
    let day = local.to_timestamp_seconds() / 86400n;
    // The remainder is below seven, so it always fits an int.
    let weekday = WEEKDAYS.at(
        (day % 7n).to_int() catch (e) {
            baml.errors.InvalidArgument => 0,
        },
    ) ?? "";
    `${weekday} ${root.core.wall_clock(at, zone)}`
}

/// Everything but the new messages. The caller reads it from home and memory.
class Context {
    system: string,
    /// The time of the turn, from `clock`.
    now: string,
    /// The channel's rolling summary; empty when there is none.
    summary: string,
    /// Rendered Theory of Mind for active/focused people in this channel; empty when none.
    people: string,
    recall: string[],
    /// The latest messages from the channel log, oldest first.
    recent: root.core.Message[],

    /// History for `Chat`: every new message, preceded by the stable window of
    /// recent ones that fit in `window_tokens` after the system text and summary.
    function history(self, messages: root.core.Message[], window_tokens: int) -> Line[] {
        let older = self.older_window(messages, window_tokens);
        let lines = older.concat(messages).map((m) -> { self.line(m) });
        // Providers want the first turn after the system text to be a user's;
        // anthropic otherwise demotes the system text to a user message.
        let first = lines.find_index((l) -> { l.role == "user" }) ?? lines.length();
        lines.slice(first, lines.length())
    }

    /// The older messages before `messages` that fit `window_tokens` after the
    /// stable `system` and `summary` prefix, starting at a coarse boundary (or
    /// staying pinned to `anchor` while it still fits) and never starting with
    /// the bot's own turn.
    function older_window(
        self,
        messages: root.core.Message[],
        window_tokens: int,
        anchor: string? = null,
    ) -> root.core.Message[] {
        let fixed = tokens(self.system) + tokens(self.summary) + tokens(self.people);
        let fresh = messages.map((m) -> { m.id });
        // The caller may have logged the new messages before reading `recent`.
        let older = self.recent.filter((m) -> { !fresh.includes(m.id) });
        let min_start = older.length();
        let left = window_tokens - fixed;
        while (min_start > 0) {
            let cost = tokens(self.line(older[min_start - 1]).text);
            if (cost > left) {
                break;
            }
            min_start -= 1;
            left -= cost;
        }
        let start = window_start(older, min_start, anchor);
        let slice = older.slice(start, older.length());
        let first = slice.find_index((m) -> { !m.is_self }) ?? slice.length();
        slice.slice(first, slice.length())
    }

    /// Native images from `image/*` attachments on `messages`, any recent
    /// messages they directly reply to, and the bot's own latest post, so it
    /// sees what it just sent when asked about it; capped at
    /// `MAX_TURN_IMAGES`. Missing or unreadable files are skipped so the turn
    /// degrades cleanly to text.
    function turn_images(self, messages: root.core.Message[]) -> image[] throws never {
        let seen_ids = messages.map((m) -> { m.id });
        let replied = messages.filter_map((m) -> {
            let id = m.reply_to;
            if (!id || seen_ids.includes(id)) {
                return null;
            }
            seen_ids.push(id);
            self.recent.find((r) -> { r.id == id })
        });
        let own = self.recent.filter((m) -> { m.is_self });
        if let last: root.core.Message = own.at(own.length() - 1) {
            if (!seen_ids.includes(last.id)) {
                replied.push(last);
            }
        }
        let images: image[] = [];
        let seen_paths: string[] = [];
        for (let m in messages.concat(replied)) {
            for (let a in m.attachments) {
                if (images.length() >= MAX_TURN_IMAGES) {
                    return images;
                }
                let loaded = load_image(a, seen_paths);
                if (loaded) {
                    images.push(loaded);
                }
            }
        }
        images
    }

    /// `m` as the model reads it, quoting the start of the message it replies
    /// to when that one is recent enough to find.
    function line(self, m: root.core.Message) -> Line {
        let id = m.reply_to;
        // Most messages reply to nothing; they need no search.
        let quoted = if (id) {
            self.recent.find((r) -> { r.id == id })
        } else {
            null
        };
        line(m, quoted = quoted)
    }
}

function window_start(older: root.core.Message[], min_start: int, anchor: string?) -> int {
    if let id: string = anchor {
        if let pinned: int = older.find_index((m) -> { m.id == id }) {
            if (pinned >= min_start) {
                return pinned;
            }
        }
        let stepped = min_start + WINDOW_STEP;
        if (
            (min_start > 0 && stepped < older.length()) || stepped + WINDOW_STEP <= older.length()
        ) {
            return stepped;
        }
    }
    if (min_start == 0) {
        return 0;
    }
    let snapped = (min_start + WINDOW_STEP - 1) / WINDOW_STEP * WINDOW_STEP;
    if (snapped < older.length()) {
        snapped
    } else {
        min_start
    }
}

function load_image(a: root.core.Attachment, seen_paths: string[]) -> image? throws never {
    let path = a.path;
    if (!path || seen_paths.includes(path)) {
        return null;
    }
    let mime = a.content_type?.split(";")?.at(0)?.trim()?.to_lower_case() ?? "";
    if (!(mime is "image/png" | "image/jpeg" | "image/gif" | "image/webp")) {
        return null;
    }
    let size = baml.fs.size(path) catch (e) {
        baml.errors.Io => 0,
    };
    if (size <= 0 || size > MAX_IMAGE_BYTES) {
        return null;
    }
    let loaded = baml.media.Image.from_file(path, mime) catch (e) {
        baml.errors.Io | baml.errors.InvalidArgument => null,
    };
    if (loaded && loaded.base64()) {
        seen_paths.push(path);
        loaded
    } else {
        null
    }
}

/// `said` as the model reads its own past turn: whole when short, and cut
/// with an ellipsis when long, so what it sees of its past never shows more
/// than it should write now. Only the reading is cut; the log keeps all.
function cut_own(said: string) -> string {
    let words = SPACES.split(said.trim());
    if (words.length() <= OWN_WORDS) {
        return said;
    }
    `${words.slice(0, OWN_WORDS).join(" ")} …`
}

// The bot's own messages are its turns, shown cut when long so the history
// never holds a wall of its own words. Everyone else's say who spoke, since
// many people share the one user role. A reply names what it answers, since
// "what did you mean by this?" means nothing without it.
function line(m: root.core.Message, quoted: root.core.Message? = null) -> Line {
    // Its own turns stay bare, or it would start writing the quote itself.
    if (m.is_self) {
        return Line {
            role: "assistant",
            text: cut_own(m.said()),
        };
    }
    let said = if (quoted) {
        let start = quoted.said().replace_all("\n", " ").slice(0, QUOTE_CHARS);
        `(replying to ${quoted.author_name}: ${start}) ${m.said()}`
    } else {
        m.said()
    };
    {
        Line {
            role: "user",
            text: `${m.author_name}: ${said}`,
        }
    }
}

function context_message(id: string, author: string, text: string) -> root.core.Message {
    root.core.Message {
        id: id,
        channel_id: "1",
        author_id: author,
        author_name: author,
        is_bot: author == "self",
        is_self: author == "self",
        at: "2026-01-01T00:00:00Z",
        text: text,
        reply_to: null,
        attachments: [],
    }
}

test "history keeps the newest messages that fit and every new one" {
    let context = Context {
        system: "s",
        now: "",
        summary: "",
        people: "",
        recall: [],
        recent: [
            context_message("1", "ann", "an old message that will not fit"),
            context_message("2", "self", "a reply"),
            context_message("3", "bob", "hello"),
            context_message("4", "ann", "new"),
        ],
    };
    let history = context.history([context_message("4", "ann", "new")], 7);
    assert.equal(history.map((l) -> { l.text }), ["bob: hello", "ann: new"]);
    let roomy = context.history([context_message("4", "ann", "new")], 1000);
    assert.equal(roomy.map((l) -> { l.role }), [
        "user",
        "assistant",
        "user",
        "user",
    ])
}

test "history never starts with the bot's own turn" {
    let context = Context {
        system: "s",
        now: "",
        summary: "",
        people: "",
        recall: [],
        recent: [context_message("1", "self", "earlier reply")],
    };
    assert.equal(
        context
            .history([context_message("2", "ann", "hi")], 1000)
            .map((l) -> { l.text }),
        ["ann: hi"],
    )
}

test "an attached file is named to the model" {
    let message = context_message("1", "ann", "what is this?");
    message.attachments = [
        root.core.Attachment {
            filename: "cat.png",
            url: "https://cdn.example/cat.png",
            content_type: "image/png",
            path: "/home/media/1-cat.png",
        },
    ];
    assert.equal(
        line(message).text,
        "ann: what is this? [file: /home/media/1-cat.png]",
    )
}

test "the clock names the weekday in its zone, on both sides of a DST change" {
    assert.equal(
        clock(baml.time.Instant.epoch(), "UTC"),
        "Thursday 1970-01-01 00:00 UTC",
    );
    assert.equal(
        clock(baml.time.Instant.parse("2026-12-06T23:59:59Z"), "UTC"),
        "Sunday 2026-12-06 23:59 UTC",
    );
    // US clocks went back at 06:00 UTC on 2026-11-01, so 01:30 came twice.
    // The weekday is the zone's: Saturday evening there is Sunday in UTC.
    let zone = "America/New_York";
    assert.equal(
        clock(baml.time.Instant.parse("2026-11-01T05:30:00Z"), zone),
        "Sunday 2026-11-01 01:30 UTC-04:00",
    );
    assert.equal(
        clock(baml.time.Instant.parse("2026-11-01T06:30:00Z"), zone),
        "Sunday 2026-11-01 01:30 UTC-05:00",
    );
    assert.equal(
        clock(baml.time.Instant.parse("2026-11-08T02:00:00Z"), zone),
        "Saturday 2026-11-07 21:00 UTC-05:00",
    );
    assert.contains(
        Chat@spec("s", "", [], "Sunday 2026-12-06 23:59 UTC", [], ["ann: hi"])
            .prompt()
            .to_string(),
        "Current time: Sunday 2026-12-06 23:59 UTC",
    )
}

test "a reply quotes the start of the recent message it answers" {
    let old = context_message("1", "self", `${"x".repeat(100)}\nend`);
    let question = context_message("2", "ann", "what did you mean by this?");
    question.reply_to = "1";
    let stray = context_message("3", "ann", "and this?");
    stray.reply_to = "0";
    let context = Context {
        system: "s",
        now: "",
        summary: "",
        people: "",
        recall: [],
        recent: [old, question, stray],
    };
    assert.equal(
        context.history([question, stray], 1000).map((l) -> {
            l.text
        }),
        [
            `ann: (replying to self: ${"x".repeat(80)}) what did you mean by this?`,
            "ann: and this?",
        ],
    )
}

test "the bot's own long turns are cut short in the history it reads" {
    let fifty = (word: string) -> { `${word} `.repeat(50).trim() };
    let own = context_message("1", "self", fifty("a"));
    assert.equal(line(own).text, `${"a ".repeat(40).trim()} …`);
    let short = context_message("2", "self", "a short reply");
    assert.equal(line(short).text, "a short reply");
    // A person's long message is never cut: the bot answers what was said.
    let human = context_message("3", "ann", fifty("b"));
    assert.equal(line(human).text, `ann: ${fifty("b")}`);
    let context = Context {
        system: "s",
        now: "",
        summary: "",
        people: "",
        recall: [],
        recent: [human, own, context_message("4", "ann", "hi")],
    };
    assert.equal(
        context
            .history([context_message("4", "ann", "hi")], 1000)
            .map((l) -> { l.text }),
        [
            `ann: ${fifty("b")}`,
            `${"a ".repeat(40).trim()} …`,
            "ann: hi",
        ],
    )
}

test "rendered prompt prefix stays identical across consecutive turns when now and recall change" {
    let msgs = baml.Array.generate(30, (i) -> {
        let who = if (i % 2 == 0) { "ann" } else { "self" };
        context_message(
            `${i}`,
            who,
            `message number ${i} with enough words to fill budget`,
        )
    });
    // Budget fits ~16 older messages + system + summary; chunk boundary stays at index 20.
    let budget = 250;
    let c1 = Context {
        system: "You are a test bot.",
        now: "Sunday 2026-12-06 10:00 UTC",
        summary: "Earlier they talked about weather.",
        people: "- ann: likes forecasts",
        recall: ["old hit one"],
        recent: msgs,
    };
    let turn1 = [context_message("30", "ann", "first question")];
    let older1 = c1.older_window(turn1, budget).map((m) -> { c1.line(m) });

    // Next turn appends two messages, changes `now` and grows `recall` sharply.
    let msgs2 = msgs.concat([turn1[0], context_message("31", "self", "first answer")]);
    let c2 = Context {
        system: "You are a test bot.",
        now: "Sunday 2026-12-06 10:05 UTC",
        summary: "Earlier they talked about weather.",
        people: "- ann: likes forecasts",
        recall: [
            "a much longer recall hit that must not shift the history start boundary",
            "second recall hit",
            "third recall hit",
        ],
        recent: msgs2,
    };
    let turn2 = [context_message("32", "ann", "follow up")];
    let older2 = c2.older_window(turn2, budget).map((m) -> { c2.line(m) });

    // Both turns start at the exact same older message and share the full turn-1 older prefix.
    assert.is_true(older1.length() > 0);
    assert.equal(older2.slice(0, older1.length()), older1);

    let spec1 = Chat@spec(
        c1.system,
        c1.summary,
        older1,
        c1.now,
        c1.recall,
        turn1.map((m) -> { c1.line(m).text }),
        people = c1.people,
    );
    let spec2 = Chat@spec(
        c2.system,
        c2.summary,
        older2,
        c2.now,
        c2.recall,
        turn2.map((m) -> { c2.line(m).text }),
        people = c2.people,
    );

    // Check both OpenAI and Anthropic wire requests: system + older history stay identical,
    // and volatile now/recall live only in the final user turn.
    let oa = openai.ChatClient.new(model = "m", api_key = "k");
    let an = anthropic.Client.new(model = "m", api_key = "k");
    let oa1 = baml.json.parse(spec1.build_request(client = oa).body);
    let oa2 = baml.json.parse(spec2.build_request(client = oa).body);
    let oa_prefix1 = baml.json
        .path<json[]>(oa1, ".messages")
        .slice(0, older1.length() + 1);
    let oa_prefix2 = baml.json
        .path<json[]>(oa2, ".messages")
        .slice(0, older1.length() + 1);
    assert.equal(oa_prefix1, oa_prefix2);
    let oa_sys = baml.json.stringify(oa_prefix1[0]);
    assert.contains(oa_sys, "People in this channel:");
    assert.contains(oa_sys, "likes forecasts");
    assert.is_true(!oa_sys.includes("Current time:"));
    assert.is_true(!oa_sys.includes("Possibly relevant"));

    let an1 = baml.json.parse(spec1.build_request(client = an).body);
    let an2 = baml.json.parse(spec2.build_request(client = an).body);
    assert.equal(
        baml.json.path<json>(an1, ".system"),
        baml.json.path<json>(an2, ".system"),
    );
    let an_prefix1 = baml.json
        .path<json[]>(an1, ".messages")
        .slice(0, older1.length());
    let an_prefix2 = baml.json
        .path<json[]>(an2, ".messages")
        .slice(0, older1.length());
    assert.equal(an_prefix1, an_prefix2)
}

test "incoming image attachments render natively for openai and anthropic, capped and resilient" {
    let dir = root.core.temp_home().root;
    defer {
        baml.fs.remove_dir_all(dir);
    }
    let png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";
    let png_bytes = baml.Uint8Array.from_base64(png_b64);
    let p1 = baml.path.join([dir, "one.png"]);
    let p2 = baml.path.join([dir, "two.png"]);
    let p3 = baml.path.join([dir, "three.png"]);
    let empty_p = baml.path.join([dir, "empty.png"]);
    let huge_p = baml.path.join([dir, "huge.png"]);
    let missing_p = baml.path.join([dir, "missing.png"]);
    baml.fs.write_bytes(p1, png_bytes);
    baml.fs.write_bytes(p2, png_bytes);
    baml.fs.write_bytes(p3, png_bytes);
    baml.fs.write(empty_p, "");
    baml.fs.write(huge_p, "x".repeat(MAX_IMAGE_BYTES + 1));

    let older_img = context_message("1", "bob", "old pic");
    older_img.attachments = [
        root.core.Attachment {
            filename: "three.png",
            url: "https://cdn.example/three.png",
            content_type: "image/png",
            path: p3,
        },
    ];
    let replied = context_message("2", "bob", "replied pic");
    replied.attachments = [
        root.core.Attachment {
            filename: "two.png",
            url: "https://cdn.example/two.png",
            content_type: "image/png; charset=binary",
            path: p2,
        },
    ];
    let current = context_message("3", "ann", "compare these");
    current.reply_to = "2";
    current.attachments = [
        root.core.Attachment {
            filename: "missing.png",
            url: "https://cdn.example/missing.png",
            content_type: "image/png",
            path: missing_p,
        },
        root.core.Attachment {
            filename: "empty.png",
            url: "https://cdn.example/empty.png",
            content_type: "image/png",
            path: empty_p,
        },
        root.core.Attachment {
            filename: "notes.txt",
            url: "https://cdn.example/notes.txt",
            content_type: "text/plain",
            path: p1,
        },
        root.core.Attachment {
            filename: "vector.svg",
            url: "https://cdn.example/vector.svg",
            content_type: "image/svg+xml",
            path: p1,
        },
        root.core.Attachment {
            filename: "huge.png",
            url: "https://cdn.example/huge.png",
            content_type: "image/png",
            path: huge_p,
        },
        root.core.Attachment {
            filename: "one.png",
            url: "https://cdn.example/one.png",
            content_type: "image/png",
            path: p1,
        },
    ];
    let extra = context_message("4", "ann", "and a third");
    extra.attachments = [
        root.core.Attachment {
            filename: "three.png",
            url: "https://cdn.example/three.png",
            content_type: "image/png",
            path: p3,
        },
    ];

    let context = Context {
        system: "s",
        now: "Sunday 2026-12-06 10:00 UTC",
        summary: "",
        people: "",
        recall: [],
        recent: [older_img, replied, current, extra],
    };

    // Missing, empty, and non-image attachments degrade cleanly; current + replied yield 2 images.
    let imgs = context.turn_images([current]);
    assert.equal(imgs.length(), 2);
    // Cap at MAX_TURN_IMAGES = 2 even when more valid images exist.
    assert.equal(
        context.turn_images([current, extra]).length(),
        MAX_TURN_IMAGES,
    );
    // Missing file alone degrades cleanly to zero images.
    let broken = context_message("5", "ann", "gone");
    broken.attachments = [
        root.core.Attachment {
            filename: "missing.png",
            url: "https://cdn.example/missing.png",
            content_type: "image/png",
            path: missing_p,
        },
    ];
    assert.equal(context.turn_images([broken]).length(), 0);

    // Build wire requests for both OpenAI and Anthropic and verify image parts appear.
    let spec = Chat@spec(
        context.system,
        context.summary,
        [context.line(older_img)],
        context.now,
        context.recall,
        [context.line(current).text],
        images = imgs,
    );
    let oa_body =
        spec.build_request(client = openai.ChatClient.new(model = "m", api_key = "k")).body;
    assert.contains(oa_body, `"type":"image_url"`);
    assert.contains(oa_body, `data:image/png;base64,${png_b64}`);

    let an_body =
        spec.build_request(client = anthropic.Client.new(model = "m", api_key = "k")).body;
    assert.contains(an_body, `"type":"image"`);
    assert.contains(an_body, `"media_type":"image/png"`);
    assert.contains(an_body, `"data":"${png_b64}"`)
}
