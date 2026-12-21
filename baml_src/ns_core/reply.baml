// The only values that may be posted to a normal channel.
//
// A PersonaReply is built in exactly two places, both in this file: from the
// model's final text, or from a file a media tool generated. Nothing else in
// the codebase constructs one (`seal_test.baml` enforces that), so tool
// errors, provider errors, and status text have no path to a channel.

/// What the model answers when it chooses to say nothing.
const SILENT = baml.regex.new("\\bNO_REPLY\\b") catch (e) {
    baml.regex.Error => baml.sys.panic(`silent token pattern: ${e}`),
};

/// The `[file: …]` marker the model reads on attached files (`Message.said`),
/// and its near variants. It sees its own past posts carrying one, so it
/// writes them too, sometimes in place of making the file.
const FILE_MARKER = baml.regex
    .new("(?i)\\[\\s*(file|image|attachment|media)\\s*:[^\\]]*\\]") catch (e) {
        baml.regex.Error => baml.sys.panic(`file marker pattern: ${e}`),
    };

/// A media file name, such as one the model made up for a marker.
const FILE_NAME = baml.regex.new(
    "(?i)[\\w-]+\\.(png|jpe?g|gif|webp|ogg|opus|mp3|wav|m4a|mp4)\\b",
) catch (e) {
    baml.regex.Error => baml.sys.panic(`file name pattern: ${e}`),
};

/// Links may end in a file name; a link is the persona's to share.
const LINK = baml.regex.new("https?://\\S+") catch (e) {
    baml.regex.Error => baml.sys.panic(`link pattern: ${e}`),
};

/// True when `text` names a file. Such text claims a file it may not carry,
/// so it never reaches a channel.
function names_file(text: string) -> bool {
    FILE_MARKER.has_match(text) || FILE_NAME.has_match(text.replace_all(LINK, ""))
}

enum MediaKind {
    Image,
    Audio,
    /// Sent as a Discord voice message (OGG/Opus with waveform).
    Voice,
}

class Media {
    kind: MediaKind,
    path: string,
}

class PersonaReply {
    channel_id: string,
    text: string,
    media: Media[],
    reply_to: string?,

    /// The model's final text for a turn. Returns null when the model stayed
    /// silent (the text is empty or is only the silent token) or the text
    /// names a file: none of it goes.
    function from_model(channel_id: string, final_text: string, reply_to: string? = null) -> Self? {
        let text = final_text.replace_all(SILENT, "").trim();
        if (!text || names_file(text)) {
            return null;
        }
        PersonaReply {
            channel_id: channel_id,
            text: text,
            media: [],
            reply_to: reply_to,
        }
    }

    /// A file produced by a media tool, with an optional model-written caption.
    /// A caption that names a file is dropped and the file goes bare.
    function from_media(
        channel_id: string,
        media: Media,
        caption: string = "",
        reply_to: string? = null,
    ) -> Self {
        let text = caption.replace_all(SILENT, "").trim();
        PersonaReply {
            channel_id: channel_id,
            text: if (names_file(text)) { "" } else { text },
            media: [media],
            reply_to: reply_to,
        }
    }
}

test "silent token and empty text produce no reply" {
    assert.equal(PersonaReply.from_model("1", "NO_REPLY"), null);
    assert.equal(PersonaReply.from_model("1", "  \n"), null);
    assert.equal(PersonaReply.from_model("1", "NO_REPLY\nNO_REPLY"), null)
}

test "silent token is stripped from mixed text" {
    assert.equal(
        PersonaReply.from_model("1", "hello NO_REPLY")?.text,
        "hello",
    );
    assert.equal(
        PersonaReply.from_model("1", "NO_REPLYING")?.text,
        "NO_REPLYING",
    );
    assert.equal(
        PersonaReply.from_model("1", "hi", reply_to = "9")?.reply_to,
        "9",
    )
}

test "media reply carries the file and a clean caption" {
    let reply = PersonaReply.from_media(
        "1",
        Media {
            kind: MediaKind.Image,
            path: "media/a.png",
        },
        caption = "NO_REPLY",
    );
    assert.equal(reply.text, "");
    assert.equal(reply.media.length(), 1)
}

test "text naming a file never reaches a channel" {
    for (
        let text in [
            "[file: 9-image.png]",
            "look [file: media/x.png] 💀",
            "[ Image : the kite ]",
            "here it is: kite-squad.PNG",
            "/home/x/media/9-voice.ogg",
        ]
    ) {
        assert.equal(PersonaReply.from_model("1", text), null);
    }
    // Links and file types named in passing are the persona's to say.
    for (let text in ["https://klipy.com/gifs/dance.gif", "send the png lol"]) {
        assert.equal(PersonaReply.from_model("1", text)?.text, text);
    }
    let reply = PersonaReply.from_media(
        "1",
        Media {
            kind: MediaKind.Image,
            path: "media/a.png",
        },
        caption = "round two 💀 [file: 9-image.png]",
    );
    assert.equal(reply.text, "")
}
