// Image, music, and voice. Music and voice are background jobs whose finished
// file goes to `Turn.on_media`. Image runs inline in the turn with up to
// `IMAGE_ATTEMPTS` tries so the model learns of a failure or filter rejection
// and can try rephrased variations before replying to the channel.
//
// The job machine, one per (origin, kind):
//
//   NoJob             --Requested--> Started{1}          (run attempt 1)
//   Retrying{n}       --Requested--> Started{n + 1}      (run next attempt)
//   other             --Requested--> same                (refuse)
//   Started{n}        --Done-------> Done                (keep / hand the file over)
//   Started{n} (n<m)  --Failed-----> Retrying{n}         (report; another try allowed)
//   Started{n} (n>=m) --Failed-----> Failed              (report; no more tries)
//
// The origin is the message being answered, or the heartbeat turn.

const MEDIA_TIMEOUT = baml.time.Duration.from_seconds(300);
const IMAGE_ATTEMPTS = 3;
const MUSIC_ATTEMPTS = 3;
const MUSIC_BACKOFF_MS = 500;
const MINIMAX_SENSITIVE_CODES = [1026, 1027];

/// A finished media job, for the caller to caption and post.
class MediaDone {
    channel_id: string,
    /// The message being answered. Null for a job from a heartbeat turn.
    message_id: string?,
    prompt: string,
    media: root.core.Media,
}

class NoJob {}

class Started {
    attempts: int,
}

class Retrying {
    attempts: int,
}

class Done {
    media: root.core.Media,
}

class Failed {
    detail: string,
}

type JobState = NoJob | Started | Retrying | Done | Failed;

class Requested {}

/// A worker finishes with `Done` or `Failed`.
type JobEvent = Requested | Done | Failed;

class JobStep {
    state: JobState,
    /// The I/O to do now: `Started` runs the work, `Done` hands the file over,
    /// `Failed` reports it. Null refuses a request or ignores a late outcome.
    act: Started | Done | Failed | null,
}

function job_step(state: JobState, event: JobEvent, max_attempts: int = 1) -> JobStep {
    match (event) {
        Requested => match (state) {
            NoJob => JobStep {
                state: Started { attempts: 1 },
                act: Started { attempts: 1 },
            },
            Retrying { attempts: let n } => JobStep {
                state: Started { attempts: n + 1 },
                act: Started { attempts: n + 1 },
            },
            _ => JobStep {
                state: state,
                act: null,
            },
        },
        let done: Done => match (state) {
            Started => JobStep {
                state: done,
                act: done,
            },
            _ => JobStep {
                state: state,
                act: null,
            },
        },
        let failed: Failed => match (state) {
            Started { attempts: let n } if n < max_attempts => JobStep {
                state: Retrying { attempts: n },
                act: failed,
            },
            Started => JobStep {
                state: failed,
                act: failed,
            },
            _ => JobStep {
                state: state,
                act: null,
            },
        },
    }
}

/// Every media job of the process, by origin and kind.
class Jobs {
    states: map<string, JobState>,
    running: baml.future.Future<null, never>[],

    function new() -> Self {
        Jobs {
            states: {},
            running: [],
        }
    }

    function step(self, key: string, event: JobEvent, max_attempts: int = 1) -> JobStep {
        // Tool calls run in parallel; two requests must not both start.
        baml.sync.atomic(self, () -> {
            let step = job_step(
                self.states.get(key) ?? NoJob {},
                event,
                max_attempts = max_attempts,
            );
            self.states.set(key, step.state);
            step
        })
    }

    /// The finished image for `origin`, if one was generated in this turn.
    function image_for(self, origin: string) -> root.core.Media? {
        baml.sync.atomic(self, () -> {
            match (self.states.get(`${origin}-image`)) {
                let done: Done => done.media,
                _ => null,
            }
        })
    }

    /// Keeps only jobs still going, so shutdown waits for nothing finished.
    function track(self, job: baml.future.Future<null, never>) -> void {
        // Two tool calls of one turn may start jobs at once.
        baml.sync.atomic(self, () -> {
            self.running = self.running.filter((j) -> { !j.is_settled() });
            self.running.push(job);
        })
    }

    /// True when the turn answering `origin` sent a voice message, or may
    /// still: waits up to `limit` for its voice job to end. False when it
    /// asked for none or the job failed.
    function voiced(self, origin: string, limit: baml.time.Duration) -> bool {
        let key = `${origin}-voice`;
        let started = baml.time.Instant.now();
        while (
            self.states.get(key) is Started
                && started.elapsed().to_milliseconds() < limit.to_milliseconds()
        ) {
            baml.sys.sleep(baml.time.Duration.from_milliseconds(50));
        }
        let state = self.states.get(key);
        state != null && !(state is Failed)
    }

    /// `messages` as the model reads them: one whose media job failed says so,
    /// without the error, so the bot knows if asked. Forgotten on restart.
    function noted(self, messages: root.core.Message[]) -> root.core.Message[] {
        messages.map((m) -> {
            let notes = ["image", "music", "voice"]
                .filter((kind) -> {
                    let state = self.states.get(`${m.id}-${kind}`);
                    state is Failed || state is Retrying
                })
                .map((kind) -> {
                    `[the ${kind} job for this message did not come out]`
                });
            if (!notes) {
                return m;
            }
            root.core.Message {
                ...m,
                text: [m.text].concat(notes).filter((t) -> { t != "" }).join(" "),
            }
        })
    }

    /// Waits for every job started so far, for shutdown and tests.
    function wait(self) -> void {
        await baml.future.all_settled(self.running);
    }
}

/// `image`, `music`, and `voice`. A heartbeat turn names the channel; a normal
/// turn uses its own.
function media_tools(turn: Turn) -> ai.tools.Tool[]
    throws baml.errors.InvalidArgument | baml.errors.Unsupported | baml.json.DecodeError
{
    // Heartbeats are hours apart, so a timestamp names one uniquely.
    let origin = turn.message?.id ?? `beat-${baml.time.Instant.now().to_timestamp_milliseconds()}`;
    let image = (channel: string, prompt: string) -> string {
        run_image(turn, origin, channel, prompt)
    };
    let music = (channel: string, prompt: string, lyrics: string) -> string {
        start_job(turn, origin, channel, "music", prompt, (stem) -> {
            make_music(turn, prompt, lyrics, stem)
        })
    };
    let voice = (channel: string, text: string) -> string {
        start_job(turn, origin, channel, "voice", text, (stem) -> {
            make_voice(turn, text, stem)
        })
    };
    let image_about = "Generates an image from a prompt and waits for it to finish, up to 3 attempts per message. If an attempt fails or is rejected, try a rephrased variation (up to 3 total) before replying to the channel. When it succeeds, the image is attached to your final reply (reply NO_REPLY to post it bare). Do not announce it ahead of time. Only this tool makes an image; naming a file in your reply attaches nothing.";
    let image_beat_about = "Generates an image from a prompt and waits for it to finish, up to 3 attempts. If an attempt fails or is rejected, try a rephrased variation (up to 3 total). When it succeeds, it is posted to the channel you name. Give the id of the channel to post in.";
    let music_about = "Starts generating a song from a prompt and lyrics, once per message; pass empty lyrics for none. It takes minutes, is posted on its own when ready, and needs no announcement; say something about it only when the moment calls for it.";
    let voice_about = "Speaks the text as a voice message, once per message. The voice message is the whole reply: nothing written is posted with it.";
    if let message: root.core.Message = turn.message {
        let here = message.channel_id;
        return [
            ai.tools.tool(
                (prompt: string) -> string { image(here, prompt) },
                name = "image",
                description = image_about,
            ),
            ai.tools.tool(
                (prompt: string, lyrics: string) -> string { music(here, prompt, lyrics) },
                name = "music",
                description = music_about,
            ),
            ai.tools.tool(
                (text: string) -> string { voice(here, text) },
                name = "voice",
                description = voice_about,
            ),
        ];
    }
    let in_channel = " Give the id of the channel to post in.";
    [
        ai.tools.tool(image, name = "image", description = image_beat_about),
        ai.tools.tool(
            music,
            name = "music",
            description = music_about + in_channel,
        ),
        ai.tools.tool(
            voice,
            name = "voice",
            description = voice_about + in_channel,
        ),
    ]
}

/// Runs an image attempt inline so the model learns whether it worked and can
/// try rephrased variations (up to `IMAGE_ATTEMPTS`) before replying to the
/// channel. On a normal turn the finished file rides on the turn's reply; on a
/// heartbeat turn (which discards final text) it is posted through `on_media`.
function run_image(turn: Turn, origin: string, channel: string, prompt: string) -> string {
    if (!turn.configured(channel)) {
        return refuse_channel(turn, "image", channel);
    }
    let key = `${origin}-image`;
    let start = turn.jobs.step(key, Requested {}, max_attempts = IMAGE_ATTEMPTS);
    let attempt = match (start.act) {
        Started { attempts: let n } => n,
        _ => {
            return match (start.state) {
                Done => "refused: image already generated for this message",
                Failed => "refused: no image attempts left for this message",
                _ => "refused: image attempt already running",
            };
        },
    };
    let stem = baml.path.join([turn.home.media_dir(), key]);
    let rejected = [false];
    let outcome: Done | Failed = Done {
        media: make_image(turn, prompt, stem),
    } catch (e) {
        ContentRejected => {
            rejected[0] = true;
            Failed { detail: `${e}` }
        },
    } catch_all (e) {
        _ => Failed { detail: `${e}` },
    };
    match (turn.jobs.step(key, outcome, max_attempts = IMAGE_ATTEMPTS).act) {
        let done: Done => {
            if (turn.message == null) {
                (turn.on_media)(MediaDone {
                    channel_id: channel,
                    message_id: null,
                    prompt: prompt,
                    media: done.media,
                });
                "image generated and posted"
            } else {
                "image ready; it will be posted with your final reply (reply NO_REPLY to post it bare)"
            }
        },
        let failed: Failed => {
            turn.reporter.report(root.core.DiagKind.Media, "image", failed.detail);
            let reason = if (rejected[0]) {
                "image prompt rejected by the generator"
            } else {
                "image generation failed"
            };
            let left = IMAGE_ATTEMPTS - attempt;
            if (left > 0) {
                `${reason} (attempt ${attempt} of ${IMAGE_ATTEMPTS}, ${left} left); try a rephrased variation before replying to the channel`
            } else {
                `${reason} (${IMAGE_ATTEMPTS} of ${IMAGE_ATTEMPTS} attempts failed); no image attempts left for this message, reply to the channel in your own voice`
            }
        },
        _ => "image failed",
    }
}

/// Starts `work` in the background unless this origin already has a job of
/// this kind. `work` gets a path without extension and returns the file.
function start_job(
    turn: Turn,
    origin: string,
    channel: string,
    name: string,
    prompt: string,
    work: (string) -> root.core.Media throws unknown,
) -> string {
    if (!turn.configured(channel)) {
        return refuse_channel(turn, name, channel);
    }
    let key = `${origin}-${name}`;
    if (!(turn.jobs.step(key, Requested {}).act is Started)) {
        return `refused: ${name} job already started`;
    }
    let job = spawn with baml.spawn.Root.new() {
        let outcome: Done | Failed = Done {
            media: work(baml.path.join([turn.home.media_dir(), key])),
        } catch_all (e) {
            _ => Failed { detail: `${e}` },
        };
        match (turn.jobs.step(key, outcome).act) {
            let done: Done => (turn.on_media)(MediaDone {
                channel_id: channel,
                message_id: turn.message?.id,
                prompt: prompt,
                media: done.media,
            }),
            let failed: Failed =>
                turn.reporter.report(root.core.DiagKind.Media, name, failed.detail),
            _ => {},
        }
        null
    };
    turn.jobs.track(job);
    `${name} started; it will be posted when ready`
}

function save(
    stem: string,
    ext: string,
    kind: root.core.MediaKind,
    bytes: uint8array,
) -> root.core.Media {
    let path = `${stem}.${ext}`;
    baml.fs.mkdir(baml.path.parent(path) ?? ".", baml.fs.MkdirOptions {
        recursive: true,
    });
    baml.fs.write_bytes(path, bytes);
    root.core.Media {
        kind: kind,
        path: path,
    }
}

// MiniMax wraps every reply in `base_resp`; a nonzero code is a failure even
// with HTTP 200.
class MinimaxStatus {
    status_code: int?,
    status_msg: string?,
}

class MinimaxReply<T> {
    data: T?,
    base_resp: MinimaxStatus?,
}

class ImageData {
    image_base64: string[]?,
}

class SpeechData {
    /// Hex-encoded audio.
    audio: string?,
}

/// A provider content-filter rejection whose detail stays in a Diagnostic.
class ContentRejected {
    detail: string,

    implements baml.ToString {
        function to_string(self) -> string {
            self.detail
        }
    }
}

/// POSTs to a MiniMax route and returns the reply's `data`.
function minimax<T>(turn: Turn, route: string, body: map<string, baml.json.json>) -> T {
    let media = turn.config.media;
    let reply = baml.json.decode<MinimaxReply<T>>(post_json(
        `${media.minimax_base_url}/${route}`,
        { "authorization": `Bearer ${secret(media.minimax_key_env)}` },
        baml.json.stringify(body),
        TOOL_TIMEOUT,
    ));
    let code = reply.base_resp?.status_code ?? 0;
    if (code != 0) {
        let detail = `MiniMax status ${code}: ${reply.base_resp?.status_msg ?? ""}`;
        if (MINIMAX_SENSITIVE_CODES.includes(code)) {
            throw ContentRejected { detail: detail };
        }
        throw ToolFailure { detail: detail };
    }
    reply.data
        ?? throw ToolFailure {
            detail: `MiniMax ${route} returned no data`,
        }
}

class GeneratedImage {
    b64_json: string?,
}

class ImagesReply {
    data: GeneratedImage[]?,
}

/// Each `images` model in order, then MiniMax. A model that fails is
/// reported and skipped, so a later success never hides it.
function make_image(turn: Turn, prompt: string, stem: string) -> root.core.Media {
    let api = turn.config.media.images;
    if (api) {
        for (let model in api.models) {
            let encoded = openai_image(api, model, prompt) catch_all (e) {
                _ => {
                    turn.reporter
                        .report(root.core.DiagKind.Media, "image", `${model} skipped: ${e}`);
                    null
                },
            };
            if (encoded) {
                return save_image(stem, encoded);
            }
        }
    }
    save_image(stem, minimax_image_b64(turn, prompt))
}

function openai_image(api: root.core.ImageApi, model: string, prompt: string) -> string {
    let reply = baml.json.decode<ImagesReply>(post_json(
        `${api.base_url}/images/generations`,
        { "authorization": `Bearer ${secret(api.key_env)}` },
        baml.json.stringify({
            "model": baml.json.from(model),
            "prompt": baml.json.from(prompt),
            "n": baml.json.from(1),
        }),
        TOOL_TIMEOUT,
    ));
    reply.data?.at(0)?.b64_json
        ?? throw ToolFailure {
            detail: "reply had no image",
        }
}

function minimax_image_b64(turn: Turn, prompt: string) -> string {
    let data = minimax<ImageData>(turn, "image_generation", {
        "model": baml.json.from(turn.config.media.image_model),
        "prompt": baml.json.from(prompt),
        "response_format": baml.json.from("base64"),
        "n": baml.json.from(1),
    });
    data.image_base64?.at(0)
        ?? throw ToolFailure {
            detail: "MiniMax returned no image",
        }
}

// Discord picks the preview from the file name, and providers differ: some
// send JPEG, some WebP, some PNG. Matched on the base64 of each magic number.
function save_image(stem: string, encoded: string) -> root.core.Media {
    let ext = if (encoded.starts_with("/9j/")) {
        "jpg"
    } else if (encoded.starts_with("UklGR")) {
        "webp"
    } else {
        "png"
    };
    save(
        stem,
        ext,
        root.core.MediaKind.Image,
        uint8array.from_base64(encoded),
    )
}

function make_voice(turn: Turn, text: string, stem: string) -> root.core.Media {
    let media = turn.config.media;
    let data = minimax<SpeechData>(turn, "t2a_v2", {
        "model": baml.json.from(media.voice_model),
        "text": baml.json.from(spoken(turn.home, text)),
        "stream": baml.json.from(false),
        "output_format": baml.json.from("hex"),
        "voice_setting": baml.json.from({ "voice_id": media.voice_id }),
        "audio_setting": baml.json.from({ "format": "mp3" }),
    });
    let audio = uint8array.from_hex(
        data.audio
            ?? throw ToolFailure {
                detail: "MiniMax returned no audio",
            },
    );
    let path = `${stem}.ogg`;
    baml.fs.mkdir(turn.home.media_dir(), baml.fs.MkdirOptions {
        recursive: true,
    });
    // Discord voice messages are OGG/Opus.
    let out = baml.sys.run(
        "ffmpeg",
        args = [
            "-y",
            "-loglevel",
            "error",
            "-i",
            "pipe:0",
            "-c:a",
            "libopus",
            "-b:a",
            "64k",
            path,
        ],
        input = audio,
        capture_output = true,
        timeout = TOOL_TIMEOUT,
    );
    if (out.exit_code != 0) {
        throw ToolFailure {
            detail: `ffmpeg exit ${out.exit_code}: ${clip(out.stderr.to_string())}`,
        };
    }
    root.core.Media {
        kind: root.core.MediaKind.Voice,
        path: path,
    }
}

/// Applies the home's pronunciation lexicon. `lexicon.toml` is a flat table of
/// written form to spoken form:
///
///     "gif" = "jif"
///     "w/" = "with"
///
/// Each written form is replaced as a whole word in any letter case, longest
/// first so a phrase wins over a word inside it. A missing file means no
/// rewrites; a malformed one fails the job, which reports it.
function spoken(home: root.core.Home, text: string) -> string {
    let file = home.lexicon_file();
    if (!baml.fs.exists(file)) {
        return text;
    }
    let rules =
        baml.json.to<map<string, string>>(baml.toml.Table.parse(baml.fs.read(file)).to_json());
    rules
        .keys()
        .sort_by_key((written) -> { 0 - written.char_count() })
        .reduce(
            (said, written) -> {
                // A form that ends in punctuation has no word boundary after it.
                let end = if (baml.regex.new(`\\w$`).has_match(written)) {
                    "\\b"
                } else {
                    ""
                };
                said.replace_all(
                    baml.regex.new(`(?i)\\b${baml.regex.escape(written)}${end}`),
                    rules.get(written) ?? written,
                )
            },
            text,
        )
}

// Gemini Interactions API reply. Audio parts carry base64 `data` directly.
class MusicPart {
    type: string?,
    data: string?,
    mime_type: string?,
}

class MusicStep {
    content: MusicPart[]?,
}

class MusicReply {
    steps: MusicStep[]?,
}

/// Tries each configured model in order. An error or a timeout moves on to the
/// next model at once, since a refusing or hung endpoint stays that way.
function make_music(turn: Turn, prompt: string, lyrics: string, stem: string) -> root.core.Media {
    let input = if (lyrics) {
        `${prompt}\n\nLyrics:\n${lyrics}`
    } else {
        prompt
    };
    let last = "no music models configured";
    for (let model in turn.config.media.music_models) {
        let part = music_from(turn, model, input) catch_all (e) {
            _ => {
                last = `${model}: ${e}`;
                null
            },
        };
        if (part) {
            let ext = if ((part.mime_type ?? "").includes("wav")) {
                "wav"
            } else {
                "mp3"
            };
            return save(
                stem,
                ext,
                root.core.MediaKind.Audio,
                uint8array.from_base64(part.data ?? ""),
            );
        }
    }
    throw ToolFailure {
        detail: `no audio: ${last}`,
    };
}

/// One model's audio. A reply with only text happens now and then, so that
/// alone is tried again, after a growing pause.
function music_from(turn: Turn, model: string, input: string) -> MusicPart {
    let attempt = 0;
    while (attempt < MUSIC_ATTEMPTS) {
        baml.sys.sleep(
            baml.time.Duration.from_milliseconds(attempt * MUSIC_BACKOFF_MS),
        );
        let part = music_once(turn, model, input);
        if (part) {
            return part;
        }
        attempt += 1;
    }
    throw ToolFailure {
        detail: "reply had no audio",
    };
}

/// The audio part of one reply, or null when it has none.
function music_once(turn: Turn, model: string, input: string) -> MusicPart? {
    let media = turn.config.media;
    let reply = baml.json.decode<MusicReply>(post_json(
        `${media.google_base_url}/interactions`,
        { "x-goog-api-key": secret(media.google_key_env) },
        baml.json.stringify({
            "model": baml.json.from(model),
            "input": baml.json.from(input),
        }),
        MEDIA_TIMEOUT,
    ));
    (reply.steps ?? [])
        .flat_map((step) -> { step.content ?? [] })
        .find((part) -> { part.type == "audio" && part.data != null })
}

function minimax_image(req: baml.http.ServerRequest) -> baml.http.Response {
    reply(
        200,
        `{"id":"x","data":{"image_base64":["${"image bytes".to_utf8().to_base64()}"]},"metadata":{"success_count":1},"base_resp":{"status_code":0,"status_msg":"success"}}`,
    )
}

function music_reply(part: string) -> baml.http.Response {
    reply(
        200,
        `{"status":"completed","steps":[{"type":"model_output","content":[${part}]}]}`,
    )
}

function body_of(r: Rig, at: int) -> map<string, unknown> {
    baml.json.decode<map<string, unknown>>(r.probe.requests.at(at)?.body ?? "{}")
}

test "an image generates inline once and refuses a second" {
    let r = rig(minimax_image, "m1");
    defer {
        r.cleanup();
    }
    assert.contains(r.call("image", { "prompt": "a red kite" }), "image ready");
    assert.equal(
        r.call("image", { "prompt": "another" }),
        "refused: image already generated for this message",
    );
    assert.equal(r.probe.requests.length(), 1);
    let sent = r.probe.requests.at(0)
        ?? throw ToolFailure {
            detail: "no request",
        };
    assert.equal(sent.url, "/v1/image_generation");
    assert.is_true(
        (sent.headers.get("authorization") ?? "").starts_with("Bearer /"),
    );
    assert.equal(body_of(r, 0).get("prompt"), "a red kite");
    assert.equal(r.probe.done, []);
    let media = r.turn.jobs.image_for("m1")
        ?? throw ToolFailure {
            detail: "no image saved",
        };
    assert.equal(media.kind, root.core.MediaKind.Image);
    assert.equal(baml.fs.read(media.path), "image bytes");
    assert.is_true(media.path.starts_with(r.turn.home.media_dir()))
}

test "a rejected image tells the model to retry up to three times without error text" {
    let r = rig(
        (req) -> {
            reply(
                200,
                `{"base_resp":{"status_code":1026,"status_msg":"sensitive provider detail"}}`,
            )
        },
        "m1",
    );
    defer {
        r.cleanup();
    }
    let first = r.call("image", { "prompt": "v1" });
    let second = r.call("image", { "prompt": "v2" });
    let third = r.call("image", { "prompt": "v3" });
    let fourth = r.call("image", { "prompt": "v4" });
    for (let result in [first, second, third, fourth]) {
        assert.is_true(
            !result.includes("1026")
                && !result.includes("sensitive")
                && !result.includes("MiniMax"),
        );
    }
    assert.contains(first, "attempt 1 of 3, 2 left");
    assert.contains(second, "attempt 2 of 3, 1 left");
    assert.contains(third, "3 of 3 attempts failed");
    assert.equal(fourth, "refused: no image attempts left for this message");
    assert.equal(r.probe.requests.length(), 3);
    assert.equal(r.probe.done, []);
    assert.equal(r.turn.jobs.image_for("m1"), null);
    assert.equal(r.probe.diags.length(), 3);
    let diag = r.probe.diags.at(0)
        ?? throw ToolFailure {
            detail: "no diagnostic",
        };
    assert.equal(diag.kind, root.core.DiagKind.Media);
    assert.is_true(diag.detail.includes("1026"))
}

test "image succeeds on a later variation after a rejection" {
    let calls = [0];
    let r = rig(
        (req) -> {
            calls[0] += 1;
            if (calls[0] == 1) {
                reply(
                    200,
                    `{"base_resp":{"status_code":1026,"status_msg":"input new_sensitive"}}`,
                )
            } else {
                minimax_image(req)
            }
        },
        "m1",
    );
    defer {
        r.cleanup();
    }
    assert.contains(
        r.call("image", { "prompt": "rough" }),
        "attempt 1 of 3, 2 left",
    );
    assert.contains(r.call("image", { "prompt": "clean" }), "image ready");
    assert.equal(
        r.call("image", { "prompt": "extra" }),
        "refused: image already generated for this message",
    );
    assert.equal(r.probe.requests.length(), 2);
    assert.equal(r.probe.diags.length(), 1);
    let media = r.turn.jobs.image_for("m1")
        ?? throw ToolFailure {
            detail: "no image saved",
        };
    assert.equal(baml.fs.read(media.path), "image bytes")
}

// `img-ok` answers in the OpenAI shape with JPEG bytes; any other image model
// errors, and MiniMax answers in its own shape.
function image_router(req: baml.http.ServerRequest) -> baml.http.Response {
    if (!req.url.ends_with("/images/generations")) {
        return minimax_image(req);
    }
    if (req.body.includes(`"img-ok"`)) {
        reply(200, `{"data":[{"b64_json":"/9j/AAAA"}]}`)
    } else {
        reply(500, `{"error":"upstream down"}`)
    }
}

function with_images(r: Rig, models: string[]) -> Rig {
    r.turn.config.media.images = root.core.ImageApi {
        base_url: r.turn.config.media.minimax_base_url,
        key_env: "HOME",
        models: models,
    };
    r
}

test "an image falls through the image models to one that works" {
    let r = with_images(rig(image_router, "m1"), ["img-down", "img-ok"]);
    defer {
        r.cleanup();
    }
    assert.contains(r.call("image", { "prompt": "a red kite" }), "image ready");
    assert.equal(r.probe.requests.map((q) -> { q.url }), [
        "/v1/images/generations",
        "/v1/images/generations",
    ]);
    assert.equal(r.probe.diags.length(), 1);
    assert.contains(r.probe.diags.at(0)?.detail ?? "", "img-down skipped");
    let media = r.turn.jobs.image_for("m1")
        ?? throw ToolFailure {
            detail: "no image saved",
        };
    assert.is_true(media.path.ends_with(".jpg"))
}

test "an image falls back to MiniMax when every image model fails" {
    let r = with_images(rig(image_router, "m1"), ["img-down"]);
    defer {
        r.cleanup();
    }
    assert.contains(r.call("image", { "prompt": "a red kite" }), "image ready");
    assert.equal(r.probe.requests.at(1)?.url, "/v1/image_generation");
    let media = r.turn.jobs.image_for("m1")
        ?? throw ToolFailure {
            detail: "no image saved",
        };
    assert.equal(baml.fs.read(media.path), "image bytes");
    assert.is_true(media.path.ends_with(".png"))
}

test "a heartbeat image posts through on_media when it succeeds" {
    let r = rig(minimax_image, null);
    defer {
        r.cleanup();
    }
    assert.equal(
        r.call("image", { "channel": TEST_CHANNEL, "prompt": "sunrise" }),
        "image generated and posted",
    );
    let done = r.probe.done.at(0)
        ?? throw ToolFailure {
            detail: "nothing handed over",
        };
    assert.equal(r.probe.done.length(), 1);
    assert.equal(done.channel_id, TEST_CHANNEL);
    assert.equal(done.message_id, null);
    assert.equal(done.prompt, "sunrise");
    assert.equal(done.media.kind, root.core.MediaKind.Image)
}

test "music retries a text-only reply and keeps the audio" {
    let calls: string[] = [];
    let r = rig(
        (req) -> {
            calls.push(req.url);
            if (calls.length() == 1) {
                music_reply(`{"type":"text","text":"no audio this time"}`)
            } else {
                music_reply(
                    `{"type":"audio","data":"${"wave".to_utf8().to_base64()}","mime_type":"audio/wav"}`,
                )
            }
        },
        "m1",
    );
    defer {
        r.cleanup();
    }
    r.call("music", { "prompt": "a calm song", "lyrics": "la la" });
    r.turn.jobs.wait();
    let done = r.probe.done.at(0)
        ?? throw ToolFailure {
            detail: "nothing handed over",
        };
    assert.equal(done.media.kind, root.core.MediaKind.Audio);
    assert.is_true(done.media.path.ends_with(".wav"));
    assert.equal(calls, ["/v1beta/interactions", "/v1beta/interactions"]);
    assert.not_null(r.probe.requests.at(0)?.headers.get("x-goog-api-key"));
    assert.equal(body_of(r, 1).get("model"), "music-a");
    assert.equal(body_of(r, 1).get("input"), "a calm song\n\nLyrics:\nla la")
}

test "music moves to the next model at once on an HTTP error" {
    let r = rig(
        (req) -> {
            if (req.body.includes("music-a")) {
                reply(503, `{"error":"overloaded"}`)
            } else {
                music_reply(`{"type":"audio","data":"${"song".to_utf8().to_base64()}"}`)
            }
        },
        "m1",
    );
    defer {
        r.cleanup();
    }
    r.call("music", { "prompt": "a calm song", "lyrics": "" });
    r.turn.jobs.wait();
    assert.equal(r.probe.done.length(), 1);
    assert.equal([body_of(r, 0).get("model"), body_of(r, 1).get("model")], [
        "music-a",
        "music-b",
    ]);
    assert.equal(r.probe.requests.length(), 2)
}

test "voice applies the lexicon and makes OGG/Opus" {
    let wav = baml.sys
        .run(
            "ffmpeg",
            args = [
                "-loglevel",
                "error",
                "-f",
                "lavfi",
                "-i",
                "anullsrc=r=24000:cl=mono",
                "-t",
                "0.3",
                "-f",
                "wav",
                "pipe:1",
            ],
            capture_output = true,
        )
        .stdout.to_hex();
    let r = rig(
        (req) -> {
            reply(
                200,
                `{"data":{"audio":"${wav}","status":2},"base_resp":{"status_code":0}}`,
            )
        },
        "m1",
    );
    defer {
        r.cleanup();
    }
    baml.fs.write(r.turn.home.lexicon_file(), `
        "gif" = "jif"
        "gif art" = "jif art"
        "w/" = "with"
    `);
    r.call("voice", { "text": "GIF art, a gif w/ a GIFT" });
    r.turn.jobs.wait();
    assert.equal(r.probe.requests.at(0)?.url, "/v1/t2a_v2");
    assert.equal(body_of(r, 0).get("text"), "jif art, a jif with a GIFT");
    let done = r.probe.done.at(0)
        ?? throw ToolFailure {
            detail: "nothing handed over",
        };
    assert.equal(done.media.kind, root.core.MediaKind.Voice);
    let probe = baml.sys.run(
        "ffprobe",
        args = [
            "-v",
            "error",
            "-show_entries",
            "stream=codec_name:format=format_name",
            "-of",
            "csv=p=0",
            done.media.path,
        ],
        capture_output = true,
    );
    assert.equal(probe.stdout.to_string().trim(), "opus\nogg")
}

test "a heartbeat media job goes to the channel it names" {
    let r = rig(
        (req) -> { music_reply(`{"type":"audio","data":"${"song".to_utf8().to_base64()}"}`) },
        null,
    );
    defer {
        r.cleanup();
    }
    assert.equal(
        r.call("music", { "channel": "999", "prompt": "x", "lyrics": "" }),
        "that channel is not available",
    );
    r.call("music", {
        "channel": TEST_CHANNEL,
        "prompt": "a morning tune",
        "lyrics": "",
    });
    assert.is_true(
        r
            .call("music", {
                "channel": TEST_CHANNEL,
                "prompt": "again",
                "lyrics": "",
            })
            .starts_with("refused"),
    );
    r.turn.jobs.wait();
    let done = r.probe.done.at(0)
        ?? throw ToolFailure {
            detail: "nothing handed over",
        };
    assert.equal(r.probe.done.length(), 1);
    assert.equal(done.channel_id, TEST_CHANNEL);
    assert.equal(done.message_id, null);
    assert.equal(done.prompt, "a morning tune");
    assert.is_true(done.media.path.ends_with(".mp3"))
}
