// The configured models, tried in order. `ai.clients.Fallback` starts from its
// first member on every call, so a hung first model would cost its full
// timeout on every step of every turn. This chain benches a failed first
// model for `limits.primary_skip_seconds` instead.
//
//   Trusted --Asked--> Trusted                 (start from the first model)
//   Trusted --FirstFailed--> Benched{until}
//   Benched --Asked, before until--> Benched   (start from the second)
//   Benched --Asked, at or after until--> Trusted

class Trusted {}

class Benched {
    until: baml.time.Instant,
}

type Standing = Trusted | Benched;

class Asked {
    at: baml.time.Instant,
}

class FirstFailed {
    at: baml.time.Instant,
    bench: baml.time.Duration,
}

type ChainEvent = Asked | FirstFailed;

class ChainStep {
    state: Standing,
    /// Whether to start from the first model. Meaningful after `Asked`.
    try_first: bool,
}

function chain_step(state: Standing, event: ChainEvent) -> ChainStep {
    match (event) {
        let failed: FirstFailed => ChainStep {
            state: Benched {
                until: failed.at + failed.bench,
            },
            try_first: false,
        },
        let asked: Asked => match (state) {
            let benched: Benched if asked.at.to_timestamp_milliseconds()
                < benched.until.to_timestamp_milliseconds() =>
                ChainStep {
                    state: benched,
                    try_first: false,
                },
            _ => ChainStep {
                state: Trusted {},
                try_first: true,
            },
        },
    }
}

class Chain {
    members: ai.Client[],
    bench: baml.time.Duration,
    standing: Standing,
    reporter: root.core.Reporter,

    function new(members: ai.Client[], bench_seconds: int, reporter: root.core.Reporter) -> Chain
        throws baml.errors.InvalidArgument
    {
        if (!members) {
            throw baml.errors.InvalidArgument {
                message: "a model chain needs at least one model",
            };
        }
        Chain {
            members: members,
            bench: baml.time.Duration.from_seconds(bench_seconds),
            standing: Trusted {},
            reporter: reporter,
        }
    }

    /// One client per `[[models]]` entry. The key is read from the named
    /// environment variable at request time, so no client holds a secret.
    function clients(config: root.core.Config) -> ai.Client[] {
        let timeout = baml.time.Duration.from_seconds(config.limits.model_timeout_seconds);
        config.models.map((m) -> ai.Client {
            match (m.api) {
                "openai-chat" => openai.ChatClient.new(
                    model = m.model,
                    api_key = baml.env.ref(m.key_env),
                    base_url = m.base_url,
                    timeout = timeout,
                    // Some compatible routers stream unless told not to.
                    request_body = { "stream": false },
                ),
                "anthropic" => anthropic.Client.new(
                    model = m.model,
                    api_key = baml.env.ref(m.key_env),
                    base_url = m.base_url,
                    timeout = timeout,
                ),
            }
        })
    }

    // The first member a call starts from. A lone model is never benched,
    // since there is nothing to fall through to.
    function start(self, try_first: bool) -> int {
        if (try_first || self.members.length() == 1) {
            0
        } else {
            1
        }
    }

    function step(self, event: ChainEvent) -> ChainStep {
        // Channels share one chain and take turns at the same time.
        baml.sync.atomic(self, () -> {
            let step = chain_step(self.standing, event);
            self.standing = step.state;
            step
        })
    }

    function attempt(self, input: ai.ModelTurnInput, index: int) -> ai.ModelTurn
        throws ai.errors.InvokeError
    {
        let member = self.members[index];
        if (index + 1 == self.members.length()) {
            return member.invoke(input);
        }
        member.invoke(input) catch (e) {
            ai.errors.Failure | baml.errors.Timeout | baml.errors.UnknownError => {
                // Every failure that falls through is reported: a reply from a
                // later model would otherwise hide that earlier ones are down.
                // Only the first is benched.
                let note = if (index == 0) {
                    self.step(FirstFailed {
                        at: baml.time.Instant.now(),
                        bench: self.bench,
                    });
                    `failed, benched for ${self.bench.to_seconds()}s`
                } else {
                    "failed"
                };
                self.reporter.report(
                    root.core.DiagKind.Model,
                    member.requested_model(),
                    `${note}: ${e}`,
                );
                self.attempt(input, index + 1)
            },
        }
    }

    implements ai.Client {
        function requested_model(self) -> string {
            self.members[0].requested_model()
        }

        function provider(self) -> string {
            self.members[0].provider()
        }

        function render(self, input: ai.ModelTurnInput) -> baml.http.Request {
            self.members[0].render(input)
        }

        function invoke(self, input: ai.ModelTurnInput) -> ai.ModelTurn {
            let step = self.step(Asked {
                at: baml.time.Instant.now(),
            });
            self.attempt(input, self.start(step.try_first))
        }
    }
}

test "a failing first model falls through, is benched, then tried again" {
    let seen: root.core.Diagnostic[] = [];
    let first = Scripted.new([Scripted.failure(), Scripted.text("first is back")]);
    let second = Scripted.new([Scripted.text("one"), Scripted.text("two")]);
    let brain = test_brain([first, second], seen);
    brain.chain.bench = baml.time.Duration.from_milliseconds(200);
    let turn = (id: string) -> string? {
        brain.run_turn("1", [context_message(id, "ann", "hi")], test_context(), [])?.text
    };
    assert.equal(turn("1"), "one");
    assert.equal(seen.map((d) -> { d.where }), ["scripted"]);
    assert.equal(turn("2"), "two");
    assert.equal(first.calls, 1);
    baml.sys.sleep(baml.time.Duration.from_milliseconds(250));
    assert.equal(turn("3"), "first is back");
    assert.equal(first.calls, 2)
}

test "a middle model's failure is reported but not benched" {
    let seen: root.core.Diagnostic[] = [];
    let first = Scripted.new([Scripted.failure(), Scripted.failure()]);
    let middle = Scripted.new([Scripted.failure(), Scripted.failure()]);
    let last = Scripted.new([Scripted.text("one"), Scripted.text("two")]);
    let brain = test_brain([first, middle, last], seen);
    let turn = (id: string) -> string? {
        brain.run_turn("1", [context_message(id, "ann", "hi")], test_context(), [])?.text
    };
    assert.equal(turn("1"), "one");
    assert.equal(seen.length(), 2);
    assert.contains(seen.at(0)?.detail ?? "", "benched");
    assert.is_true(!(seen.at(1)?.detail ?? "").includes("benched"));
    // The benched first is skipped; the middle is tried again.
    assert.equal(turn("2"), "two");
    assert.equal(first.calls, 1);
    assert.equal(middle.calls, 2);
    assert.equal(seen.length(), 3)
}
