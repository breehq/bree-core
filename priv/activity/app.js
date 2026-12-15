// Bree's activity page: follows GET /api/v0/activity and draws what happens.
(() => {
  "use strict";

  const $ = (id) => document.getElementById(id);
  const esc = (s) =>
    String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);
  const org = new URLSearchParams(location.search).get("org");
  const clearKey = "bree-activity-cleared:" + org;

  const S = {
    agents: new Map(), // agent id -> {id, kind, sandbox, conversation, task, run, seenAt}
    sandboxes: new Map(), // sandbox name -> {state, worker, since, wakeMs, freezeMs, seenAt}
    tasks: new Map(),
    builds: new Map(),
    convs: new Map(),
    warm: new Set(), // sandboxes that build environments
    workers: [],
    nodes: [],
    chat: [],
    doing: new Map(), // agent id -> text
    lastWake: null,
    nodeHit: null,
    cat: "",
    filter: "",
    view: location.hash === "#extensions" ? "extensions" : "overview",
    x: { exts: new Map(), instances: new Map(), deliv: new Map(), calls: new Map(), events: new Map(), focus: null, open: new Set() },
    clearedAt: Number(localStorage.getItem(clearKey) || 0),
  };

  // ---------- connection ----------

  async function connect() {
    setLive("connecting", "connecting");
    try {
      const t = await fetch("/activity/token?org=" + encodeURIComponent(org), { credentials: "same-origin" });
      if (t.status === 403) {
        const body = await t.json().catch(() => ({}));
        setLive("off", body.error === "signed_out" ? "signed out" : "not allowed");
        caption("🔒", "You can't follow this organization's activity.", "Sign in as one of its owners, then reload.");
        return;
      }
      const { access_token, name } = await t.json();
      S.token = access_token;
      $("org").textContent = name;
      document.title = name + " · Bree, behind the curtain";

      const res = await fetch("/api/v0/activity?wait=600", {
        headers: { authorization: "Bearer " + access_token, "bree-org": org, accept: "application/x-ndjson, application/json" },
      });
      if (!res.ok || !res.body) throw new Error("HTTP " + res.status);
      setLive("on", "live");

      const reader = res.body.getReader();
      const decoder = new TextDecoder();
      let buffer = "";
      for (;;) {
        const { value, done } = await reader.read();
        if (done) break;
        buffer += decoder.decode(value, { stream: true });
        let nl;
        while ((nl = buffer.indexOf("\n")) >= 0) {
          const line = buffer.slice(0, nl).trim();
          buffer = buffer.slice(nl + 1);
          if (line) handle(JSON.parse(line));
        }
      }
      setLive("connecting", "reconnecting");
      setTimeout(connect, 300);
    } catch (e) {
      setLive("off", "reconnecting…");
      setTimeout(connect, 2000);
    }
  }

  function setLive(cls, text) {
    $("live").className = "live " + cls;
    $("live-text").textContent = text;
  }

  function handle(msg) {
    if (msg.type === "snapshot") applySnapshot(msg.snapshot);
    else if (msg.type === "event") applyEvent(msg.event);
  }

  // ---------- state ----------

  function applySnapshot(s) {
    S.nodes = s.nodes || [];
    S.workers = s.workers || [];
    S.convs = new Map((s.conversations || []).map((c) => [c.id, c]));
    S.tasks = new Map((s.tasks || []).map((t) => [t.id, t]));
    S.builds = new Map(
      (s.builds || []).map((b) => [b.id, { ...b, order: Object.keys(b.steps || {}), at: parseAt(b.started_at) }]),
    );
    S.warm = new Set((s.builds || []).map((b) => b.warm_sandbox).filter(Boolean));
    const now = Date.now();
    const known = new Map(S.sandboxes);
    S.sandboxes = new Map(
      (s.sandboxes || []).map((a) => [a.name, { ...(known.get(a.name) || {}), state: a.state, worker: a.worker, since: a.since || known.get(a.name)?.since || now }]),
    );
    S.agents = new Map(
      (s.agents || []).map((a) => [a.id, { ...a, seenAt: a.run ? parseAt(a.run.started_at) : 0 }]),
    );
    applyExtSnapshot(s.extensions || {});
    renderAll();
  }

  function agent(id, hint = {}) {
    if (!id) return null;
    let a = S.agents.get(id);
    if (!a) {
      a = { id, kind: hint.agent_kind || kindOf(hint.sandbox), sandbox: hint.sandbox, seenAt: Date.now() };
      S.agents.set(id, a);
    }
    if (hint.sandbox && !a.sandbox) a.sandbox = hint.sandbox;
    a.seenAt = Date.now();
    return a;
  }

  const kindOf = (sandbox) => (sandbox?.startsWith("f-") ? "front" : sandbox?.startsWith("t-") ? "task" : "agent");
  const agentBySandbox = (name) => [...S.agents.values()].find((a) => a.sandbox === name);

  function role(a) {
    return a?.kind === "front" ? "Front agent" : a?.kind === "task" ? "Task agent" : "Agent";
  }

  function title(a) {
    if (!a) return "";
    if (a.kind === "task") return S.tasks.get(a.task_id)?.title || a.task || "a task";
    return S.convs.get(a.conversation_id)?.title || a.conversation || "a Slack conversation";
  }

  function label(a) {
    if (!a) return "an agent";
    return a.kind === "task" ? `the task agent for “${trim(title(a), 44)}”` : "the front agent";
  }

  function sandboxLabel(name) {
    const a = agentBySandbox(name);
    if (a) return label(a);
    if (S.warm.has(name)) return "the environment builder";
    if (name?.startsWith("xw-")) return "an extension worker";
    if (name?.startsWith("xd-")) return "the sandbox that lists extensions";
    return kindOf(name) === "front" ? "a front agent" : kindOf(name) === "task" ? "a task agent" : "a sandbox";
  }

  const short = (name) => {
    const a = agentBySandbox(name);
    if (a) return a.kind === "task" ? "Task · " + trim(title(a), 22) : "Front agent";
    if (S.warm.has(name)) return "Environment builder";
    if (name?.startsWith("xw-")) return "Extension worker";
    if (name?.startsWith("xd-")) return "Extension lister";
    return kindOf(name) === "front" ? "Front agent" : kindOf(name) === "task" ? "Task agent" : "Sandbox";
  };

  const parseAt = (t) => (!t ? 0 : Date.parse(/Z$|[+-]\d\d:?\d\d$/.test(t) ? t : t + "Z"));
  const trim = (s, n) => (s && s.length > n ? s.slice(0, n - 1) + "…" : s || "");
  const ms = (n) => (n == null ? "–" : n < 1000 ? Math.round(n) + " ms" : (n / 1000).toFixed(n < 10000 ? 2 : 1) + " s");
  const ago = (t) => {
    const s = Math.max(0, Math.round((Date.now() - t) / 1000));
    return s < 60 ? s + "s" : s < 3600 ? Math.floor(s / 60) + "m " + (s % 60) + "s" : Math.floor(s / 3600) + "h";
  };

  // ---------- events ----------

  const catOf = (k) =>
    /^(slack|github|conversation)\./.test(k) ? "slack" : k === "build" ? "builds" : /^gateway\./.test(k) ? "git" : /^extension\./.test(k) ? "ext" : /^network\./.test(k) ? "network" : "agents";

  function applyEvent(e) {
    hitNode(e.node);
    S.cat = catOf(e.kind);
    const fn = HANDLERS[e.kind];
    if (fn) fn(e);
    renderAll();
  }

  const HANDLERS = {
    "slack.message"(e) {
      S.chat.push({ who: e.from, text: e.text, kind: "human", at: Date.now() });
      if (e.conversation_id) S.convs.set(e.conversation_id, { id: e.conversation_id, title: e.conversation });
      feed("💬", `<b>${esc(e.from)}</b> wrote to Bree in Slack`, `“${esc(trim(e.text, 140))}”`);
      caption("💬", `${e.from} asked Bree something in Slack`, "Slack sends it to Bree's core, which checks who it's from and hands it to this conversation's agent.");
      lit("zone-slack"); pulse("wire-1"); duty("route"); lit("zone-core");
    },

    "github.message"(e) {
      S.chat.push({ who: e.from + " · on GitHub", text: e.text, kind: "human", at: Date.now() });
      if (e.conversation_id) S.convs.set(e.conversation_id, { id: e.conversation_id, title: e.conversation });
      feed("💬", `<b>${esc(e.from)}</b> mentioned Bree on ${esc(e.repository)}#${esc(String(e.number))}`, `“${esc(trim(e.text, 140))}”`);
      caption("💬", `${e.from} asked Bree something on GitHub`, "GitHub sends the mention to Bree's core, which checks the author can write to the repository and is a member, then hands it to this conversation's agent.");
      lit("zone-slack"); pulse("wire-1"); duty("route"); lit("zone-core");
    },

    "github.reply"(e) {
      S.chat.push({ who: "Bree", text: "Replied on GitHub", kind: "bree", at: Date.now() });
      S.doing.delete(e.agent_id);
      feed("✉️", `Bree posted its reply on ${esc(e.repository)}#${esc(String(e.number))}`);
      caption("✉️", "Bree's reply is on GitHub", "The core posts what the agent wrote as Bree's app, then the agent's sandbox can freeze until the next message.");
      pulse("wire-1", true); lit("zone-slack");
    },

    "conversation.message"(e) {
      S.chat.push({ who: e.from + " · via the API", text: e.text, kind: "human", at: Date.now() });
      if (e.conversation_id) S.convs.set(e.conversation_id, { id: e.conversation_id, title: e.conversation });
      feed("💬", `<b>${esc(e.from)}</b> wrote to Bree`, `“${esc(trim(e.text, 140))}”`);
      caption("💬", `${e.from} asked Bree something`, "The core checks who it's from and hands it to this conversation's agent.");
      lit("zone-slack"); pulse("wire-1"); duty("route"); lit("zone-core");
    },

    "slack.reply"(e) {
      S.chat.push({ who: "Bree", text: "Replied in the thread", kind: "bree", at: Date.now() });
      S.doing.delete(e.agent_id);
      feed("✉️", "Bree posted its reply in Slack");
      caption("✉️", "Bree's reply is in Slack", "The core posts what the agent wrote, then the agent's sandbox can freeze until the next message.");
      pulse("wire-1", true); lit("zone-slack");
    },

    "agent.setting_up"(e) {
      const a = agent(e.agent_id, e);
      S.doing.set(a.id, "Getting its own sandbox…");
      feed("🧱", `Creating a sandbox for ${esc(label(a))}`);
      caption("🧱", `Creating a fresh sandbox for ${label(a)}`, "Every agent works in its own isolated machine. Nothing inside it holds a password or an API key.");
      duty("agents"); pulse("wire-2"); lit("zone-floor");
    },

    "agent.created"(e) {
      const a = agent(e.agent_id, e);
      S.doing.set(a.id, "Sandbox ready");
      feed("✨", `${esc(cap(label(a)))} has its own sandbox`, "an isolated machine, started from a snapshot");
    },

    sandbox(e) {
      const prev = S.sandboxes.get(e.sandbox) || {};
      const a = { ...prev, state: e.state, worker: e.worker, since: Date.now(), changed: Date.now() };
      const who = sandboxLabel(e.sandbox);
      if (e.state === "deleted") {
        S.sandboxes.delete(e.sandbox);
        return;
      }
      S.sandboxes.set(e.sandbox, a);

      if (e.state === "resuming") {
        feed("☀️", `Waking ${esc(who)} from its snapshot`, "", "k-sandbox");
        caption("☀️", `Waking ${who}`, "While it waited it was frozen: no CPU, no memory. Agent Substrate restores it onto a free worker.");
        pulse("wire-2"); duty("agents"); lit("zone-floor");
      } else if (e.state === "running" && e.previous === "resuming") {
        a.wakeMs = e.previous_ms;
        S.lastWake = e.previous_ms;
        bump("stat-wake");
        feed("🟢", `${esc(cap(who))} is awake in <b>${ms(e.previous_ms)}</b>`, "same memory, files and processes as when it froze", "k-sandbox");
        caption("🟢", `${cap(who)} is awake in ${ms(e.previous_ms)}`, "It picks up exactly where it left off: same memory, same files, same running processes.");
      } else if (e.state === "running") {
        feed("🟢", `${esc(cap(who))} is running`, "", "k-sandbox");
      } else if (e.state === "suspending") {
        feed("❄️", `Freezing ${esc(who)} into a snapshot`, "", "k-sandbox");
        caption("❄️", `Its turn is done, so Bree freezes ${who}`, "Front agents freeze after every reply; task agents after a short pause. The snapshot keeps everything.");
        pulse("wire-2", true); duty("agents");
      } else if (e.state === "suspended" && e.previous === "suspending") {
        a.freezeMs = e.previous_ms;
        feed("🧊", `${esc(cap(who))} frozen in <b>${ms(e.previous_ms)}</b>`, "the worker is free for someone else", "k-sandbox");
        caption("🧊", `Frozen in ${ms(e.previous_ms)}: it costs nothing while it waits`, "The snapshot sits in storage; the worker it used is free for the next agent.");
      }
    },

    "run.started"(e) {
      const a = agent(e.agent_id, e);
      a.run = { status: "running", started_at: new Date().toISOString() };
      S.doing.set(a.id, a.kind === "task" ? "Working on the task…" : "Reading the message…");
      feed("▶️", `${esc(cap(label(a)))} started working`);
      if (a.kind === "task") caption("🛠", "The task agent is at work", "It runs commands in a real copy of the app: its own checkout, database and server.");
      else caption("🧠", "The front agent is reading the message", "It decides what to do: answer directly, or hand real work to a task agent.");
      duty("agents");
    },

    "run.ended"(e) {
      const a = agent(e.agent_id, e);
      a.run = { status: e.status };
      S.doing.set(a.id, e.status === "completed" ? "Done for now" : "Stopped: " + (e.error || e.status));
      feed(e.status === "completed" ? "✔️" : "⚠️", `${esc(cap(label(a)))} finished its turn`, e.status === "completed" ? "" : esc(e.error || e.status));
    },

    "agent.thinking"(e) {
      const a = agent(e.agent_id, e);
      S.doing.set(a.id, "Thinking…");
      gateway("gw-model");
    },

    "agent.writing"(e) {
      const a = agent(e.agent_id, e);
      S.doing.set(a.id, "Writing its reply…");
      gateway("gw-model");
      feed("✍️", `${esc(cap(label(a)))} is writing a reply`);
    },

    "agent.tool"(e) {
      const a = agent(e.agent_id, e);
      gateway("gw-model");
      if (e.tool === "bree:start_task") {
        S.doing.set(a.id, "Starting a task…");
        feed("🧩", `${esc(cap(label(a)))} asked Bree to start a task`);
        caption("🧩", "The front agent is handing the work to a task agent", "Bree checks the request, then gives the task its own agent and its own copy of the app.");
        duty("tasks");
      } else if (e.tool === "bree:open_pull_request") {
        S.doing.set(a.id, "Opening a pull request…");
        feed("📬", `${esc(cap(label(a)))} asked Bree to open a pull request`);
        caption("📬", "Opening a pull request", "Bree opens it on GitHub as the person who asked, never as a robot account.");
        duty("policy");
      } else if (e.tool) {
        S.doing.set(a.id, `Using Bree: ${e.tool.replace("bree:", "").replace(/_/g, " ")}`);
        feed("🔧", `${esc(cap(label(a)))} used <code>${esc(e.tool)}</code>`);
      } else {
        S.doing.set(a.id, `<code>${esc(trim(e.title, 70))}</code>`);
        feed("🔧", `${esc(cap(label(a)))} ran <code>${esc(trim(e.title, 90))}</code>`);
        caption("🔧", `${cap(label(a))} is running commands`, "Inside its sandbox: a real shell, a real checkout, a real running app.");
      }
    },

    "agent.waiting"(e) {
      const a = agent(e.agent_id, e);
      if (e.reason === "no_room") {
        S.doing.set(a.id, "Waiting for a free worker…");
        feed("⏳", `Every worker is busy; ${esc(label(a))} waits for one`);
        caption("⏳", "Every worker is busy", "The agent waits its turn. A worker frees up the moment another agent freezes.");
      } else {
        S.doing.set(a.id, "Waking up…");
      }
    },

    "task.started"(e) {
      S.tasks.set(e.task_id, { id: e.task_id, title: e.title, status: "working", repository: e.repository, environment: e.environment, build_id: e.build_id });
      const a = agent(e.agent_id, { agent_kind: "task" });
      a.kind = "task";
      a.task_id = e.task_id;
      a.task = e.title;
      S.doing.set(a.id, "Starting…");
      feed("🧩", `New task: <b>“${esc(trim(e.title, 70))}”</b>`, `${esc(e.repository || "")}${e.environment ? " · " + esc(e.environment) + " environment" : ""}`);
      caption("🧩", `New task: “${trim(e.title, 60)}”`, `It gets its own agent, in its own sandbox, with a running copy of ${e.repository || "the repository"}.`);
      duty("tasks"); lit("zone-core");
    },

    "task.status"(e) {
      const t = S.tasks.get(e.task_id);
      if (t) t.status = e.status;
      if (e.status !== "working") feed("🏁", `Task “${esc(trim(t?.title, 60))}” is ${esc(e.status.replace(/_/g, " "))}`);
    },

    build(e) {
      let b = S.builds.get(e.build_id);
      if (!b) {
        b = { id: e.build_id, environment: e.environment, status: "building", steps: {}, order: [], at: Date.now() };
        S.builds.set(e.build_id, b);
        if (e.task_id) S.tasks.get(e.task_id) && (S.tasks.get(e.task_id).build_id = e.build_id);
      }
      b.at = Date.now();
      const env = e.environment || b.environment;
      duty("builds");
      if (e.event === "step") {
        if (!b.order.includes(e.step)) b.order.push(e.step);
        b.steps[e.step] = { status: e.status, seconds: e.seconds ?? b.steps[e.step]?.seconds };
        b.status = "building";
        if (e.status === "running") {
          feed("🏗", `Building <b>${esc(env)}</b>: ${esc(stepName(e.step))}`);
          caption("🏗", `Building the ${env} environment: ${stepName(e.step)}`, "Bree builds a running copy of the app once, then snapshots it, so every task starts in seconds.");
        } else if (e.status === "done") {
          feed("✅", `${esc(stepName(e.step))} done in ${ms((e.seconds || 0) * 1000)}`, esc(env));
        } else if (e.status === "cached") {
          feed("♻️", `${esc(stepName(e.step))} reused from cache`, esc(env));
        } else if (e.status === "failed") {
          feed("❌", `${esc(stepName(e.step))} failed`, esc(env));
        }
      } else if (e.event === "warming") {
        b.status = "warming";
        feed("🔥", `Starting <b>${esc(env)}</b> once to snapshot it warm`);
        caption("🔥", `Starting the ${env} app once, then freezing it warm`, "Tasks resume this warm snapshot: database up, server running, in well under a second.");
      } else if (e.event === "ready") {
        b.status = "ready";
        feed("🎉", `The <b>${esc(env)}</b> environment is ready`, "snapshotted, so the next task starts from it instantly");
        caption("🎉", `The ${env} environment is ready`, "From now on, a task in this repository starts from this snapshot in seconds.");
      } else if (e.event === "reused") {
        b.status = "reused";
        feed("⚡", `Reusing the <b>${esc(env)}</b> environment`, "already built for this code: no waiting");
        caption("⚡", `The ${env} environment is already built`, "Same code, same definition: the task starts straight from the existing snapshot.");
      } else if (e.event === "failed") {
        b.status = "failed";
        feed("❌", `The <b>${esc(env)}</b> environment failed to build`, esc(e.error || e.message || ""));
      }
    },

    "gateway.git"(e) {
      const a = agent(e.agent_id, e);
      const push = e.action === "git.push";
      gateway("gw-git", !e.allowed);
      duty("policy");
      pulse("wire-2", true);
      if (!e.allowed) {
        feed("⛔", `${push ? "Push" : "Fetch"} refused by Bree's rules`, esc(e.reason || ""));
        caption("⛔", `Bree refused the ${push ? "push" : "fetch"}`, e.reason || "The rule lives in the core, outside the agent's reach.");
      } else if (push) {
        feed("🔐", `Push to <b>${esc(e.repository)}</b> checked and allowed`, `as ${esc(e.as || "the person who asked")}; the gateway added the GitHub credential, the agent never saw it`);
        caption("🔐", `Bree checked the push to ${e.repository} and let it through`, `It goes out as ${e.as || "the person who asked"}. The credential is added at the gateway; the agent never sees it.`);
      } else if (Date.now() - (a.fetchedAt || 0) > 15000) {
        a.fetchedAt = Date.now();
        feed("📥", `${esc(cap(label(a)))} fetched <b>${esc(e.repository)}</b>`, "through the git gateway, with a read-only token");
      }
    },

    workers(e) {
      S.workers = e.workers || [];
    },
  };

  const cap = (s) => (s ? s[0].toUpperCase() + s.slice(1) : s);
  const stepName = (s) => (s === "warm" ? "start the app and snapshot it" : s);

  // ---------- effects ----------

  function caption(icon, text, why) {
    $("caption-icon").textContent = icon;
    $("caption-text").textContent = text;
    $("caption-why").textContent = why || "";
    const c = $("caption");
    c.classList.remove("flash");
    void c.offsetWidth;
    c.classList.add("flash");
  }

  function feed(icon, html, small = "", cls = "") {
    const li = document.createElement("li");
    li.className = cls;
    li.dataset.cat = S.cat;
    if (S.filter && S.filter !== S.cat) li.hidden = true;
    const t = new Date();
    li.innerHTML =
      `<span class="t">${t.toLocaleTimeString([], { hour12: false })}</span><span class="i">${icon}</span>` +
      `<span class="x">${html}${small ? `<small>${small}</small>` : ""}</span>`;
    const list = $("feed");
    list.prepend(li);
    while (list.children.length > 200) list.lastChild.remove();
  }

  function pulse(id, back = false) {
    const w = $(id);
    w.classList.remove("go", "back");
    void w.offsetWidth;
    w.classList.add(back ? "back" : "go");
  }

  const timers = new Map();
  function flag(el, cls, msLong) {
    if (!el) return;
    el.classList.add(cls);
    clearTimeout(timers.get(el.id + cls));
    timers.set(el.id + cls, setTimeout(() => el.classList.remove(cls), msLong));
  }
  const lit = (id) => flag($(id), "lit", 1600);
  const duty = (d) => flag(document.querySelector(`[data-duty="${d}"]`), "hit", 2200);
  function gateway(id, denied = false) {
    flag($(id), "hit", 2000);
    if (denied) flag($(id), "denied", 3000);
  }
  function bump(id) {
    flag($(id), "bump", 350);
  }
  function hitNode(node) {
    if (!node) return;
    if (!S.nodes.includes(node)) S.nodes.push(node);
    S.nodeHit = { node, at: Date.now() };
  }

  // ---------- render ----------

  function renderAll() {
    renderChat();
    renderNodes();
    renderFloor();
    renderAgents();
    renderBuilds();
    renderStats();
    renderExtSummary();
    if (S.view === "extensions") renderXStage();
  }

  let chatKey = "";
  function renderChat() {
    const items = S.chat.filter((m) => m.at > S.clearedAt).slice(-12);
    const key = items.map((m) => m.at).join(",");
    if (key === chatKey) return;
    chatKey = key;
    $("chat").innerHTML = items.length
      ? items.map((m) => `<div class="msg ${m.kind}"><div class="who">${esc(m.who)}</div><div class="text">${esc(m.text)}</div></div>`).join("")
      : `<div class="empty">Messages to Bree appear here.</div>`;
    $("chat").scrollTop = $("chat").scrollHeight;
  }

  function renderNodes() {
    const nodes = S.nodes.filter((n) => !/^probe/.test(n));
    const hit = S.nodeHit && Date.now() - S.nodeHit.at < 1500 ? S.nodeHit.node : null;
    $("nodes").innerHTML = nodes
      .map((n) => `<div class="node ${n === hit ? "hit" : ""}"><span class="led"></span><div><div class="n-name">${esc(n)}</div><div class="n-note">core node</div></div></div>`)
      .join("");
  }

  // After "Clear stage", only what has happened since counts; before, recent work does.
  function relevant(name) {
    const a = agentBySandbox(name);
    const act = S.sandboxes.get(name);
    if (S.clearedAt) return Math.max(act?.changed || 0, act?.since || 0, a?.seenAt || 0) > S.clearedAt;
    if (act && ["running", "resuming", "suspending"].includes(act.state)) return true;
    return !!(act?.changed || (a && a.seenAt)) || S.warm.has(name);
  }

  function renderFloor() {
    const live = [...S.sandboxes.entries()].filter(([name, a]) => ["running", "resuming", "suspending"].includes(a.state) && relevant(name));
    const workers = S.workers.length ? S.workers.map((w) => w.name) : [];
    const deskCount = Math.max(workers.length, live.length, 1);
    const placed = new Map();
    const unplaced = [];
    for (const [name, a] of live) {
      if (a.worker && workers.includes(a.worker) && !placed.has(a.worker)) placed.set(a.worker, [name, a]);
      else unplaced.push([name, a]);
    }
    const desks = [];
    for (let i = 0; i < deskCount; i++) desks.push({ n: i + 1, occ: placed.get(workers[i]) });
    for (const d of desks) if (!d.occ && unplaced.length) d.occ = unplaced.shift();
    $("desks").innerHTML = desks
      .map(({ n, occ }) => {
        if (!occ) return `<div class="desk"><span class="d-label">Worker ${n}</span><span class="d-state">free</span></div>`;
        const [name, a] = occ;
        const st = a.state === "running" ? `awake ${ago(a.since)}` : a.state === "resuming" ? "waking…" : "freezing…";
        const fresh = Date.now() - (a.changed || 0) < 900 ? "arrive" : "";
        return `<div class="desk busy ${a.state !== "running" ? "waking" : ""} ${fresh}"><span class="d-label">Worker ${n}</span><span class="d-who">${esc(short(name))}</span><span class="d-state">${st}</span></div>`;
      })
      .join("");
    $("floor-sub").textContent = `${deskCount} worker${deskCount === 1 ? "" : "s"} · ${live.length} in use`;

    const frozen = [...S.sandboxes.entries()].filter(([name, a]) => a.state === "suspended" && relevant(name));
    const hidden = S.clearedAt ? 0 : [...S.sandboxes.values()].filter((a) => a.state === "suspended").length - frozen.length;
    $("vault").innerHTML =
      (frozen.length
        ? frozen
            .map(([name, a]) => `<span class="cube ${Date.now() - (a.changed || 0) < 1200 ? "new" : ""}">❄ ${esc(short(name))}${a.freezeMs ? ` · ${ms(a.freezeMs)}` : ""}</span>`)
            .join("")
        : `<div class="empty">Idle agents freeze here.</div>`) +
      (hidden > 0 ? `<span class="cube more">+${hidden} more from earlier</span>` : "");
  }

  function renderAgents() {
    const list = [...S.agents.values()]
      .filter((a) => (a.sandbox && relevant(a.sandbox)) || (S.clearedAt && (a.seenAt || 0) > S.clearedAt))
      .sort((x, y) => rank(y) - rank(x) || (y.seenAt || 0) - (x.seenAt || 0))
      .slice(0, 9);
    $("agents").innerHTML = list.length
      ? list
          .map((a) => {
            const act = S.sandboxes.get(a.sandbox);
            const st = act?.state || (S.doing.get(a.id) ? "creating" : "unknown");
            const word = { running: "awake", suspended: "frozen", resuming: "waking", suspending: "freezing", creating: "starting", unknown: "–" }[st] || st;
            const since = act?.since ? (st === "suspended" ? `frozen <b>${ago(act.since)}</b>` : st === "running" ? `awake <b>${ago(act.since)}</b>` : "") : "";
            const doing = S.doing.get(a.id) || (st === "suspended" ? "Waiting in its snapshot" : "");
            return `<div class="agent ${st}">
              <div class="a-top"><span class="a-role">${role(a)}</span><span class="pill ${st}">${word}</span></div>
              <div class="a-name">${esc(a.kind === "task" ? title(a) : title(a))}</div>
              <div class="a-doing">${doing}</div>
              <div class="a-meta">${since ? `<span>${since}</span>` : ""}${act?.wakeMs ? `<span>woke in <b>${ms(act.wakeMs)}</b></span>` : ""}${act?.freezeMs ? `<span>froze in <b>${ms(act.freezeMs)}</b></span>` : ""}</div>
            </div>`;
          })
          .join("")
      : `<div class="empty">No agents yet.</div>`;
  }

  const rank = (a) => ({ running: 3, resuming: 2, suspending: 2 })[S.sandboxes.get(a.sandbox)?.state] || 0;

  function renderBuilds() {
    const list = [...S.builds.values()]
      .filter((b) => (b.at || 0) > S.clearedAt || (!S.clearedAt && ["building", "warming"].includes(b.status)))
      .sort((x, y) => (y.at || 0) - (x.at || 0))
      .slice(0, 3);
    $("builds").innerHTML = list.length
      ? list
          .map((b) => {
            const order = b.order?.length ? b.order : Object.keys(b.steps || {});
            const stations = [...order];
            if (!stations.includes("warm")) stations.push("warm");
            const parts = stations.map((s, i) => {
              const st = b.steps?.[s]?.status || (s === "warm" && ["ready", "reused"].includes(b.status) ? "done" : s === "warm" && b.status === "warming" ? "running" : "pending");
              const sec = b.steps?.[s]?.seconds;
              const icon = st === "done" ? "✓" : st === "running" ? "●" : st === "failed" ? "✕" : st === "cached" ? "♻" : i + 1;
              const track = i < stations.length - 1 ? `<div class="track ${st === "done" || st === "cached" ? "done" : ""}"></div>` : "";
              return `<div class="station ${st}"><div class="s-dot">${icon}</div><div class="s-name">${esc(s === "warm" ? "snapshot" : s)}</div><div class="s-time">${sec ? ms(sec * 1000) : "&nbsp;"}</div></div>${track}`;
            });
            const status = { building: "building…", warming: "starting it warm…", ready: "ready", reused: "reused", failed: "failed" }[b.status] || b.status;
            return `<div class="build"><div class="b-top"><span class="b-name">${esc(b.environment)}</span><span class="b-repo">${esc(b.repository || "")} · ${esc(status)}</span></div><div class="line">${parts.join("")}</div></div>`;
          })
          .join("")
      : `<div class="empty">No environment builds yet.</div>`;
  }

  function renderStats() {
    const states = [...S.sandboxes.entries()].filter(([name]) => !S.clearedAt || relevant(name));
    $("stat-awake").textContent = states.filter(([, a]) => a.state === "running").length;
    $("stat-frozen").textContent = states.filter(([, a]) => a.state === "suspended").length;
    $("stat-wake").textContent = S.lastWake == null ? "–" : ms(S.lastWake);
  }

  // ---------- extensions ----------

  const X = S.x;
  const extName = (id, fallback) => X.exts.get(id)?.name || fallback || "an extension";

  function applyExtSnapshot(s) {
    X.exts = new Map((s.extensions || []).map((e) => [e.id, { ...e, pending: e.pending || [] }]));
    X.instances = new Map(
      (s.workflow_instances || []).map((a) => [a.id, { ...a, at: parseAt(a.updated_at), timers: (a.timers || []).filter((t) => t.kind !== "schedule") }]),
    );
    X.deliv = new Map();
    for (const d of [...(s.deliveries || [])].reverse()) {
      const sum = d.summary || {};
      X.deliv.set(d.id, {
        id: d.id, extension_id: d.extension_id, instance_id: d.workflow_instance_id, instance: d.workflow_instance_key, kind: d.kind, name: d.name, seq: d.seq,
        event: d.source ? `${d.source} ${d.type}${d.action ? "." + d.action : ""}` : null,
        status: d.status === "pending" && d.started_at && d.error ? "retry" : d.status, attempt: d.attempts, error: d.error, nextAt: d.next_at,
        calls: sum.calls, waits: sum.waits, timers: sum.timers, done: sum.done,
        at: parseAt(d.finished_at || d.started_at) || 0,
        ms: d.finished_at && d.started_at ? parseAt(d.finished_at) - parseAt(d.started_at) : null,
      });
    }
  }

  function xinstance(e) {
    if (!e.workflow_instance_id) return null;
    let a = X.instances.get(e.workflow_instance_id);
    if (!a) {
      a = { id: e.workflow_instance_id, extension_id: e.extension_id, type: e.workflow_instance_type, key: e.workflow_instance_key, status: "active", waits: [], timers: [] };
      X.instances.set(e.workflow_instance_id, a);
    }
    a.at = Date.now();
    return a;
  }

  function what(d) {
    if (d.event) return d.event;
    return (
      {
        timer: `timer “${d.name}”`,
        wait_expired: `wait “${d.name}” expired`,
        wait: `wait “${d.name}” matched`,
        task: "a task update",
        agent_run: "an agent's answer",
        interaction: "a button click",
        emit: "an event from another workflow instance",
        schedule: `schedule “${d.name}”`,
      }[d.kind] || d.kind || "an event"
    );
  }

  const KIND_FEED = {
    timer: ["⏰", (e) => `Timer <b>${esc(e.name)}</b> fired`],
    wait_expired: ["⌛", (e) => `Wait <b>${esc(e.name)}</b> ran out of time`],
    wait: ["🔔", (e) => `Wait <b>${esc(e.name)}</b> matched an event`],
    schedule: ["🗓", (e) => `Schedule <b>${esc(e.name)}</b> ticked`],
  };

  Object.assign(HANDLERS, {
    "extension.event"(e) {
      X.events.set(e.seq, e);
      const t = `${e.source} ${e.type}${e.action ? "." + e.action : ""}`;
      feed("📨", `<b>${esc(t)}</b> went to ${e.workflow_instances} workflow instance${e.workflow_instances === 1 ? "" : "s"}`, `event #${e.seq}`);
      duty("ext"); lit("zone-core");
    },

    "extension.queued"(e) {
      const a = xinstance(e);
      if (a && a.status === "done") a.status = "active";
      const k = KIND_FEED[e.kind];
      if (k) feed(k[0], k[1](e), `${esc(extName(e.extension_id))} · ${esc(e.workflow_instance_key)}`);
    },

    "extension.delivery"(e) {
      const a = xinstance(e);
      let d = X.deliv.get(e.delivery_id);
      if (!d) {
        d = { id: e.delivery_id, extension_id: e.extension_id, instance_id: e.workflow_instance_id, instance: e.workflow_instance_key, kind: e.kind };
        X.deliv.set(e.delivery_id, d);
      }
      Object.assign(d, { attempt: e.attempt, at: Date.now() });
      if (e.name) d.name = e.name;
      if (e.seq != null) d.seq = e.seq;
      if (e.event) d.event = e.event;
      const ext = e.extension;
      duty("ext");

      if (e.phase === "started") {
        d.status = "running"; d.startedAt = Date.now(); d.error = null;
        if (a) a.busy = true;
        feed("⚙️", `<b>${esc(ext)}</b> is handling ${esc(what(d))}`, `workflow instance ${esc(e.workflow_instance_key)}${e.attempt > 1 ? ` · attempt ${e.attempt}` : ""}`);
        caption("⚙️", `${ext} is handling ${what(d)}`, "The extension's worker runs in its own sandbox. Everything it does goes through the core, which journals each effect so a retry can't repeat it.");
        lit("zone-core");
        return;
      }
      if (a) a.busy = false;
      d.ms = e.ms;
      if (e.phase === "done") {
        Object.assign(d, { status: "done", calls: e.calls, waits: e.waits, timers: e.timers, done: e.done });
        if (a && e.done) a.status = "done";
        const bits = [`${e.calls || 0} call${e.calls === 1 ? "" : "s"}`];
        if (e.waits?.length) bits.push("waiting for " + e.waits.join(", "));
        if (e.timers?.length) bits.push("timer " + e.timers.join(", "));
        if (e.done) bits.push("workflow instance finished");
        feed("✅", `<b>${esc(ext)}</b> handled it in <b>${ms(e.ms)}</b>`, esc(bits.join(" · ")));
      } else if (e.phase === "retry") {
        Object.assign(d, { status: "retry", error: e.error, nextAt: e.next_at });
        const at = parseAt(e.next_at);
        feed("🔁", `<b>${esc(ext)}</b> failed; it tries again in ${ago(Date.now() - (at - Date.now()))}`, esc(trim(e.error, 160)));
      } else if (e.phase === "parked") {
        Object.assign(d, { status: "parked", error: e.error });
        const seen = a && Date.now() - (a.parkedAt || 0) < 3000;
        if (a) { a.status = "parked"; a.parked_reason = e.error; a.parkedAt = Date.now(); }
        if (!seen) feed("🅿️", `<b>${esc(ext)}</b> parked workflow instance <code>${esc(e.workflow_instance_key)}</code>`, esc(trim(e.error, 160)));
        caption("🅿️", `${ext} stopped on ${e.workflow_instance_key}`, "After its retries, the workflow instance parks. Later events queue behind it until an owner retries or skips the event. Bree never skips one silently.");
      } else if (e.phase === "stale") {
        d.status = "stale";
        feed("⌛", `<b>${esc(ext)}</b> answered after its lease moved on`, "the answer was discarded");
      }
    },

    "extension.call"(e) {
      if (e.delivery_id) {
        const list = X.calls.get(e.delivery_id) || [];
        list.push({ action: e.action, detail: e.detail, ok: e.ok, code: e.code, attempt: e.attempt, at: Date.now() });
        X.calls.set(e.delivery_id, list.slice(-50));
      }
      duty("ext");
      feed(e.ok ? "↗️" : "⛔", `<b>${esc(e.extension)}</b> ${e.ok ? "called" : "was refused"} <code>${esc(e.action)}</code>`,
        esc([e.detail, e.ok ? "" : e.code].filter(Boolean).join(" · ")));
    },

    "extension.lifecycle"(e) {
      const x = e.extension_id && X.exts.get(e.extension_id);
      const by = e.by ? ` by ${esc(e.by)}` : "";
      const name = esc(e.extension || "");
      switch (e.action) {
        case "registered":
          if (x && e.status === "pending" && !x.pending.some((p) => p.id === e.version_id)) x.pending.push({ id: e.version_id, digest: e.digest });
          if (!x && e.extension_id) X.exts.set(e.extension_id, { id: e.extension_id, name: e.extension, status: "active", pending: e.status === "pending" ? [{ id: e.version_id, digest: e.digest }] : [] });
          feed("📦", `New version of <b>${name}</b>: <code>${esc(e.digest)}</code>`, e.status === "pending" ? "waiting for an owner's approval" : "");
          if (e.status === "pending") caption("📦", `${e.extension} has a version waiting for approval`, "It's new or asks for more than the live version, so an owner approves exactly what's new before it runs.");
          break;
        case "approval_requested":
          feed("✉️", `Asked to approve <b>${name}</b> <code>${esc(e.digest)}</code>`, esc((e.asked || []).join(", ")));
          break;
        case "approval_undelivered": {
          const p = x && x.pending.find((p) => p.id === e.version_id);
          if (p) p.approval_error = e.reason;
          feed("⚠️", `Nobody could be asked to approve <b>${name}</b> <code>${esc(e.digest)}</code>`,
            `${esc(e.reason || "")} · an owner approves with: bree extensions approve ${esc(e.version_id)}`, "bad");
          caption("⚠️", `${e.extension} is waiting for an approval nobody was asked for`, "Bree asks owners in Slack. With Slack disconnected, no owner linked, or every message failing, the version waits until an owner approves it from the CLI.");
          break;
        }
        case "approved":
          feed("👍", `<b>${name}</b> <code>${esc(e.digest)}</code> approved${by}`);
          break;
        case "declined":
          if (x) x.pending = x.pending.filter((p) => p.id !== e.version_id);
          feed("👎", `<b>${name}</b> <code>${esc(e.digest)}</code> declined${by}`);
          break;
        case "merged_live":
          feed("🚀", `<b>${name}</b> <code>${esc(e.digest)}</code> upgraded on its own`, "it asks for nothing new, and a member pushed it");
          break;
        case "deployed":
          feed("🏗", "The extensions repository was deployed", "each changed extension gets a new version");
          break;
        case "paused":
          if (x) { x.status = "paused"; x.paused_reason = e.reason; }
          feed("⏸", `<b>${name}</b> paused${by}`, esc(e.reason || ""));
          break;
        case "resumed":
          if (x) { x.status = "active"; x.paused_reason = null; }
          feed("▶️", `<b>${name}</b> resumed${by}`);
          break;
        case "workflow_instance_parked": {
          const a = xinstance(e);
          if (a && Date.now() - (a.parkedAt || 0) > 3000) {
            a.status = "parked"; a.parked_reason = e.reason; a.parkedAt = Date.now();
            feed("🅿️", `<b>${name}</b> parked workflow instance <code>${esc(e.workflow_instance_key)}</code>`, esc(trim(e.reason, 160)));
          }
          break;
        }
        case "workflow_instance_unparked": {
          const a = xinstance(e);
          if (a) {
            a.status = "active"; a.parked_reason = null;
            const last = lastDeliv(a);
            if (last && ["retry", "parked"].includes(last.status)) last.status = "pending";
          }
          feed("🔓", `<b>${name}</b> workflow instance <code>${esc(e.workflow_instance_key)}</code> unparked${by}`);
          break;
        }
        case "hosting_configured":
          feed("🏠", `Extensions now deploy from the organization's repository${by}`);
          break;
        case "hosting_disabled":
          feed("🏠", `Extensions stopped deploying from the repository${by}`);
          break;
        case "worker_replaced":
          feed("♻️", `<b>${name}</b>'s worker was replaced`, esc(e.reason || ""));
          caption("♻️", `Bree is replacing ${e.extension}'s worker`, "A worker holds nothing of its own, so a lost sandbox is rebuilt from the same build. The delivery is retried once it's ready.");
          break;
        case "worker_failed":
          feed("❌", `A worker for <b>${name}</b> failed to start`, esc(e.reason || ""));
          break;
        case "workflow_instance_expired": {
          const a = xinstance(e);
          if (a) a.status = "done";
          feed("🍂", `<b>${name}</b> workflow instance <code>${esc(e.workflow_instance_key)}</code> ended after being idle`, "its final delivery set no wait or timer");
          break;
        }
        case "workflow_instances_pruned":
          feed("🧹", `Idle workflow instances of <b>${name}</b> were marked done${by}`);
          break;
        case "limit_warning":
          if (x?.usage) x.usage.level = "warning";
          feed("⚠️", `<b>${name}</b> is at 80% of its limits`, esc(e.reason || ""), "bad");
          break;
        case "limit_reached":
          if (x?.usage) x.usage.level = "reached";
          feed("⛔", `<b>${name}</b> reached its limits`, esc(e.reason || ""), "bad");
          caption("⛔", `${e.extension} reached its limits`, "New workflow instances are refused until some are done or an owner raises a limit. Existing ones keep working.");
          break;
        case "limits_changed":
          feed("📏", `<b>${name}</b>'s limits changed${by}`);
          break;
        case "settings_changed":
          feed("⚙️", `Extension settings changed${by}`);
          break;
      }
      duty("ext");
    },

    "extension.live"(e) {
      let x = X.exts.get(e.extension_id);
      if (!x) { x = { id: e.extension_id, name: e.extension, pending: [] }; X.exts.set(e.extension_id, x); }
      Object.assign(x, { status: "active", paused_reason: null, digest: e.digest, origin: e.origin });
      x.pending = x.pending.filter((p) => p.id !== e.version_id);
      feed("🟢", `<b>${esc(e.extension)}</b> <code>${esc(e.digest)}</code> is live`);
      caption("🟢", `${e.extension} ${e.digest} is live`, "Each workflow instance moves to the new version at its next delivery.");
    },

    "extension.activity"(e) {
      feed("📣", `<b>${esc(e.extension)}</b>: ${esc(trim(e.text, 200))}`, `workflow instance ${esc(e.workflow_instance_key)}`);
    },

    "extension.agent_run"(e) {
      feed("🤖", `<b>${esc(e.extension)}</b> asked an agent for a judgment: <b>${esc(e.name)}</b>`, `workflow instance ${esc(e.workflow_instance_key)}`);
      caption("🤖", `${e.extension} asked a short-lived agent: ${e.name}`, "It runs in its own sandbox with only the tools the extension chose, and answers in a fixed shape.");
    },
  });

  const hostList = (hs) => (hs || []).map((h) => `<code>${esc(h)}</code>`).join(", ");

  Object.assign(HANDLERS, {
    "network.changed"(e) {
      const by = e.by ? ` by ${esc(e.by)}` : "";
      const what = { rule_added: "Baseline rule added", rule_removed: "Baseline rule removed", settings: "Network settings changed" }[e.change] || "Network policy changed";
      feed(e.open ? "⚠️" : "🌐", `${what}${by}`, esc(e.summary || ""));
      if (e.open) caption("⚠️", "Every host is now open to some agents", "A * rule or ceiling lets sandboxes reach any name the egress gateway can resolve, the cluster's internal names included.");
      else caption("🌐", what, "Running sandboxes get the change within a few seconds.");
    },

    "network.requested"(e) {
      const a = agent(e.agent_id, e);
      feed("🙋", `${esc(cap(label(a)))} asks for ${hostList(e.hosts)}`, `${esc(trim(e.reason, 160))} · for ${esc(e.for || "")}${e.member_may_approve ? " · they may approve it" : " · an owner decides"}`);
      caption("🙋", `${cap(label(a))} asks to reach ${(e.hosts || []).join(", ")}`, "Nothing opens until a person approves.");
    },

    "network.decided"(e) {
      const a = agent(e.agent_id, e);
      const icon = { approved: "✅", declined: "🚫", expired: "⌛" }[e.outcome] || "•";
      const scope = e.outcome === "approved" ? (e.scope === "baseline" ? " and added to the baseline" : " for its task") : "";
      const by = e.by ? ` by ${esc(e.by)}` : e.outcome === "expired" ? ": nobody decided in time" : "";
      feed(icon, `${hostList(e.hosts)} ${esc(e.outcome)}${scope}${by}`, esc(cap(label(a))));
    },

    "network.refused"(e) {
      const a = agentBySandbox(e.sandbox) || agent(e.agent_id, e);
      feed("⛔", `${esc(cap(label(a)))} lost ${hostList(e.hosts)}`, `the ${esc(e.environment || "")} environment requests them, and the ceiling no longer covers them`);
    },
  });

  const xvisible = (t) => !S.clearedAt || (t || 0) > S.clearedAt;

  function lastDeliv(a) {
    let last = null;
    for (const d of X.deliv.values()) if (d.instance_id === a.id && (!last || d.at > last.at)) last = d;
    return last;
  }

  function instanceState(a, last = lastDeliv(a)) {
    if (a.status === "parked") return ["parked", "parked"];
    if (a.status === "done") return ["done", "finished"];
    if (a.busy) return ["running", "handling"];
    if (last?.status === "retry") return ["resuming", "retrying"];
    if (a.waits?.length || a.timers?.length) return ["suspended", "waiting"];
    return ["unknown", "idle"];
  }

  const until = (t) => {
    const d = parseAt(t) - Date.now();
    if (!t || isNaN(d)) return "";
    return d <= 0 ? "due" : "in " + ago(Date.now() - d);
  };

  function renderExtSummary() {
    const exts = [...X.exts.values()];
    if (!exts.length) { $("xsum").innerHTML = `<div class="empty">No extensions yet.</div>`; return; }
    const instances = [...X.instances.values()];
    const recent = [...X.deliv.values()].filter((d) => xvisible(d.at)).sort((a, b) => b.at - a.at).slice(0, 4);
    $("xsum").innerHTML =
      exts.map((x) => {
        const mine = instances.filter((a) => a.extension_id === x.id);
        const n = (s) => mine.filter((a) => instanceState(a)[1] === s).length;
        const st = x.status === "paused" ? `<span class="pill parked">paused</span>` : x.pending?.length ? `<span class="pill resuming">needs approval</span>` : `<span class="pill running">live</span>`;
        return `<div class="xrow"><span class="xname">${esc(x.name)}</span>${st}<span class="xcounts">${n("handling")} handling · ${n("waiting")} waiting${n("retrying") ? ` · ${n("retrying")} retrying` : ""}${n("parked") ? ` · <b class="bad">${n("parked")} parked</b>` : ""}</span></div>`;
      }).join("") +
      (recent.length ? `<div class="xrecent">${recent.map((d) => `<div>${statusDot(d.status)} ${esc(trim(what(d), 30))} <span class="dim">· ${esc(trim(d.instance || extName(d.extension_id), 22))}${d.ms != null ? " · " + ms(d.ms) : ""}</span></div>`).join("")}</div>` : "");
  }

  const statusDot = (s) => `<span class="sd ${esc(s)}"></span>`;

  const bytes = (n) => n >= 1048576 ? `${(n / 1048576).toFixed(1)} MB` : n >= 1024 ? `${(n / 1024).toFixed(1)} KB` : `${n} bytes`;
  const pct = (a, b) => b ? `${Math.floor((100 * a) / b)}%` : "";

  // What an extension holds against its ceilings.
  function holdings(u) {
    if (!u) return "";
    const c = u.workflow_instances || {};
    const lim = u.limits || {};
    const counts = `${c.active || 0} active${c.parked ? ` · <b class="bad">${c.parked} parked</b>` : ""} · ${c.done || 0} done`;
    const live = `${u.live} of ${(lim.max_workflow_instances || 0).toLocaleString()} live (${pct(u.live, lim.max_workflow_instances)})`;
    const state = `${bytes(u.state_bytes || 0)} of ${bytes(lim.max_state_bytes || 0)} state (${pct(u.state_bytes || 0, lim.max_state_bytes)})`;
    const largest = u.largest ? `<span>largest <code>${esc(trim(u.largest.key, 28))}</code> ${bytes(u.largest.state_bytes)}</span>` : "";
    const idle = u.oldest_idle ? `<span>idle longest <code>${esc(trim(u.oldest_idle.key, 28))}</code> ${ago(Date.now() - parseAt(u.oldest_idle.idle_since))}</span>` : "";
    const level = u.level === "reached" ? `<div class="xerr">At its limits: new workflow instances are refused.</div>`
      : u.level === "warning" ? `<div class="xerr">At 80% of its limits.</div>` : "";
    return `<div class="a-meta"><span>${counts}</span></div><div class="a-meta"><span>${live}</span><span>${state}</span></div>
      ${largest || idle ? `<div class="a-meta">${largest}${idle}</div>` : ""}${level}`;
  }

  function renderXStage() {
    const exts = [...X.exts.values()];
    $("xlist").innerHTML = exts.length
      ? exts.map((x) => {
          const st = x.status === "paused" ? `<span class="pill parked">paused</span>` : `<span class="pill running">live</span>`;
          const pend = (x.pending || []).map((p) => `<div class="xpend">Waiting for approval: <code>${esc(p.digest)}</code>${p.approval_error ? `<small>Nobody was asked: ${esc(p.approval_error)}</small>` : ""}</div>`).join("");
          return `<div class="xcard"><div class="a-top"><span class="xname">${esc(x.name)}</span>${st}</div>
            <div class="a-meta"><span>live <code>${esc(x.digest || "none")}</code>${x.origin ? ` · ${esc(x.origin === "build" ? "hosted" : "by URL")}` : ""}</span></div>
            ${holdings(x.usage)}
            ${x.paused_reason ? `<div class="xerr">${esc(x.paused_reason)}</div>` : ""}${pend}</div>`;
        }).join("")
      : `<div class="empty">No extensions yet.</div>`;

    const rank = (a) => ({ parked: 5, handling: 4, retrying: 3, waiting: 2, idle: 1, finished: 0 })[instanceState(a)[1]];
    const instances = [...X.instances.values()].filter((a) => xvisible(a.at) || ["parked", "handling", "retrying"].includes(instanceState(a)[1]))
      .sort((a, b) => rank(b) - rank(a) || (b.at || 0) - (a.at || 0)).slice(0, 40);
    $("xinstances").innerHTML = instances.length
      ? instances.map((a) => {
          const last = lastDeliv(a);
          const [cls, word] = instanceState(a, last);
          const retry = word === "retrying"
            ? `<div class="a-doing">${statusDot("retry")} ${esc(trim(what(last), 30))} failed (attempt ${last.attempt || 1}) · next attempt ${last.nextAt ? until(last.nextAt) : "soon"}</div>${last.error ? `<div class="xerr">${esc(trim(last.error, 200))}</div>` : ""}`
            : "";
          const waits = (a.waits || []).map((w) => `<span class="tag">wait ${esc(w.name)}${w.deadline_at ? ` · ${until(w.deadline_at)}` : ""}</span>`);
          const timers = (a.timers || []).map((t) => `<span class="tag">timer ${esc(t.name)} · ${until(t.fire_at)}</span>`);
          return `<div class="xcard instance ${X.focus === a.id ? "focus" : ""}" data-instance="${esc(a.id)}">
            <div class="a-top"><span class="a-role">${esc(extName(a.extension_id))} · ${esc(a.type || "")}</span><span class="pill ${cls}">${word}</span></div>
            <div class="a-name"><code>${esc(a.key)}</code></div>
            ${waits.length || timers.length ? `<div class="tags">${waits.join("")}${timers.join("")}</div>` : ""}
            ${a.parked_reason ? `<div class="xerr">${esc(trim(a.parked_reason, 200))}</div>` : ""}
            ${retry || (last ? `<div class="a-doing">${statusDot(last.status)} last: ${esc(trim(what(last), 40))} · ${ago(last.at)} ago</div>` : "")}
          </div>`;
        }).join("")
      : `<div class="empty">No workflow instances yet.</div>`;

    const focus = X.focus && X.instances.get(X.focus);
    const det = focus && X.detail?.id === focus.id ? X.detail : null;
    $("xstate").hidden = !focus;
    if (focus) {
      const json = !det ? "loading…" : det.state == null ? "no state yet" : JSON.stringify(det.state, null, 2);
      if ($("xstate-body").textContent !== json) $("xstate-body").textContent = json;
      $("xstate-title").innerHTML = `State of <code>${esc(focus.key)}</code>${det?.status ? ` · ${esc(det.status)}` : ""}`;
    }
    $("xdeliv-note").innerHTML = focus
      ? `for <code>${esc(focus.key)}</code> · <button class="link" id="xunfocus">show all</button>`
      : "each event a workflow instance handled; click one for its calls";
    const list = [...X.deliv.values()].filter((d) => (!X.focus || d.instance_id === X.focus) && xvisible(d.at))
      .sort((a, b) => b.at - a.at).slice(0, 60);
    $("xdeliv").innerHTML = list.length
      ? list.map((d) => {
          const open = X.open.has(d.id);
          const seen = X.calls.get(d.id) || [];
          const tagged = seen.some((c) => c.attempt != null);
          const cur = d.attempt || Math.max(1, ...seen.map((c) => c.attempt || 0));
          const calls = tagged ? seen.filter((c) => c.attempt === cur) : seen;
          const earlier = cur - 1;
          const attemptNote = earlier > 0
            ? `<div class="dim">${tagged ? `attempt ${cur}'s calls · ${earlier} earlier attempt${earlier === 1 ? "" : "s"}` : `calls journaled across ${cur} attempts`}</div>`
            : "";
          const none = tagged || earlier > 0
            ? `no calls in attempt ${cur}${d.status === "running" ? " yet" : ""}`
            : d.calls ? `${d.calls} calls, made before this page opened` : "no calls";
          const run = d.status === "running" ? ms(Date.now() - (d.startedAt || d.at)) : d.ms != null ? ms(d.ms) : "";
          const detail = open
            ? `<div class="xdetail">${attemptNote}${calls.length ? calls.map((c) => `<div>${c.ok ? "↗" : "⛔"} <code>${esc(c.action)}</code> ${esc(c.detail || "")}${c.ok ? "" : ` <b class="bad">${esc(c.code)}</b>`}</div>`).join("") : `<div class="dim">${none}</div>`}
                ${d.waits?.length ? `<div>waits: ${esc(d.waits.join(", "))}</div>` : ""}${d.timers?.length ? `<div>timers: ${esc(d.timers.join(", "))}</div>` : ""}
                ${d.done ? `<div>the workflow instance finished</div>` : ""}${d.error ? `<div class="xerr">${esc(trim(d.error, 400))}</div>` : ""}</div>`
            : "";
          return `<div class="xd ${open ? "open" : ""}" data-deliv="${esc(d.id)}">
            <div class="xd-row">${statusDot(d.status)}<span class="xd-t">${new Date(d.at).toLocaleTimeString([], { hour12: false })}</span>
            <span class="xd-what"><b>${esc(extName(d.extension_id))}</b> · ${esc(what(d))}<small>${esc(d.instance || "")}${d.attempt > 1 ? ` · attempt ${d.attempt}` : ""}</small></span>
            <span class="xd-ms">${run}</span><span class="xd-calls">${calls.length || d.calls || 0} calls</span></div>${detail}</div>`;
        }).join("")
      : `<div class="empty">No deliveries yet.</div>`;
  }

  async function loadInstance(id) {
    try {
      const r = await fetch("/api/v0/workflow-instances/" + encodeURIComponent(id), {
        headers: { authorization: "Bearer " + S.token, "bree-org": org, accept: "application/json" },
      });
      if (!r.ok) throw new Error("HTTP " + r.status);
      const { workflow_instance: instance, deliveries } = await r.json();
      X.detail = { id, state: instance.state, status: instance.status };
      for (const d of deliveries || []) {
        if (!X.calls.has(d.id) && d.calls?.length)
          X.calls.set(d.id, d.calls.map((c) => ({ action: c.action, ok: c.status === "done", detail: c.request?.path || c.request?.url?.split("?")[0] || c.request?.title || c.request?.name || "" })));
      }
    } catch (e) {
      X.detail = { id, state: "couldn't load the workflow instance: " + e.message };
    }
    renderXStage();
  }

  function setView(v) {
    S.view = v;
    document.body.classList.toggle("view-ext", v === "extensions");
    document.querySelectorAll(".view").forEach((b) => b.classList.toggle("on", b.dataset.view === v));
    history.replaceState(null, "", v === "extensions" ? "#extensions" : location.pathname + location.search);
    renderAll();
  }

  document.addEventListener("click", (ev) => {
    const view = ev.target.closest("[data-view]");
    if (view) return setView(view.dataset.view);
    const chip = ev.target.closest(".chip");
    if (chip) {
      S.filter = chip.dataset.cat;
      document.querySelectorAll(".chip").forEach((c) => c.classList.toggle("on", c === chip));
      for (const li of $("feed").children) li.hidden = !!S.filter && li.dataset.cat !== S.filter;
      return;
    }
    if (ev.target.id === "xunfocus") { X.focus = null; return renderXStage(); }
    const card = ev.target.closest("[data-instance]");
    if (card) {
      X.focus = X.focus === card.dataset.instance ? null : card.dataset.instance;
      if (X.focus) loadInstance(X.focus);
      return renderXStage();
    }
    const row = ev.target.closest("[data-deliv]");
    if (row) {
      const id = row.dataset.deliv;
      X.open.has(id) ? X.open.delete(id) : X.open.add(id);
      renderXStage();
    }
  });

  setView(S.view);

  // ---------- controls ----------

  $("clear").addEventListener("click", () => {
    S.clearedAt = Date.now();
    localStorage.setItem(clearKey, String(S.clearedAt));
    S.chat = [];
    S.doing.clear();
    S.lastWake = null;
    $("feed").innerHTML = "";
    caption("✦", "Stage cleared. Mention Bree in Slack.", "Everything Bree does behind that conversation will appear here as it happens.");
    renderAll();
  });

  setInterval(() => {
    renderFloor();
    renderAgents();
    renderNodes();
    if (S.view === "extensions") renderXStage();
  }, 1000);

  if (!org) {
    caption("❓", "Which organization?", "Open this page as /activity?org=<organization>.");
  } else {
    connect();
  }
})();
