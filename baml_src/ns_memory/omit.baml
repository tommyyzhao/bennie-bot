// Omission rules for what the model reads of the past. The log keeps what was
// said; a rule drops whole messages from the view, so deleting it undoes it.
// Unlike a rewording it changes nothing that is shown: a matching message is
// simply not there, in recent history, recall, or anything else the model
// reads. That keeps error and status text an older bot posted as if speaking
// from teaching the model to produce more of it.

class OmitRule {
    /// Plain words match whole, ignoring case; anything else is a regular expression.
    pattern: string,
    /// False omits only what the bot itself said.
    everyone: bool,
}

/// An omission rule with its pattern compiled, so a long history compiles it once.
class Omission {
    regex: baml.regex.Regex,
    rule: OmitRule,
}

/// The usable omission rules, in order. One whose pattern does not compile is left out.
function compile_omissions(rules: OmitRule[]) -> Omission[] {
    rules.filter_map((rule) -> {
        let regex = regex_of(rule.pattern) catch (e) {
            baml.regex.Error => {
                return null;
            },
        };
        Omission {
            regex: regex,
            rule: rule,
        }
    })
}

/// Why `rules` cannot be used, or null when they can.
function omissions_fault(rules: OmitRule[]) -> string? {
    for (let rule in rules) {
        if (!rule.pattern) {
            return "a rule has an empty pattern";
        }
        regex_of(rule.pattern) catch (e) {
            baml.regex.Error => {
                return `${rule.pattern}: ${e.message}`;
            },
        };
    }
    null
}

/// Whether `m` is omitted from what the model reads: a rule that applies to
/// its author matches its text. Matching is against the logged text, never a
/// reworded view, so a rule means the same thing whatever else is configured.
function hidden(omissions: Omission[], m: root.core.Message) -> bool {
    omissions.some((o) -> {
        (m.is_self || o.rule.everyone) && o.regex.has_match(m.text)
    })
}

test "an omission hides the bot's own matching message and nobody else's by default" {
    let omissions = compile_omissions([
        OmitRule {
            pattern: "^\\[Memory\\] ",
            everyone: false,
        },
    ]);
    let own = root.core.Message {
        ...fake_message(
            "1",
            "2026-01-01T10:00:00Z",
            "self",
            "[Memory] embeddings: unreachable",
        ),
        is_bot: true,
        is_self: true,
    };
    assert.is_true(hidden(omissions, own));
    let quoted = fake_message(
        "2",
        "2026-01-01T10:01:00Z",
        "ann",
        "[Memory] embeddings: unreachable",
    );
    assert.is_true(!hidden(omissions, quoted));
    let normal = root.core.Message {
        ...fake_message("3", "2026-01-01T10:02:00Z", "self", "hello there"),
        is_bot: true,
        is_self: true,
    };
    assert.is_true(!hidden(omissions, normal))
}

test "an omission for everyone hides a person's matching message too" {
    let omissions = compile_omissions([
        OmitRule {
            pattern: "gateway logs",
            everyone: true,
        },
    ]);
    let person = fake_message(
        "1",
        "2026-01-01T10:00:00Z",
        "ann",
        "it said to ask the operator to check the gateway logs again",
    );
    assert.is_true(hidden(omissions, person));
    // A plain phrase matches whole: a longer word containing it does not count.
    let other = fake_message("2", "2026-01-01T10:01:00Z", "ann", "gateway logsby");
    assert.is_true(!hidden(omissions, other))
}

test "a bad omission rule is a fault and compiles to nothing usable" {
    assert.equal(
        omissions_fault([
            OmitRule {
                pattern: "gateway logs",
                everyone: false,
            },
        ]),
        null,
    );
    assert.is_true(
        omissions_fault([
            OmitRule {
                pattern: "",
                everyone: false,
            },
        ]) != null,
    );
    assert.is_true(
        omissions_fault([
            OmitRule {
                pattern: "(",
                everyone: false,
            },
        ]) != null,
    );
    assert.equal(
        compile_omissions([
            OmitRule {
                pattern: "(",
                everyone: false,
            },
        ]),
        [],
    )
}
