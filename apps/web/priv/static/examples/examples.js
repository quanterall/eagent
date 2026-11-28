// examples page: /api/eagents/examples (eagent_examples)
(function () {
  "use strict";

  var $ = function (id) { return document.getElementById(id); };

  function el(tag, cls, text) {
    var n = document.createElement(tag);
    if (cls) n.className = cls;
    if (text !== undefined && text !== null) n.textContent = text;
    return n;
  }

  function api(path, method) {
    return fetch(path, { method: method || "GET", credentials: "same-origin",
                         headers: { "content-type": "application/json" }, body: method === "POST" ? "{}" : undefined })
      .then(function (r) {
        return r.json().catch(function () { return {}; }).then(function (d) {
          if (r.status === 401) throw new Error("Not signed in to eagent.");
          if (!r.ok) throw new Error(d.error || ("HTTP " + r.status));
          return d;
        });
      });
  }

  function showError(m) { var e = $("error"); e.hidden = !m; e.textContent = m || ""; }

  function load() {
    return api("/api/eagents/examples").then(function (d) { render(d.scenarios || []); })
      .catch(function (e) { showError("Could not load the examples: " + e.message); });
  }

  function render(list) {
    var box = $("scenarios");
    box.innerHTML = "";
    list.forEach(function (s) { box.appendChild(card(s)); });
  }

  function card(s) {
    var c = el("section", "card scenario");
    var head = el("div", "scenario-head");
    var t = el("div");
    t.appendChild(el("h2", null, s.title));
    head.appendChild(t);
    var acts = el("div", "actions");
    var install = el("button", null, s.installed ? "Reset" : "Install");
    install.title = s.installed ? "Delete and recreate its instances (learned procedures and alerts go too)" : "Create its instances and documents";
    install.onclick = function () { busy(install, "…"); api("/api/eagents/examples/" + s.id + "/install", "POST")
      .then(load).catch(function (e) { showError(e.message); load(); }); };
    acts.appendChild(install);
    if (s.installed) {
      var rm = el("button", null, "Remove");
      rm.onclick = function () { busy(rm, "…"); api("/api/eagents/examples/" + s.id + "/remove", "POST")
        .then(load).catch(function (e) { showError(e.message); load(); }); };
      acts.appendChild(rm);
    }
    head.appendChild(acts);
    c.appendChild(head);
    c.appendChild(el("p", "summary", s.summary));
    var chips = el("div", "chips");
    s.instances.forEach(function (i) {
      var a = el("a", "chip");
      a.href = "/eagents#window=1h&instance=" + encodeURIComponent(i.id);
      a.title = s.installed ? "Open the dashboard for this instance" : "Not installed yet";
      a.appendChild(el("b", null, i.name));
      a.appendChild(document.createTextNode(" · " + i.id + " · " + i.kind));
      chips.appendChild(a);
    });
    c.appendChild(chips);
    var ol = el("ol", "steps");
    s.steps.forEach(function (st, k) {
      var li = el("li", "step");
      var h = el("div", "step-head");
      h.appendChild(el("span", "n", String(k + 1)));
      h.appendChild(el("h3", null, st.title));
      var b = el("button", null, "Run");
      b.disabled = !s.installed;
      if (!s.installed) b.title = "Install the scenario first";
      var res = el("div", "result");
      b.onclick = function () { runStep(s, k + 1, b, res); };
      h.appendChild(b);
      li.appendChild(h);
      li.appendChild(el("p", "explain", st.explain));
      li.appendChild(res);
      ol.appendChild(li);
    });
    c.appendChild(ol);
    return c;
  }

  function busy(b, label) { b.disabled = true; b.textContent = label; }

  function runStep(s, n, btn, res) {
    showError(null);
    busy(btn, "Running…");
    res.innerHTML = "";
    res.appendChild(el("div", "running", "Running: questions to a model and monitoring analyses can take a minute."));
    api("/api/eagents/examples/" + s.id + "/" + n, "POST")
      .then(function (d) {
        res.innerHTML = "";
        d.actions.forEach(function (a) { res.appendChild(action(a)); });
        res.appendChild(el("div", "act meta", "step took " + fmtMs(d.ms) + " · see the dashboard for the runs, alerts and the owners map"));
      })
      .catch(function (e) { res.innerHTML = ""; res.appendChild(el("div", "act check bad", e.message)); })
      .then(function () { btn.disabled = false; btn.textContent = "Run again"; });
  }

  function action(a) {
    var d;
    if (a.action === "metrics") {
      d = el("div", "act");
      d.appendChild(el("span", "who", a.instance));
      d.appendChild(document.createTextNode("reports " + Object.keys(a.values).map(function (k) {
        return k + " = " + a.values[k]; }).join(", ")));
      return d;
    }
    if (a.action === "check") {
      var bad = (a.results || []).some(function (r) { return r.state === "abnormal" || r.state === "error"; });
      d = el("div", "act check " + (bad ? "bad" : "good"));
      d.appendChild(el("span", "who", a.instance));
      d.appendChild(document.createTextNode("monitoring check: "));
      (a.results || []).forEach(function (r, i) {
        var s = el("span", "state-" + (r.state === "ok" || r.state === "abnormal" || r.state === "error" ? r.state : "other"),
                   (i ? ", " : "") + (r.key || "") + " " + (r.state === "ok" ? "✓ ok" : r.state === "abnormal" ? "! abnormal" : r.state));
        d.appendChild(s);
      });
      (a.open_alerts || []).forEach(function (al) {
        var deps = (al.dependencies || []).map(function (x) { return x.id + " " + x.state; }).join(", ");
        d.appendChild(el("div", "meta", "open alert " + al.key + (al.value !== undefined ? " = " + al.value : "") +
                                         (deps ? " · dependencies: " + deps : "")));
        if (al.analysis) d.appendChild(el("div", "analysis", al.analysis));
        else if (al.analysis_status === "running") d.appendChild(el("div", "analysis",
          "The instance's model is analysing this alert; the analysis will appear on the dashboard (Monitoring)."));
      });
      return d;
    }
    if (a.action === "ask") {
      d = el("div", "act ask");
      d.appendChild(el("span", "who", a.instance));
      d.appendChild(el("span", "q", "“" + a.message + "”"));
      if (a.error) { d.appendChild(el("div", "reply state-error", a.error)); return d; }
      d.appendChild(el("div", "reply", a.reply));
      var m = el("div", "meta");
      var local = a.path === "fast";
      m.appendChild(el("span", "badge " + (local ? "local" : "model"), local ? "local (learned procedure)" : "through the model"));
      m.appendChild(document.createTextNode(fmtMs(a.ms) +
        (a.tools && a.tools.length ? " · tools: " + a.tools.join(", ") : "") +
        (a.escalated ? " · handed over: " + a.escalated : "") +
        (a.feedback ? " · marked " + a.feedback : "")));
      d.appendChild(m);
      return d;
    }
    return el("div", "act", JSON.stringify(a));
  }

  function fmtMs(ms) { return ms >= 1000 ? (ms / 1000).toFixed(1) + " s" : ms + " ms"; }

  load();
})();
