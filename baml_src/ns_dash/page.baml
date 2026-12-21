// The whole page: markup, style and script in one response, so nothing is
// fetched from anywhere else. The script avoids template strings because this
// file is one.

const PAGE = `
    <!doctype html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>Rules</title>
    <style>
    :root { color-scheme: light dark; --line: #8884; --dim: #888; --accent: #4a7dff; --bad: #d33; }
    * { box-sizing: border-box; }
    body { font: 15px/1.45 system-ui, sans-serif; max-width: 860px; margin: 0 auto; padding: 16px; }
    h1 { font-size: 20px; margin: 8px 0 4px; }
    h2 { font-size: 16px; margin: 20px 0 4px; }
    p.hint { color: var(--dim); margin: 0 0 16px; }
    .rule { border: 1px solid var(--line); border-radius: 8px; padding: 12px; margin-bottom: 12px; }
    .row { display: flex; gap: 8px; align-items: center; flex-wrap: wrap; margin-bottom: 8px; }
    label { color: var(--dim); font-size: 13px; }
    input[type=text] { flex: 1; min-width: 160px; padding: 6px 8px; border: 1px solid var(--line);
      border-radius: 6px; background: transparent; color: inherit; font: inherit; }
    input[type=number] { width: 64px; padding: 6px; border: 1px solid var(--line); border-radius: 6px;
      background: transparent; color: inherit; font: inherit; }
    button { padding: 6px 12px; border: 1px solid var(--line); border-radius: 6px; background: transparent;
      color: inherit; font: inherit; cursor: pointer; }
    button.primary { background: var(--accent); border-color: var(--accent); color: #fff; }
    button.quiet { border: none; color: var(--dim); }
    .share { color: var(--dim); font-size: 13px; width: 44px; text-align: right; }
    .preview { font-size: 13px; margin-top: 8px; }
    .preview .sample { border-top: 1px solid var(--line); padding: 6px 0; overflow-wrap: anywhere; }
    .preview .before { color: var(--dim); }
    .bar { position: sticky; bottom: 0; padding: 12px 0; display: flex; gap: 8px; align-items: center;
      background: Canvas; }
    #status { color: var(--dim); }
    #status.bad { color: var(--bad); }
    .tabs { display: flex; gap: 8px; border-bottom: 1px solid var(--line); padding-bottom: 10px; margin-bottom: 16px; }
    .tab { border: 1px solid var(--line); border-radius: 6px; padding: 6px 12px; }
    .tab.active { background: var(--accent); border-color: var(--accent); color: #fff; }
    .hidden { display: none; }
    .mind-channel { margin-bottom: 24px; }
    .mind-meta { color: var(--dim); font-size: 13px; margin: 0 0 10px; }
    .mind-pulse { border-left: 3px solid var(--accent); padding: 6px 10px; margin: 0 0 12px; }
    .person { border: 1px solid var(--line); border-radius: 8px; padding: 12px; margin-bottom: 10px; }
    .person-head { display: flex; justify-content: space-between; gap: 8px; flex-wrap: wrap; margin-bottom: 6px; }
    .person-name { font-weight: 600; }
    .person-field { font-size: 14px; margin: 4px 0; }
    .person-field strong { color: var(--dim); font-weight: 500; }
    </style>
    </head>
    <body>
    <div class="tabs">
      <button id="tab-rules" class="tab active">Rules</button>
      <button id="tab-mind" class="tab">Theory of Mind</button>
    </div>
    <div id="view-rules">
    <h1>Rewording rules</h1>
    <p class="hint">Each rule rewords what the bot reads of the past. The stored log never changes, and
    removing a rule undoes it. A pattern of only letters, digits, spaces and apostrophes matches that
    word or phrase whole, in any case; any other pattern is a regular expression, used as typed, and
    <code>$1</code> in a replacement stands for its first group. Links are never changed. Rules apply
    in order.</p>
    <div id="rules"></div>
    <div class="bar">
      <button id="add">Add rule</button>
      <button id="save" class="primary">Save</button>
      <span id="status"></span>
    </div>
    <h2>Omission rules</h2>
    <p class="hint">A message the bot itself sent that matches one of these is left out of everything
    it reads: recent history, recall, search. The log keeps it.</p>
    <div id="omissions"></div>
    <div class="bar">
      <button id="add-omission">Add omission</button>
      <button id="save-omissions" class="primary">Save</button>
      <span id="status-omissions"></span>
    </div>
    </div>
    <div id="view-mind" class="hidden">
      <div class="row">
        <h1 style="margin-right:auto">Theory of Mind</h1>
        <button id="refresh-mind">Refresh</button>
      </div>
      <p class="hint">Read-only view of each channel's log-derived mental model (<code>index/&lt;channel&gt;.mind.json</code>). Updated automatically in the background from observed messages.</p>
      <div id="mind-status" class="hint"></div>
      <div id="mind-root"></div>
    </div>
    <script>
    var rules = [];
    var omits = [];
    var box = document.getElementById("rules");
    var omissionsBox = document.getElementById("omissions");
    var statusLine = document.getElementById("status");
    var unsaved = false;

    function say(text, bad) {
      statusLine.textContent = text;
      statusLine.className = bad ? "bad" : "";
    }

    // What is on screen no longer matches the file, nor a preview shown for the rule.
    function edited(out) {
      unsaved = true;
      say("");
      if (out) out.textContent = "";
    }

    function redraw() {
      edited();
      draw();
    }

    function el(tag, attrs, kids) {
      var node = document.createElement(tag);
      for (var k in attrs || {}) {
        if (k === "text") node.textContent = attrs[k];
        else if (k.slice(0, 2) === "on") node.addEventListener(k.slice(2), attrs[k]);
        else node[k] = attrs[k];
      }
      (kids || []).forEach(function (kid) { node.appendChild(kid); });
      return node;
    }

    function send(method, path, body) {
      return fetch(path, { method: method, headers: { "content-type": "application/json" },
        body: body === undefined ? undefined : JSON.stringify(body) })
        .then(function (res) {
          return res.text().then(function (text) {
            if (!res.ok) throw new Error(text);
            return text ? JSON.parse(text) : null;
          });
        });
    }

    function draw() {
      box.textContent = "";
      rules.forEach(function (rule, i) {
        var out = el("div", { className: "preview" });
        var shares = rule.choices.map(function () { return el("span", { className: "share" }); });
        // In place, not by draw(): a rebuild on blur would swallow the click that caused it.
        function share() {
          var total = rule.choices.reduce(function (sum, c) { return sum + (c.weight || 0); }, 0);
          shares.forEach(function (span, j) {
            span.textContent = total ? Math.round(100 * rule.choices[j].weight / total) + "%" : "";
          });
        }
        share();
        var choices = rule.choices.map(function (choice, j) {
          return el("div", { className: "row" }, [
            el("label", { text: "becomes" }),
            el("input", { type: "text", value: choice.text,
              oninput: function (e) { choice.text = e.target.value; edited(out); } }),
            el("label", { text: "weight" }),
            el("input", { type: "number", min: 1, value: choice.weight,
              oninput: function (e) { choice.weight = Math.max(1, parseInt(e.target.value, 10) || 1); share(); edited(out); },
              onchange: function (e) { e.target.value = choice.weight; } }),
            shares[j],
            el("button", { className: "quiet", text: "remove", disabled: rule.choices.length < 2,
              onclick: function () { rule.choices.splice(j, 1); redraw(); } })
          ]);
        });
        box.appendChild(el("div", { className: "rule" }, [
          el("div", { className: "row" }, [
            el("label", { text: "find" }),
            el("input", { type: "text", className: "pattern", value: rule.pattern,
              oninput: function (e) { rule.pattern = e.target.value; edited(out); } })
          ])
        ].concat(choices).concat([
          el("div", { className: "row" }, [
            el("button", { text: "Add alternative",
              onclick: function () { rule.choices.push({ text: "", weight: 1 }); redraw(); } }),
            el("label", {}, [
              el("input", { type: "checkbox", checked: rule.everyone,
                onchange: function (e) { rule.everyone = e.target.checked; edited(out); } }),
              document.createTextNode(" everyone's messages, not only the bot's")
            ]),
            el("button", { text: "Preview", onclick: function () { preview(rule, out); } }),
            el("button", { className: "quiet", text: "move up", disabled: i === 0,
              onclick: function () { rules.splice(i - 1, 0, rules.splice(i, 1)[0]); redraw(); } }),
            el("button", { className: "quiet", text: "delete rule",
              onclick: function () { rules.splice(i, 1); redraw(); } })
          ]),
          out
        ])));
      });
    }

    function draw_omissions() {
      omissionsBox.textContent = "";
      omits.forEach(function (rule, i) {
        var card = el("div", { className: "rule" }, [
          el("div", { className: "row" }, [
            el("label", { text: "find" }),
            el("input", { type: "text", className: "pattern", value: rule.pattern,
              oninput: function (e) { rule.pattern = e.target.value; edited(); } }),
            el("label", {}, [
              el("input", { type: "checkbox", checked: rule.everyone,
                onchange: function (e) { rule.everyone = e.target.checked; edited(); } }),
              document.createTextNode(" everyone's messages, not only the bot's")
            ]),
            el("button", { className: "quiet", text: "delete rule",
              onclick: function () { omits.splice(i, 1); draw_omissions(); } })
          ])
        ]);
        omissionsBox.appendChild(card);
      });
    }

    document.getElementById("add").onclick = function () {
      rules.push({ pattern: "", choices: [{ text: "", weight: 1 }], everyone: false });
      redraw();
    };
    document.getElementById("add-omission").onclick = function () {
      omits.push({ pattern: "", everyone: false });
      draw_omissions();
    };
    document.getElementById("save").onclick = function () {
      // Cleared now, so an edit made while this is in flight stays unsaved.
      unsaved = false;
      send("PUT", "rules", rules)
        .then(function () { if (!unsaved) say("Saved. It applies from the next turn."); })
        .catch(function (err) { unsaved = true; say(err.message, true); });
    };
    document.getElementById("save-omissions").onclick = function () {
      unsaved = false;
      send("PUT", "omissions", omits)
        .then(function () { if (!unsaved) say("Saved. It applies from the next turn."); })
        .catch(function (err) { unsaved = true; say(err.message, true); });
    };
    fetch("rules").then(function (res) {
      if (!res.ok) throw new Error("Could not load the rules: HTTP " + res.status);
      return res.json();
    })
      .then(function (found) { rules = found; draw(); })
      .catch(function (err) { say(err.message, true); });
    fetch("omissions").then(function (res) {
      if (!res.ok) throw new Error("Could not load the omissions: HTTP " + res.status);
      return res.json();
    })
      .then(function (found) { omits = found; draw_omissions(); })
      .catch(function (err) { say(err.message, true); });

    var viewRules = document.getElementById("view-rules");
    var viewMind = document.getElementById("view-mind");
    var tabRules = document.getElementById("tab-rules");
    var tabMind = document.getElementById("tab-mind");
    var mindRoot = document.getElementById("mind-root");
    var mindStatus = document.getElementById("mind-status");

    function showTab(which) {
      var isMind = which === "mind";
      viewRules.className = isMind ? "hidden" : "";
      viewMind.className = isMind ? "" : "hidden";
      tabRules.className = isMind ? "tab" : "tab active";
      tabMind.className = isMind ? "tab active" : "tab";
      if (isMind) loadMind();
    }

    function fieldLine(label, value) {
      if (!value || (Array.isArray(value) && value.length === 0)) return null;
      var text = Array.isArray(value) ? value.join("; ") : value;
      return el("div", { className: "person-field" }, [
        el("strong", { text: label + ": " }),
        document.createTextNode(text)
      ]);
    }

    function drawMind(data) {
      mindRoot.textContent = "";
      var channels = Object.keys(data || {}).sort();
      if (channels.length === 0) {
        mindStatus.textContent = "No Theory of Mind files built yet.";
        return;
      }
      mindStatus.textContent = "";
      channels.forEach(function (ch) {
        var m = data[ch] || {};
        var kids = [
          el("h2", { text: "Channel " + ch }),
          el("div", { className: "mind-meta", text: "through: " + (m.through || "none") + " · " + ((m.people || []).length) + " people" })
        ];
        if (m.room_pulse) {
          kids.push(el("div", { className: "mind-pulse", text: m.room_pulse }));
        }
        (m.people || []).forEach(function (p) {
          var aka = (p.aliases && p.aliases.length) ? " (aka " + p.aliases.join(", ") + ")" : "";
          var meta = "id " + p.author_id + " · last seen " + (p.last_seen || "").slice(0, 10) + " · 30d: " + (p.messages_30d || 0) + " · total: " + (p.messages_total || 0);
          var cardKids = [
            el("div", { className: "person-head" }, [
              el("span", { className: "person-name", text: (p.name || p.author_id) + aka }),
              el("span", { className: "mind-meta", text: meta })
            ])
          ];
          [
            fieldLine("Style", p.style),
            fieldLine("Interests", p.interests),
            fieldLine("Open threads", p.open_threads),
            fieldLine("Lands", p.lands),
            fieldLine("Misses", p.misses)
          ].forEach(function (node) { if (node) cardKids.push(node); });
          kids.push(el("div", { className: "person" }, cardKids));
        });
        mindRoot.appendChild(el("div", { className: "mind-channel" }, kids));
      });
    }

    function loadMind() {
      mindStatus.textContent = "Loading…";
      fetch("mind").then(function (res) {
        if (!res.ok) throw new Error("Could not load mind: HTTP " + res.status);
        return res.json();
      })
        .then(function (data) { drawMind(data); })
        .catch(function (err) { mindStatus.textContent = err.message; });
    }

    tabRules.onclick = function () { showTab("rules"); };
    tabMind.onclick = function () { showTab("mind"); };
    document.getElementById("refresh-mind").onclick = loadMind;
    </script>
    </body>
    </html>
`;
