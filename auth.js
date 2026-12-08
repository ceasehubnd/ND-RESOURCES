/* Supabase email sign-in gate for the NDQuits Clinician Dashboard.
 * Loaded in the <head> of every page. It hides the page until a signed-in
 * session is confirmed; otherwise it sends the visitor to login.html.
 * The publishable key is safe to ship in the browser.
 */
(function () {
  // Production values. The deploy workflow swaps these for the demo
  // (cease-dev) project when it publishes the /demo/ copy of the site.
  var ENV = "production";
  var SUPABASE_URL = "https://sqbwkbiskjgkmywuxewe.supabase.co";
  var SUPABASE_KEY = "sb_publishable_Ct1MdYJEUqQs9G80k0KaCw_sHANWQVF";
  window.NDQ_ENV = ENV;

  if (ENV === "demo") {
    var addBanner = function () {
      if (document.getElementById("ndq-demo-banner")) return;
      var b = document.createElement("div");
      b.id = "ndq-demo-banner";
      b.textContent = "DEMO SITE — for testing only. Test accounts and data here are separate from the live dashboard.";
      b.style.cssText = "background:#D14627;color:#fff;text-align:center;font:600 13px/1.4 system-ui,sans-serif;padding:6px 12px";
      document.body.insertBefore(b, document.body.firstChild);
    };
    if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", addBanner);
    else addBanner();
  }

  // Work out the site root from this script's own URL, so it works at a
  // domain root or under a GitHub Pages /repo-name/ path.
  var me = document.currentScript && document.currentScript.src;
  var ROOT = me ? me.replace(/auth\.js(\?.*)?$/, "") : "/";
  window.NDQ_ROOT = ROOT;

  var isLogin = /\/login\.html$/.test(location.pathname);

  // A password-reset link carries "type=recovery" in the address. Note it now,
  // before the sign-in library reads the link and clears the address, and
  // make sure it always ends up on the "Choose a new password" screen.
  var RECOVERY = /(^|[#&?])type=recovery(&|$)/.test(location.hash);
  window.NDQ_RECOVERY = RECOVERY;
  if (RECOVERY && !isLogin) {
    location.replace(ROOT + "login.html" + location.hash);
    return;
  }

  // Hide the page until the session check finishes (not on the login page).
  if (!isLogin) {
    var hide = document.createElement("style");
    hide.id = "ndq-auth-hide";
    hide.textContent = "body{visibility:hidden}";
    document.head.appendChild(hide);
  }

  function reveal() {
    var s = document.getElementById("ndq-auth-hide");
    if (s) s.remove();
  }

  function toLogin() {
    var back = location.pathname + location.search + location.hash;
    location.replace(ROOT + "login.html?next=" + encodeURIComponent(back));
  }

  function addSignOut(user) {
    var nav = document.querySelector(".topbar .tabs") || document.querySelector(".topbar");
    if (!nav || document.getElementById("ndq-signout")) return;
    var wrap = document.createElement("span");
    wrap.className = "ndq-user";
    wrap.style.cssText = "margin-left:auto;display:inline-flex;gap:.5rem;align-items:center;font-size:.85rem;opacity:.9";
    var who = document.createElement("span");
    who.textContent = user.email || "";
    var btn = document.createElement("button");
    btn.id = "ndq-signout";
    btn.type = "button";
    btn.className = "tab";
    btn.textContent = "Sign out";
    btn.onclick = function () {
      window.ndqSupabase.auth.signOut().then(function () {
        location.replace(ROOT + "login.html");
      });
    };
    wrap.appendChild(who);
    wrap.appendChild(btn);
    nav.appendChild(wrap);
  }

  function start() {
    if (!window.supabase || !window.supabase.createClient) {
      // Library failed to load: fail closed.
      if (!isLogin) document.documentElement.innerHTML =
        "<body style='font-family:sans-serif;padding:2rem'>Sign-in service could not load. Please refresh the page.</body>";
      return;
    }
    var client = window.supabase.createClient(SUPABASE_URL, SUPABASE_KEY);
    window.ndqSupabase = client;
    if (isLogin) return; // login.html drives its own flow

    client.auth.getSession().then(function (res) {
      var session = res && res.data && res.data.session;
      if (!session) return toLogin();
      reveal();
      // Let page scripts (module.js, admin.html) know the session is ready.
      window.NDQ_SESSION = session;
      document.dispatchEvent(new CustomEvent("ndq:ready", { detail: { session: session, client: client } }));
      var ready = function () {
        addSignOut(session.user);
        client.rpc("is_admin").then(function (r) {
          if (!r || r.error || r.data !== true || document.getElementById("ndq-admin-link")) return;
          var nav = document.querySelector(".topbar .tabs");
          if (!nav) return;
          var a = document.createElement("a");
          a.id = "ndq-admin-link"; a.className = "tab"; a.href = ROOT + "admin.html"; a.textContent = "Admin";
          var who = nav.querySelector(".ndq-user");
          nav.insertBefore(a, who || null);
        });
      };
      if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", ready);
      else ready();
    });

    client.auth.onAuthStateChange(function (event) {
      if (event === "SIGNED_OUT") toLogin();
    });
  }

  // Load supabase-js, then start.
  var lib = document.createElement("script");
  lib.src = "https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2/dist/umd/supabase.min.js";
  lib.onload = start;
  lib.onerror = start;
  document.head.appendChild(lib);
})();
