// NCM page: /api/ncm (status, tasks) and POST /api/ncm/:task with levels.
(function () {
  "use strict";

  var $ = function (id) { return document.getElementById(id); };
  var tasks = {}, last = null, replayTimer = null;

  var EXAMPLES = {
    translate_de_en: {
      "Pump report": "Die Pumpe ist in der Nacht zweimal ausgefallen, weil der Druck zu hoch war. Bitte prüfen Sie das Ventil morgen früh.",
      "Operator note": "Der Sensor an Linie drei meldet seit gestern falsche Temperaturwerte. Wir haben ihn neu gestartet, aber das Problem besteht weiter.",
      "News": "Die Regierung hat neue Gesetze zum Klimaschutz beschlossen. Sie sollen im nächsten Jahr in Kraft treten."
    }
  };

  function api(path, opts) {
    return fetch(path, Object.assign({ credentials: "same-origin" }, opts || {}))
      .then(function (r) { return r.json().then(function (d) { if (!r.ok) throw new Error(d.error || r.status); return d; }); });
  }

  function loadStatus() {
    return api("/api/ncm").then(function (s) {
      tasks = s.tasks || {};
      var p = $("w-status");
      if (s.running) { p.className = "pill ok"; p.textContent = s.ready ? "running" : "starting"; }
      else { p.className = "pill"; p.textContent = "stopped"; }
      var w = s.worker || {};
      var bits = [];
      if (w.device) bits.push(w.device + ", torch " + w.torch + ", " + w.threads + " threads");
      bits.push(s.loaded && s.loaded.length ? "loaded: " + s.loaded.join(", ") : "no model loaded");
      if (!s.running) bits.push("starts on the first request");
      if (s.last_error && s.last_error !== "null") bits.push("last error: " + s.last_error);
      $("w-detail").textContent = bits.join(" · ");
      var sel = $("task");
      if (!sel.options.length) {
        Object.keys(tasks).sort().forEach(function (k) {
          var o = document.createElement("option"); o.value = k;
          o.textContent = tasks[k].title || k; sel.appendChild(o);
        });
        sel.value = tasks.translate_de_en ? "translate_de_en" : sel.value;
        onTask();
      }
      $("first-note").hidden = (s.loaded || []).indexOf(sel.value) >= 0;
      return s;
    }).catch(function (e) { showError("Status: " + e.message); });
  }

  function onTask() {
    var t = tasks[$("task").value] || {};
    $("task-desc").textContent = (t.experimental ? "Experimental. " : "") + (t.description || "");
    $("input").placeholder = t.input || "";
    var ex = EXAMPLES[$("task").value] || {}, sel = $("example");
    sel.innerHTML = "";
    Object.keys(ex).forEach(function (k) { var o = document.createElement("option"); o.value = k; o.textContent = k; sel.appendChild(o); });
    $("input").value = ex[sel.value] || "";
  }

  function run() {
    var task = $("task").value, text = $("input").value.trim();
    if (!text) return;
    showError(null);
    // translation works sentence by sentence; summaries take the whole text
    var inputs = task === "translate_de_en" ? text.split(/(?<=[.!?])\s+/).filter(Boolean) : [text];
    setOut("warn", "generating…");
    $("run").disabled = true;
    $("final").textContent = "";
    $("levels").innerHTML = "";
    $("out-meta").textContent = "";
    api("/api/ncm/" + encodeURIComponent(task), {
      method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify({ inputs: inputs, levels: true })
    }).then(function (r) {
      last = r;
      $("final").textContent = r.outputs.map(function (o) { return o.text; }).join(" ");
      $("out-meta").textContent = r.ms + " ms model · " + r.wall_ms + " ms in all · " + r.outputs.length +
        (r.outputs.length === 1 ? " input" : " inputs") + (r.outputs.some(function (o) { return o.truncated; }) ? " · input truncated" : "");
      setOut("ok", "done");
      renderLevels(r, true);
      $("replay").disabled = false;
    }).catch(function (e) {
      setOut("err", "failed");
      showError(e.message);
    }).then(function () { $("run").disabled = false; loadStatus(); });
  }

  // One row per level; the inputs of a batch side by side, joined.
  function renderLevels(r, animate) {
    clearInterval(replayTimer);
    var n = r.outputs[0].levels ? r.outputs[0].levels.length : 0, ol = $("levels");
    ol.innerHTML = "";
    for (var i = 0; i < n; i++) {
      var li = document.createElement("li");
      var lv = document.createElement("span"); lv.className = "lv"; lv.textContent = "level " + (i + 1);
      var tx = document.createElement("span"); tx.className = "tx";
      tx.textContent = r.outputs.map(function (o) { return o.levels[i]; }).join(" ").trim();
      li.appendChild(lv); li.appendChild(tx);
      if (i === n - 1) li.className = "last";
      if (animate) li.classList.add("hidden");
      ol.appendChild(li);
    }
    if (animate) {
      var k = 0, rows = ol.children;
      replayTimer = setInterval(function () {
        if (k >= rows.length) { clearInterval(replayTimer); return; }
        rows[k++].classList.remove("hidden");
      }, 220);
    }
  }

  function setOut(cls, label) { var p = $("out-status"); p.className = "pill " + cls; p.textContent = label; }
  function showError(m) { var e = $("error"); e.hidden = !m; e.textContent = m || ""; }

  $("task").onchange = function () { onTask(); loadStatus(); };
  $("example").onchange = function () { $("input").value = (EXAMPLES[$("task").value] || {})[$("example").value] || ""; };
  $("run").onclick = run;
  $("replay").onclick = function () { if (last) renderLevels(last, true); };
  $("input").addEventListener("keydown", function (e) {
    if ((e.ctrlKey || e.metaKey) && e.key === "Enter") { e.preventDefault(); run(); }
  });
  loadStatus();
  setInterval(loadStatus, 15000);
})();
