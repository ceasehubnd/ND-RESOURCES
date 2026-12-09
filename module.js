/* Gated module flow: 1 pre-test (Qualtrics) -> 2 video -> 3 post-test (Qualtrics).
   Every unlock is decided by the database (module_state / start_* RPCs); this file only shows it.
   If the module has no flow configured, or the database is not set up, nothing is shown. */
(function () {
  "use strict";
  var slug = (location.pathname.match(/\/pages\/([^\/]+)\.html$/) || [])[1];
  var generic = slug === "module";          // pages/module.html?m=<slug> for modules added on the Admin page
  if (generic) slug = new URLSearchParams(location.search).get("m");
  if (!slug) return;

  var sb, box, state, poll, tick, watched = 0, lastTick = 0, role = null;

  function esc(s) { return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) {
    return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]; }); }

  function embedUrl(u) {
    var m = /synthesia\.io\/(?:embeds\/videos\/)?([0-9a-f-]{36})/i.exec(u || "");
    return m ? "https://share.synthesia.io/embeds/videos/" + m[1] : u;
  }

  function css() {
    if (document.getElementById("mf-css")) return;
    var s = document.createElement("style"); s.id = "mf-css";
    s.textContent =
      "#module-flow{margin:0 0 20px}" +
      ".mf-steps{display:flex;gap:8px;margin:0 0 14px;flex-wrap:wrap}" +
      ".mf-step{flex:1;min-width:150px;padding:10px 12px;border-radius:10px;border:1px solid #d6dee8;background:#f6f8fb;font-size:13px;color:#5b6b7d}" +
      ".mf-step b{display:block;font-size:14px;color:#0b2545}" +
      ".mf-step.done{background:#e8f5ec;border-color:#9fd3ae}.mf-step.now{background:#fff;border-color:#0b2545;box-shadow:0 0 0 2px #0b254522}" +
      ".mf-pane{background:#fff;border:1px solid #d6dee8;border-radius:12px;padding:18px}" +
      ".mf-frame{position:relative;padding-top:56.25%;border-radius:8px;overflow:hidden;background:#000}" +
      ".mf-frame iframe{position:absolute;inset:0;width:100%;height:100%;border:0}" +
      ".mf-survey{width:100%;height:640px;border:1px solid #d6dee8;border-radius:8px}" +
      ".mf-row{display:flex;gap:10px;align-items:center;flex-wrap:wrap;margin-top:12px}" +
      ".mf-note{font-size:13px;color:#5b6b7d}.mf-err{color:#b42318;font-size:13px}" +
      ".mf-bar{height:8px;background:#e5eaf0;border-radius:4px;overflow:hidden;flex:1;min-width:160px}.mf-bar i{display:block;height:100%;background:#1f7a4a}" +
      ".mf-pid{font-family:ui-monospace,monospace;background:#eef2f7;padding:2px 6px;border-radius:4px}" +
      ".mf-modal{position:fixed;inset:0;background:#0b254599;display:flex;align-items:center;justify-content:center;z-index:9999;padding:16px}" +
      ".mf-res{margin:6px 0 0;padding:0;list-style:none}.mf-res li{padding:7px 0;border-bottom:1px solid #eef2f7}" +
      ".mf-modal>div{background:#fff;border-radius:12px;width:min(920px,100%);max-height:94vh;overflow:auto;padding:18px}" +
      "@media(max-width:600px){.mf-steps .mf-step{flex:1 1 100%}body .mf-modal{padding:0}body .mf-modal>div{max-height:100vh;border-radius:0;padding:12px}.mf-modal iframe{height:80vh}}";
    document.head.appendChild(s);
  }

  function rpc(name, args) {
    return sb.rpc(name, args || {}).then(function (r) { if (r.error) throw r.error; return r.data; });
  }

  function load() {
    return rpc("module_state", { p_module: slug }).then(function (s) {
      state = s;
      if (generic) fillHeader();
      renderResources();
      render();
    }).catch(function () { box.hidden = true; });   // database not set up yet: page works as before
  }

  function fillHeader() {
    var h = document.querySelector(".page-title"), lede = document.querySelector(".lede");
    var card = box.parentNode.querySelector(".card");
    if (!state || !state.module) {
      if (h) h.textContent = "Module not found";
      if (card) card.innerHTML = "<p>This module is not available. <a href='../index.html'>Back to the dashboard</a></p>";
      return;
    }
    var m = state.module;
    document.title = m.title + " — NDQuits Dashboard";
    if (h) h.textContent = m.title;
    if (lede) lede.textContent = m.tier ? "Tier " + m.tier + " CME module" : "CME module";
    if (card) card.innerHTML = m.summary ? "<p>" + esc(m.summary) + "</p>"
      : "<p class='muted'>Content for this module is in development.</p>";
  }

  // "Additional resources": links and files an admin attached to this module.
  function renderResources() {
    var list = (state && state.resources) || [];
    var el = document.getElementById("module-resources");
    if (!el) { el = document.createElement("div"); el.id = "module-resources"; el.className = "card";
      var main = box.parentNode, after = main.querySelector(".card") || box; after.after(el); }
    if (!list.length) { el.hidden = true; return; }
    el.hidden = false;
    el.innerHTML = "<h3>Additional resources</h3><ul class='mf-res'>" + list.map(function (r, i) {
      return "<li>" + (r.kind === "file" ? "📄 " : "🔗 ") + "<a href='" + (r.kind === "link" ? esc(r.url) : "#") +
        "' target='_blank' rel='noopener' data-i='" + i + "'>" + esc(r.label) + "</a></li>"; }).join("") + "</ul>";
    Array.prototype.forEach.call(el.querySelectorAll("a[data-i]"), function (a) {
      var r = list[+a.getAttribute("data-i")];
      if (r.kind !== "file") return;
      a.onclick = function (ev) {   // private files open through a short-lived signed link
        ev.preventDefault();
        var w = window.open("", "_blank");
        sb.storage.from("module-files").createSignedUrl(r.storage_path, 600).then(function (x) {
          if (x.error) { if (w) w.close(); alert("Could not open the file."); return; }
          if (w) w.location = x.data.signedUrl; else location.href = x.data.signedUrl;
        });
      };
    });
  }

  function stepClass(done, now) { return "mf-step" + (done ? " done" : now ? " now" : ""); }

  function render() {
    stopTimers();
    var m = state && state.module;
    if (!m || (!m.has_pretest && !m.video_url && !m.has_posttest)) { box.hidden = true; return; }
    box.hidden = false;
    var pre = !!state.pretest_completed_at || !m.has_pretest;
    var vid = !!state.video_completed_at || !m.video_url;
    var post = !!state.posttest_completed_at || !m.has_posttest;
    var current = !pre ? 1 : !vid ? 2 : !post ? 3 : 4;

    var h = "<div class='mf-steps'>" +
      "<div class='" + stepClass(pre, current === 1) + "'><b>1. Pre-test</b>" + (pre ? "Completed ✓" : "Start here") + "</div>" +
      "<div class='" + stepClass(vid, current === 2) + "'><b>2. Video</b>" + (vid ? "Watched ✓" : current < 2 ? "🔒 Locked" : "Watch now") + "</div>" +
      "<div class='" + stepClass(post, current === 3) + "'><b>3. Post-test</b>" + (post ? "Completed ✓" : current < 3 ? "🔒 Locked" : "Take it now") + "</div>" +
      "</div><div class='mf-pane' id='mf-pane'></div>" +
      "<p class='mf-note' style='margin-top:8px'>Your participant ID: <span class='mf-pid'>" + esc(state.participant_id) +
      "</span> — your surveys are linked by this ID, not your email.</p>";
    if (role) h += "<div class='mf-note' style='margin-top:10px;padding:8px 10px;background:#fff4d6;border-radius:8px'>" +
      "<b>" + (role === "admin" ? "Admin" : "Tester") + " view</b>" + (m.status === "draft" ? " — this module is a draft; only testers and admins can see it." : ".") +
      " Your results are marked as team test data. <button class='tab' id='mf-reset' style='margin-left:6px'>Reset my progress</button></div>";
    box.innerHTML = h;
    var rs = document.getElementById("mf-reset");
    if (rs) rs.onclick = function () {
      if (!window.confirm("Start this module over? Your pre-test, video and post-test progress for this module will be cleared.")) return;
      rs.disabled = true;
      rpc("reset_my_progress", { p_module: slug }).then(function (s) { state = s; render(); })
        .catch(function (e) { rs.disabled = false; window.alert(e.message); });
    };
    var pane = document.getElementById("mf-pane");
    renderFollowup();
    if (current === 1) surveyStep(pane, "pre");
    else if (current === 2) videoStep(pane, m);
    else if (current === 3) surveyStep(pane, "post");
    else pane.innerHTML = "<h3>Module complete ✓</h3><p class='mf-note'>Pre-test, video and post-test are all recorded. Thank you.</p>";
  }


  // ---------------------------------------------------------------- follow-up survey (after the post-test)
  function renderFollowup() {
    var old = document.getElementById("mf-follow"); if (old) old.remove();
    var m = state && state.module;
    if (!m || !m.has_followup || !state.posttest_completed_at) return;
    var due = state.followup_due_at ? new Date(state.followup_due_at) : null;
    var ready = due && new Date(state.server_now) >= due;
    var el = document.createElement("div"); el.id = "mf-follow"; el.className = "mf-pane"; el.style.marginTop = "12px";
    if (state.followup_completed_at) {
      el.innerHTML = "<h3>Follow-up survey</h3><p class='mf-note'>Completed ✓ Thank you.</p>";
    } else if (!ready) {
      el.innerHTML = "<h3>Follow-up survey</h3><p class='mf-note'>We will ask you a few questions " + m.followup_days +
        " days after your post-test. It opens on <b>" + esc(due ? due.toLocaleDateString(undefined, { year: "numeric", month: "long", day: "numeric" }) : "") +
        "</b>. Come back to this page then; it is linked to your participant ID.</p>";
    } else {
      el.innerHTML = "<h3>Follow-up survey</h3><p class='mf-note'>It is time for your follow-up questions. They are linked to your earlier answers by your participant ID.</p>" +
        "<div class='mf-row'><button class='primary' id='mf-fgo'>Open the follow-up survey</button><span class='mf-err' id='mf-ferr'></span></div><div id='mf-fbox'></div>";
    }
    box.appendChild(el);
    var go = document.getElementById("mf-fgo");
    if (go) go.onclick = function () {
      rpc("start_assessment", { p_module: slug, p_kind: "followup" }).then(function (r) {
        if (r.status === "completed") return load();
        document.getElementById("mf-fbox").innerHTML = "<div class='mf-row' style='justify-content:space-between;margin:10px 0'><b>Follow-up survey</b><a href='" + esc(r.url) +
          "' target='_blank' rel='noopener'>Open in a new tab ↗</a></div><iframe class='mf-survey' src='" + esc(r.url) + "' title='Survey'></iframe>" +
          "<p class='mf-note'>Waiting for Qualtrics to confirm your response… This updates by itself after you submit.</p>";
        clearInterval(poll);
        poll = setInterval(function () {
          rpc("module_state", { p_module: slug }).then(function (s) {
            if (s.followup_completed_at) { clearInterval(poll); state = s; render(); }
          }).catch(function () {});
        }, 4000);
      }).catch(function (e) { document.getElementById("mf-ferr").textContent = e.message || "Could not open the survey."; });
    };
  }

  // ---------------------------------------------------------------- surveys
  function surveyStep(pane, kind) {
    var label = kind === "pre" ? "pre-test" : "post-test";
    pane.innerHTML = "<h3>" + (kind === "pre" ? "Step 1: Pre-test" : "Step 3: Post-test") + "</h3>" +
      "<p class='mf-note'>" + (kind === "pre"
        ? "Complete this short survey first. The video unlocks automatically once Qualtrics confirms your response."
        : "Complete the post-test to finish the module. It is linked to your pre-test.") + "</p>" +
      "<div class='mf-row'><button class='primary' id='mf-go'>Open the " + label + "</button>" +
      "<span class='mf-err' id='mf-err'></span></div>";
    document.getElementById("mf-go").onclick = function () { launch(kind, pane); };
    if (kind === "post") launch(kind, pane);   // post-test pops open as soon as it unlocks
  }

  function launch(kind, pane) {
    var err = document.getElementById("mf-err");
    rpc("start_assessment", { p_module: slug, p_kind: kind }).then(function (r) {
      if (r.status === "completed") return load();
      var html = "<div class='mf-row' style='justify-content:space-between;margin:0 0 10px'><b>" +
        (kind === "pre" ? "Pre-test" : "Post-test") + "</b><a href='" + esc(r.url) +
        "' target='_blank' rel='noopener'>Open in a new tab ↗</a></div>" +
        "<iframe class='mf-survey' src='" + esc(r.url) + "' title='Survey'></iframe>" +
        "<p class='mf-note' id='mf-wait'>Waiting for Qualtrics to confirm your response… This updates by itself after you submit.</p>";
      if (kind === "post") {
        var modal = document.createElement("div"); modal.className = "mf-modal"; modal.id = "mf-modal";
        modal.innerHTML = "<div>" + html + "<div class='mf-row'><button class='tab' id='mf-close'>Close (finish later)</button></div></div>";
        document.body.appendChild(modal);
        document.getElementById("mf-close").onclick = function () { modal.remove(); };
      } else {
        pane.innerHTML = "<h3>Step 1: Pre-test</h3>" + html;
      }
      startPolling(kind);
    }).catch(function (e) { if (err) err.textContent = e.message || "Could not open the survey."; });
  }

  function startPolling(kind) {
    clearInterval(poll);
    poll = setInterval(function () {
      rpc("module_state", { p_module: slug }).then(function (s) {
        var done = kind === "pre" ? s.pretest_completed_at : s.posttest_completed_at;
        if (done) { clearInterval(poll); var md = document.getElementById("mf-modal"); if (md) md.remove(); state = s; render(); }
      }).catch(function () {});
    }, 4000);
  }

  // ---------------------------------------------------------------- video
  function videoStep(pane, m) {
    var need = Math.ceil((m.video_seconds || 0) * 0.9);
    pane.innerHTML = "<h3>Step 2: Watch the video</h3>" +
      "<div class='mf-frame'><iframe src='" + esc(embedUrl(m.video_url)) +
      "' allow='encrypted-media; fullscreen' allowfullscreen title='Module video'></iframe></div>" +
      "<div class='mf-row'><div class='mf-bar'><i id='mf-fill' style='width:0'></i></div>" +
      "<span class='mf-note' id='mf-time'></span></div>" +
      "<div class='mf-row'><button class='primary' id='mf-done' disabled>I've finished watching — continue to the post-test</button>" +
      "<span class='mf-err' id='mf-err'></span></div>" +
      "<p class='mf-note'>Keep this tab open while the video plays. Time only counts while this page is visible.</p>";

    rpc("start_video", { p_module: slug }).catch(function () {});
    var btn = document.getElementById("mf-done");
    try { watched = +sessionStorage.getItem("mf-w-" + slug) || 0; } catch (e) { watched = 0; }
    lastTick = Date.now();
    function update() {
      var now = Date.now();
      if (document.visibilityState === "visible") watched += (now - lastTick) / 1000;
      lastTick = now;
      try { sessionStorage.setItem("mf-w-" + slug, String(watched)); } catch (e) {}
      var pct = need ? Math.min(100, watched / need * 100) : 100;
      document.getElementById("mf-fill").style.width = pct + "%";
      document.getElementById("mf-time").textContent = need
        ? (pct >= 100 ? "Video time reached" : fmt(Math.max(0, need - watched)) + " remaining")
        : "";
      btn.disabled = pct < 100;
    }
    update(); tick = setInterval(update, 1000);
    btn.onclick = function () {
      btn.disabled = true;
      rpc("complete_video", { p_module: slug }).then(function (s) { state = s; render(); })
        .catch(function (e) { document.getElementById("mf-err").textContent = e.message; btn.disabled = false; });
    };
  }

  function fmt(s) { s = Math.ceil(s); return Math.floor(s / 60) + ":" + ("0" + (s % 60)).slice(-2); }
  function stopTimers() { clearInterval(tick); clearInterval(poll); }

  function init(client) {
    sb = client || window.ndqSupabase;
    box = document.getElementById("module-flow");
    if (!sb || !box) return;
    css();
    rpc("my_role").catch(function () { return null; }).then(function (r) { role = r; load(); });
  }
  if (window.NDQ_SESSION) init(window.ndqSupabase);
  else document.addEventListener("ndq:ready", function (e) { init(e.detail.client); });
})();
