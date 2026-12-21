# BAML notes

Facts verified by running code on toolchain 0.26.0. The full spike that
produced them is on the `spike` branch (`git show spike:baml_src/<file>`).
Re-verify after any toolchain bump.

## Agent loop

- Tools are plain functions listed as `tools: [f, g]` in an AI function. The
  `///` comment is the tool description; parameter types are the schema. Both
  OpenAI-chat and Anthropic clients use the provider's native tool-call format.
- Runtime history needs template `for`, not a closure:

  ```baml
  function Chat(system: string, history: Msg[]) -> string {
      client: Chain
      tools: [shell, recall]
      prompt: `
          ${role("system")}
          ${system}
          ${for (let m in history)}
          ${role(m.role)}
          ${m.text}
          ${endfor}
      `
  }
  let result = ai.Agent.new(client = chain, max_steps = 12).run(Chat@spec(system, history));
  // result.value: string, result.usage: per-model token counts
  ```

- Tools that need per-turn state are closures. `ai.tools.tool(closure, name = ..., description = ...)`
  derives the schema from the closure's typed parameters, and a spec takes a
  runtime toolbox by struct update:
  `ai.FunctionSpec<string> { ...Chat@spec(system, history), toolbox: ai.tools.Toolbox.new(tools) }`.
- History is text only. Tool calls from earlier runs cannot be replayed.
- Prompt text may come from `baml.fs.read` at runtime. Interpolated text is
  inert: `${role(...)}` inside it is not evaluated.
- Clients: `openai.ChatClient.new(model, api_key, base_url, timeout)` and
  `anthropic.Client.new(model, api_key, base_url, max_tokens)`.
  `ai.clients.Retry.new(inner = c, max_attempts = 2)`;
  `ai.clients.Fallback { members: [a, b] }` (no `.new`).
- `Fallback` starts from its first member on every call. A hung first member
  costs its full timeout each turn, hence `limits.primary_skip_seconds`.
- `${cache()}` emits a field a strict OpenAI-compatible router may reject.
- A scripted model is a class with `implements ai.Client { requested_model,
  provider, render, invoke }` returning `ai.ModelTurn` values. A full tool loop
  runs offline in about 20 ms. See `spike:baml_src/fake.baml`.
- Cancel a run: `let t = baml.spawn.CancelToken.new(); let f = spawn with t { ... }; t.cancel();`
  then `await baml.future.all_settled([f])`. An in-flight HTTP call is aborted.

## Network

- `baml.ws.connect(url, headers)` gives `send`, `next` (returns
  `string | uint8array | baml.ws.CloseEvent`), and `close(code, reason)`. No
  automatic reconnect and no ping control.
- `baml.http.Server.bind("127.0.0.1:0")`, then
  `spawn with token { server.serve(handler, websocket = accept) }`; `server.addr()`
  gives the bound address. Cancel the token or the test warns about a leaked task.
- **HTTP request bodies are strings.** Binary bytes are corrupted. Upload files
  with `baml.sys.run("curl", args = ["-sS", "-F", "payload_json=...;type=application/json", "-F", "files[0]=@path", url], capture_output = true, timeout = ...)`.
  `Response.bytes()` is fine for downloads.
- `baml.http.Request.from_url(u)` needs `.set_method(...)` before sending.

## Processes and files

- `baml.sys.run(cmd, args = [...], capture_output = true, timeout = d, input = bytes)`
  and `baml.sys.shell(cmd, ...)` return `ProcessOutput { stdout, stderr, exit_code, signal }`.
  A timeout throws `baml.errors.Timeout`.
- Append: `baml.fs.open(path, "a")` then `.write(line)`. Also
  `baml.fs.write_atomic(path, bytes)` and `baml.fs.lock(path, timeout_ms)`.
- TOML to a typed class: `baml.json.to<T>(baml.toml.Table.parse(text).to_json())`.
- `baml.path.join` takes an array. `baml.glob.new(pattern).scan(".")` lists files.
- `defer` blocks run on SIGTERM, and when a task panics. `catch_all` does not catch a panic.
- `baml.sys.shell` and `run` pass the parent's environment on unless called
  with `inherit_env = false` and an explicit `env`.
- `baml.http.send` waits five minutes unless given a `timeout`.

## Speed and footprint

- The runtime is an interpreter, roughly 4 million simple operations a second.
  `baml pack` bundles the same interpreter (about 40 MB); it does not compile.
- Over 100,000 items: BM25 with an inverted index answers in about 30 ms for
  rare words, and in seconds for a sentence of common ones (each scans most
  of the corpus);
  Hamming distance over 512-bit vectors packed in 32-bit words takes about
  0.5 s; an int8 dot-product scan takes 6 s and is not usable.
- Idle memory: about 35 MB packed, 67 MB under `baml run`. Decoding a 46 MB
  JSONL file into typed classes takes 0.8 s and about 500 MB peak.
- Garbage piles up unless collected: indexing 100,000 messages peaked at
  1.5 GB resident, and at about 0.5 GB with `baml.sys.collect_garbage()` every
  10,000 documents. That load takes about 5 s.
- Recordings under `.baml/btel/` grow without bound at the default level. Run
  with `BAML_TELEMETRY=off`. CLI usage telemetry is separate: `baml telemetry disable`.

## Language traps met so far

- A defaulted parameter must be passed by name.
- A value left as the last expression of a `void` body or test is an error; end it with `;`.
- Do not declare `throws` wider than what is thrown (E0097); usually omit it.
- Inside backtick strings write `\\"` for a literal `\"`.
- There are no private members. Encapsulation is by convention plus `seal_test.baml`.
- An AI function must declare `client:`, even when the caller always passes its own.
- A function-typed field or parameter needs an explicit `throws`, and a
  function-valued member is called as `(self.f)(x)`.
- A nullable closure parameter is still required in the tool schema: the model
  must pass `null`.
- `ai.tools.Tool.call(args)` JSON-encodes a string result, so the model reads it quoted.
- A local captured by a closure is not narrowed by `if (x)`. Use `if let x: T = v` or `?? default`.
- `Instant` and `Duration` have no ordering; compare their millisecond values.
- `"".is_alphanumeric()` and `"".is_ascii_numeric()` are true.
- A `const` that can throw (a regex) warns unless it ends in
  `catch (e) { baml.regex.Error => baml.sys.panic(...) }`.
- `map.get_or_insert(k, default)` builds the default on every call; in a hot loop use `get` then `set`.
- `uint8array.to_string()` decodes UTF-8; that is how to read `ProcessOutput.stdout`.
- A WebSocket URL needs a `/` before its `?`.
- Regex Unicode classes work: `\p{L}`, `\p{N}`, `\p{Extended_Pictographic}`.
- `log.info/warn/...` print under `baml run` but a `baml pack` binary discards them, whatever `BAML_LOG` says. `baml.io.println` and `baml.io.eprintln` work in both, unbuffered.
