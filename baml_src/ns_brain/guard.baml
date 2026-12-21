// Two bots that answer each other would talk forever. Each message from
// another bot counts as one exchange with it, since every such message starts
// a turn; more than PAIR_LIMIT within PAIR_WINDOW_MINUTES pauses that pair for as long.
//
//   Open{seen} --exchange, within limit--> Open{seen + at}   (allow)
//   Open{seen} --exchange, over limit--> Paused{until}       (refuse)
//   Paused --exchange, before until--> Paused                (refuse)
//   Paused --exchange, at or after until--> Open{at}         (allow)

const PAIR_LIMIT = 20;
/// A model turn takes seconds, so two bots answering each other manage a few
/// exchanges a minute: a window of minutes is one their loop can fill.
const PAIR_WINDOW_MINUTES = 10;

class Open {
    /// When each exchange of the last window happened.
    seen: baml.time.Instant[],
}

class Paused {
    until: baml.time.Instant,
}

type PairState = Open | Paused;

class PairStep {
    state: PairState,
    allow: bool,
}

/// The event is one exchange with the other bot, at `at`.
function pair_step(state: PairState, at: baml.time.Instant) -> PairStep {
    let window = baml.time.Duration.from_minutes(PAIR_WINDOW_MINUTES);
    let now = at.to_timestamp_milliseconds();
    match (state) {
        let paused: Paused if now < paused.until.to_timestamp_milliseconds() => PairStep {
            state: paused,
            allow: false,
        },
        let open: Open => {
            let seen = open.seen
                .filter((t) -> { (t + window).to_timestamp_milliseconds() > now })
                .concat([at]);
            if (seen.length() > PAIR_LIMIT) {
                PairStep {
                    state: Paused { until: at + window },
                    allow: false,
                }
            } else {
                PairStep {
                    state: Open { seen: seen },
                    allow: true,
                }
            }
        },
        Paused => PairStep {
            state: Open { seen: [at] },
            allow: true,
        },
    }
}

/// One per process, shared by every channel.
class PairGuard {
    /// By the other bot's author id.
    pairs: map<string, PairState>,

    function new() -> PairGuard {
        PairGuard { pairs: {} }
    }

    /// Whether `message` may start a turn. Only other bots are ever refused.
    function allow(self, message: root.core.Message, at: baml.time.Instant) -> bool throws never {
        if (!message.is_bot || message.is_self) {
            return true;
        }
        let state = self.pairs.get(message.author_id) ?? Open { seen: [] };
        let step = pair_step(state, at);
        self.pairs.set(message.author_id, step.state);
        step.allow
    }
}

test "two bots answering each other at model speed are paused, then released" {
    let guard = PairGuard.new();
    let other = context_message("1", "other-bot", "hi");
    other.is_bot = true;
    let person = context_message("2", "ann", "hi");
    let start = baml.time.Instant.from_timestamp_seconds(1000n);
    // One reply every ten seconds, as fast as a model turn goes.
    let turn = baml.time.Duration.from_seconds(10);
    let allowed = baml.Array.generate(PAIR_LIMIT + 1, (i) -> {
        guard.allow(other, start + turn * i)
    });
    assert.equal(allowed.filter((a) -> { a }).length(), PAIR_LIMIT);
    assert.equal(allowed.at(PAIR_LIMIT), false);
    let paused_at = start + turn * PAIR_LIMIT;
    let window = baml.time.Duration.from_minutes(PAIR_WINDOW_MINUTES);
    assert.is_true(guard.allow(person, paused_at + turn));
    assert.equal(guard.allow(other, paused_at + window - turn), false);
    assert.is_true(guard.allow(other, paused_at + window))
}
