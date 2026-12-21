// Per-channel Theory of Mind, derived strictly from the channel log and safe
// to delete. Kept separate from the persona turn: deterministic code owns
// identity, aliases, recency, counts, and silence markers, while an offline
// non-persona pass updates each person's semantic profile from observed chat.

// Minimum new non-self messages before an idle turn (or cold start) updates
// the channel's Theory of Mind. Batching keeps the system prefix cache-stable.
const MIND_BATCH = 12;

// Clip the bot's own messages in the tracker transcript so human signal
// dominates and multi-month bootstraps fit inside a single pass.
const BOT_CLIP_CHARS = 200;

// A bot message posted at least this long after the prior human message (or
// with no prior human message) is treated as a proactive drop.
const PROACTIVE_GAP_SECONDS = 7200n;

// An unanswered proactive drop older than this is annotated as ignored and
// triggers a pre-heartbeat mind refresh.
const SILENCE_SECONDS = 14400n;

// People active within this many days render by default; dormant people render
// whenever they speak in the current turn.
const ACTIVE_SECONDS = 90n * 86400n;

const THIRTY_DAYS_SECONDS = 30n * 86400n;

const MAX_ROSTER_PEOPLE = 15;
const MAX_RENDER_PEOPLE = 10;
const MAX_INTERESTS = 5;
const MAX_THREADS = 5;
const MAX_REACTIONS = 4;
const MAX_ITEM_CHARS = 160;
const MAX_STYLE_CHARS = 200;
const MAX_PULSE_CHARS = 500;

/// Deterministic per-author activity computed directly from the channel log.
class AuthorStats {
    author_id: string,
    name: string,
    aliases: string[],
    last_seen: string,
    messages_30d: int,
    messages_total: int,
}

/// Grounded mental model of one person in a channel.
class PersonMind {
    author_id: string,
    name: string,
    aliases: string[],
    last_seen: string,
    messages_30d: int,
    messages_total: int,
    interests: string[],
    open_threads: string[],
    lands: string[],
    misses: string[],
    style: string,
}

/// Channel-level Theory of Mind state, derived from the log and safe to delete.
class ChannelMind {
    /// Id of the last message covered; empty when nothing is covered.
    through: string,
    /// Room-level pulse: who is active and what proactive drops landed vs. missed.
    room_pulse: string,
    /// Observed people in this channel, newest first.
    people: PersonMind[],
}

function empty_mind() -> ChannelMind {
    ChannelMind {
        through: "",
        room_pulse: "",
        people: [],
    }
}

function parse_instant(iso: string) -> baml.time.Instant? throws never {
    if (!iso) {
        return null;
    }
    baml.time.Instant.parse(iso) catch_all (e) {
        _ => null,
    }
}

function format_stamp(iso: string, zone: string) -> string throws never {
    let at = parse_instant(iso) ?? return iso;
    root.core.wall_clock(at, zone) catch_all (e) {
        _ => iso,
    }
}

function format_date(iso: string, zone: string) -> string throws never {
    let stamp = format_stamp(iso, zone);
    if (stamp.length() >= 10) {
        stamp.slice(0, 10)
    } else {
        stamp
    }
}

function record_author(existing: AuthorStats?, m: root.core.Message, recent: bool) -> AuthorStats {
    let add_30d = if (recent) { 1 } else { 0 };
    let prev = existing
        ?? return AuthorStats {
            author_id: m.author_id,
            name: m.author_name,
            aliases: [],
            last_seen: m.at,
            messages_30d: add_30d,
            messages_total: 1,
        };
    let aliases = prev.aliases;
    let name = prev.name;
    if (m.author_name && m.author_name != name) {
        if (name && !aliases.includes(name)) {
            aliases.push(name);
        }
        aliases = aliases.filter((a) -> { a != m.author_name });
        name = m.author_name;
    }
    AuthorStats {
        author_id: m.author_id,
        name: name,
        aliases: aliases,
        last_seen: if (m.at > prev.last_seen) {
            m.at
        } else {
            prev.last_seen
        },
        messages_30d: prev.messages_30d + add_30d,
        messages_total: prev.messages_total + 1,
    }
}

/// Pure deterministic identity, alias, recency, and message counts per non-self
/// author with a non-empty `author_id`, sorted newest first.
function author_stats(messages: root.core.Message[], now: baml.time.Instant) -> AuthorStats[]
    throws never
{
    let cutoff = now.to_timestamp_seconds() - THIRTY_DAYS_SECONDS;
    let by_id: map<string, AuthorStats> = {};
    for (let m in messages) {
        if (m.is_self || !m.author_id) {
            continue;
        }
        let at = parse_instant(m.at);
        let recent = at != null && at.to_timestamp_seconds() >= cutoff;
        by_id.set(
            m.author_id,
            record_author(by_id.get(m.author_id), m, recent),
        );
    }
    by_id.values().sort_by_key((s) -> { s.last_seen }).reverse()
}

/// Timestamp of the last non-self message in `all` at or before `through`.
function last_human_before(all: root.core.Message[], through: string) -> string? throws never {
    if (!through) {
        return null;
    }
    let idx = all.find_index((m) -> { m.id == through }) ?? return null;
    let i = idx;
    while (i >= 0) {
        let m = all[i];
        if (!m.is_self && m.author_id) {
            return m.at;
        }
        i -= 1;
    }
    null
}

/// Returns the timestamp of `m` when it is a proactive bot drop (at least
/// `PROACTIVE_GAP_SECONDS` after `last_human`, or with no prior human).
function proactive_drop_at(m: root.core.Message, last_human: string?) -> baml.time.Instant?
    throws never
{
    if (!m.is_self) {
        return null;
    }
    let at = parse_instant(m.at) ?? return null;
    let prev = parse_instant(last_human ?? "") ?? return at;
    if (at.to_timestamp_seconds() - prev.to_timestamp_seconds() >= PROACTIVE_GAP_SECONDS) {
        at
    } else {
        null
    }
}

/// True when `tail` ends with a proactive bot drop that has gone unanswered
/// for at least `SILENCE_SECONDS`.
function unanswered_proactive_drop(
    tail: root.core.Message[],
    now: baml.time.Instant,
    prev_human_at: string?,
) -> bool throws never {
    let last_human: string? = prev_human_at;
    let first_drop_at: baml.time.Instant? = null;
    for (let m in tail) {
        if (!m.is_self && m.author_id) {
            last_human = m.at;
            first_drop_at = null;
        } else if (!first_drop_at) {
            first_drop_at = proactive_drop_at(m, last_human);
        }
    }
    let drop_at = first_drop_at ?? return false;
    now.to_timestamp_seconds() - drop_at.to_timestamp_seconds() >= SILENCE_SECONDS
}

/// Pure trigger decision: whether `tail` warrants updating the channel's mind.
function mind_due(
    current: ChannelMind,
    tail: root.core.Message[],
    now: baml.time.Instant,
    prev_human_at: string? = null,
    for_heartbeat: bool = false,
    force: bool = false,
) -> bool throws never {
    if (!tail) {
        return false;
    }
    if (force) {
        return true;
    }
    let humans = tail
        .filter((m) -> { !m.is_self && m.author_id != "" })
        .length();
    if (!current.through) {
        return humans >= MIND_BATCH;
    }
    if (for_heartbeat) {
        return humans >= 1 || unanswered_proactive_drop(tail, now, prev_human_at);
    }
    humans >= MIND_BATCH
}

function clip_text(text: string, limit: int) -> string {
    let flat = text.replace_all("\n", " ").trim();
    if (flat.char_count() <= limit) {
        return flat;
    }
    `${flat.slice(0, limit)}…`
}

function format_mind_line(
    m: root.core.Message,
    by_id: map<string, root.core.Message>,
    zone: string,
) -> string throws never {
    let stamp = format_stamp(m.at, zone);
    let body = if (m.is_self) {
        clip_text(m.said(), BOT_CLIP_CHARS)
    } else {
        m.said().replace_all("\n", " ").trim()
    };
    let target = if let rid: string = m.reply_to {
        by_id.get(rid)
    } else {
        null
    };
    let quote = if let t: root.core.Message = target {
        `(replying to ${t.author_name}: ${clip_text(t.said(), QUOTE_CHARS)}) `
    } else {
        ""
    };
    let who = if (m.is_self) {
        "[bot] self"
    } else if (m.author_id) {
        `[id:${m.author_id}] ${m.author_name}`
    } else {
        m.author_name
    };
    `${stamp} ${who}: ${quote}${body}`
}

function silence_marker(
    drop_at: baml.time.Instant?,
    until: baml.time.Instant?,
    ongoing: bool,
) -> string? {
    let start = drop_at ?? return null;
    let end = until ?? return null;
    let gap = end.to_timestamp_seconds() - start.to_timestamp_seconds();
    if (gap < SILENCE_SECONDS) {
        return null;
    }
    let hours = gap / 3600n;
    if (ongoing) {
        `[no human replies since the proactive bot drop above, ${hours}h ago]`
    } else {
        `[no human replies for ${hours}h after the proactive bot drop above]`
    }
}

/// Formats `tail` for `UpdateMind`: wall-clock times, `author_id` tags, reply
/// quotes, clipped bot messages, and explicit silence markers when a proactive
/// bot drop receives no human reply. Trims oldest lines to stay within
/// `max_tokens`.
function format_mind_transcript(
    tail: root.core.Message[],
    zone: string,
    now: baml.time.Instant,
    prev_human_at: string? = null,
    max_tokens: int = 48000,
) -> string[] throws never {
    let by_id: map<string, root.core.Message> = {};
    for (let m in tail) {
        by_id.set(m.id, m);
    }
    let lines: string[] = [];
    let last_human: string? = prev_human_at;
    let pending_drop: baml.time.Instant? = null;
    for (let m in tail) {
        if (!m.is_self && m.author_id) {
            if let note: string = silence_marker(pending_drop, parse_instant(m.at), false) {
                lines.push(note);
            }
            pending_drop = null;
            last_human = m.at;
        } else if (!pending_drop) {
            pending_drop = proactive_drop_at(m, last_human);
        }
        lines.push(format_mind_line(m, by_id, zone));
    }
    if let note: string = silence_marker(pending_drop, now, true) {
        lines.push(note);
    }
    let size = lines.reduce((sum, l) -> { sum + tokens(l) }, 0);
    let skip = 0;
    while (size > max_tokens && skip + 1 < lines.length()) {
        size -= tokens(lines[skip]);
        skip += 1;
    }
    lines.slice(skip, lines.length())
}

/// Compact ground-truth roster passed to `UpdateMind`.
function format_roster(stats: AuthorStats[], zone: string) -> string throws never {
    stats
        .slice(0, MAX_ROSTER_PEOPLE)
        .map((s) -> {
            let aka = if (s.aliases) {
                ` (aka ${s.aliases.join(", ")})`
            } else {
                ""
            };
            `- id=${s.author_id} | name=${s.name}${aka} | last_seen=${format_date(s.last_seen, zone)} | 30d=${s.messages_30d} | total=${s.messages_total}`
        })
        .join("\n")
}

function clean_list(items: string[], max_items: int, max_chars: int) -> string[] {
    let out: string[] = [];
    for (let raw in items) {
        let item = raw.replace_all("\n", " ").trim();
        if (!item) {
            continue;
        }
        let clipped = if (item.char_count() > max_chars) {
            `${item.slice(0, max_chars)}…`
        } else {
            item
        };
        if (!out.includes(clipped)) {
            out.push(clipped);
        }
        if (out.length() >= max_items) {
            break;
        }
    }
    out
}

function clean_text(raw: string, max_chars: int) -> string {
    let flat = raw.replace_all("\n", " ").trim();
    if (flat.char_count() > max_chars) {
        `${flat.slice(0, max_chars)}…`
    } else {
        flat
    }
}

/// Pure merge: applies `draft` onto `current` using `stats` as identity ground
/// truth. Hallucinated `author_id`s are dropped, untouched people are preserved,
/// and per-field length/count caps are enforced.
function merge_mind(
    current: ChannelMind,
    draft: MindDraft,
    stats: AuthorStats[],
    through: string,
) -> ChannelMind {
    let existing_by_id: map<string, PersonMind> = {};
    for (let p in current.people) {
        existing_by_id.set(p.author_id, p);
    }
    let draft_by_id: map<string, PersonDraft> = {};
    for (let d in draft.people) {
        if (d.author_id) {
            draft_by_id.set(d.author_id, d);
        }
    }
    let people: PersonMind[] = [];
    for (let s in stats) {
        let upd = draft_by_id.get(s.author_id);
        let prev = existing_by_id.get(s.author_id);
        if let d: PersonDraft = upd {
            let style = clean_text(d.style, MAX_STYLE_CHARS);
            people.push(PersonMind {
                author_id: s.author_id,
                name: s.name,
                aliases: s.aliases,
                last_seen: s.last_seen,
                messages_30d: s.messages_30d,
                messages_total: s.messages_total,
                interests: clean_list(d.interests, MAX_INTERESTS, MAX_ITEM_CHARS),
                open_threads: clean_list(d.open_threads, MAX_THREADS, MAX_ITEM_CHARS),
                lands: clean_list(d.lands, MAX_REACTIONS, MAX_ITEM_CHARS),
                misses: clean_list(d.misses, MAX_REACTIONS, MAX_ITEM_CHARS),
                style: if (style) { style } else { prev?.style ?? "" },
            });
        } else if let old: PersonMind = prev {
            people.push(PersonMind {
                ...old,
                name: s.name,
                aliases: s.aliases,
                last_seen: s.last_seen,
                messages_30d: s.messages_30d,
                messages_total: s.messages_total,
            });
        }
    }
    let pulse = clean_text(draft.room_pulse, MAX_PULSE_CHARS);
    ChannelMind {
        through: through,
        room_pulse: if (pulse) { pulse } else { current.room_pulse },
        people: people.sort_by_key((p) -> { p.last_seen }).reverse(),
    }
}

/// Renders `mind` for a prompt. Includes people active within `ACTIVE_SECONDS`
/// plus anyone in `focus_ids` (e.g. a dormant user speaking in the current turn).
function render_mind(
    mind: ChannelMind,
    now: baml.time.Instant,
    zone: string,
    focus_ids: string[] = [],
    include_pulse: bool = false,
) -> string throws never {
    let cutoff = now.to_timestamp_seconds() - ACTIVE_SECONDS;
    let focused = mind.people.filter((p) -> { focus_ids.includes(p.author_id) });
    let active = mind.people.filter((p) -> { !focus_ids.includes(p.author_id) && match (
                parse_instant(p.last_seen)
            ) {
                let at: baml.time.Instant => at.to_timestamp_seconds() >= cutoff,
                null => false,
            } });
    let chosen = focused.concat(active).slice(0, MAX_RENDER_PEOPLE);
    let blocks: string[] = [];
    if (include_pulse && mind.room_pulse) {
        blocks.push(`Room pulse: ${mind.room_pulse}`);
    }
    for (let p in chosen) {
        let aka = if (p.aliases) {
            `aka ${p.aliases.join(", ")}; `
        } else {
            ""
        };
        let header = `- ${p.name} (${aka}last seen ${format_date(p.last_seen, zone)}, 30d: ${p.messages_30d}, total: ${p.messages_total})`;
        let details: string[] = [header];
        if (p.style) {
            details.push(`  style: ${p.style}`);
        }
        if (p.interests) {
            details.push(`  interests: ${p.interests.join("; ")}`);
        }
        if (p.open_threads) {
            details.push(`  open threads: ${p.open_threads.join("; ")}`);
        }
        if (p.lands) {
            details.push(`  lands: ${p.lands.join("; ")}`);
        }
        if (p.misses) {
            details.push(`  misses: ${p.misses.join("; ")}`);
        }
        blocks.push(details.join("\n"));
    }
    blocks.join("\n")
}

/// Formats an existing `ChannelMind` as input for `UpdateMind` (including
/// exact `author_id`s so updates map back deterministically).
function format_current_mind(mind: ChannelMind, zone: string) -> string throws never {
    if (!mind.through && !mind.people && !mind.room_pulse) {
        return "";
    }
    let blocks: string[] = [];
    if (mind.room_pulse) {
        blocks.push(`Room pulse: ${mind.room_pulse}`);
    }
    for (let p in mind.people.slice(0, MAX_ROSTER_PEOPLE)) {
        let details: string[] = [
            `- [id:${p.author_id}] ${p.name} (last seen ${format_date(p.last_seen, zone)})`,
        ];
        if (p.style) {
            details.push(`  style: ${p.style}`);
        }
        if (p.interests) {
            details.push(`  interests: ${p.interests.join("; ")}`);
        }
        if (p.open_threads) {
            details.push(`  open threads: ${p.open_threads.join("; ")}`);
        }
        if (p.lands) {
            details.push(`  lands: ${p.lands.join("; ")}`);
        }
        if (p.misses) {
            details.push(`  misses: ${p.misses.join("; ")}`);
        }
        blocks.push(details.join("\n"));
    }
    blocks.join("\n")
}

function mind_msg(
    id: string,
    author_id: string,
    author_name: string,
    at: string,
    text: string,
    is_self: bool = false,
) -> root.core.Message {
    root.core.Message {
        id: id,
        channel_id: "1",
        author_id: author_id,
        author_name: author_name,
        is_bot: is_self,
        is_self: is_self,
        at: at,
        text: text,
        reply_to: null,
        attachments: [],
    }
}

test "author_stats consolidates aliases under stable author_id and counts recency" {
    let now = baml.time.Instant.parse("2026-12-10T12:00:00Z");
    let msgs = [
        mind_msg("1", "u1", "OldName", "2026-10-01T10:00:00Z", "hi"),
        mind_msg(
            "2",
            "bot",
            "bot",
            "2026-10-01T10:01:00Z",
            "yo",
            is_self = true,
        ),
        mind_msg("3", "u1", "NewName", "2026-12-08T10:00:00Z", "back"),
        mind_msg("4", "u2", "Bob", "2026-12-09T10:00:00Z", "hey"),
        mind_msg("5", "", "Legacy", "2026-12-09T11:00:00Z", "ignored"),
    ];
    let stats = author_stats(msgs, now);
    assert.equal(stats.map((s) -> { s.author_id }), ["u2", "u1"]);
    let u1 = stats[1];
    assert.equal(u1.name, "NewName");
    assert.equal(u1.aliases, ["OldName"]);
    assert.equal(u1.messages_total, 2);
    assert.equal(u1.messages_30d, 1)
}

test "format_mind_transcript clips bot replies and marks unanswered proactive drops" {
    let now = baml.time.Instant.parse("2026-12-11T15:00:00Z");
    let long_bot = "a".repeat(250);
    let msgs = [
        mind_msg("1", "u1", "Ann", "2026-12-08T10:00:00Z", "normal chat"),
        // Direct reply 1 minute later: NOT a proactive drop, even though 2 days pass after it.
        mind_msg(
            "2",
            "bot",
            "bot",
            "2026-12-08T10:01:00Z",
            long_bot,
            is_self = true,
        ),
        // Proactive drop 2 days later: goes unanswered for 24h until `now`.
        mind_msg(
            "3",
            "bot",
            "bot",
            "2026-12-10T15:00:00Z",
            "random promo drop",
            is_self = true,
        ),
    ];
    let lines = format_mind_transcript(msgs, "UTC", now);
    assert.is_true(lines[1].includes(`${"a".repeat(BOT_CLIP_CHARS)}…`));
    assert.is_true(!lines.some((l) -> { l.includes("after the proactive") }));
    assert.contains(
        lines[lines.length() - 1],
        "[no human replies since the proactive bot drop above, 24h ago]",
    )
}

test "mind_due enforces cold-start batching and pre-heartbeat silent-drop refresh" {
    let now = baml.time.Instant.parse("2026-12-11T15:00:00Z");
    let few = [mind_msg("1", "u1", "Ann", "2026-12-10T10:00:00Z", "hi")];
    // Cold start waits for MIND_BATCH unless forced.
    assert.equal(
        mind_due(empty_mind(), few, now, for_heartbeat = false),
        false,
    );
    assert.equal(
        mind_due(empty_mind(), few, now, for_heartbeat = true),
        false,
    );
    assert.equal(mind_due(empty_mind(), few, now, force = true), true);

    let batch = baml.Array.generate(MIND_BATCH, (i) -> {
        mind_msg(`${i + 1}`, "u1", "Ann", "2026-12-10T10:00:00Z", `msg ${i}`)
    });
    assert.equal(
        mind_due(empty_mind(), batch, now, for_heartbeat = false),
        true,
    );

    // Existing mind: idle waits for batch; heartbeat refreshes on 1 human msg or a >=4h silent drop.
    let existing = ChannelMind {
        through: "10",
        room_pulse: "",
        people: [],
    };
    assert.equal(mind_due(existing, few, now, for_heartbeat = false), false);
    assert.equal(mind_due(existing, few, now, for_heartbeat = true), true);

    let recent_drop = [
        mind_msg(
            "11",
            "bot",
            "bot",
            "2026-12-11T14:00:00Z",
            "drop",
            is_self = true,
        ),
    ];
    let stale_drop = [
        mind_msg(
            "11",
            "bot",
            "bot",
            "2026-12-10T15:00:00Z",
            "drop",
            is_self = true,
        ),
    ];
    assert.equal(
        mind_due(
            existing,
            recent_drop,
            now,
            prev_human_at = "2026-12-08T10:00:00Z",
            for_heartbeat = true,
        ),
        false,
    );
    assert.equal(
        mind_due(
            existing,
            stale_drop,
            now,
            prev_human_at = "2026-12-08T10:00:00Z",
            for_heartbeat = true,
        ),
        true,
    )
}

test "merge_mind drops unknown author_ids, preserves untouched people, and enforces caps" {
    let now = baml.time.Instant.parse("2026-12-10T12:00:00Z");
    let stats = author_stats(
        [
            mind_msg("1", "u1", "Ann", "2026-12-09T10:00:00Z", "hi"),
            mind_msg("2", "u2", "Bob", "2026-12-01T10:00:00Z", "yo"),
        ],
        now,
    );
    let current = ChannelMind {
        through: "1",
        room_pulse: "quiet",
        people: [
            PersonMind {
                author_id: "u2",
                name: "OldBob",
                aliases: [],
                last_seen: "2026-11-01T10:00:00Z",
                messages_30d: 0,
                messages_total: 1,
                interests: ["chess"],
                open_threads: [],
                lands: ["puzzles"],
                misses: [],
                style: "brief",
            },
        ],
    };
    let draft = MindDraft {
        room_pulse: "Ann active; Bob quiet.",
        people: [
            PersonDraft {
                author_id: "u1",
                interests: ["a", "b", "c", "d", "e", "f", "g"],
                open_threads: ["arc 1"],
                lands: ["sports"],
                misses: ["celebrity promos"],
                style: "asks for wild scenarios",
            },
            PersonDraft {
                author_id: "hallucinated",
                interests: ["fake"],
                open_threads: [],
                lands: [],
                misses: [],
                style: "ghost",
            },
        ],
    };
    let merged = merge_mind(current, draft, stats, "2");
    assert.equal(merged.through, "2");
    assert.equal(merged.people.map((p) -> { p.author_id }), ["u1", "u2"]);
    assert.equal(merged.people[0].interests.length(), MAX_INTERESTS);
    // Untouched Bob keeps semantic fields and gets refreshed deterministic name/counts.
    assert.equal(merged.people[1].name, "Bob");
    assert.equal(merged.people[1].interests, ["chess"]);
    assert.equal(merged.people[1].messages_30d, 1)
}

test "render_mind shows active people and includes a dormant speaker when focused" {
    let now = baml.time.Instant.parse("2026-12-10T12:00:00Z");
    let mind = ChannelMind {
        through: "2",
        room_pulse: "Ann driving chat.",
        people: [
            PersonMind {
                author_id: "u1",
                name: "Ann",
                aliases: ["Annie"],
                last_seen: "2026-12-08T10:00:00Z",
                messages_30d: 10,
                messages_total: 50,
                interests: ["nba odds"],
                open_threads: [],
                lands: ["matchup breakdowns"],
                misses: ["tv promos"],
                style: "short prompts",
            },
            PersonMind {
                author_id: "u2",
                name: "OldFriend",
                aliases: [],
                last_seen: "2025-01-01T10:00:00Z",
                messages_30d: 0,
                messages_total: 20,
                interests: ["retro games"],
                open_threads: [],
                lands: [],
                misses: [],
                style: "lurker",
            },
        ],
    };
    let normal = render_mind(mind, now, "UTC");
    assert.contains(normal, "Ann (aka Annie");
    assert.is_true(!normal.includes("OldFriend"));
    assert.is_true(!normal.includes("Room pulse:"));

    let focused = render_mind(mind, now, "UTC", focus_ids = ["u2"], include_pulse = true);
    assert.contains(focused, "Room pulse: Ann driving chat.");
    assert.contains(focused, "OldFriend");
    assert.contains(focused, "retro games")
}
