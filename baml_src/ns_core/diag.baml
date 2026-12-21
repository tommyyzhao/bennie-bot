// Everything that is not the persona speaking. A Diagnostic goes to the local
// log and to the configured debug channel, and nowhere else. There is no
// function that turns one into a PersonaReply.

enum DiagKind {
    Config,
    Discord,
    Model,
    Tool,
    Media,
    Memory,
    Heartbeat,
}

class Diagnostic {
    kind: DiagKind,
    /// Where it happened: a function or tool name.
    where: string,
    detail: string,

    /// One terse line for the log and the debug channel.
    function line(self) -> string {
        `[${self.kind}] ${self.where}: ${self.detail}`
    }
}

/// Where every Diagnostic goes. `main` builds the one that writes the log line
/// and the debug channel; a test builds one that collects.
class Reporter {
    sink: (Diagnostic) -> void throws never,

    function report(self, kind: DiagKind, where: string, detail: string) -> void {
        (self.sink)(Diagnostic {
            kind: kind,
            where: where,
            detail: detail,
        });
    }
}

test "diagnostic renders one line" {
    let d = Diagnostic {
        kind: DiagKind.Tool,
        where: "web_fetch",
        detail: "timeout after 30s",
    };
    assert.equal(d.line(), "[Tool] web_fetch: timeout after 30s")
}

test "a reporter hands each diagnostic to its sink" {
    let seen: Diagnostic[] = [];
    let reporter = Reporter {
        sink: (d) -> {
            seen.push(d);
        },
    };
    reporter.report(DiagKind.Model, "run_turn", "timeout");
    assert.equal(seen.map((d) -> { d.line() }), ["[Model] run_turn: timeout"])
}
