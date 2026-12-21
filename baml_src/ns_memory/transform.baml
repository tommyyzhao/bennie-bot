// Rewording rules for what the model reads of the past. The log keeps what was
// said; a rule changes only the view, so deleting it undoes it.

class Choice {
    /// The replacement. `$1` to `$9` stand for the pattern's groups.
    text: string,
    /// Share of the matches this choice gets, against the other weights.
    weight: int,
}

class Rule {
    /// Plain words match whole, ignoring case; anything else is a regular expression.
    pattern: string,
    choices: Choice[],
    /// False rewords only what the bot itself said.
    everyone: bool,
}

const GROUP_REF = baml.regex.new("\\$([1-9])") catch (e) {
    baml.regex.Error => baml.sys.panic(`group pattern: ${e}`),
};

// Only letters, digits, spaces and apostrophes, like "gonna" or "don't". An
// owner who types that means the word, not every string that contains it.
const PLAIN = baml.regex.new("^[\\p{L}\\p{N} ']+$") catch (e) {
    baml.regex.Error => baml.sys.panic(`plain pattern: ${e}`),
};

// A web link, like "https://ex.com/gonna-go": rewording inside one breaks it.
const LINK = baml.regex.new("https?://\\S+") catch (e) {
    baml.regex.Error => baml.sys.panic(`link pattern: ${e}`),
};

const WORD_START = baml.regex.new("^\\w") catch (e) {
    baml.regex.Error => baml.sys.panic(`word start pattern: ${e}`),
};

const WORD_END = baml.regex.new("\\w$") catch (e) {
    baml.regex.Error => baml.sys.panic(`word end pattern: ${e}`),
};

/// The regular expression a rule's pattern stands for.
function regex_of(pattern: string) -> baml.regex.Regex throws baml.regex.Error {
    if (PLAIN.has_match(pattern)) {
        // A word edge only beside a letter or digit: "goin'" ends in neither.
        let typed = pattern.trim();
        let front = if (WORD_START.has_match(typed)) {
            "\\b"
        } else {
            ""
        };
        let back = if (WORD_END.has_match(typed)) {
            "\\b"
        } else {
            ""
        };
        return baml.regex.new(`(?i)${front}${typed}${back}`);
    }
    baml.regex.new(pattern)
}

/// A rule with its pattern compiled, so a long history compiles it once.
class Rewording {
    regex: baml.regex.Regex,
    rule: Rule,
}

/// The usable rules, in order. One whose pattern does not compile is left out.
function compile(rules: Rule[]) -> Rewording[] {
    rules.filter_map((rule) -> {
        let regex = regex_of(rule.pattern) catch (e) {
            baml.regex.Error => {
                return null;
            },
        };
        Rewording {
            regex: regex,
            rule: rule,
        }
    })
}

/// Why `rules` cannot be used, or null when they can.
function rules_fault(rules: Rule[]) -> string? {
    for (let rule in rules) {
        if (!rule.pattern) {
            return "a rule has an empty pattern";
        }
        regex_of(rule.pattern) catch (e) {
            baml.regex.Error => {
                return `${rule.pattern}: ${e.message}`;
            },
        };
        if (!rule.choices || rule.choices.some((c) -> { c.weight < 1 })) {
            return `${rule.pattern}: needs a replacement, each with a weight of 1 or more`;
        }
    }
    null
}

/// The choice for one match. It is drawn from a hash of `seed`, so the mix
/// follows the weights and a given match always reads the same way.
function pick(choices: Choice[], seed: string) -> Choice {
    let hasher = baml.crypto.Sha256.new();
    hasher.update(seed.to_utf8());
    let bytes = hasher.finish();
    let total = choices.reduce((sum, c) -> { sum + c.weight }, 0);
    let at = (bytes[0] * 65536 + bytes[1] * 256 + bytes[2]) % total;
    for (let c in choices) {
        if (at < c.weight) {
            return c;
        }
        at -= c.weight;
    }
    choices[0]
}

function fill_replacement(r: Rewording, m: baml.regex.Match, key: string) -> string {
    let choice = pick(r.rule.choices, `${key}:${r.rule.pattern}:${m.start}`);
    let filled = if (choice.text.includes("$")) {
        GROUP_REF.match_all(choice.text).reduce(
            (text, ref) -> {
                let group = int.parse(ref.groups.at(1)?.text ?? "") catch (e) {
                    baml.errors.ParseError => 0,
                };
                text.replace_all(ref.text, m.groups.at(group)?.text ?? "")
            },
            choice.text,
        )
    } else {
        choice.text
    };
    // A match that opens a sentence keeps its capital.
    let lead = filled.at(0) ?? "";
    if ((m.text.at(0) ?? "").is_uppercase() && lead.is_lowercase()) {
        return `${lead.to_upper_case()}${filled.slice(1, filled.length())}`;
    }
    filled
}

/// `text` with every match of every rule replaced. `key` names the text, so
/// the same text is always reworded the same way.
function reword(rules: Rewording[], text: string, key: string) -> string {
    let out = text;
    for (let r in rules) {
        if (!r.regex.has_match(out)) {
            continue;
        }
        let links: baml.regex.Match[] = if (out.includes("http")) {
            LINK.match_all(out)
        } else {
            []
        };
        let parts: string[] = [];
        let from = 0;
        for (let m in r.regex.match_all(out)) {
            // An empty match would put a replacement between every letter.
            if (m.end == m.start || links.some((l) -> { m.start < l.end && l.start < m.end })) {
                continue;
            }
            parts.push(out.slice(from, m.start));
            parts.push(fill_replacement(r, m, key));
            from = m.end;
        }
        if (from > 0) {
            parts.push(out.slice(from, out.length()));
            out = parts.join("");
        }
    }
    out
}

/// A message as the model should read it.
function reworded(rules: Rewording[], m: root.core.Message) -> root.core.Message {
    let mine = rules.filter((r) -> { m.is_self || r.rule.everyone });
    if (!mine) {
        return m;
    }
    root.core.Message {
        ...m,
        text: reword(mine, m.text, m.id),
    }
}

test "a rule rewords every match, fills groups, and leaves the rest alone" {
    let rules = [
        Rule {
            pattern: "(?i)\\bgonna\\b",
            choices: [
                Choice {
                    text: "going to",
                    weight: 1,
                },
            ],
            everyone: false,
        },
        Rule {
            pattern: "(\\w+)in'",
            choices: [
                Choice {
                    text: "$1ing",
                    weight: 1,
                },
            ],
            everyone: false,
        },
    ];
    assert.equal(
        reword(
            compile(rules),
            "é Gonna go, gonna be runnin' late, gonnabe",
            "1",
        ),
        "é Going to go, going to be running late, gonnabe",
    );
    assert.equal(rules_fault(rules), null);
    assert.is_true(
        rules_fault([
            Rule {
                pattern: "(",
                choices: [],
                everyone: false,
            },
        ]) != null,
    )
}

test "a plain word matches whole in any case, keeps a capital, and spares links" {
    let rules = [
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
    ];
    assert.equal(
        reword(
            compile(rules),
            "Gonna be late, GONNA nap, gonnabe, see https://ex.com/gonna-go or http://x.io/?q=gonna",
            "1",
        ),
        "Going to be late, Going to nap, gonnabe, see https://ex.com/gonna-go or http://x.io/?q=gonna",
    );
    // Anything else is still a regular expression, exactly as typed.
    let dotted = [
        Rule {
            ...rules[0],
            pattern: "gonn.",
        },
    ];
    assert.equal(reword(compile(dotted), "gonnabe", "1"), "going tobe");
    assert.equal(rules_fault(dotted), null)
}

test "a typed word that ends in an apostrophe still matches whole" {
    let rules = compile([
        Rule {
            pattern: "goin'",
            choices: [
                Choice {
                    text: "going",
                    weight: 1,
                },
            ],
            everyone: false,
        },
        Rule {
            pattern: "a",
            choices: [
                Choice {
                    text: "one",
                    weight: 1,
                },
            ],
            everyone: false,
        },
    ]);
    assert.equal(
        reword(rules, "goin' to get a apple, ongoin' too", "1"),
        "going to get one apple, ongoin' too",
    )
}

test "weighted choices mix by weight and never change for the same text" {
    let rules = [
        Rule {
            pattern: "gonna",
            choices: [
                Choice {
                    text: "A",
                    weight: 3,
                },
                Choice {
                    text: "B",
                    weight: 1,
                },
            ],
            everyone: false,
        },
    ];
    let once = baml.Array.generate(400, (i) -> { reword(compile(rules), "gonna", `${i}`) });
    let again = baml.Array.generate(400, (i) -> { reword(compile(rules), "gonna", `${i}`) });
    assert.equal(once, again);
    let share = once.filter((t) -> { t == "B" }).length();
    assert.is_true(share > 60 && share < 140)
}

test "reword skips non-matching rules, handles link-free text, and spares links introduced earlier" {
    let rules = compile([
        Rule {
            pattern: "absentword",
            choices: [
                Choice {
                    text: "never",
                    weight: 1,
                },
            ],
            everyone: true,
        },
        Rule {
            pattern: "site",
            choices: [
                Choice {
                    text: "https://ex.com/gonna",
                    weight: 1,
                },
            ],
            everyone: true,
        },
        Rule {
            pattern: "gonna",
            choices: [
                Choice {
                    text: "going to",
                    weight: 1,
                },
            ],
            everyone: true,
        },
    ]);
    assert.equal(
        reword(rules, "plain text without matches", "1"),
        "plain text without matches",
    );
    assert.equal(reword(rules, "gonna go now", "1"), "going to go now");
    assert.equal(
        reword(rules, "gonna check site soon", "1"),
        "going to check https://ex.com/gonna soon",
    )
}
