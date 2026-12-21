// The channel logs, the notes, and the search index over both. The files are
// the truth. `Memory.open` reads them once and every write keeps the in-memory
// copy current, so a turn never re-reads or re-indexes the corpus. Only the
// quantized vectors are kept under `index/`, because they cost an embeddings
// call to rebuild; deleting them only queues that work again.

// How many candidates each ranker passes to the fusion.
const CANDIDATES = 50;

// Reciprocal-rank fusion constant.
const RRF_K = 60;

// Small, so a batch of long messages on a slow CPU ends well inside the
// timeout: a request that times out keeps a one-slot server busy.
const EMBED_BATCH = 8;

// The query is embedded while a turn waits; a slow endpoint must not stall it.
const QUERY_TIMEOUT = baml.time.Duration.from_seconds(5);

const BATCH_TIMEOUT = baml.time.Duration.from_seconds(60);

const HIT_CHARS = 300;

const NOTE_HIT_CHARS = 1000;

// Auto-recall skips short phatic messages unless they reply to another message.
const MIN_RECALL_WORDS = 3;

// Short follow-ups pull in prior channel context so pronouns resolve in search.
const SHORT_FOLLOWUP_WORDS = 6;

// Maximum Hamming distance (out of 512 bits) for a vector-only auto-recall hit.
const MAX_RECALL_DISTANCE = 185;

const GC_EVERY = 10000;

/// A section of a notes file, from one heading to the next.
class Note {
    day: string,
    n: int,
    heading: string,
    text: string,
}

type Doc = root.core.Message | Note;

class VectorRow {
    key: string,
    model: string,
    bits: int[],
}

function doc_key(doc: Doc) -> string {
    match (doc) {
        let m: root.core.Message => `${m.channel_id}/${m.id}`,
        let n: Note => `notes/${n.day}#${n.n}`,
    }
}

function doc_text(doc: Doc) -> string {
    match (doc) {
        let m: root.core.Message => `${m.author_name}: ${m.text}`,
        let n: Note => `${n.heading}\n${n.text}`,
    }
}

/// Whether a document is omitted from what the model reads. Notes are never omitted.
function doc_hidden(omissions: Omission[], doc: Doc) -> bool {
    match (doc) {
        let m: root.core.Message => hidden(omissions, m),
        Note => false,
    }
}

/// One line the model can read: when in `zone`, who, what — or a note path and its text.
function render(doc: Doc, zone: string) -> string {
    match (doc) {
        let m: root.core.Message => {
            let at = root.core.wall_clock(baml.time.Instant.parse(m.at), zone) catch (e) {
                baml.errors.ParseError => m.at,
            };
            `${at} ${m.author_name}: ${m.said()}`
                .replace_all("\n", " ")
                .slice(0, HIT_CHARS)
        },
        let n: Note => {
            let heading = n.heading.replace_all("#", "").trim();
            let prefix = if (heading) {
                `notes/${n.day}.md ${heading}`
            } else {
                `notes/${n.day}.md`
            };
            `${prefix}: ${n.text}`
                .replace_all("\n", " ")
                .slice(0, NOTE_HIT_CHARS)
        },
    }
}

/// Lexical order is time order for the UTC ISO-8601 stamps Discord and the
/// importers write.
function by_time(messages: root.core.Message[]) -> root.core.Message[] {
    messages.sort_by_key((m) -> { m.at })
}

function ensure_dir(path: string) -> void {
    if (!baml.fs.exists(path)) {
        baml.fs.mkdir(path, baml.fs.MkdirOptions { recursive: true });
    }
}

function append_lines(path: string, lines: string[]) -> void {
    if (!lines) {
        return;
    }
    let f = baml.fs.open(path, "a");
    defer {
        f.close();
    }
    f.write(lines.map((l) -> { `${l}\n` }).join(""));
}

/// Non-empty lines of a file, or none when it does not exist.
function file_lines(path: string) -> string[] {
    if (!baml.fs.exists(path)) {
        return [];
    }
    baml.fs.read(path).split("\n").filter((l) -> {
        l.trim() != ""
    })
}

// A user mention as Discord stores it. History imported before mentions were
// resolved on arrival holds these.
const MENTION = baml.regex.new("<@!?(\\d+)>") catch (e) {
    baml.regex.Error => baml.sys.panic(`mention pattern: ${e}`),
};

// Mention forms ignored when counting substantive words for auto-recall.
const MENTION_TOKEN = baml.regex.new("(?:^|\\s)@\\S+|<[@#][!&]?\\d+>") catch (e) {
    baml.regex.Error => baml.sys.panic(`mention token pattern: ${e}`),
};

function substantive_words(text: string) -> string[] {
    words(MENTION_TOKEN.split(text).join(" "))
}

/// Context from `seen` appended to a reply-linked or short auto-recall query
/// so pronouns and follow-ups still pull the topic they refer to.
function recall_context(
    messages: root.core.Message[],
    seen: root.core.Message[],
    word_count: int,
    replies: string[],
) -> string {
    let own: map<string, bool> = {};
    for (let m in messages) {
        own.set(m.id, true);
    }
    if (replies) {
        return seen
            .filter((m) -> {
                !own.has(m.id) && replies.includes(m.id) && m.text.trim() != ""
            })
            .map((m) -> { m.text })
            .join("\n");
    }
    if (word_count < SHORT_FOLLOWUP_WORDS) {
        let i = seen.length() - 1;
        while (i >= 0) {
            let m = seen[i];
            if (!own.has(m.id) && !m.is_self && m.text.trim()) {
                return m.text;
            }
            i -= 1;
        }
    }
    ""
}

/// Mtime and byte length of `path`, or null when the file is absent.
function file_stamp(path: string) -> (int, int)? throws never {
    (() -> {
        let mtime = baml.fs.metadata(path).modified_ms ?? return null;
        (mtime, baml.fs.size(path))
    })() catch_all (e) {
        _ => null,
    }
}

/// Mtime-cached view of a JSON rules file (`transforms.json` or `omissions.json`).
/// Re-reads and recompiles only when the file changes on disk; an absent or
/// deleted file resets to empty rules without reading disk.
class RuleCache<R, C> {
    path: string,
    label: string,
    reporter: root.core.Reporter,
    decode: (string) -> R[] throws unknown,
    fault: (R[]) -> string? throws never,
    compile: (R[]) -> C[] throws never,
    stamp: (int, int)?,
    raw: R[],
    compiled: C[],
    loads: int,

    function new(
        path: string,
        label: string,
        reporter: root.core.Reporter,
        decode: (string) -> R[] throws unknown,
        fault: (R[]) -> string? throws never,
        compile: (R[]) -> C[] throws never,
    ) -> Self {
        RuleCache {
            path: path,
            label: label,
            reporter: reporter,
            decode: decode,
            fault: fault,
            compile: compile,
            stamp: null,
            raw: [],
            compiled: [],
            loads: 0,
        }
    }

    /// Forces the next access to re-check disk, even within the same millisecond.
    function invalidate(self) -> void throws never {
        baml.sync.atomic(self, () -> {
            self.stamp = (-1, -1);
        });
    }

    function sync(self) -> void throws never {
        let error = baml.sync.atomic(self, () -> {
            let current = file_stamp(self.path);
            if (current == self.stamp) {
                return null;
            }
            self.stamp = current;
            if (!current) {
                self.raw = [];
                self.compiled = [];
                return null;
            }
            self.loads += 1;
            (() -> {
                let rules = (self.decode)(baml.fs.read(self.path));
                let bad = (self.fault)(rules);
                if (bad) {
                    throw bad;
                }
                self.raw = rules;
                self.compiled = (self.compile)(rules);
                null
            })() catch_all (e) {
                _ => {
                    self.raw = [];
                    self.compiled = [];
                    `${e}`
                },
            }
        });
        if let msg: string = error {
            self.reporter.report(root.core.DiagKind.Config, self.label, msg);
        }
    }

    function raw_rules(self) -> R[] throws never {
        self.sync();
        baml.sync.atomic(self, () -> { self.raw })
    }

    function compiled_rules(self) -> C[] throws never {
        self.sync();
        baml.sync.atomic(self, () -> { self.compiled })
    }
}

class Memory {
    home: root.core.Home,
    embedder: Embedder,
    hits: int,
    reporter: root.core.Reporter,
    /// Each channel's messages in time order.
    channels: map<string, root.core.Message[]>,
    docs: Doc[],
    /// Live documents by key. A document replaced during an import leaves
    /// this map but keeps its slot, so positions in the rankers stay valid.
    keys: map<string, int>,
    bm25: Bm25,
    vectors: Vectors,
    /// Vectors read from `index/` during `open`, until their documents load.
    stored: map<string, int[]>,
    /// Documents still waiting for an embedding.
    pending: int[],
    /// Set while the embeddings endpoint is failing, so one outage is one diagnostic.
    down: bool,
    /// Each author's name as last logged, for mentions stored as ids.
    names: map<string, string>,
    /// The time zone the model reads times in.
    zone: string,
    /// Each channel's guild as the gateway listed it. Not kept on disk:
    /// Discord lists every guild's channels again on each connect.
    guilds: map<string, string>,
    transforms_cache: RuleCache<Rule, Rewording>,
    omissions_cache: RuleCache<OmitRule, Omission>,

    function open(
        home: root.core.Home,
        config: root.core.Config,
        reporter: root.core.Reporter,
    ) -> Self throws baml.errors.Io | baml.errors.ParseError {
        let memory = Memory {
            home: home,
            embedder: Embedder {
                config: config.embeddings,
            },
            hits: config.limits.recall_hits,
            reporter: reporter,
            channels: {},
            names: {},
            zone: config.zone(),
            guilds: {},
            docs: [],
            keys: {},
            bm25: Bm25.new(),
            vectors: Vectors.new(),
            stored: {},
            pending: [],
            down: false,
            transforms_cache: RuleCache.new(
                home.transforms_file(),
                "transforms.json",
                reporter,
                (raw) -> { baml.json.decode<Rule[]>(raw) },
                (rs) -> { rules_fault(rs) },
                (rs) -> { compile(rs) },
            ),
            omissions_cache: RuleCache.new(
                home.omissions_file(),
                "omissions.json",
                reporter,
                (raw) -> { baml.json.decode<OmitRule[]>(raw) },
                (rs) -> { omissions_fault(rs) },
                (rs) -> { compile_omissions(rs) },
            ),
        };
        memory.load_vectors();
        memory.load_logs();
        memory.load_notes();
        // Every stored vector now sits in `vectors`; later documents are new.
        memory.stored = {};
        memory
    }

    function vector_file(self) -> string {
        baml.path.join([self.home.index_dir(), "vectors.jsonl"])
    }

    function load_vectors(self) -> void {
        for (let line in file_lines(self.vector_file())) {
            let row = baml.json.decode<VectorRow>(line) catch (e) {
                baml.json.DecodeError | baml.json.ParseError => null,
            };
            // A row of another width would index past the end in every search.
            if (row && row.model == self.embedder.config.model && row.bits.length() == WORDS) {
                self.stored.set(row.key, row.bits);
            }
        }
    }

    function load_logs(self) -> void {
        let dir = baml.path.join([self.home.root, "log"]);
        if (!baml.fs.exists(dir)) {
            return;
        }
        for (let entry in baml.fs.read_dir(dir)) {
            if (!entry.name.ends_with(".jsonl")) {
                continue;
            }
            let channel_id = entry.name.replace(".jsonl", "");
            let messages = file_lines(self.home.log_file(channel_id)).filter_map((line) -> {
                baml.json.decode<root.core.Message>(line) catch (e) {
                    baml.json.DecodeError | baml.json.ParseError => {
                        self.reporter.report(
                            root.core.DiagKind.Memory,
                            "memory.open",
                            `skipped an unreadable line in log/${entry.name}`,
                        );
                        null
                    },
                }
            });
            self.channels.set(
                channel_id,
                by_time(messages.filter((m) -> { self.add_doc(m) })),
            );
        }
    }

    /// Indexes a document unless its key is already live. Returns whether it was new.
    function add_doc(self, doc: Doc) -> bool {
        let key = doc_key(doc);
        if (self.keys.has(key)) {
            return false;
        }
        if let m: root.core.Message = doc {
            self.names.set(m.author_id, m.author_name);
        }
        let slot = self.docs.length();
        self.docs.push(doc);
        self.keys.set(key, slot);
        self.bm25.add(doc_text(doc));
        // Tokenizing leaves short-lived garbage the collector lets pile up;
        // collecting now and then keeps a full load near its live size.
        if (slot % GC_EVERY == 0) {
            baml.sys.collect_garbage();
        }
        let bits = self.stored.get(key);
        if (bits) {
            self.vectors.add(slot, bits);
        } else {
            self.pending.push(slot);
        }
        true
    }

    function load_notes(self) -> void {
        let dir = baml.path.join([self.home.root, "notes"]);
        if (!baml.fs.exists(dir)) {
            return;
        }
        for (let entry in baml.fs.read_dir(dir)) {
            if (entry.name.ends_with(".md")) {
                self.index_notes(entry.name.replace(".md", ""));
            }
        }
    }

    /// Indexes the sections of a day's notes that are not indexed yet.
    function index_notes(self, day: string) -> void {
        for (let note in note_chunks(day, baml.fs.read(self.home.note_file(day)))) {
            self.add_doc(note);
        }
    }

    /// Appends a section to today's notes and makes it searchable.
    function remember(self, text: string) -> void {
        let now = root.core.wall_clock(baml.time.Instant.now(), self.zone);
        let day = now.slice(0, 10);
        baml.sync.atomic(self, () -> {
            ensure_dir(baml.path.join([self.home.root, "notes"]));
            append_lines(self.home.note_file(day), [
                `\n## ${now.slice(11, now.length())}\n\n${text.trim()}`,
            ]);
            self.index_notes(day);
        });
    }

    // ---- log ----

    /// Appends a message to its channel log. Returns false, and writes
    /// nothing, when a message with that id is already logged.
    function append(self, message: root.core.Message) -> bool {
        baml.sync.atomic(self, () -> {
            let fresh = self.record([message]).length() > 0;
            if (fresh) {
                self.channel(message.channel_id).push(message);
            }
            fresh
        })
    }

    /// Writes the messages not yet logged to their channel logs and indexes
    /// them. Returns those messages. Leaves the in-memory channels alone.
    function record(self, messages: root.core.Message[]) -> root.core.Message[] {
        baml.sync.atomic(self, () -> {
            let fresh = messages.filter((m) -> { self.add_doc(m) });
            let lines: map<string, string[]> = {};
            for (let m in fresh) {
                lines.get_or_insert(m.channel_id, []).push(
                    baml.json.stringify(m),
                );
            }
            ensure_dir(baml.path.join([self.home.root, "log"]));
            for (let channel_id in lines.keys()) {
                append_lines(self.home.log_file(channel_id), lines.get(channel_id) ?? []);
            }
            fresh
        })
    }

    /// Replaces a channel's messages and its log, which is rewritten whole.
    function rewrite(self, channel_id: string, messages: root.core.Message[]) -> void {
        self.channels.set(channel_id, messages);
        baml.fs.write_atomic(
            self.home.log_file(channel_id),
            messages
                .map((m) -> { `${baml.json.stringify(m)}\n` })
                .join("")
                .to_utf8(),
        );
    }

    /// Removes messages Discord deleted from the channel log, the index, the
    /// stored vectors and the files saved with them. Ids the log does not
    /// hold are ignored. Returns the messages removed.
    function forget(self, channel_id: string, ids: string[]) -> root.core.Message[] {
        baml.sync.atomic(self, () -> {
            let all = self.channels.get(channel_id) ?? return [];
            let gone = all.filter((m) -> { ids.includes(m.id) });
            if (!gone) {
                return [];
            }
            let keys = gone.map((m) -> {
                let key = doc_key(m);
                let slot = self.keys.get(key);
                if (slot != null) {
                    // The slot stays so ranker positions hold; its text goes.
                    self.docs[slot] = root.core.Message {
                        ...m,
                        text: "",
                        attachments: [],
                    };
                }
                self.keys.delete(key);
                baml.json.stringify(key)
            });
            self.pending = self.pending.filter((d) -> { self.live(d) });
            self.rewrite(channel_id, all.filter((m) -> { !ids.includes(m.id) }));
            let rows = file_lines(self.vector_file());
            let kept = rows.filter((row) -> { !keys.some((key) -> { row.includes(key) }) });
            if (kept.length() < rows.length()) {
                baml.fs.write_atomic(
                    self.vector_file(),
                    kept.map((row) -> { `${row}\n` }).join("").to_utf8(),
                );
            }
            for (let a in gone.flat_map((m) -> { m.attachments })) {
                let path = a.path ?? continue;
                if (baml.fs.exists(path)) {
                    baml.fs.remove(path);
                }
            }
            gone
        })
    }

    /// Records that Discord lists `channel_ids` in the guild `guild_id`.
    function place(self, guild_id: string, channel_ids: string[]) -> void {
        baml.sync.atomic(self, () -> {
            for (let channel_id in channel_ids) {
                self.guilds.set(channel_id, guild_id);
            }
        });
    }

    function channel(self, channel_id: string) -> root.core.Message[] {
        self.channels.get_or_insert(channel_id, [])
    }

    /// A logged message as the model reads it: a mention stored as an id
    /// names its user as last seen, and the rules reword it.
    function read(self, rules: Rewording[], m: root.core.Message) -> root.core.Message {
        let resolved = if (m.text.includes("<@")) {
            let text = MENTION.match_all(m.text).reduce(
                (text, hit) -> {
                    let name = self.names.get(hit.groups.at(1)?.text ?? "") ?? return text;
                    text.replace_all(hit.text, `@${name}`)
                },
                m.text,
            );
            if (text == m.text) {
                m
            } else {
                root.core.Message { ...m, text: text }
            }
        } else {
            m
        };
        reworded(rules, resolved)
    }

    /// The last `n` messages of a channel, oldest first, leaving out any an
    /// omission rule hides: `n` counts messages the model can read.
    function tail(self, channel_id: string, n: int) -> root.core.Message[] {
        if (n <= 0) {
            return [];
        }
        let all = self.channel(channel_id);
        let rules = self.rewordings();
        let omissions = self.omissions();
        let picked: root.core.Message[] = [];
        let i = all.length() - 1;
        while (i >= 0 && picked.length() < n) {
            let m = all[i];
            if (!hidden(omissions, m)) {
                picked.push(self.read(rules, m));
            }
            i -= 1;
        }
        picked.reverse()
    }

    /// The messages logged after the one with id `after`, oldest first,
    /// leaving out any an omission rule hides. All of them when `after` is
    /// null or no longer in the log.
    function after(self, channel_id: string, after: string?) -> root.core.Message[] {
        let all = self.channel(channel_id);
        let at = all.find_index((m) -> { m.id == after }) ?? -1;
        let rules = self.rewordings();
        let omissions = self.omissions();
        all
            .slice(at + 1, all.length())
            .filter((m) -> { !hidden(omissions, m) })
            .map((m) -> { self.read(rules, m) })
    }

    /// The rules file, or none when it is absent. A file that cannot be read
    /// as rules is reported and rewords nothing.
    function rules(self) -> Rule[] throws never {
        self.transforms_cache.raw_rules()
    }

    /// Cached by file mtime, so edits apply on the next turn without steady-state I/O.
    function rewordings(self) -> Rewording[] throws never {
        self.transforms_cache.compiled_rules()
    }

    /// The omission rules file, or none when it is absent. A file that cannot
    /// be read as rules is reported and omits nothing.
    function omit_rules(self) -> OmitRule[] throws never {
        self.omissions_cache.raw_rules()
    }

    /// Cached by file mtime, so edits apply on the next turn without steady-state I/O.
    function omissions(self) -> Omission[] throws never {
        self.omissions_cache.compiled_rules()
    }

    /// Text the model wrote about the past, reworded like its own messages.
    function reword_own(self, text: string, key: string) -> string {
        reword(self.rewordings(), text, key)
    }

    // ---- search ----

    /// The best documents for `query`, best first, within the reach of
    /// `channel_id` (see `reach`). Answers from BM25 alone while the
    /// embeddings endpoint is down. When `strict` is true, vector-only hits
    /// beyond `MAX_RECALL_DISTANCE` are dropped.
    function search(
        self,
        query: string,
        k: int,
        channel_id: string? = null,
        exclude: map<string, bool> = {},
        strict: bool = false,
    ) -> Doc[] {
        // Some embeddings endpoints refuse empty input, which would read as an outage.
        if (!query.trim()) {
            return [];
        }
        let near = self.query_vector(query);
        let rules = self.rewordings();
        baml.sync
            .atomic(self, () -> {
                let keep = self.reach(channel_id, exclude = exclude);
                let lists = [self.bm25.top(query, CANDIDATES, keep)];
                if let q: int[] = near {
                    let max_distance = if (strict) { MAX_RECALL_DISTANCE } else { BITS };
                    lists.push(
                        self.vectors.top(q, CANDIDATES, keep, max_distance = max_distance),
                    );
                }
                let fused: map<int, float> = {};
                for (let list in lists) {
                    let rank = 0;
                    for (let doc in list) {
                        rank += 1;
                        fused.set(doc, (fused.get(doc) ?? 0.0) + 1.0 / (RRF_K + rank));
                    }
                }
                best(
                    fused.keys().map((d) -> {
                        Scored {
                            doc: d,
                            score: fused.get(d) ?? 0.0,
                        }
                    }),
                    k,
                )
                .map((d) -> { self.docs[d] })
            })
            .map((doc) -> Doc {
                match (doc) {
                    let m: root.core.Message => self.read(rules, m),
                    let n: Note => n,
                }
            })
    }

    /// Whether slot `d` still holds a document: one replaced by an import or
    /// deleted on Discord has left `keys`.
    function live(self, d: int) -> bool {
        self.keys.get(doc_key(self.docs[d])) == d
    }

    /// The live documents a search from `channel_id` may return: the notes,
    /// that channel's messages, and those of channels Discord lists in its
    /// guild. A channel whose guild is not known reaches only its own log.
    /// Null reaches every channel. Keys in `exclude` are skipped before ranking.
    function reach(
        self,
        channel_id: string?,
        exclude: map<string, bool> = {},
    ) -> (int) -> bool throws never {
        let guild = self.guilds.get(channel_id ?? "");
        let omissions = self.omissions();
        (d) -> {
            let doc = self.docs[d];
            if (exclude && exclude.has(doc_key(doc))) {
                return false;
            }
            let near = match (doc) {
                let m: root.core.Message => channel_id == null
                    || m.channel_id == channel_id
                    || (guild != null && self.guilds.get(m.channel_id) == guild),
                Note => true,
            };
            near && self.live(d) && !doc_hidden(omissions, doc)
        }
    }

    function query_vector(self, query: string) -> int[]? {
        // During an outage only `embed_pending` asks, once the channel is
        // idle, so a hanging endpoint does not slow every turn.
        if (!self.vectors.owners || self.down) {
            return null;
        }
        let rows = self.try_embed([query], self.embedder.config.query_prefix, QUERY_TIMEOUT);
        rows?.at(0)
    }

    /// Embeds or returns null. A failure is reported once per outage.
    function try_embed(
        self,
        texts: string[],
        prefix: string,
        timeout: baml.time.Duration,
    ) -> int[][]? {
        let rows = self.embedder.embed(texts, prefix, timeout) catch_all (e) {
            _ => {
                if (!self.down) {
                    self.down = true;
                    self.reporter.report(
                        root.core.DiagKind.Memory,
                        "embeddings",
                        `unreachable, searching by keyword only: ${e}`,
                    );
                }
                return null;
            },
        };
        self.down = false;
        rows
    }

    /// Recall hits for the messages that start a turn in one channel: one
    /// short line each. Leaves out those messages and `seen`, the ones the
    /// model reads anyway.
    function recall_for(
        self,
        messages: root.core.Message[],
        seen: root.core.Message[] = [],
    ) -> string[] {
        let base = messages.map((m) -> { m.text }).join("\n");
        let count = substantive_words(base).length();
        let replies = messages.filter_map((m) -> { m.reply_to });
        if (count < MIN_RECALL_WORDS && !replies) {
            return [];
        }
        let extra = recall_context(messages, seen, count, replies);
        if (count < MIN_RECALL_WORDS && !extra) {
            return [];
        }
        let query = if (extra) { `${base}\n${extra}` } else { base };
        self.recall(
            query,
            messages.at(0)?.channel_id,
            messages.concat(seen),
            strict = true,
        )
    }

    /// Hits for `query` within the reach of `channel_id`, one short line
    /// each, leaving out `shown`: a hit the model already reads would only
    /// crowd out one it does not.
    function recall(
        self,
        query: string,
        channel_id: string?,
        shown: root.core.Message[],
        strict: bool = false,
    ) -> string[] {
        let exclude: map<string, bool> = {};
        for (let m in shown) {
            exclude.set(doc_key(m), true);
        }
        self
            .search(
                query,
                self.hits,
                channel_id = channel_id,
                exclude = exclude,
                strict = strict,
            )
            .map((d) -> { render(d, self.zone) })
    }

    /// Embeds every document that has no vector yet, in batches. Stops at the
    /// first failure and leaves the rest queued. Returns how many it embedded.
    function embed_pending(self) -> int {
        let done = 0;
        let omissions = self.omissions();
        let batch = self.take_batch();
        while (batch) {
            // Omitted documents are dropped, not embedded: their text never
            // goes to the embeddings endpoint. A later restart reconsiders
            // them, when the rules are read again from the log.
            let visible = batch.filter((d) -> { !doc_hidden(omissions, self.docs[d]) });
            if (!visible) {
                batch = self.take_batch();
                continue;
            }
            let texts = visible.map((d) -> { doc_text(self.docs[d]) });
            let got = self.try_embed(texts, self.embedder.config.document_prefix, BATCH_TIMEOUT);
            if (!got || got.length() != visible.length()) {
                baml.sync.atomic(self, () -> {
                    self.pending = visible.concat(self.pending);
                });
                return done;
            }
            let rows: int[][] = got;
            baml.sync.atomic(self, () -> {
                let model = self.embedder.config.model;
                let lines = baml.Array.generate(visible.length(), (i) -> {
                    let d = visible[i];
                    // Deleted while it was being embedded: it leaves no row.
                    if (!self.live(d)) {
                        return null;
                    }
                    self.vectors.add(d, rows[i]);
                    baml.json.stringify(VectorRow {
                        key: doc_key(self.docs[d]),
                        model: model,
                        bits: rows[i],
                    })
                });
                ensure_dir(self.home.index_dir());
                append_lines(self.vector_file(), lines.filter_map((line) -> { line }));
            });
            done += visible.length();
            batch = self.take_batch();
        }
        done
    }

    function take_batch(self) -> int[] {
        baml.sync.atomic(self, () -> {
            let batch = self.pending.slice(0, EMBED_BATCH);
            self.pending = self.pending.slice(batch.length(), self.pending.length());
            batch
        })
    }
}

// ---- test fixtures, shared by the tests in this namespace ----

function fake_message(id: string, at: string, author: string, text: string) -> root.core.Message {
    root.core.Message {
        id: id,
        channel_id: "1",
        author_id: author,
        author_name: author,
        is_bot: false,
        is_self: false,
        at: at,
        text: text,
        reply_to: null,
        attachments: [],
    }
}

/// Words the fake model treats as one meaning each; a text lights up 32
/// dimensions per meaning it mentions.
const MEANINGS = [
    ["dog", "puppy", "hound"],
    ["car", "automobile", "vehicle"],
    ["rain", "storm", "weather"],
];

class FakeEmbeddings {
    up: bool,
    inputs: string[],
    requests: int,
}

function fake_vector(text: string) -> float[] {
    let lower = text.to_lower_case();
    baml.Array.generate(BITS, (dim) -> {
        let lit = (MEANINGS.at(dim / 32) ?? []).some((w) -> { lower.includes(w) });
        if (lit) {
            1.0
        } else {
            -1.0
        }
    })
}

/// A local OpenAI-compatible embeddings endpoint. Cancel the token when done.
function serve_fake_embeddings(fake: FakeEmbeddings, token: baml.spawn.CancelToken) -> string {
    let server = baml.http.Server.bind("127.0.0.1:0");
    spawn with token {
        server.serve((req) -> {
            fake.requests += 1;
            if (!fake.up) {
                return baml.http.Response.new(503, {}, "down".to_utf8());
            }
            let request = baml.json.decode<EmbeddingRequest>(req.body) catch_all (e) {
                _ => EmbeddingRequest {
                    model: "",
                    input: [],
                },
            };
            fake.inputs = fake.inputs.concat(request.input);
            let rows = baml.Array.generate(request.input.length(), (i) -> {
                EmbeddingRow {
                    embedding: fake_vector(request.input[i]),
                    index: i,
                }
            });
            let body = baml.json.stringify(EmbeddingReply { data: rows }) catch_all (e) {
                _ => "{}",
            };
            baml.http.Response.new(200, { "content-type": "application/json" }, body.to_utf8())
        })
    };
    `http://${server.addr()}/v1/embeddings`
}

function test_config(url: string) -> root.core.Config {
    let config = root.core.Config.load(root.core.Home {
        root: "example-home",
    });
    config.embeddings.url = url;
    config.embeddings.model = "fake-embedder";
    config.embeddings.query_prefix = "query: ";
    config.embeddings.document_prefix = "doc: ";
    config.limits.recall_hits = 2;
    config
}

function collecting(into: root.core.Diagnostic[]) -> root.core.Reporter {
    root.core.Reporter {
        sink: (d) -> {
            into.push(d);
        },
    }
}

function texts(docs: Doc[]) -> string[] {
    docs.map((d) -> { render(d, "UTC") })
}

test "an appended duplicate id is refused" {
    let home = root.core.temp_home();
    defer {
        baml.fs.remove_dir_all(home.root);
    }
    let config = test_config("http://127.0.0.1:1/v1/embeddings");
    let memory = Memory.open(home, config, collecting([]));
    let first = fake_message("101", "2026-01-01T10:00:00Z", "ann", "first");
    assert.is_true(memory.append(first));
    assert.is_true(
        memory.append(fake_message("102", "2026-01-01T10:01:00Z", "bo", "second")),
    );
    assert.equal(memory.append(first), false);
    assert.equal(file_lines(home.log_file("1")).length(), 2);
    let reopened = Memory.open(home, config, collecting([]));
    assert.equal(reopened.append(first), false);
    assert.equal(reopened.tail("1", 5).map((m) -> { m.id }), ["101", "102"]);
    assert.equal(reopened.after("1", "101").map((m) -> { m.id }), ["102"]);
    assert.equal(reopened.after("1", null).length(), 2)
}

test "a mention logged as an id reads as that user's latest name" {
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
        "101",
        "2026-01-01T10:00:00Z",
        "ann",
        "hi <@222> and <@!222>, also <@333>",
    ));
    memory.append(root.core.Message {
        ...fake_message("102", "2026-01-01T10:01:00Z", "222", "hello"),
        author_name: "bo",
    });
    memory.append(root.core.Message {
        ...fake_message("103", "2026-01-01T10:02:00Z", "222", "renamed"),
        author_name: "Bo B",
    });
    assert.equal(
        memory.tail("1", 3).at(0)?.text,
        "hi @Bo B and @Bo B, also <@333>",
    );
    // The log keeps what Discord sent.
    assert.is_true(
        file_lines(home.log_file("1")).at(0)?.includes("<@222>") ?? false,
    )
}

test "recall finds a seeded message by keyword and by paraphrase" {
    let home = root.core.temp_home();
    let token = baml.spawn.CancelToken.new();
    defer {
        token.cancel();
        baml.fs.remove_dir_all(home.root);
    }
    let fake = FakeEmbeddings {
        up: true,
        inputs: [],
        requests: 0,
    };
    let memory = Memory.open(
        home,
        test_config(serve_fake_embeddings(fake, token)),
        collecting([]),
    );
    memory.append(fake_message(
        "201",
        "2026-01-01T10:00:00Z",
        "ann",
        "the zeppelin tickets are 42 dollars",
    ));
    memory.append(fake_message(
        "202",
        "2026-01-01T10:01:00Z",
        "bo",
        "my car will not start again",
    ));
    memory.append(fake_message(
        "203",
        "2026-01-01T10:02:00Z",
        "cy",
        "lunch was great today 🍕",
    ));
    assert.equal(memory.embed_pending(), 3);
    let asked = fake.requests;
    assert.equal(memory.search(" \n", 3), []);
    assert.equal(fake.requests, asked);
    assert.contains(
        texts(memory.search("Zeppelin", 1)).at(0) ?? "",
        "zeppelin tickets",
    );
    assert.contains(texts(memory.search("🍕", 1)).at(0) ?? "", "lunch");
    let paraphrase = fake_message(
        "204",
        "2026-01-02T09:00:00Z",
        "dee",
        "is the automobile fixed?",
    );
    memory.append(paraphrase);
    let hits = memory.recall_for([paraphrase]);
    // The two texts share no word, so only the embeddings can find it.
    assert.is_true(
        hits.includes("2026-01-01 10:01 UTC bo: my car will not start again"),
    );
    assert.is_true(!hits.some((h) -> { h.includes("automobile") }));
    // A message the model reads in its window anyway is not recalled.
    let window = memory.tail("1", 10);
    assert.equal(memory.recall_for([paraphrase], seen = window), []);
    assert.is_true(fake.inputs.includes("doc: bo: my car will not start again"));
    assert.is_true(fake.inputs.includes("query: is the automobile fixed?"))
}

test "search survives the embeddings endpoint being down" {
    let home = root.core.temp_home();
    let token = baml.spawn.CancelToken.new();
    defer {
        token.cancel();
        baml.fs.remove_dir_all(home.root);
    }
    let fake = FakeEmbeddings {
        up: true,
        inputs: [],
        requests: 0,
    };
    let seen: root.core.Diagnostic[] = [];
    let memory = Memory.open(
        home,
        test_config(serve_fake_embeddings(fake, token)),
        collecting(seen),
    );
    memory.append(fake_message(
        "301",
        "2026-01-01T10:00:00Z",
        "ann",
        "the puppy chewed a shoe",
    ));
    memory.embed_pending();
    fake.up = false;
    assert.is_true(memory.append(fake_message(
        "302",
        "2026-01-01T10:01:00Z",
        "bo",
        "rain all week in the valley",
    )));
    assert.equal(memory.embed_pending(), 0);
    assert.contains(
        texts(memory.search("valley", 1)).at(0) ?? "",
        "rain all week",
    );
    assert.contains(texts(memory.search("puppy shoe", 1)).at(0) ?? "", "chewed");
    assert.equal(seen.map((d) -> { d.kind }), [root.core.DiagKind.Memory]);
    fake.up = true;
    assert.equal(memory.embed_pending(), 1);
    assert.equal(memory.pending, []);
    assert.contains(
        texts(memory.search("storm", 1)).at(0) ?? "",
        "rain all week",
    );
    assert.equal(seen.length(), 1)
}

test "deleting the index directory loses nothing" {
    let home = root.core.temp_home();
    let token = baml.spawn.CancelToken.new();
    defer {
        token.cancel();
        baml.fs.remove_dir_all(home.root);
    }
    let fake = FakeEmbeddings {
        up: true,
        inputs: [],
        requests: 0,
    };
    let config = test_config(serve_fake_embeddings(fake, token));
    let memory = Memory.open(home, config, collecting([]));
    memory.append(fake_message(
        "401",
        "2026-01-01T10:00:00Z",
        "ann",
        "the hound howled at noon",
    ));
    memory.remember("The quartz lamp is in the attic.");
    assert.equal(memory.embed_pending(), 2);
    let before = fake.requests;
    assert.equal(Memory.open(home, config, collecting([])).embed_pending(), 0);
    assert.equal(fake.requests, before);
    baml.fs.remove_dir_all(home.index_dir());
    let rebuilt = Memory.open(home, config, collecting([]));
    assert.contains(texts(rebuilt.search("quartz", 1)).at(0) ?? "", "attic");
    assert.contains(texts(rebuilt.search("howled", 1)).at(0) ?? "", "hound");
    assert.equal(rebuilt.embed_pending(), 2);
    assert.contains(texts(rebuilt.search("dog", 1)).at(0) ?? "", "hound")
}

test "an omission rule hides the bot's own past from tail, after and search, and removing it restores it" {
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
    let bad = "[Memory] embeddings: unreachable, searching by keyword only: down";
    memory.append(root.core.Message {
        ...fake_message("501", "2026-01-01T10:00:00Z", "self", bad),
        is_bot: true,
        is_self: true,
    });
    // A person quoting the same words is not the bot speaking, so it stays.
    memory.append(fake_message("502", "2026-01-01T10:01:00Z", "ann", bad));
    memory.append(root.core.Message {
        ...fake_message(
            "503",
            "2026-01-01T10:02:00Z",
            "self",
            "the zeppelin tickets are 42 dollars",
        ),
        is_bot: true,
        is_self: true,
    });
    baml.fs.write(
        home.omissions_file(),
        baml.json.stringify([
            OmitRule {
                pattern: "^\\[Memory\\] ",
                everyone: false,
            },
        ]),
    );
    assert.equal(memory.tail("1", 10).map((m) -> { m.id }), ["502", "503"]);
    assert.equal(memory.after("1", "501").map((m) -> { m.id }), [
        "502",
        "503",
    ]);
    let hits = texts(memory.search("unreachable", 5));
    assert.equal(hits.length(), 1);
    assert.contains(hits.at(0) ?? "", "ann:");
    assert.contains(
        texts(memory.search("zeppelin", 5)).at(0) ?? "",
        "zeppelin tickets",
    );
    // The log itself is untouched.
    assert.equal(file_lines(home.log_file("1")).length(), 3);
    assert.contains(baml.fs.read(home.log_file("1")), "embeddings: unreachable");
    baml.fs.remove(home.omissions_file());
    assert.equal(memory.tail("1", 10).map((m) -> { m.id }), [
        "501",
        "502",
        "503",
    ]);
    // A file that cannot be read as rules omits nothing and is reported.
    baml.fs.write(home.omissions_file(), "not json");
    assert.equal(memory.tail("1", 10).map((m) -> { m.id }), [
        "501",
        "502",
        "503",
    ]);
    assert.is_true(seen.some((d) -> { d.where == "omissions.json" }))
}

test "an omitted message is never sent to the embeddings endpoint" {
    let home = root.core.temp_home();
    let token = baml.spawn.CancelToken.new();
    defer {
        token.cancel();
        baml.fs.remove_dir_all(home.root);
    }
    let fake = FakeEmbeddings {
        up: true,
        inputs: [],
        requests: 0,
    };
    let memory = Memory.open(
        home,
        test_config(serve_fake_embeddings(fake, token)),
        collecting([]),
    );
    baml.fs.write(
        home.omissions_file(),
        baml.json.stringify([
            OmitRule {
                pattern: "^\\[Memory\\] ",
                everyone: false,
            },
        ]),
    );
    memory.append(root.core.Message {
        ...fake_message(
            "601",
            "2026-01-01T10:00:00Z",
            "self",
            "[Memory] the zeppelin exploded",
        ),
        is_bot: true,
        is_self: true,
    });
    memory.append(fake_message(
        "602",
        "2026-01-01T10:01:00Z",
        "ann",
        "the zeppelin tickets are 42 dollars",
    ));
    assert.equal(memory.embed_pending(), 1);
    assert.is_true(!fake.inputs.some((text) -> { text.includes("exploded") }));
    assert.is_true(
        fake.inputs.some((text) -> { text.includes("zeppelin tickets") }),
    )
}

test "recall finds older matches even when more than 50 shown messages match" {
    let home = root.core.temp_home();
    let token = baml.spawn.CancelToken.new();
    defer {
        token.cancel();
        baml.fs.remove_dir_all(home.root);
    }
    let fake = FakeEmbeddings {
        up: true,
        inputs: [],
        requests: 0,
    };
    let memory = Memory.open(
        home,
        test_config(serve_fake_embeddings(fake, token)),
        collecting([]),
    );
    memory.append(fake_message(
        "1",
        "2025-01-01T10:00:00Z",
        "ann",
        "the ancient dog dragon guards the emerald",
    ));
    let i = 0;
    while (i < 60) {
        let sec = `${100 + i}`.slice(1, 3);
        memory.append(fake_message(
            `${100 + i}`,
            `2026-01-01T10:00:${sec}Z`,
            "bo",
            `recent dog dragon chatter ${i}`,
        ));
        i += 1;
    }
    assert.equal(memory.embed_pending(), 61);
    let shown = memory.tail("1", 60);
    // BM25 + vector hit survives 60 newer matching messages in `shown`.
    let kw_hits = memory.recall("dragon", "1", shown);
    assert.is_true(kw_hits.some((h) -> { h.includes("guards the emerald") }));
    assert.is_true(!kw_hits.some((h) -> { h.includes("chatter") }));
    // Vector-only paraphrase ("puppy" -> "dog") also survives 60 newer shown matches.
    let vec_hits = memory.recall("puppy", "1", shown);
    assert.is_true(vec_hits.some((h) -> { h.includes("guards the emerald") }));
    assert.is_true(!vec_hits.some((h) -> { h.includes("chatter") }))
}

test "auto-recall gates phatic messages and enriches replies and short follow-ups" {
    let home = root.core.temp_home();
    let token = baml.spawn.CancelToken.new();
    defer {
        token.cancel();
        baml.fs.remove_dir_all(home.root);
    }
    let fake = FakeEmbeddings {
        up: true,
        inputs: [],
        requests: 0,
    };
    let memory = Memory.open(
        home,
        test_config(serve_fake_embeddings(fake, token)),
        collecting([]),
    );
    memory.append(fake_message(
        "10",
        "2025-01-01T10:00:00Z",
        "ann",
        "the zeppelin hangar is beneath mount vesuvius",
    ));
    memory.append(fake_message(
        "11",
        "2025-01-01T10:01:00Z",
        "bo",
        "captain marlow lost the brass compass in lisbon",
    ));
    let recent_a = fake_message(
        "20",
        "2026-01-01T10:00:00Z",
        "ann",
        "we should check the zeppelin hangar tonight",
    );
    let bot_a = root.core.Message {
        ...fake_message("21", "2026-01-01T10:01:00Z", "self", "sure thing"),
        is_bot: true,
        is_self: true,
    };
    let recent_b = fake_message(
        "22",
        "2026-01-01T10:02:00Z",
        "bo",
        "remember captain marlow from last spring?",
    );
    let bot_b = root.core.Message {
        ...fake_message("23", "2026-01-01T10:03:00Z", "self", "yeah I do"),
        is_bot: true,
        is_self: true,
    };
    for (let m in [recent_a, bot_a, recent_b, bot_b]) {
        memory.append(m);
    }
    assert.equal(memory.embed_pending(), 6);
    let before = fake.requests;
    // Phatic messages (< 3 non-mention words, no reply_to) skip auto-recall completely.
    let phatic = fake_message(
        "24",
        "2026-01-01T10:04:00Z",
        "ann",
        "@bennie <@999> nice one",
    );
    assert.equal(
        memory.recall_for([phatic], seen = [recent_a, bot_a, recent_b, bot_b, phatic]),
        [],
    );
    assert.equal(fake.requests, before);
    // A short reply referencing a message in `seen` pulls in the replied-to text.
    let reply = root.core.Message {
        ...fake_message("25", "2026-01-01T10:05:00Z", "ann", "where?"),
        reply_to: "20",
    };
    let reply_hits = memory.recall_for([reply], seen = [recent_a, bot_a, recent_b, bot_b, reply]);
    assert.is_true(reply_hits.some((h) -> { h.includes("mount vesuvius") }));
    // A short follow-up (< 6 words, no reply_to) pulls the last non-self message in `seen`,
    // skipping both the incoming message and the bot's own reply.
    let followup = fake_message(
        "26",
        "2026-01-01T10:06:00Z",
        "bo",
        "where was he coming from?",
    );
    let followup_hits = memory.recall_for([followup], seen = [
        recent_a,
        bot_a,
        recent_b,
        bot_b,
        followup,
    ]);
    assert.is_true(
        followup_hits.some((h) -> { h.includes("brass compass in lisbon") }),
    )
}

/// Serves fixed 512-dim vectors chosen per keyword so Hamming distances are exact.
function serve_distance_embeddings(token: baml.spawn.CancelToken) -> string {
    let ones = (count: int) -> float[] {
        baml.Array.generate(BITS, (i) -> {
            if (i < count) {
                1.0
            } else {
                -1.0
            }
        })
    };
    let server = baml.http.Server.bind("127.0.0.1:0");
    spawn with token {
        server.serve((req) -> {
            let request = baml.json.decode<EmbeddingRequest>(req.body) catch_all (e) {
                _ => EmbeddingRequest {
                    model: "",
                    input: [],
                },
            };
            let rows = baml.Array.generate(request.input.length(), (i) -> {
                let t = request.input[i];
                let vec = if (t.includes("query:")) {
                    ones(BITS)
                } else if (t.includes("greenhouse")) {
                    // Hamming distance 152 from all-ones (within MAX_RECALL_DISTANCE = 185).
                    ones(BITS - 152)
                } else if (t.includes("cosmic")) {
                    // Hamming distance 256 from all-ones (beyond MAX_RECALL_DISTANCE).
                    ones(BITS - 256)
                } else {
                    // Hamming distance 512 from all-ones (opposite vector, BM25-only match).
                    ones(0)
                };
                EmbeddingRow {
                    embedding: vec,
                    index: i,
                }
            });
            let body = baml.json.stringify(EmbeddingReply { data: rows }) catch_all (e) {
                _ => "{}",
            };
            baml.http.Response.new(200, { "content-type": "application/json" }, body.to_utf8())
        })
    };
    `http://${server.addr()}/v1/embeddings`
}

test "auto-recall drops unrelated vectors while keeping close vectors, BM25 hits, and explicit recall" {
    let home = root.core.temp_home();
    let token = baml.spawn.CancelToken.new();
    defer {
        token.cancel();
        baml.fs.remove_dir_all(home.root);
    }
    let memory = Memory.open(
        home,
        test_config(serve_distance_embeddings(token)),
        collecting([]),
    );
    memory.append(fake_message(
        "1",
        "2025-01-01T10:00:00Z",
        "ann",
        "unrelated cosmic static",
    ));
    assert.equal(memory.embed_pending(), 1);
    let ask = fake_message(
        "10",
        "2026-01-01T10:00:00Z",
        "bo",
        "what happened to the orchid?",
    );
    // Strict auto-recall drops the distance-256 vector-only neighbor.
    assert.equal(memory.recall_for([ask]), []);
    // Explicit recall (strict = false) still returns nearest neighbors.
    assert.is_true(
        memory.recall(ask.text, "1", []).some((h) -> {
            h.includes("cosmic static")
        }),
    );
    // Add a close vector-only doc (distance 152) and a far BM25 match (distance 512).
    memory.append(fake_message(
        "2",
        "2025-01-01T10:01:00Z",
        "ann",
        "botanical greenhouse bloom",
    ));
    memory.append(
        fake_message("3", "2025-01-01T10:02:00Z", "ann", "far away orchid story"),
    );
    assert.equal(memory.embed_pending(), 2);
    let hits = memory.recall_for([ask]);
    assert.is_true(hits.some((h) -> { h.includes("greenhouse bloom") }));
    assert.is_true(hits.some((h) -> { h.includes("orchid story") }));
    assert.is_true(!hits.some((h) -> { h.includes("cosmic static") }))
}

test "note hits carry their file path and allow longer text than messages" {
    let long_body = baml.Array.generate(120, (i) -> { `word${i}` }).join(" ");
    let note = Note {
        day: "2026-04-01",
        n: 0,
        heading: "## 14:30 UTC",
        text: `${long_body} TAILMARKER`,
    };
    let rendered_note = render(note, "UTC");
    assert.is_true(rendered_note.starts_with("notes/2026-04-01.md 14:30 UTC: "));
    assert.is_true(rendered_note.length() > HIT_CHARS);
    assert.is_true(rendered_note.length() <= NOTE_HIT_CHARS);
    assert.contains(rendered_note, "TAILMARKER");
    let huge_note = Note {
        ...note,
        text: baml.Array.generate(300, (i) -> { `section${i}` }).join(" "),
    };
    assert.equal(render(huge_note, "UTC").length(), NOTE_HIT_CHARS);
    let long_msg = fake_message("1", "2026-04-01T14:30:00Z", "ann", long_body);
    assert.equal(render(long_msg, "UTC").length(), HIT_CHARS)
}

test "rule caches avoid steady-state reads and refresh on edit or delete" {
    let home = root.core.temp_home();
    defer {
        baml.fs.remove_dir_all(home.root);
    }
    let memory = Memory.open(
        home,
        test_config("http://127.0.0.1:1/v1/embeddings"),
        collecting([]),
    );
    memory.append(root.core.Message {
        ...fake_message("1", "2026-01-01T10:00:00Z", "self", "gonna skip this"),
        is_bot: true,
        is_self: true,
    });
    // Absent files do zero reads.
    assert.equal(memory.tail("1", 5).at(0)?.text, "gonna skip this");
    assert.equal(memory.transforms_cache.loads, 0);
    assert.equal(memory.omissions_cache.loads, 0);
    // Writing rules loads once; repeated steady-state turns do zero extra reads.
    baml.fs.write(
        home.transforms_file(),
        baml.json.stringify([
            Rule {
                pattern: "gonna",
                choices: [
                    Choice {
                        text: "going to",
                        weight: 1,
                    },
                ],
                everyone: false,
            },
        ]),
    );
    assert.equal(memory.tail("1", 5).at(0)?.text, "going to skip this");
    assert.equal(memory.tail("1", 5).at(0)?.text, "going to skip this");
    assert.equal(memory.rules().length(), 1);
    assert.equal(memory.transforms_cache.loads, 1);
    // Editing the file on disk invalidates the cache and applies immediately.
    baml.sys.sleep(baml.time.Duration.from_milliseconds(5));
    baml.fs.write(
        home.transforms_file(),
        baml.json.stringify([
            Rule {
                pattern: "gonna",
                choices: [
                    Choice {
                        text: "about to",
                        weight: 1,
                    },
                ],
                everyone: false,
            },
        ]),
    );
    assert.equal(memory.tail("1", 5).at(0)?.text, "about to skip this");
    assert.equal(memory.transforms_cache.loads, 2);
    assert.equal(memory.tail("1", 5).at(0)?.text, "about to skip this");
    assert.equal(memory.transforms_cache.loads, 2);
    // Deleting the file clears rules without re-reading disk.
    baml.fs.remove(home.transforms_file());
    assert.equal(memory.tail("1", 5).at(0)?.text, "gonna skip this");
    assert.equal(memory.rules(), []);
    assert.equal(memory.transforms_cache.loads, 2)
}

test "tail walks backwards to collect n visible messages in chronological order" {
    let home = root.core.temp_home();
    defer {
        baml.fs.remove_dir_all(home.root);
    }
    let memory = Memory.open(
        home,
        test_config("http://127.0.0.1:1/v1/embeddings"),
        collecting([]),
    );
    baml.fs.write(
        home.omissions_file(),
        baml.json.stringify([
            OmitRule {
                pattern: "HIDE",
                everyone: true,
            },
        ]),
    );
    let rows = [
        ("1", "keep one"),
        ("2", "HIDE a"),
        ("3", "keep two"),
        ("4", "keep three"),
        ("5", "HIDE b"),
        ("6", "keep four"),
        ("7", "HIDE c"),
    ];
    for (let row in rows) {
        memory.append(
            fake_message(row.0, `2026-01-01T10:00:0${row.0}Z`, "ann", row.1),
        );
    }
    assert.equal(memory.tail("1", 0), []);
    assert.equal(memory.tail("1", 2).map((m) -> { m.id }), ["4", "6"]);
    assert.equal(memory.tail("1", 10).map((m) -> { m.id }), [
        "1",
        "3",
        "4",
        "6",
    ])
}
