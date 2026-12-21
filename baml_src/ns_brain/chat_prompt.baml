// Prompt skeletons. Every word the persona is told arrives as an argument read
// from `$BENNIE_HOME/prompts/`; the labels here only say what follows.

class Line {
    role: "user" | "assistant",
    text: string,
}

// Every call passes the model chain. Reaching this means a caller forgot, and
// an empty fallback fails loudly instead of calling some default provider.
client Unset = ai.clients.Fallback { members: [] };

function Chat(
    system: string,
    summary: string,
    history: Line[],
    now: string,
    recall: string[],
    turn: string[],
    images: image[] = [],
    notes: string[] = [],
    people: string = "",
) -> string {
    client: Unset
    prompt: `
        ${role("system")}
        ${system}
        ${if (summary)}

        Summary of earlier messages:
        ${summary}
        ${endif}
        ${if (people)}

        People in this channel:
        ${people}
        ${endif}
        ${for (let line in history)}
        ${role(line.role)}
        ${line.text}
        ${endfor}
        ${role("user")}
        ${if (now)}
        Current time: ${now}
        ${endif}
        ${if (recall)}
        Possibly relevant past messages:
        ${for (let hit in recall)}
        - ${hit}
        ${endfor}
        ${endif}
        ${if (now || recall)}

        ${endif}
        ${for (let message in turn)}
        ${message}
        ${endfor}
        ${if (notes)}

        Results gathered so far:
        ${for (let note in notes)}
        - ${note}
        ${endfor}
        ${endif}
        ${for (let img in images)}
        ${img}
        ${endfor}
    `
}

function Summarize(instruction: string, previous: string, transcript: string[]) -> string {
    client: Unset
    prompt: `
        ${role("system")}
        ${instruction}
        ${role("user")}
        ${if (previous)}
        Summary so far:
        ${previous}

        ${endif}
        ${for (let line in transcript)}
        ${line}
        ${endfor}
    `
}

class PersonDraft {
    author_id: string @description("Exact author_id from the observed roster or transcript."),
    interests: string[]
        @description(
            "Specific topics, domains, formats, or humor this person genuinely engages with (up to 5 concise items).",
        ),
    open_threads: string[]
        @description(
            "Active arcs, callbacks, promises, or shared context involving this person (up to 5 concise items).",
        ),
    lands: string[]
        @description(
            "Observed hits: what gets replies, laughs, or follow-ups from this person (up to 4 concise items).",
        ),
    misses: string[]
        @description(
            "Observed misses: topics, styles, or drops this person ignored, left on read, or pushed back on (up to 4 concise items).",
        ),
    style: string
        @description(
            "One short factual sentence on how this person interacts in this channel.",
        ),
}

class MindDraft {
    room_pulse: string
        @description(
            "1-3 short factual sentences on who is active right now and which recent proactive drops landed vs. got ignored.",
        ),
    people: PersonDraft[]
        @description(
            "Updated profiles for people with new evidence in the transcript. Omit anyone with no new evidence.",
        ),
}

function UpdateMind(
    instruction: string,
    now: string,
    current: string,
    roster: string,
    transcript: string[],
) -> MindDraft {
    client: Unset
    prompt: `
        ${role("system")}
        ${instruction}
        ${role("user")}
        Current time: ${now}
        ${if (current)}

        Current Theory of Mind:
        ${current}
        ${endif}
        ${if (roster)}

        Observed channel roster (ground truth):
        ${roster}
        ${endif}

        New messages:
        ${for (let line in transcript)}
        ${line}
        ${endfor}

        ${ctx.output_format()}
    `
}
