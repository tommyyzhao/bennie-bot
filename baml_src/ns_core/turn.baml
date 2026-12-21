// The channel turn machine. One instance per channel; turns in a channel never
// overlap. Messages that arrive while a turn runs are held and become the next
// turn together, so a burst of messages gets one reply, not one per message.
//
//   Idle --Arrived--> Running            (start a turn on that message)
//   Running --Arrived--> Running         (hold it)
//   Running --Finished--> Idle           (nothing held)
//   Running --Finished--> Running        (start a turn on everything held)

class Idle {}

class Running {
    held: Message[],
}

type TurnState = Idle | Running;

class Arrived {
    message: Message,
}

class Finished {}

type TurnEvent = Arrived | Finished;

class TurnStep {
    state: TurnState,
    /// Messages to start a new turn on now. Empty means start nothing.
    start: Message[],
}

function turn_step(state: TurnState, event: TurnEvent) -> TurnStep {
    match (state) {
        let idle: Idle => match (event) {
            let arrived: Arrived => TurnStep {
                state: Running { held: [] },
                start: [arrived.message],
            },
            let finished: Finished => TurnStep {
                state: idle,
                start: [],
            },
        },
        let running: Running => match (event) {
            let arrived: Arrived => TurnStep {
                state: Running {
                    held: running.held.concat([arrived.message]),
                },
                start: [],
            },
            let finished: Finished => if (running.held) {
                TurnStep {
                    state: Running { held: [] },
                    start: running.held,
                }
            } else {
                TurnStep {
                    state: Idle {},
                    start: [],
                }
            },
        },
    }
}

function test_message(id: string) -> Message {
    Message {
        id: id,
        channel_id: "1",
        author_id: "7",
        author_name: "someone",
        is_bot: false,
        is_self: false,
        at: "2026-01-01T00:00:00Z",
        text: `message ${id}`,
        reply_to: null,
        attachments: [],
    }
}

test "a message in an idle channel starts a turn" {
    let step = turn_step(Idle {}, Arrived {
        message: test_message("a"),
    });
    assert.equal(step.start.map((m) -> { m.id }), ["a"]);
    assert.is_type<Running>(step.state);
}

test "messages during a turn are held, then start one combined turn" {
    let first = turn_step(Idle {}, Arrived {
        message: test_message("a"),
    });
    let second = turn_step(first.state, Arrived {
        message: test_message("b"),
    });
    let third = turn_step(second.state, Arrived {
        message: test_message("c"),
    });
    assert.equal(third.start, []);
    let next = turn_step(third.state, Finished {});
    assert.equal(next.start.map((m) -> { m.id }), ["b", "c"]);
    let done = turn_step(next.state, Finished {});
    assert.is_type<Idle>(done.state);
    assert.equal(done.start, [])
}
