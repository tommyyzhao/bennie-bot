// One message as stored in the log. The log is the transcript, the search
// corpus, and the context source; there is no separate session store.

class Attachment {
    filename: string,
    url: string,
    content_type: string?,
    /// Where the file is saved under `media/` at receipt. A failed download
    /// leaves the path naming no file.
    path: string?,
}

class Message {
    /// Discord snowflake. Also the dedupe key for gateway replays.
    id: string,
    channel_id: string,
    author_id: string,
    /// The server nickname when Discord sends one, else the display name.
    author_name: string,
    is_bot: bool,
    /// True for messages this bot posted.
    is_self: bool,
    /// ISO-8601 UTC timestamp.
    at: string,
    /// Mentions read `@name`; an id Discord did not resolve stays `<@id>`.
    text: string,
    reply_to: string?,
    attachments: Attachment[],

    /// The text followed by a marker for each attached file. The model reads
    /// only text, so this is how it learns a file exists and where it is.
    function said(self) -> string {
        [self.text]
            .concat(
                self.attachments.map((a) -> { `[file: ${a.path ?? a.filename}]` }),
            )
            .filter((part) -> { part != "" })
            .join(" ")
    }
}

/// `at` as the model reads it: the wall clock in `zone`, an IANA name, to the
/// minute, and the offset in force then, so the label follows daylight
/// saving. The standard library names no abbreviations such as EST.
function wall_clock(at: baml.time.Instant, zone: string) -> string
    throws baml.time.UnknownTimezoneError
{
    let offset = baml.time.TimeZoneOffset.from_timezone(zone, at);
    // Whole seconds put the offset at a fixed place: 2026-03-08T03:30:00-04:00.
    let stamp = baml.time.ZonedDateTime.from_instant(
        baml.time.Instant.from_timestamp_seconds(at.to_timestamp_seconds()),
        offset,
    )
    .to_string();
    let label = match (stamp.slice(19, stamp.length())) {
        "Z" => "UTC",
        let o => `UTC${o}`,
    };
    `${stamp.slice(0, 16).replace("T", " ")} ${label}`
}

test "a wall clock follows daylight saving and keeps UTC plain" {
    // US clocks went forward at 07:00 UTC on 2026-03-08.
    let zone = "America/New_York";
    assert.equal(
        wall_clock(baml.time.Instant.parse("2026-03-08T06:59:30Z"), zone),
        "2026-03-08 01:59 UTC-05:00",
    );
    assert.equal(
        wall_clock(baml.time.Instant.parse("2026-03-08T07:00:00Z"), zone),
        "2026-03-08 03:00 UTC-04:00",
    );
    assert.equal(
        wall_clock(baml.time.Instant.parse("2026-03-08T07:00:00.9Z"), "UTC"),
        "2026-03-08 07:00 UTC",
    )
}
