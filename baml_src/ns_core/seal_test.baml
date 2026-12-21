// Source-level checks for the two rules the type system cannot express,
// because BAML has no private constructors.

function sources() -> string[] throws baml.errors.Io | baml.errors.ParseError {
    baml.glob.new("baml_src/**/*.baml").scan(".")
}

function offenders(needle: string, allowed: string[]) -> string[]
    throws baml.errors.Io | baml.errors.ParseError
{
    sources().filter((path) -> {
        !allowed.some((a) -> { path.includes(a) })
            && !path.ends_with("seal_test.baml")
            && baml.fs.read(path).includes(needle)
    })
}

test "PersonaReply is constructed only in reply.baml" {
    assert.equal(offenders("PersonaReply " + "{", ["ns_core/reply.baml"]), [])
}

// The constructors take any string, so who may call them is a short list: the
// model's final text, its `say` tool, a caption, and a finished media file.
test "PersonaReply constructors are called only where the persona speaks" {
    let speakers = [
        "ns_core/reply.baml",
        "ns_brain/brain.baml",
        "ns_tools/tools.baml",
        "baml_src/main.baml",
        "ns_discord/client.baml",
    ];
    assert.equal(offenders("from_" + "model(", speakers), []);
    assert.equal(offenders("from_" + "media(", speakers), [])
}

test "Discord message routes are used only in ns_discord" {
    assert.equal(offenders("/messages", ["ns_discord/"]), []);
    assert.equal(offenders(".create" + "(", ["ns_discord/"]), [])
}
