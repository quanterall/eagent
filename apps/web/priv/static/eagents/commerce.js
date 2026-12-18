// eagent's commerce page: GET /api/v1/commerce (every instance that sells or buys), and the
// decisions a person makes: approve or reject a purchase (/api/v1/approvals), say whether a payment
// whose answer was lost went through (/api/v1/instances/:id/commerce/{orders|purchases}/:id), change
// a product (/api/v1/instances/:id/commerce/products/:sku). Text from the API is inserted as text.
(function () {
  "use strict";
  var $ = EA.$, el = EA.el, clear = EA.clear;
  var all = [], tab = "overview";

  // an amount in its currency's smallest unit, as money (USDC: six decimals; the rest: cents)
  function money(amount, currency, decimals) {
    var c = String(currency || "").toLowerCase();
    var d = typeof decimals === "number" ? decimals : (c === "usdc" ? 6 : 2);
    var v = (Number(amount) || 0) / Math.pow(10, d);
    // a stablecoin's six decimals shown as far as they matter, at least two
    var s = v.toFixed(d);
    if (d > 2) s = s.replace(/0+$/, "").replace(/\.(\d)?$/, function (m, x) { return "." + (x || "0") + "0"; });
    return s + " " + c.toUpperCase();
  }
  function moneys(byCur) {
    var keys = Object.keys(byCur || {});
    return keys.length ? keys.sort().map(function (c) { return money(byCur[c], c); }).join(" · ") : "–";
  }
  function add(into, byCur) { Object.keys(byCur || {}).forEach(function (c) { into[c] = (into[c] || 0) + byCur[c]; }); return into; }
  // a hash or address as its ends (all of it on hover)
  function short(v) { v = String(v || ""); var m = v.match(/^(.*?)(0x[0-9a-fA-F]{8})[0-9a-fA-F]{8,}([0-9a-fA-F]{6})$/); return m ? m[1] + m[2] + "…" + m[3] : v; }
  function pill(text, kind) { return el("span", { cls: "pill " + (kind || ""), text: text }); }
  function table(head, rows, empty) {
    if (!rows.length) return el("p", { cls: "muted", text: empty });
    return el("table", {}, [el("thead", {}, [el("tr", {}, head.map(function (h) { return el("th", { text: h }); }))]),
                            el("tbody", {}, rows)]);
  }
  function shown() {
    var pick = $("instance").value;
    return all.filter(function (i) { return !pick || i.instance === pick; });
  }
  function fail(e) { $("error").hidden = false; $("error").textContent = e.message; }

  function load() {
    return EA.api("GET", "/api/v1/commerce").then(function (r) {
      $("error").hidden = true;
      all = (r && r.instances) || [];
      var sel = $("instance"), keep = sel.value;
      clear(sel).appendChild(el("option", { value: "", text: "All instances" }));
      all.forEach(function (i) { sel.appendChild(el("option", { value: i.instance, text: i.name || i.instance })); });
      if (keep) sel.value = keep;
      $("updated").textContent = "updated " + EA.fmtTime(Date.now());
      render();
    }, fail);
  }

  function render() {
    var list = shown();
    $("count").textContent = "(" + all.length + " selling or buying)";
    kpis(list);
    charts(list); overview(list); decide(list); purchases(list); sales(list); catalog(list); exports();
  }

  function kpis(list) {
    var today = {}, week = {}, spent = {}, appr = 0, dec = 0, low = 0;
    list.forEach(function (i) {
      var s = i.summary || {};
      add(today, s.sales_today); add(week, s.sales_7d); add(spent, s.spent_today);
      appr += s.awaiting_approval || 0; dec += s.awaiting_decision || 0; low += (s.low_stock || []).length;
    });
    var box = clear($("kpis"));
    [["Sales today", moneys(today), ""], ["Sales, 7 days", moneys(week), ""], ["Bought today", moneys(spent), "paid"],
     ["Awaiting approval", String(appr), appr ? "purchases for an owner" : ""],
     ["Needs a decision", String(dec), dec ? "may have been paid" : ""], ["Low stock", String(low), low ? "2 or fewer left" : ""]
    ].forEach(function (k) {
      box.appendChild(el("div", { cls: "kpi" }, [el("div", { cls: "label", text: k[0] }), el("div", { cls: "value money", text: k[1] }),
                                                 el("div", { cls: "note", text: k[2] })]));
    });
    $("decide-count").textContent = dec ? "(" + dec + ")" : "";
    $("approve-count").textContent = appr ? "(" + appr + " to approve)" : "";
  }

  // -- charts: what was sold and bought per day, 30 days, one small chart per currency (never two scales on one) --
  var SVG = "http://www.w3.org/2000/svg";
  function svg(tag, attrs, kids) {
    var n = document.createElementNS(SVG, tag);
    Object.keys(attrs || {}).forEach(function (k) { n.setAttribute(k, attrs[k]); });
    (kids || []).forEach(function (c) { n.appendChild(typeof c === "string" ? document.createTextNode(c) : c); });
    return n;
  }
  // a clean top for the axis, in the currency's smallest unit: 1, 2 or 5 × a power of ten
  function niceMax(v, unit) {
    if (v <= 0) return unit;
    var p = Math.pow(10, Math.floor(Math.log10(v))), m = v / p;
    return (m <= 1 ? 1 : m <= 2 ? 2 : m <= 5 ? 5 : 10) * p;
  }
  var tip = null;
  function showTip(ev, text) {
    if (!tip) { tip = el("div", { cls: "tip" }); document.body.appendChild(tip); }
    tip.textContent = text; tip.hidden = false;
    tip.style.left = Math.min(ev.clientX + 12, window.innerWidth - 220) + "px"; tip.style.top = (ev.clientY - 30) + "px";
  }
  function hideTip() { if (tip) tip.hidden = true; }
  function chart(title, days, values, currency) {
    var W = 600, H = 170, L = 64, R = 8, T = 10, B = 22, pw = W - L - R, ph = H - T - B;
    var unit = currency === "usdc" ? 1e6 : 100;
    var top = niceMax(Math.max.apply(null, values), unit), band = pw / days.length, w = Math.min(24, band - 2);
    var g = svg("svg", { viewBox: "0 0 " + W + " " + H, role: "img", "aria-label": title });
    [0, top].forEach(function (v) {
      var y = T + ph - v / top * ph;
      g.appendChild(svg("line", { "class": "grid", x1: L, x2: W - R, y1: y, y2: y }));
      g.appendChild(svg("text", { "class": "tick", x: L - 6, y: y + 3, "text-anchor": "end" }, [money(v, currency)]));
    });
    [0, Math.floor(days.length / 2), days.length - 1].forEach(function (i) {
      g.appendChild(svg("text", { "class": "tick", x: L + i * band + band / 2, y: H - 6, "text-anchor": "middle" }, [days[i].slice(5)]));
    });
    values.forEach(function (v, i) {
      var x = L + i * band + (band - w) / 2, h = v / top * ph, y0 = T + ph;
      var hit = svg("rect", { "class": "hit", x: L + i * band, y: T, width: band, height: ph, fill: "transparent" });
      var text = days[i] + " · " + money(v, currency);
      hit.addEventListener("mousemove", function (ev) { showTip(ev, text); });
      hit.addEventListener("mouseleave", hideTip);
      g.appendChild(hit);
      if (h > 0) {
        // a column from the baseline, its data-end rounded (4px), square at the base
        var r = Math.min(4, w / 2, h), yt = y0 - h;
        g.appendChild(svg("path", { "class": "bar", "pointer-events": "none",
          d: "M" + x + "," + y0 + "V" + (yt + r) + "Q" + x + "," + yt + " " + (x + r) + "," + yt + "H" + (x + w - r) +
             "Q" + (x + w) + "," + yt + " " + (x + w) + "," + (yt + r) + "V" + y0 + "Z" }));
      }
    });
    return el("section", { cls: "card chart" }, [el("h3", { text: title }), g]);
  }
  function charts(list) {
    var box = clear($("c-charts")), days = null, sold = {}, bought = {};
    list.forEach(function (i) {
      var d = (i.summary || {}).daily || [];
      if (!days && d.length) days = d.map(function (x) { return x.day; });
      d.forEach(function (x, k) {
        Object.keys(x.sales || {}).forEach(function (c) { (sold[c] = sold[c] || new Array(d.length).fill(0))[k] += x.sales[c]; });
        Object.keys(x.spent || {}).forEach(function (c) { (bought[c] = bought[c] || new Array(d.length).fill(0))[k] += x.spent[c]; });
      });
    });
    if (!days) return;
    Object.keys(sold).sort().forEach(function (c) { box.appendChild(chart("Sold per day, " + c.toUpperCase() + " (30 days)", days, sold[c], c)); });
    Object.keys(bought).sort().forEach(function (c) { box.appendChild(chart("Bought per day, " + c.toUpperCase() + " (30 days)", days, bought[c], c)); });
  }

  function overview(list) {
    var rows = list.map(function (i) {
      var s = i.summary || {}, sells = i.sells, n = sells ? (sells.products || []).length : 0;
      return el("tr", {}, [
        el("td", {}, [EA.instanceLink(i.instance, i.name || i.instance)]),
        el("td", {}, [sells ? pill("sells " + n, "ok") : null, " ", i.buys ? pill("buys", "") : null]),
        el("td", { cls: "money", text: moneys(s.sales_7d) }),
        el("td", { cls: "money", text: moneys(s.spent_today) }),
        el("td", {}, [s.awaiting_approval ? pill(s.awaiting_approval + " to approve", "warn") : "–"]),
        el("td", {}, [s.awaiting_decision ? pill(s.awaiting_decision + " to decide", "err") : "–"]),
        el("td", { text: (s.low_stock || []).join(", ") || "–" }),
        el("td", { cls: "mono", text: sells ? (sells.protocols || []).join(" ") : "" })]);
    });
    clear($("c-overview")).appendChild(table(["Instance", "", "Sales, 7 days", "Bought today", "Approval", "Decision", "Low stock", "Sells over"],
                                           rows, "No instance sells or buys yet: give a profile commerce.sell or commerce.buy."));
  }

  // what may have been paid: a person says
  function decide(list) {
    var rows = [];
    list.forEach(function (i) {
      (i.unknown || []).forEach(function (o) {
        rows.push(decision(i, "orders", o.order, "sold " + o.qty + " × " + o.product, money(o.total, o.currency), o.why, o.at));
      });
      (i.purchases || []).filter(function (p) { return p.status === "outcome_unknown"; }).forEach(function (p) {
        rows.push(decision(i, "purchases", p.id, "bought " + p.qty + " × " + p.sku + " from " + p.seller, money(p.amount, p.currency), p.error, p.at));
      });
    });
    clear($("c-decide")).appendChild(table(["When", "Instance", "What", "Amount", "Why unknown", "Decision"], rows, "Nothing waits for a decision."));
  }
  function decision(i, kind, id, what, amount, why, at) {
    var note = el("input", { type: "text", placeholder: "tx hash, what you saw" });
    var go = function (outcome) {
      return function (ev) {
        ev.target.disabled = true;
        EA.api("POST", "/api/v1/instances/" + encodeURIComponent(i.instance) + "/commerce/" + kind + "/" + encodeURIComponent(id),
               { outcome: outcome, note: note.value || null }).then(load, function (e) { ev.target.disabled = false; fail(e); });
      };
    };
    return el("tr", {}, [el("td", { text: EA.fmtTime(at) }), el("td", {}, [EA.instanceLink(i.instance, i.name)]),
      el("td", { text: what }), el("td", { cls: "money", text: amount }), el("td", { cls: "muted", title: why || "", text: (why || "").length > 70 ? why.slice(0, 69) + "…" : (why || "") }),
      el("td", {}, [el("div", { cls: "actions" }, [note,
        el("button", { text: "Paid", onclick: go("paid") }), el("button", { text: "Not paid", onclick: go("not_paid") })])])]);
  }

  function purchases(list) {
    var rows = [];
    list.forEach(function (i) {
      (i.purchases || []).forEach(function (p) { rows.push({ i: i, p: p }); });
    });
    rows.sort(function (a, b) { return (b.p.at || 0) - (a.p.at || 0); });
    var kind = { paid: "ok", awaiting_approval: "warn", outcome_unknown: "err", failed: "err", rejected: "" };
    clear($("c-purchases")).appendChild(table(["When", "Instance", "Seller", "What", "At most", "State", ""], rows.map(function (x) {
      var p = x.p, act = null;
      if (p.status === "awaiting_approval" && p.approval) {
        var decideAppr = function (a) {
          return function (ev) {
            ev.target.disabled = true;
            EA.api("POST", "/api/v1/approvals/" + encodeURIComponent(p.approval) + "/" + a, {}).then(load, function (e) { ev.target.disabled = false; fail(e); });
          };
        };
        act = el("div", { cls: "actions" }, [el("button", { text: "Approve", onclick: decideAppr("approve") }),
                                             el("button", { text: "Reject", onclick: decideAppr("reject") })]);
      } else if (p.status === "outcome_unknown") {
        act = el("a", { href: "#decide", text: "decide…" });
      }
      return el("tr", {}, [el("td", { text: EA.fmtTime(p.at) }), el("td", {}, [EA.instanceLink(x.i.instance, x.i.name)]),
        el("td", { text: p.seller || "" }), el("td", { text: (p.qty || "") + " × " + (p.sku || "") + (p.note ? " — " + p.note : "") }),
        el("td", { cls: "money", text: money(p.amount, p.currency) }),
        el("td", {}, [pill(String(p.status || "").replace(/_/g, " "), kind[p.status] || ""), p.error ? el("div", { cls: "muted", title: p.error, text: p.error.length > 70 ? p.error.slice(0, 69) + "…" : p.error }) : null]),
        el("td", {}, [act])]);
    }), "No purchases."));
  }

  // money back for a sale, the way it was paid: the amount in the sale's currency, a reason, units back in stock;
  // a transaction when it was paid back outside eagent
  function refundCell(i, s) {
    var d = typeof s.decimals === "number" ? s.decimals : 2, left = s.total - (s.refunded || 0);
    var open = el("button", { text: "Refund…" });
    var box = el("div", { cls: "actions" }, [open]);
    open.onclick = function () {
      var amount = el("input", { cls: "num", type: "number", step: "any", min: "0", value: (left / Math.pow(10, d)).toFixed(d), title: "amount, " + String(s.currency || "").toUpperCase() });
      var reason = el("input", { placeholder: "reason" });
      var restock = el("input", { cls: "num", type: "number", min: "0", max: String(s.qty - (s.restocked || 0)), value: "0", title: "units back in stock" });
      var tx = el("input", { placeholder: "paid outside? its tx", title: "only when you paid it back yourself" });
      var go = el("button", { text: "Refund", onclick: function (ev) {
        if (!reason.value.trim()) { reason.focus(); return; }
        var body = { reason: reason.value.trim(), amount: Math.round(Number(amount.value) * Math.pow(10, d)), restock: Number(restock.value) || 0 };
        if (tx.value.trim()) body.transaction = tx.value.trim();
        ev.target.disabled = true;
        EA.api("POST", "/api/v1/instances/" + encodeURIComponent(i.instance) + "/commerce/refunds/" + encodeURIComponent(s.order), body)
          .then(load, function (e) { ev.target.disabled = false; fail(e); });
      } });
      clear(box); [amount, reason, el("label", { title: "units back in stock" }, ["restock ", restock]), tx, go].forEach(function (n) { box.appendChild(n); });
      reason.focus();
    };
    return box;
  }

  // the CSV links follow the instance picked and the dates (the export has every row, not the last ones shown)
  function exports() {
    ["sales", "purchases"].forEach(function (w) {
      var q = [], pick = $("instance").value, from = $(w + "-from").value, to = $(w + "-to").value;
      if (pick) q.push("instance=" + encodeURIComponent(pick));
      if (from) q.push("from=" + from);
      if (to) q.push("to=" + to);
      $(w + "-csv").href = "/api/v1/commerce/" + w + ".csv" + (q.length ? "?" + q.join("&") : "");
    });
  }

  function sales(list) {
    var rows = [];
    list.forEach(function (i) { (i.sales || []).forEach(function (s) { rows.push({ i: i, s: s }); }); });
    rows.sort(function (a, b) { return (b.s.at || 0) - (a.s.at || 0); });
    clear($("c-sales")).appendChild(table(["When", "Instance", "What", "Total", "Buyer", "Receipt", ""], rows.map(function (x) {
      var s = x.s, r = s.receipt || {};
      var ref = r.transaction || r.reference || r.charge || (r.resolved ? "decided by " + (r.resolved.by || "a person") : "");
      var back = s.refunded ? el("div", { cls: "muted", title: (s.refunds || []).map(function (f) { return money(f.amount, s.currency) + " " + f.status + ": " + f.reason; }).join("\n"),
                                          text: (s.refunded >= s.total ? "refunded" : money(s.refunded, s.currency) + " refunded") }) : null;
      return el("tr", {}, [el("td", { text: EA.fmtTime(s.at) }), el("td", {}, [EA.instanceLink(x.i.instance, x.i.name)]),
        el("td", { text: s.qty + " × " + s.product }), el("td", { cls: "money" }, [money(s.total, s.currency), back]),
        el("td", { cls: "muted", title: s.buyer || "", text: short(s.buyer) }), el("td", { cls: "mono", title: ref, text: short(ref) }),
        el("td", {}, [(s.refunded || 0) < s.total ? refundCell(x.i, s) : null])]);
    }), "No sales yet."));
  }

  // its reorder rule for this product (commerce.buy.reorder), and whether it has ordered since stock was last enough
  function reorderCell(i, sku) {
    var r = (i.reorder || []).filter(function (x) { return x.sku === sku; })[0];
    if (!r) return [el("span", { cls: "muted", text: "–" })];
    return [el("span", { text: r.qty + " from " + r.seller + " below " + r.below }),
            r.ordered ? el("div", { cls: "muted", text: "ordered " + EA.fmtTime(r.ordered) }) : null];
  }

  function catalog(list) {
    var rows = [];
    list.filter(function (i) { return i.sells; }).forEach(function (i) {
      (i.sells.products || []).forEach(function (p) {
        var price = el("input", { cls: "num", type: "number", min: "1", value: String(p.price) });
        var stock = el("input", { cls: "num", type: "number", min: "0", value: String(p.stock) });
        var save = el("button", { text: "Save", onclick: function (ev) {
          var change = {};
          if (Number(price.value) !== p.price) change.price = Number(price.value);
          if (Number(stock.value) !== p.stock) change.stock = Number(stock.value);
          if (!Object.keys(change).length) return;
          ev.target.disabled = true;
          EA.api("POST", "/api/v1/instances/" + encodeURIComponent(i.instance) + "/commerce/products/" + encodeURIComponent(p.sku), change)
            .then(load, function (e) { ev.target.disabled = false; fail(e); });
        } });
        rows.push(el("tr", {}, [el("td", {}, [EA.instanceLink(i.instance, i.name)]), el("td", { cls: "mono", text: p.sku }),
          el("td", { text: p.name || "" }),
          el("td", {}, [el("div", { cls: "actions" }, [price, el("span", { cls: "muted", text: money(p.price, p.currency, p.decimals) })])]),
          el("td", {}, [stock]), el("td", { text: String(p.held || 0) }),
          el("td", {}, [(p.available || 0) <= 2 ? pill(String(p.available || 0), "warn") : String(p.available)]),
          el("td", {}, reorderCell(i, p.sku)),
          el("td", {}, [save])]));
      });
    });
    clear($("c-catalog")).appendChild(table(["Instance", "SKU", "Name", "Price (smallest unit)", "Stock", "Held", "Available", "Reorder", ""],
                                          rows, "Nothing for sale."));
  }

  function show(t) {
    tab = t;
    document.querySelectorAll(".tab-button").forEach(function (b) { b.classList.toggle("active", b.getAttribute("data-tab") === t); });
    document.querySelectorAll(".tab-content").forEach(function (c) { c.classList.toggle("active", c.id === "tab-" + t); });
    if (location.hash !== "#" + t) history.replaceState(null, "", "#" + t);
  }
  document.querySelectorAll(".tab-button").forEach(function (b) {
    b.addEventListener("click", function () { show(b.getAttribute("data-tab")); });
  });
  window.addEventListener("hashchange", function () { show((location.hash || "#overview").slice(1)); });
  // a team's token: the operator's pages hidden, as on the dashboard
  fetch("/api/whoami", { credentials: "same-origin" }).then(function (r) { return r.ok ? r.json() : null; })
    .then(function (w) { if (w && w.role === "client") document.body.classList.add("team-view"); }, function () {});
  $("instance").addEventListener("change", render);
  ["sales-from", "sales-to", "purchases-from", "purchases-to"].forEach(function (id) { $(id).addEventListener("change", exports); });
  var q = new URLSearchParams(location.search).get("instance");
  if (q) { $("instance").appendChild(el("option", { value: q, text: q })); $("instance").value = q; }
  show(["overview", "decide", "purchases", "sales", "catalog"].indexOf((location.hash || "").slice(1)) >= 0 ? location.hash.slice(1) : tab);
  load();
  setInterval(load, 30000);
})();
