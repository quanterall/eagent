// eagent instance page: one instance — ask it, its metrics, documents, commerce, files, follow-ups and notes,
// procedures, golden cases, history. The API calls are the public /api/v1 ones.
(function () {
  "use strict";
  var $ = EA.$, el = EA.el, clear = EA.clear, api = EA.api;
  var id = new URLSearchParams(location.search).get("id");
  var P = null, conv = "web-" + Date.now(), minutes = 60;
  var V = "/api/v1/instances/" + encodeURIComponent(id || "");

  function fail(e) { var b = $("error"); b.hidden = false; b.textContent = String(e && e.message || e); }
  function ok() { $("error").hidden = true; }
  function note(box, text) { clear(box).appendChild(el("p", { cls: "muted", text: text })); }

  // -- header -------------------------------------------------------------------------
  function header(o) {
    P = o.profile || {};
    document.title = (P.name || id) + " · eagent";
    $("title").textContent = P.name || id;
    var owner = P.owner ? (P.owner.name || "") + (P.owner.contact ? " (" + P.owner.contact + ")" : "") : "no owner set";
    $("subtitle").textContent = [id, P.kind, "owner: " + owner, (P.tools || []).length + " tools",
      o.agent && o.agent.running ? "agent running" : "agent idle"].join(" · ");
    var a = clear($("head-actions"));
    a.appendChild(el("a", { href: "/eagents/edit.html?id=" + encodeURIComponent(id), text: "Edit the profile" }));
    a.appendChild(document.createTextNode(" · "));
    a.appendChild(el("a", { href: "/eagents?instance=" + encodeURIComponent(id), text: "On the dashboard" }));
    var m = o.metrics || {};
    if ((m.declared_not_reporting || []).length)
      a.appendChild(el("span", { cls: "pill warn", style: "margin-left:12px", text: "silent: " + m.declared_not_reporting.join(", ") }));
  }

  // -- chat ---------------------------------------------------------------------------
  function bubble(who, node) {
    var b = el("div", { cls: "msg " + who }, [node]);
    $("chat-log").appendChild(b);
    b.scrollIntoView({ block: "nearest" });
    return b;
  }
  function steps(r) {
    var s = [];
    (r.phase_trace || []).forEach(function (p) { if (p.phase === "execute") (p.data.steps || []).forEach(function (x) { s.push(x.tool + (x.ok === false ? " (failed)" : "")); }); });
    return s;
  }
  function answer(r, q) {
    var box = el("div");
    box.appendChild(EA.md(r.reply || "(no answer)"));
    var path = r.path === "fast" ? "from a learned procedure, no model" : r.path === "deep" ? "through the model" : r.path;
    var meta = [path, Math.round((r.duration_ms || 0) / 100) / 10 + " s"];
    var st = steps(r); if (st.length) meta.push("tools: " + st.join(", "));
    if (r.escalated) meta.push("handed to the model: " + r.escalated);
    if (r.model_fallback) meta.push("the smaller model answered");
    var info = el("div", { cls: "meta muted", text: meta.join(" · ") });
    box.appendChild(info);
    if (r.run_id) {
      var fb = el("div", { cls: "feedback" });
      var good = el("button", { text: "👍 right", onclick: function () { send(true); } });
      var bad = el("button", { text: "👎 wrong", onclick: function () {
        var c = prompt("What is the right answer? (it becomes a golden case; leave empty to skip)", "");
        send(false, c);
      } });
      function send(helpful, correct) {
        good.disabled = bad.disabled = true;
        var body = { run_id: r.run_id, helpful: helpful };
        if (correct) body.correct_answer = correct;
        api("POST", V + "/feedback", body).then(function (x) {
          fb.appendChild(el("span", { cls: "muted", text: " recorded" + (x && x.suggested_case ? ": suggested as a golden case" : correct ? ": saved as a golden case" : "") }));
          loadGolden();
        }, fail);
      }
      fb.appendChild(good); fb.appendChild(bad);
      box.appendChild(fb);
    }
    return box;
  }
  function ask(q) {
    bubble("me", el("div", { text: q }));
    var wait = bubble("them", el("div", { cls: "muted", text: "thinking…" }));
    var t0 = Date.now(), timer = setInterval(function () { wait.firstChild.textContent = "thinking… " + Math.round((Date.now() - t0) / 1000) + " s"; }, 1000);
    $("chat-send").disabled = true;
    return api("POST", V + "/jobs", { message: q, mode: "deep", conversation_id: conv, requester: "web" }).then(function (j) {
      return new Promise(function (res, rej) {
        (function poll() {
          api("GET", V + "/jobs/" + encodeURIComponent(j.job_id)).then(function (s) {
            if (s.status === "running") setTimeout(poll, 1500); else res(s);
          }, rej);
        })();
      });
    }).then(function (s) {
      clear(wait);
      wait.appendChild(s.status === "done" ? answer(s.result, q) : el("div", { cls: "error", text: "failed: " + (s.error || s.status) }));
    }, function (e) { clear(wait).appendChild(el("div", { cls: "error", text: String(e.message || e) })); })
      .then(function () { clearInterval(timer); $("chat-send").disabled = false;
                          // an answer may teach a procedure, plan a follow-up, add to the history
                          loadFollowups(); loadProcedures(); loadHistory(); });
  }

  // -- metrics ------------------------------------------------------------------------
  var SVGNS = "http://www.w3.org/2000/svg";
  function s(tag, a) { var n = document.createElementNS(SVGNS, tag); Object.keys(a).forEach(function (k) { n.setAttribute(k, a[k]); }); return n; }
  function chart(samples, range, unit) {
    var W = 320, H = 90, pad = 4, svg = s("svg", { viewBox: "0 0 " + W + " " + H, class: "spark", preserveAspectRatio: "none" });
    if (!samples.length) return el("p", { cls: "muted", text: "no readings in this window" });
    var ts = samples.map(function (x) { return x.ts; }), vs = samples.map(function (x) { return x.value; });
    var lo = Math.min.apply(null, vs), hi = Math.max.apply(null, vs);
    if (range && typeof range.min === "number") lo = Math.min(lo, range.min);
    if (range && typeof range.max === "number") hi = Math.max(hi, range.max);
    if (hi === lo) { hi += 1; lo -= 1; }
    var t0 = Date.now() - minutes * 60000, t1 = Date.now();
    var X = function (t) { return pad + (W - 2 * pad) * (t - t0) / (t1 - t0); }, Y = function (v) { return H - pad - (H - 2 * pad) * (v - lo) / (hi - lo); };
    if (range && (typeof range.min === "number" || typeof range.max === "number")) {
      var ymax = Y(typeof range.max === "number" ? range.max : hi), ymin = Y(typeof range.min === "number" ? range.min : lo);
      svg.appendChild(s("rect", { x: pad, y: ymax, width: W - 2 * pad, height: Math.max(1, ymin - ymax), class: "band" }));
    }
    var d = samples.map(function (x, i) { return (i ? "L" : "M") + X(x.ts).toFixed(1) + "," + Y(x.value).toFixed(1); }).join("");
    svg.appendChild(s("path", { d: d, class: "line" }));
    samples.forEach(function (x) {
      var out = range && ((typeof range.min === "number" && x.value < range.min) || (typeof range.max === "number" && x.value > range.max));
      if (out) svg.appendChild(s("circle", { cx: X(x.ts), cy: Y(x.value), r: 2.2, class: "out" }));
    });
    return svg;
  }
  function loadMetrics() {
    var box = $("metrics");
    var dev = (P && P.device) || id;
    return api("GET", "/api/v1/devices/" + encodeURIComponent(dev) + "/metrics").then(function (d) {
      var ranges = {}; ((P && P.metrics) || []).forEach(function (m) { ranges[m.name] = m; });
      clear(box);
      var ms = (d.metrics || []).map(function (m) { return m.metric; });
      if (!ms.length) { note(box, "No readings yet."); return; }
      return Promise.all(ms.map(function (m) {
        return api("GET", "/api/v1/devices/" + encodeURIComponent(dev) + "/metrics?metric=" + encodeURIComponent(m) +
                   "&window_minutes=" + minutes + "&limit=500").then(function (x) { return [m, x]; }, function () { return [m, null]; });
      })).then(function (all) {
        all.forEach(function (p) {
          var m = p[0], x = p[1] || {}, r = ranges[m] || {}, sm = x.summary || {};
          var last = sm.last, out = typeof last === "number" && ((typeof r.min === "number" && last < r.min) || (typeof r.max === "number" && last > r.max));
          var hasMin = typeof r.min === "number", hasMax = typeof r.max === "number";
          var rng = hasMin && hasMax ? "normal " + r.min + "–" + r.max : hasMax ? "normal ≤ " + r.max : hasMin ? "normal ≥ " + r.min : "no range set";
          box.appendChild(el("div", { cls: "metric" + (out ? " abnormal" : "") }, [
            el("div", { cls: "metric-head" }, [el("span", { cls: "mono", text: m }), el("span", { cls: "dim", text: r.description || "" })]),
            el("div", { cls: "metric-now" }, [el("strong", { text: EA.num(last) + (r.unit ? " " + r.unit : "") }),
                                              el("span", { cls: "muted", text: " " + rng + (sm.slope_per_min ? " · trend " + EA.num(sm.slope_per_min) + "/min" : "") })]),
            chart(x.samples || [], r, r.unit)]));
        });
      });
    }, function (e) { note(box, e.status === 404 ? "No readings from this device yet." : String(e.message)); });
  }

  // -- documents ----------------------------------------------------------------------
  function domain() { return (P && P.docs_domain) || id; }
  function loadDocs() {
    var box = $("docs");
    return api("GET", "/api/v1/knowledge/" + encodeURIComponent(domain()) + "/sources").then(function (d) {
      clear(box);
      if (!d.sources.length) { note(box, "No documents yet: add a manual below."); return; }
      var t = el("table", {}, [el("thead", {}, [el("tr", {}, [el("th", { text: "Document" }), el("th", { text: "Chunks" }), el("th", { text: "" })])])]);
      var b = el("tbody");
      d.sources.forEach(function (x) {
        b.appendChild(el("tr", {}, [el("td", { cls: "mono", text: x.source }), el("td", { text: String(x.chunks) }),
          el("td", {}, [el("button", { text: "Remove", onclick: function () {
            if (!confirm("Remove " + x.source + " from " + domain() + "?")) return;
            api("DELETE", "/api/v1/knowledge/" + encodeURIComponent(domain()) + "?source=" + encodeURIComponent(x.source)).then(loadDocs, fail);
          } })])]));
      });
      t.appendChild(b); box.appendChild(el("div", { cls: "table-wrap" }, [t]));
    }, function (e) { note(box, e.status === 404 ? "No documents yet: add a manual below." : String(e.message)); });
  }
  function searchDocs(q) {
    var box = clear($("doc-hits"));
    return api("POST", "/api/v1/knowledge/search", { domain: domain(), query: q, k: 5 }).then(function (d) {
      var hits = d.results || [];
      if (!hits.length) { note(box, "Nothing found."); return; }
      hits.forEach(function (h) {
        var m = h.metadata || {};
        box.appendChild(el("div", { cls: "hit" }, [
          el("div", { cls: "muted", text: (m.source || h.id) + (m.heading ? " › " + m.heading : "") + " · " + EA.num(h.score) + (m.match === "keywords" ? " (by its words)" : "") }),
          el("div", { text: String(h.text || m.text || "").slice(0, 500) })]));
      });
    }, fail);
  }
  function upload(file) {
    var msg = $("doc-msg");
    msg.textContent = "reading " + file.name + "…";
    return file.text().then(function (text) {
      msg.textContent = "adding " + file.name + " (embedding takes a moment)…";
      return api("POST", "/api/v1/knowledge/ingest", { domain: domain(), source: file.name, text: text,
                                                      format: /\.(md|markdown)$/i.test(file.name) ? "markdown" : "text" });
    }).then(function (r) { msg.textContent = file.name + ": " + r.chunks + " chunks" + (r.replaced ? ", replacing " + r.replaced : ""); loadDocs(); },
            function (e) { msg.textContent = "not added: " + e.message; });
  }

  // -- commerce: shown only when it sells or buys --------------------------------------
  function money(amount, currency, decimals) {
    var c = String(currency || "").toLowerCase(), d = typeof decimals === "number" ? decimals : (c === "usdc" ? 6 : 2);
    var s = ((Number(amount) || 0) / Math.pow(10, d)).toFixed(d);
    if (d > 2) s = s.replace(/0+$/, "").replace(/\.(\d)?$/, function (m, x) { return "." + (x || "0") + "0"; });
    return s + " " + c.toUpperCase();
  }
  function small(head, rows, empty) {
    if (!rows.length) return el("p", { cls: "muted", text: empty });
    return el("div", { cls: "table-wrap" }, [el("table", {}, [el("thead", {}, [el("tr", {}, head.map(function (h) { return el("th", { text: h }); }))]),
                                                            el("tbody", {}, rows)])]);
  }
  function loadCommerce() {
    return api("GET", V + "/commerce").then(function (o) {
      if (!o.sells && !o.buys) return;
      $("commerce-card").hidden = false;
      $("commerce-more").href = "/eagents/commerce.html?instance=" + encodeURIComponent(id);
      var box = clear($("commerce"));
      var waiting = (o.purchases || []).filter(function (p) { return p.status === "awaiting_approval"; }).length;
      var unknown = (o.unknown || []).length + (o.purchases || []).filter(function (p) { return p.status === "outcome_unknown"; }).length;
      if (waiting || unknown) {
        box.appendChild(el("p", {}, [waiting ? el("span", { cls: "pill warn", text: waiting + " purchase" + (waiting > 1 ? "s" : "") + " to approve" }) : null, " ",
          unknown ? el("a", { href: "/eagents/commerce.html?instance=" + encodeURIComponent(id) + "#decide" },
                       [el("span", { cls: "pill err", text: unknown + " awaiting a decision" })]) : null]));
      }
      if (o.sells) {
        box.appendChild(el("h3", { text: "Sells (" + (o.sells.protocols || []).join(", ") + ")" }));
        box.appendChild(small(["Product", "Price", "Stock"], (o.sells.products || []).map(function (p) {
          return el("tr", {}, [el("td", {}, [el("span", { cls: "mono", text: p.sku }), " ", el("span", { cls: "muted", text: p.name || "" })]),
            el("td", { cls: "money", text: money(p.price, p.currency, p.decimals) }),
            el("td", { text: String(p.stock) + (p.held ? " (" + p.held + " held)" : "") })]);
        }), "No products."));
        box.appendChild(small(["Last sales", "", ""], (o.sales || []).slice(0, 5).map(function (x) {
          return el("tr", {}, [el("td", { text: EA.fmtTime(x.at) }), el("td", { text: x.qty + " × " + x.product }),
                               el("td", { cls: "money", text: money(x.total, x.currency) })]);
        }), "No sales yet."));
      }
      if (o.buys) {
        box.appendChild(el("h3", { text: "Buys" }));
        box.appendChild(small(["Last purchases", "", "", ""], (o.purchases || []).slice(0, 5).map(function (p) {
          return el("tr", {}, [el("td", { text: EA.fmtTime(p.at) }), el("td", { text: (p.qty || "") + " × " + (p.sku || "") + " from " + (p.seller || "") }),
                               el("td", { cls: "money", text: money(p.amount, p.currency) }),
                               el("td", {}, [el("span", { cls: "pill", text: String(p.status || "").replace(/_/g, " ") })])]);
        }), "No purchases yet."));
      }
    }, function () {});
  }

  // -- files: shown only when the profile has `files` ------------------------------------
  var F = null;
  function fsize(n) { return n >= 1048576 ? (n / 1048576).toFixed(1) + " MB" : n >= 1024 ? Math.round(n / 1024) + " KB" : n + " B"; }
  function filesPath() { var r = $("files-path").value.replace(/^\/+|\/+$/g, ""); return $("files-root").value + (r ? "/" + r : ""); }
  function loadFiles() {
    return api("GET", V + "/files").then(function (o) {
      if (!o.files) return;
      F = o; $("files-card").hidden = false;
      var sel = $("files-root");
      if (!sel.options.length) (o.roots || []).forEach(function (r) { sel.appendChild(el("option", { value: r.name, text: r.name })); });
      archivesFiles(o);
      return listFiles();
    }, function () {});
  }
  function listFiles() {
    var box = clear($("files-list"));
    return api("GET", V + "/files/list?path=" + encodeURIComponent(filesPath()) + "&sort=" + $("files-sort").value).then(function (d) {
      if (!d.entries.length) { note(box, "Empty."); return; }
      box.appendChild(small(["Name", "Kind", "Size", "Modified"], d.entries.map(function (e) {
        var name = e.type === "directory"
          ? el("a", { href: "#", text: e.name + "/", onclick: function (ev) {
              ev.preventDefault(); var p = $("files-path").value.replace(/\/+$/, ""); $("files-path").value = (p ? p + "/" : "") + e.name; listFiles(); } })
          : el("span", { cls: "mono", text: e.name });
        return el("tr", {}, [el("td", {}, [name]), el("td", { cls: "muted", text: e.kind }),
                             el("td", { text: e.type === "regular" ? fsize(e.size) : "" }), el("td", { text: EA.fmtTime(e.mtime) })]);
      }), "Empty."));
      if (d.total > d.entries.length) box.appendChild(el("p", { cls: "muted", text: d.entries.length + " of " + d.total + " shown" }));
    }, function (e) { note(box, e.message); });
  }
  function planFiles(apply) {
    var out = clear($("files-plan-out")), body = { path: filesPath(), by: $("files-by").value };
    return api("POST", V + "/files/" + (apply ? "organize" : "plan"), body).then(function (r) {
      if (apply) {
        $("files-apply").disabled = true;
        note(out, r.moved + " moved" + (r.skipped.length ? ", " + r.skipped.length + " skipped" : "") + ".");
        return listFiles();
      }
      if (!r.moves.length) { note(out, "Nothing to move."); $("files-apply").disabled = true; return; }
      out.appendChild(small(["Moves", ""], r.moves.slice(0, 50).map(function (m) {
        return el("tr", {}, [el("td", { cls: "mono", text: m.from }), el("td", { cls: "mono", text: "→ " + m.to })]);
      }), ""));
      if (r.moves.length > 50) out.appendChild(el("p", { cls: "muted", text: "and " + (r.moves.length - 50) + " more" }));
      $("files-apply").disabled = false;
    }, function (e) { note(out, e.message); });
  }
  function archivesFiles(o) {
    var box = clear($("files-archives"));
    var dests = o.destinations || [];
    box.appendChild(el("h3", { text: "Archives (in " + o.archives_dir + ")" }));
    box.appendChild(small(["Archive", "Size", "SHA-256", "Send"], (o.archives || []).map(function (a) {
      var dsel = el("select", {}, dests.map(function (d) { return el("option", { value: d.name, title: d.target, text: d.name }); }));
      var go = el("button", { text: "Send", onclick: function (ev) {
        ev.target.disabled = true;
        api("POST", V + "/files/send", { archive: a.name, destination: dsel.value }).then(function () { return loadFiles(); },
          function (e) { ev.target.disabled = false; fail(e); });
      } });
      return el("tr", {}, [el("td", { cls: "mono", title: (a.sources || []).join(", "), text: a.name }), el("td", { text: fsize(a.size) }),
        el("td", { cls: "mono", title: a.sha256, text: a.sha256.slice(0, 12) + "…" }),
        el("td", {}, dests.length ? [el("div", { cls: "actions" }, [dsel, go])] : [el("span", { cls: "muted", text: "no destinations listed" })])]);
    }), "No archives yet."));
    if ((o.sends || []).length) {
      box.appendChild(el("h3", { text: "Sends" }));
      box.appendChild(small(["When", "Archive", "To", "State"], o.sends.slice(0, 10).map(function (x) {
        return el("tr", {}, [el("td", { text: EA.fmtTime(x.at) }), el("td", { cls: "mono", text: x.archive }),
          el("td", { text: x.destination }),
          el("td", {}, [el("span", { cls: "pill " + (x.status === "sent" ? "ok" : x.status === "failed" ? "err" : "warn"), text: x.status }),
                        x.error ? el("div", { cls: "muted", title: x.error, text: x.error.slice(0, 80) }) : null])]);
      }), ""));
    }
  }

  // -- follow-ups, notes, messages ------------------------------------------------------
  function loadFollowups() {
    var box = $("followups");
    return Promise.all([api("GET", V + "/followups").catch(function () { return { followups: [] }; }),
                        api("GET", V + "/timeline?days=30&limit=200").catch(function () { return { events: [] }; })]).then(function (r) {
      clear(box);
      var f = r[0].followups || [], ev = (r[1].events || []).filter(function (e) {
        return ["note.added", "owner.notified", "follow_up.answered"].indexOf(e.type) >= 0; });
      if (!f.length && !ev.length) { note(box, "Nothing yet: the instance plans follow-ups (follow_up), notes things (remember) and tells its owner (notify_owner) when its profile lists those tools."); return; }
      f.forEach(function (x) {
        box.appendChild(el("div", { cls: "event" }, [el("span", { cls: "pill warn", text: "due " + EA.fmtTime(x.due) }), " ", el("span", { text: x.question })]));
      });
      ev.slice(0, 20).forEach(function (e) {
        var d = e.data || {}, label = { "note.added": "note", "owner.notified": "to the owner", "follow_up.answered": "follow-up" }[e.type];
        var body = e.type === "note.added" ? (d.title ? d.title + ": " : "") + (d.note || "")
                 : e.type === "owner.notified" ? (d.subject || "") + " — " + (d.message || "") + (d.mail ? " (" + d.mail + ")" : "")
                 : (d.question || "") + " → " + (d.answer || "");
        box.appendChild(el("div", { cls: "event" }, [el("span", { cls: "pill", text: label }), " ",
          el("span", { cls: "muted", text: EA.fmtTime(e.at) + " " }), EA.md(body)]));
      });
    });
  }

  // -- procedures, golden ---------------------------------------------------------------
  function loadProcedures() {
    var box = $("procedures");
    return api("GET", V + "/procedures").then(function (d) {
      clear(box);
      var ps = d.procedures || [];
      if (!ps.length) { note(box, "None learned yet."); return; }
      var t = el("table", {}, [el("thead", {}, [el("tr", {}, ["Asked as", "Status", "Uses", ""].map(function (h) { return el("th", { text: h }); }))])]);
      var b = el("tbody");
      ps.forEach(function (p) {
        var act = el("td");
        [["approve", "committed", p.status === "progenitor"], ["retire", "retired", p.status !== "retired"]].forEach(function (a) {
          if (a[2]) act.appendChild(el("button", { text: a[0], onclick: function () {
            api("PUT", V + "/procedures/" + encodeURIComponent(p.id), { status: a[1] }).then(loadProcedures, fail); } }));
        });
        b.appendChild(el("tr", {}, [el("td", { text: String(p.example || "").slice(0, 80) }),
          el("td", { cls: "state-" + (p.status === "committed" || p.status === "mature" ? "ok" : p.status === "retired" ? "abnormal" : "unknown"), text: p.status }),
          el("td", { text: String(p.uses || 0) }), act]));
      });
      t.appendChild(b); box.appendChild(t);
    }, fail);
  }
  function loadGolden() {
    var box = $("golden");
    return api("GET", V + "/golden").then(function (g) {
      clear(box);
      var r = g.last_run;
      if (r) box.appendChild(el("p", { cls: r.passed === r.total ? "state-ok" : "state-abnormal",
        text: "Last run (" + r.trigger + ", " + EA.fmtAgo(r.started_at) + "): " + r.passed + " of " + r.total + " passed" + ((r.regressions || []).length ? "; regressions: " + r.regressions.join(", ") : "") }));
      (g.cases || []).forEach(function (c) {
        box.appendChild(el("div", { cls: "event" }, [el("strong", { text: c.question }), el("div", { cls: "muted",
          text: "expects: " + (c.checks || []).map(function (k) { return k.answer || k.type; }).join("; ").slice(0, 200) })]));
      });
      (g.suggested || []).forEach(function (c) {
        box.appendChild(el("div", { cls: "event" }, [el("span", { cls: "pill", text: "suggested" }), " ", el("span", { text: c.question }), " ",
          el("button", { text: "Save as a case", onclick: function () {
            api("PUT", V + "/golden/" + encodeURIComponent(c.id), { question: c.question, checks: c.checks }).then(loadGolden, fail); } })]));
      });
      if (!(g.cases || []).length && !(g.suggested || []).length) note(box, "No cases yet: mark a right answer 👍 in the chat, or a wrong one 👎 with the right answer.");
      else if (!g.enough) box.appendChild(el("p", { cls: "muted", text: "Learned rules are measured once there are " + g.minimum + " cases." }));
    }, fail);
  }

  // -- history --------------------------------------------------------------------------
  function loadHistory() {
    var box = $("history");
    return api("GET", V + "/timeline?days=90&limit=60").then(function (d) {
      clear(box);
      var ev = d.events || [];
      if (!ev.length) { note(box, "Nothing yet."); return; }
      ev.forEach(function (e) {
        var data = e.data || {}, keys = Object.keys(data);
        var txt = keys.slice(0, 4).map(function (k) { var v = data[k]; return k + ": " + (typeof v === "object" ? JSON.stringify(v) : v); }).join(" · ");
        box.appendChild(el("div", { cls: "event" }, [el("span", { cls: "muted mono", text: EA.fmtTime(e.at) + " " }),
          el("span", { cls: "pill", text: e.type }), " ", el("span", { text: txt.slice(0, 240) })]));
      });
    }, fail);
  }

  // -- Averato Messenger: keys for chatting with the instance from a phone ------------------
  function loadAverato() {
    return api("GET", V + "/averato-keys").then(function (x) {
      var box = clear($("averato-keys"));
      if (!x.keys.length) { note(box, "No keys yet. Make one, then enter the three values in the messenger (Chats, AI agent)."); return; }
      var t = el("table", {});
      t.appendChild(el("tr", {}, ["Key", "Person", "Notifications", "Made", ""].map(function (h) { return el("th", { text: h }); })));
      x.keys.forEach(function (k) {
        var revoke = el("button", { text: "Revoke", onclick: function () {
          api("DELETE", V + "/averato-keys/" + encodeURIComponent(k.id)).then(loadAverato, fail); } });
        t.appendChild(el("tr", {}, [el("td", { text: k.id }), el("td", { text: k.person || "" }),
          el("td", { text: k.notify ? "yes" : "no" }), el("td", { text: new Date(k.created_at).toLocaleString() }),
          el("td", {}, [revoke])]));
      });
      box.appendChild(t);
    }, function (e) { note($("averato-keys"), "Keys can't be listed: " + (e.message || e)); });
  }

  function newAverato() {
    var body = { notify: $("averato-notify").checked }, person = $("averato-person").value.trim();
    if (person) body.person = person;
    api("POST", V + "/averato-keys", body).then(function (x) {
      var box = clear($("averato-shown"));
      box.appendChild(el("p", { text: "In the Averato Messenger, Chats, AI agent, enter:" }));
      var t = el("table", {});
      [["Service address", x.service_address || "eagent's https address (not set: EAGENT_AVERATO_URL)"],
       ["Agent name", x.agent], ["Access key", x.key]].forEach(function (r) {
        t.appendChild(el("tr", {}, [el("th", { text: r[0] }), el("td", {}, [el("code", { text: r[1] })])]));
      });
      box.appendChild(t);
      box.appendChild(el("p", { cls: "muted", text: "The key is shown only now: copy it into the messenger before leaving this page." }));
      $("averato-person").value = "";
      return loadAverato();
    }, fail);
  }

  function pairAverato() {
    var code = $("averato-code").value.trim();
    if (!code) return;
    var body = { pairing_code: code, notify: $("averato-notify").checked }, person = $("averato-person").value.trim();
    if (person) body.person = person;
    api("POST", V + "/averato-keys", body).then(function (x) {
      var box = clear($("averato-shown"));
      box.appendChild(el("p", { text: "Paired (" + x.paired.id + "). The companion, eagent-peer, carries the chat: while it runs, " +
                                     "this instance shows as online in the messenger." }));
      $("averato-code").value = "";
      return loadAverato();
    }, fail);
  }

  // -- start ----------------------------------------------------------------------------
  function init() {
    if (!id) { fail("No instance given: open it from the dashboard (instance.html?id=…)."); return; }
    $("chat-form").addEventListener("submit", function (e) {
      e.preventDefault(); var q = $("chat-input").value.trim(); if (!q) return; $("chat-input").value = ""; ask(q); });
    $("chat-input").addEventListener("keydown", function (e) { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); $("chat-form").requestSubmit(); } });
    $("chat-new").addEventListener("click", function () { conv = "web-" + Date.now(); clear($("chat-log")); });
    Array.prototype.forEach.call(document.querySelectorAll("#metric-window button"), function (b) {
      b.addEventListener("click", function () {
        minutes = Number(b.getAttribute("data-min"));
        Array.prototype.forEach.call(document.querySelectorAll("#metric-window button"), function (o) { o.classList.toggle("active", o === b); });
        loadMetrics();
      });
    });
    $("doc-search").addEventListener("submit", function (e) { e.preventDefault(); var q = $("doc-q").value.trim(); if (q) searchDocs(q); });
    $("doc-upload").addEventListener("submit", function (e) { e.preventDefault(); var f = $("doc-file").files[0]; if (f) upload(f); });
    $("files-open").addEventListener("click", function () { listFiles(); });
    $("files-root").addEventListener("change", function () { $("files-path").value = ""; listFiles(); });
    $("files-sort").addEventListener("change", function () { listFiles(); });
    $("files-plan").addEventListener("click", function () { planFiles(false); });
    $("files-apply").addEventListener("click", function () { planFiles(true); });
    $("files-by").addEventListener("change", function () { $("files-apply").disabled = true; clear($("files-plan-out")); });
    $("files-archive").addEventListener("click", function (ev) {
      ev.target.disabled = true;
      api("POST", V + "/files/archives", { paths: [filesPath()], format: $("files-format").value })
        .then(function () { return loadFiles(); }, fail).then(function () { ev.target.disabled = false; });
    });
    $("averato-new").addEventListener("submit", function (e) { e.preventDefault(); newAverato(); });
    $("averato-pair").addEventListener("submit", function (e) { e.preventDefault(); pairAverato(); });
    $("golden-run").addEventListener("click", function () {
      var b = $("golden-run"); b.disabled = true; b.textContent = "Running…";
      api("POST", V + "/golden/run").then(loadGolden, fail).then(function () { b.disabled = false; b.textContent = "Run now"; });
    });
    api("GET", V).then(function (o) {
      ok(); header(o);
      return Promise.all([loadMetrics(), loadDocs(), loadFollowups(), loadProcedures(), loadGolden(), loadHistory(),
                          loadAverato(), loadCommerce(), loadFiles()]);
    }, function (e) { fail(e.status === 404 ? "No instance " + id + "." : e); });
    setInterval(function () { if (P) loadMetrics(); }, 30000);
  }
  init();
})();
