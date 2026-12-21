// Notes and the two tools the model uses on memory. A note file is chunked at
// every heading, so `remember` adds one searchable section per call.

const NOTHING_FOUND = "No matching memories.";

/// The sections of one day's notes, in file order.
function note_chunks(day: string, text: string) -> Note[] {
    let chunks: Note[] = [];
    let heading = "";
    let body: string[] = [];
    for (let line in text.split("\n").concat(["# end"])) {
        if (line.starts_with("#")) {
            let content = body.join("\n").trim();
            if (heading || content) {
                chunks.push(Note {
                    day: day,
                    n: chunks.length(),
                    heading: heading,
                    text: content,
                });
            }
            heading = line.trim();
            body = [];
        } else {
            body.push(line);
        }
    }
    chunks
}

/// `recall` and `remember` for the model, as closures over one memory.
/// `recall` reaches what a search from `channel_id` may (see `Memory.reach`)
/// and leaves out `shown`, the messages the turn already shows.
function tools(
    memory: Memory,
    channel_id: string?,
    shown: root.core.Message[] = [],
) -> ai.tools.Tool[]
    throws baml.errors.InvalidArgument | baml.errors.Unsupported | baml.json.DecodeError
{
    [
        ai.tools.tool(
            (query: string) -> string {
                let hits = memory.recall(query, channel_id, shown);
                if (hits) {
                    hits.join("\n")
                } else {
                    NOTHING_FOUND
                }
            },
            name = "recall",
            description = "Search past conversation and saved notes. Returns matching lines with date and author, or note path.",
        ),
        ai.tools.tool(
            (text: string) -> string {
                memory.remember(text) catch_all (e) {
                    _ => {
                        memory.reporter.report(root.core.DiagKind.Memory, "remember", `${e}`);
                        return "Not saved.";
                    },
                };
                "Saved."
            },
            name = "remember",
            description = "Save a note for later. Use for facts worth keeping beyond this conversation.",
        ),
    ]
}

/// What the model reads back from a tool call. The agent loop JSON-encodes a
/// string result.
function call_tool(tools: ai.tools.Tool[], name: string, args: map<string, unknown>) -> string {
    baml.json.decode<string>(
        tools.find((t) -> { t.name == name })?.call(args) ?? `"no such tool"`,
    )
}

test "remember saves a note that recall finds after a restart" {
    let home = root.core.temp_home();
    defer {
        baml.fs.remove_dir_all(home.root);
    }
    let config = test_config("http://127.0.0.1:1/v1/embeddings");
    let seen: root.core.Diagnostic[] = [];
    let memory = Memory.open(home, config, collecting(seen));
    memory.append(fake_message(
        "501",
        "2026-01-01T10:00:00Z",
        "ann",
        "who keeps the spare key?",
    ));
    let kit = tools(memory, null);
    assert.equal(kit.map((t) -> { t.name }), ["recall", "remember"]);
    assert.equal(
        call_tool(kit, "remember", {
            "text": "Bo keeps the spare key under the fern.",
        }),
        "Saved.",
    );
    assert.equal(
        call_tool(kit, "remember", {
            "text": "The wifi password rotates on Mondays.",
        }),
        "Saved.",
    );
    assert.contains(
        call_tool(kit, "recall", { "query": "fern" }),
        "under the fern",
    );
    assert.equal(
        call_tool(kit, "recall", { "query": "xylophone" }),
        NOTHING_FOUND,
    );
    let later = tools(Memory.open(home, config, collecting(seen)), null);
    let found = call_tool(later, "recall", { "query": "wifi mondays" });
    assert.contains(found, "rotates on Mondays");
    assert.is_true(!found.includes("fern"));
    // Diagnostics so far are only the unreachable embeddings endpoint.
    assert.is_true(seen.every((d) -> { d.where == "embeddings" }))
}

test "recall leaves out the messages the turn already shows" {
    let home = root.core.temp_home();
    defer {
        baml.fs.remove_dir_all(home.root);
    }
    let memory = Memory.open(
        home,
        test_config("http://127.0.0.1:1/v1/embeddings"),
        collecting([]),
    );
    let question = fake_message(
        "601",
        "2026-01-01T10:00:00Z",
        "ann",
        "where is the spare key?",
    );
    let old = fake_message(
        "600",
        "2025-01-01T10:00:00Z",
        "bo",
        "the spare key is under the fern",
    );
    memory.append(old);
    memory.append(question);
    let found = call_tool(tools(memory, "1", shown = [question]), "recall", {
        "query": "spare key",
    });
    assert.contains(found, "under the fern");
    assert.is_true(!found.includes("where is"))
}

test "a failed remember tells the model only that it was not saved" {
    let home = root.core.temp_home();
    defer {
        baml.fs.remove_dir_all(home.root);
    }
    let seen: root.core.Diagnostic[] = [];
    let memory = Memory.open(
        home,
        test_config("http://127.0.0.1:1/v1/embeddings"),
        collecting(seen),
    );
    // A file where the notes directory should be makes every write fail.
    baml.fs.write(baml.path.join([home.root, "notes"]), "");
    assert.equal(
        call_tool(tools(memory, null), "remember", { "text": "anything" }),
        "Not saved.",
    );
    assert.equal(seen.map((d) -> { d.where }), ["remember"])
}
