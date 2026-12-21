# AGENTS.md

Bennie is a Discord persona bot in pure BAML. It replaced a multi-million-line
framework; its value is that it is small. Keep it that way.

## Rules

1. **The best part is no part.** A new file, type, tool, config key, or
   dependency needs a use that has been observed, not imagined. Prefer deleting.
2. **No personalization in this repo.** No channel ids, user names, model
   names, hosts, prompt text, or persona wording. They live in `$BENNIE_HOME`.
   `example-home/` stays generic and working.
3. **Only the persona speaks.** A normal channel receives only a
   `PersonaReply`, built only in `ns_core/reply.baml` from the model's final
   text or a generated file. Every failure is a `Diagnostic` and goes to the
   log and the debug channel. Never add a conversion between the two, and never
   hand error text to the model as something to relay.
4. **One door.** Only `ns_discord` talks to Discord. `seal_test.baml` checks
   rules 3 and 4; do not weaken it.
5. **State is files.** The per-channel log is the transcript, the search
   corpus, and the context source. Anything else on disk is derived from it and
   safe to delete.
6. **State machines are explicit.** Model states as a union of classes and
   transitions as a pure function `(state, event) -> step`, as in
   `ns_core/turn.baml`. I/O happens outside the transition.
7. **Tests run offline.** Use the simulated Discord, a scripted `ai.Client`,
   and local fake providers. A test never needs a secret or the network. Test
   behavior through the entry point a user would hit, not helpers.
8. **Tools return facts to the model, not apologies.** On failure a tool
   returns a short neutral result and reports a `Diagnostic`.

## Working here

- Toolchain is pinned in `baml.toml`. Do not bump it as a side effect.
- The language has no human docs. Run `baml agent install`, read the
  `.claude/skills/baml-core/SKILL.md` it writes, use `baml describe <symbol>`,
  and read `docs/baml-notes.md`. Never guess the standard library.
- Before committing: `baml fmt && baml check && baml test`.
- Layout: `baml_src/ns_<name>/` is a namespace. `<name>_prompt.baml` holds AI
  functions with no logic; tests sit at the bottom of the file they test.
- Set `BAML_TELEMETRY=off` when running; recordings otherwise grow without bound.
- Comments say why. Docs say what is true now; no history, no plans outside
  `docs/plan.md`.
