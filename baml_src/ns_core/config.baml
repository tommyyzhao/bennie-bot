// Deployment configuration. Everything personal lives in `$BENNIE_HOME`; the
// engine holds no channel ids, model names, keys, or prompt text.

class DiscordConfig {
    api_base: string,
    token_env: string,
    channels: string[],
    debug_channel: string,
    allow_bots: bool,
}

class ModelConfig {
    api: "openai-chat" | "anthropic",
    base_url: string,
    model: string,
    key_env: string,
}

class Limits {
    model_timeout_seconds: int,
    primary_skip_seconds: int,
    max_steps: int,
    window_tokens: int,
    recall_hits: int,
}

class EmbeddingsConfig {
    url: string,
    model: string,
    /// Text the model expects in front of a search query and of a stored
    /// document. Empty for models that take bare text.
    query_prefix: string,
    document_prefix: string,
}

/// An OpenAI-compatible image endpoint tried before MiniMax.
class ImageApi {
    /// `/images/generations` is appended.
    base_url: string,
    key_env: string,
    /// Tried in order; a failure moves on to the next at once.
    models: string[],
}

class MediaConfig {
    minimax_base_url: string,
    minimax_key_env: string,
    google_base_url: string,
    google_key_env: string,
    /// Absent: images come from MiniMax alone.
    images: ImageApi?,
    /// MiniMax's model; the last resort when `images` is set.
    image_model: string,
    voice_model: string,
    voice_id: string,
    music_models: string[],
}

class WebConfig {
    search_url: string,
    search_model: string,
    key_env: string,
}

class DashboardConfig {
    /// Where the rules page listens. Loopback only: the page has no login.
    addr: string,
}

class HeartbeatConfig {
    every_hours: int,
}

class Config {
    discord: DiscordConfig,
    models: ModelConfig[],
    limits: Limits,
    embeddings: EmbeddingsConfig,
    media: MediaConfig,
    web: WebConfig,
    heartbeat: HeartbeatConfig,
    /// Absent for a bot with no rules page.
    dashboard: DashboardConfig?,
    /// The IANA time zone the model reads times in; UTC when absent.
    time_zone: string?,

    function parse(toml: string) -> Self
        throws baml.toml.ParseError
            | baml.json.SerializationError
            | baml.json.DecodeError
            | baml.errors.InvalidArgument
    {
        let config = baml.json.to<Config>(baml.toml.Table.parse(toml).to_json());
        if (!config.models) {
            throw baml.errors.InvalidArgument {
                message: "config needs at least one [[models]] entry",
            };
        }
        if (!config.discord.debug_channel) {
            throw baml.errors.InvalidArgument {
                message: "config needs discord.debug_channel",
            };
        }
        if (config.heartbeat.every_hours < 1) {
            throw baml.errors.InvalidArgument {
                message: "config needs heartbeat.every_hours of at least 1",
            };
        }
        if (!(config.dashboard?.addr ?? "127.0.0.1:").starts_with("127.0.0.1:")) {
            throw baml.errors.InvalidArgument {
                message: "config needs dashboard.addr on 127.0.0.1",
            };
        }
        // Checked here, so a misspelt zone stops the bot before it says anything.
        baml.time.TimeZoneOffset.from_timezone(config.zone(), baml.time.Instant.now()) catch (e) {
            baml.time.UnknownTimezoneError => throw baml.errors.InvalidArgument {
                message: `config time_zone ${config.zone()} is not an IANA time zone`,
            },
        };
        config
    }

    /// The time zone the model reads times in. The log keeps UTC.
    function zone(self) -> string {
        self.time_zone ?? "UTC"
    }

    /// The names of the environment variables that hold this deployment's secrets.
    function secret_envs(self) -> string[] {
        [
            self.discord.token_env,
            self.media.minimax_key_env,
            self.media.google_key_env,
            self.web.key_env,
            self.media.images?.key_env ?? self.web.key_env,
        ]
        .concat(self.models.map((m) -> { m.key_env }))
    }

    function load(home: Home) -> Self
        throws baml.errors.Io
            | baml.errors.ParseError
            | baml.toml.ParseError
            | baml.json.SerializationError
            | baml.json.DecodeError
            | baml.errors.InvalidArgument
    {
        Config.parse(baml.fs.read(home.config_file()))
    }
}

/// The layout of `$BENNIE_HOME`. Every path the engine touches is named here.
class Home {
    root: string,

    /// There is no default: a forgotten variable must not start a bot on
    /// whatever config happens to be nearby.
    function from_env() -> Self {
        Home {
            root: baml.env.get("BENNIE_HOME")
                ?? throw baml.errors.InvalidArgument {
                    message: "set BENNIE_HOME to the deployment directory",
                },
        }
    }

    function config_file(self) -> string {
        baml.path.join([self.root, "config.toml"])
    }

    /// Prompt text, one file per role: `system`, `heartbeat`, `summary`, `caption`, `mind`.
    function prompt_file(self, name: string) -> string {
        baml.path.join([self.root, `prompts/${name}.md`])
    }

    /// Rewording rules for what the model reads of the past, as JSON.
    function transforms_file(self) -> string {
        baml.path.join([self.root, "transforms.json"])
    }

    /// Omission rules for what the model reads of the past, as JSON.
    function omissions_file(self) -> string {
        baml.path.join([self.root, "omissions.json"])
    }

    /// Append-only message log, one JSON `Message` per line.
    function log_file(self, channel_id: string) -> string {
        baml.path.join([self.root, `log/${channel_id}.jsonl`])
    }

    /// Notes the model writes with `remember`, one file per day in `time_zone`.
    function note_file(self, day: string) -> string {
        baml.path.join([self.root, `notes/${day}.md`])
    }

    /// Pronunciation rewrites applied before speech synthesis.
    function lexicon_file(self) -> string {
        baml.path.join([self.root, "lexicon.toml"])
    }

    /// Rolling summary of a channel. Derived from the log; safe to delete.
    function summary_file(self, channel_id: string) -> string {
        baml.path.join([self.index_dir(), `${channel_id}.summary.json`])
    }

    /// Per-channel Theory of Mind. Derived from the log; safe to delete.
    function mind_file(self, channel_id: string) -> string {
        baml.path.join([self.index_dir(), `${channel_id}.mind.json`])
    }

    /// Empty file whose modification time is when the last heartbeat began.
    function beat_file(self) -> string {
        baml.path.join([self.index_dir(), "heartbeat"])
    }

    /// Derived search index. Safe to delete; rebuilt from the logs and notes.
    function index_dir(self) -> string {
        baml.path.join([self.root, "index"])
    }

    /// Generated and downloaded files.
    function media_dir(self) -> string {
        baml.path.join([self.root, "media"])
    }
}

/// A fresh, empty home for one test.
function temp_home() -> Home {
    Home {
        root: baml.sys
            .run("mktemp", args = ["-d"], capture_output = true)
            .stdout.to_string()
            .trim(),
    }
}

test "example-home config parses" {
    let config = Config.load(Home {
        root: "example-home",
    });
    assert.equal(config.models.length(), 2);
    assert.equal(config.discord.channels, ["100000000000000001"]);
    assert.equal(config.limits.max_steps, 12)
}

test "the time zone is UTC unless set, and must be one the library knows" {
    let toml = baml.fs.read("example-home/config.toml");
    let with_zone = (zone: string) -> string {
        toml.replace(`time_zone = "UTC"`, `time_zone = "${zone}"`)
    };
    let outcome = (() -> {
        Config.parse(with_zone("Nowhere/Land"));
        "accepted"
    })() catch_all (e) {
        _ => "rejected",
    };
    assert.equal(outcome, "rejected");
    assert.equal(
        Config.parse(with_zone("Asia/Kolkata")).zone(),
        "Asia/Kolkata",
    );
    assert.equal(
        Config.parse(toml.replace(`time_zone = "UTC"`, "")).zone(),
        "UTC",
    )
}

test "config without models is rejected" {
    let toml = baml.fs
        .read("example-home/config.toml")
        .split("[[models]]")
        .at(0)
        ?? "";
    let outcome = (() -> {
        Config.parse(toml);
        "accepted"
    })() catch_all (e) {
        _ => "rejected",
    };
    assert.equal(outcome, "rejected")
}
