// Bringing old history into the log. Records from the Discord API win: an
// archive line survives only when no API message has its author at the same
// second. Both importers leave the log in time order.

const PAGE = 100;

// An archive line: - `2024-01-02T03:04:05Z` | **someone** | the text
const ARCHIVE_LINE = baml.regex.new("^- `([^`]+)` \\| \\*\\*(.+?)\\*\\* \\| (.*)$") catch (e) {
    baml.regex.Error => baml.sys.panic(`archive pattern: ${e}`),
};

/// Discord ids are decimal snowflakes; archive lines get synthetic ids.
function is_api_id(id: string) -> bool {
    id != "" && id.is_ascii_numeric()
}

/// Snowflakes grow with time; compare by length first, as numbers.
function older_id(a: string, b: string) -> bool {
    a.length() < b.length() || (a.length() == b.length() && a < b)
}

/// The id of the newest Discord message in `messages`; null when there is none.
function newest_api_id(messages: root.core.Message[]) -> string? {
    let newest: string? = null;
    for (let m in messages) {
        if (is_api_id(m.id) && (!newest || older_id(newest, m.id))) {
            newest = m.id;
        }
    }
    newest
}

function author_second(m: root.core.Message) -> string {
    `${m.at.slice(0, 19)} ${m.author_name.to_lower_case()}`
}

/// Author-and-second keys of the API messages among `messages`.
function api_marks(messages: root.core.Message[]) -> map<string, bool> {
    let marks: map<string, bool> = {};
    for (let m in messages) {
        if (is_api_id(m.id)) {
            marks.set(author_second(m), true);
        }
    }
    marks
}

/// Imports a text archive of one channel. Returns how many messages were added.
function import_archive(memory: Memory, channel_id: string, path: string) -> int {
    let seen: map<string, int> = {};
    let parsed = baml.fs.read(path).split("\n").filter_map((line) -> {
        let m = ARCHIVE_LINE.match_full(line.trim_end()) ?? return null;
        let stamp = m.groups.at(1)?.text ?? "";
        let at = baml.time.Instant.parse(stamp).to_string() catch (e) {
            baml.errors.ParseError => {
                return null;
            },
        };
        // Same-second lines are numbered so a re-import maps to the same ids.
        let n = seen.get(at) ?? 0;
        seen.set(at, n + 1);
        root.core.Message {
            id: `archive:${at}:${n}`,
            channel_id: channel_id,
            author_id: "",
            author_name: m.groups.at(2)?.text ?? "",
            is_bot: false,
            is_self: false,
            at: at,
            text: m.groups.at(3)?.text ?? "",
            reply_to: null,
            attachments: [],
        }
    });
    let marks = api_marks(memory.channel(channel_id));
    let added = memory.record(parsed.filter((m) -> { !marks.has(author_second(m)) }));
    tidy(memory, channel_id, added);
    added.length()
}

/// Imports a channel's history through the door, oldest end first: paging
/// starts below the oldest Discord message already logged, so an interrupted
/// import resumes where it stopped. Returns whether it reached the start of
/// the channel; false means a page failed (the door has reported it) and a
/// later call continues.
function import_history(memory: Memory, door: root.core.Door, channel_id: string) -> bool {
    let before: string? = null;
    for (let m in memory.channel(channel_id)) {
        if (is_api_id(m.id) && (!before || older_id(m.id, before))) {
            before = m.id;
        }
    }
    let added: root.core.Message[] = [];
    let complete = false;
    while (!complete) {
        let page = door.history(channel_id, before, PAGE);
        if (page == null) {
            break;
        }
        complete = page.length() == 0;
        for (let m in memory.record(page)) {
            added.push(m);
        }
        before = page.at(page.length() - 1)?.id;
    }
    tidy(memory, channel_id, added);
    complete
}

/// Merges newly recorded messages into the channel, drops archive lines an API
/// message now covers, and rewrites the log in time order.
function tidy(memory: Memory, channel_id: string, added: root.core.Message[]) -> void {
    if (!added) {
        return;
    }
    baml.sync.atomic(memory, () -> {
        let all = memory.channel(channel_id).concat(added);
        let marks = api_marks(all);
        let kept = by_time(all.filter((m) -> {
            let covered = !is_api_id(m.id) && marks.has(author_second(m));
            if (covered) {
                memory.keys.delete(doc_key(m));
            }
            !covered
        }));
        memory.rewrite(channel_id, kept);
    });
}

/// Serves seeded channel history, newest first, and fails one chosen request.
class FakeDoor {
    /// Oldest first.
    history_rows: root.core.Message[],
    fail_on: int,
    calls: int,
    limits: int[],

    implements root.core.Door {
        function post(self, reply: root.core.PersonaReply) -> root.core.Message[] {
            []
        }

        function react(self, channel_id: string, message_id: string, emoji: string) -> bool {
            false
        }

        function history(
            self,
            channel_id: string,
            before: string?,
            limit: int,
        ) -> root.core.Message[]? {
            self.calls += 1;
            self.limits.push(limit);
            if (self.calls == self.fail_on) {
                return null;
            }
            let cut = before ?? "";
            let older = self.history_rows.filter((m) -> { !cut || older_id(m.id, cut) });
            older
                .slice(0.max(older.length() - limit), older.length())
                .reverse()
        }
    }
}

function seeded_history(n: int) -> root.core.Message[] {
    baml.Array.generate(n, (i) -> {
        let minute = `${100 + i / 60}`.slice(1, 3);
        let second = `${100 + i % 60}`.slice(1, 3);
        fake_message(
            `${7000 + i}`,
            `2025-06-01T10:${minute}:${second}Z`,
            "ann",
            `history line ${i}`,
        )
    })
}

test "an interrupted history import resumes without duplicates" {
    let home = root.core.temp_home();
    defer {
        baml.fs.remove_dir_all(home.root);
    }
    let memory = Memory.open(
        home,
        test_config("http://127.0.0.1:1/v1/embeddings"),
        collecting([]),
    );
    // The bot was already running: the newest message is logged.
    let rows = seeded_history(250);
    memory.append(rows[249]);
    let door = FakeDoor {
        history_rows: rows,
        fail_on: 2,
        calls: 0,
        limits: [],
    };
    assert.equal(import_history(memory, door, "1"), false);
    assert.equal(memory.channel("1").length(), 101);
    assert.equal(import_history(memory, door, "1"), true);
    assert.equal(door.limits.every((l) -> { l == PAGE }), true);
    let ids =
        file_lines(home.log_file("1")).map((l) -> { baml.json.decode<root.core.Message>(l).id });
    assert.equal(ids, rows.map((m) -> { m.id }));
    assert.equal(import_history(memory, door, "1"), true);
    assert.equal(file_lines(home.log_file("1")).length(), 250);
    assert.contains(
        render(memory.search("line 17", 1).at(0) ?? rows[0], "UTC"),
        "history line 17",
    )
}

test "archive lines merge with API records and the log stays in time order" {
    let home = root.core.temp_home();
    defer {
        baml.fs.remove_dir_all(home.root);
    }
    let memory = Memory.open(
        home,
        test_config("http://127.0.0.1:1/v1/embeddings"),
        collecting([]),
    );
    memory.append(fake_message(
        "9001",
        "2025-06-01T10:00:05.250000+00:00",
        "Ann",
        "hello from the api",
    ));
    let archive = baml.path.join([home.root, "archive.md"]);
    baml.fs.write(archive, `
        - \`2025-06-01T10:00:05Z\` | **ann** | hello from the archive
        - \`2025-06-01T09:59:00Z\` | **bo** | an older archive line
        a line that is not part of the archive format
        - \`2025-06-01T10:03:00Z\` | **cy** | a newer archive line
        - \`2025-06-01T10:03:00Z\` | **cy** | twice in one second
    `);
    assert.equal(import_archive(memory, "1", archive), 3);
    assert.equal(import_archive(memory, "1", archive), 0);
    let log = () -> {
        file_lines(home.log_file("1")).map((l) -> { baml.json.decode<root.core.Message>(l).text })
    };
    assert.equal(log(), [
        "an older archive line",
        "hello from the api",
        "a newer archive line",
        "twice in one second",
    ]);
    // A later API record covers the archive line with its author and second.
    let door = FakeDoor {
        history_rows: [
            fake_message(
                "8999",
                "2025-06-01T10:03:00.900000+00:00",
                "cy",
                "a newer api line",
            ),
        ],
        fail_on: 0,
        calls: 0,
        limits: [],
    };
    assert.is_true(import_history(memory, door, "1"));
    assert.equal(log(), [
        "an older archive line",
        "hello from the api",
        "a newer api line",
    ]);
    assert.equal(memory.search("archive", 5).length(), 1)
}
