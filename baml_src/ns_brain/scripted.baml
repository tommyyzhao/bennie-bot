// A model that plays back a script, for offline tests here and in other
// namespaces. Each step is a turn to return, a failure to throw, or a wait
// that only costs time; running past the end is a failure too.

/// A step that only costs time, for tests of things that wait.
class Pause {
    seconds: int,
}

class Scripted {
    steps: (ai.ModelTurn | ai.errors.ProviderError | Pause)[],
    /// How many times the model was asked.
    calls: int,
    /// What each call was given (arguments and tool results), as text.
    seen: string[],

    function new(steps: (ai.ModelTurn | ai.errors.ProviderError | Pause)[]) -> Scripted {
        Scripted {
            steps: steps,
            calls: 0,
            seen: [],
        }
    }

    function text(text: string) -> ai.ModelTurn {
        scripted_turn(
            [ai.content.Text { text: text }],
            ai.content.StopReason.Complete,
        )
    }

    function tool_call(name: string, args: map<string, unknown>) -> ai.ModelTurn {
        scripted_turn(
            [
                ai.content.ToolUse {
                    id: `call-${name}`,
                    name: name,
                    args: args,
                },
            ],
            ai.content.StopReason.ToolUse,
        )
    }

    function wait(seconds: int) -> Pause {
        Pause { seconds: seconds }
    }

    function failure() -> ai.errors.ProviderError {
        ai.errors.ProviderError {
            provider: "scripted",
            message: "scripted failure",
            error_type: null,
            error_code: null,
            raw_body: null,
            status_code: 500,
        }
    }

    implements ai.Client {
        function requested_model(self) -> string {
            "scripted"
        }

        function provider(self) -> string {
            "scripted"
        }

        function render(self, input: ai.ModelTurnInput) -> baml.http.Request {
            baml.http.Request.from_url("http://scripted.invalid/")
        }

        function invoke(self, input: ai.ModelTurnInput) -> ai.ModelTurn {
            self.seen.push(
                input.journal
                    .entries()
                    .map((e) -> { e.to_string() })
                    .join("\n"),
            );
            self.answer()
        }
    }

    /// The next step to return, sleeping through any Pauses on the way.
    function answer(self) -> ai.ModelTurn {
        let step = self.steps.at(self.calls) ?? Scripted.failure();
        self.calls += 1;
        match (step) {
            let pause: Pause => {
                baml.sys.sleep(baml.time.Duration.from_seconds(pause.seconds));
                self.answer()
            },
            let turn: ai.ModelTurn => turn,
            let failure: ai.errors.ProviderError => throw failure,
        }
    }
}

function scripted_turn(
    content: ai.content.ModelBlock[],
    stop: ai.content.StopReason,
) -> ai.ModelTurn {
    ai.ModelTurn {
        parsed_output: null,
        content: content,
        stop_reason: stop,
        resolved_model: null,
        requested_model: "scripted",
        calls: [],
        child_turns: [],
        error: null,
    }
}
