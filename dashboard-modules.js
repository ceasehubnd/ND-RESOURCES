/* Dashboard CME cards follow the modules table:
   - existing cards get their link and "Video available" badge once a video or survey is set,
   - modules added on the Admin page get a new card in their tier,
   - hidden modules are removed from the dashboard. */
(function () {
  "use strict";
  function esc(s) { return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) {
    return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]; }); }

  function gridFor(tier) {
    var g = document.querySelector('.cme-grid[data-tier="' + tier + '"]');
    if (g) return g;
    var grids = document.querySelectorAll(".cme-grid[data-tier]");
    var last = grids[grids.length - 1];
    if (!last) return null;
    var label = document.createElement("h3");
    label.className = "section-label"; label.textContent = "Tier " + tier;
    g = document.createElement("div"); g.className = "cme-grid"; g.setAttribute("data-tier", tier);
    last.parentNode.insertBefore(label, last.nextSibling);
    label.parentNode.insertBefore(g, label.nextSibling);
    return g;
  }

  function apply(client) {
    client.from("modules").select("slug, title, tier, summary, status, video_url, pretest_url, sort_order")
      .order("sort_order").then(function (r) {
        if (r.error || !r.data) return;
        r.data.forEach(function (m) {
          var card = document.querySelector('.cme-mod[data-module="' + m.slug + '"]');
          if (m.status === "hidden") { if (card) card.remove(); return; }
          var ready = !!(m.video_url || m.pretest_url);
          if (!card) {
            if (!m.tier) return;  // drafts only reach testers/admins (database rule)
            var grid = gridFor(m.tier); if (!grid) return;
            card = document.createElement("div");
            card.className = "cme-mod"; card.setAttribute("data-module", m.slug);
            card.innerHTML = "<div class='cme-badge'>In development</div><h3>" + esc(m.title) + "</h3>" +
              "<a href='pages/module.html?m=" + encodeURIComponent(m.slug) + "' class='link' hidden>Open the module ▶</a>";
            grid.appendChild(card);
          }
          if (m.status === "draft") {
            var b = card.querySelector(".cme-badge");
            if (b) { b.textContent = "Draft — testers only"; b.style.background = "#fff4d6"; b.style.color = "#7a4b00"; }
          }
          if (m.summary) {
            var p = card.querySelector("p.ndq-summary");
            if (!p) { p = document.createElement("p"); p.className = "ndq-summary"; card.querySelector("h3").after(p); }
            p.textContent = m.summary;
          }
          var a = card.querySelector("a.link"); if (a && ready) a.hidden = false;
          var b = card.querySelector(".cme-badge"); if (b && m.video_url && m.status !== "draft") b.textContent = "Video available";
        });
      });
  }

  if (window.NDQ_SESSION) apply(window.ndqSupabase);
  else document.addEventListener("ndq:ready", function (e) { apply(e.detail.client); });
})();
