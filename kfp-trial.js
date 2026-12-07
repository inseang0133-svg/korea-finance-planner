/* kfp-trial.js — free trial of Premium (Phase 27)
 *   • a "ทดลองใช้ Premium ฟรี N วัน" banner on the pricing page (above the Free card)
 *   • a 2-step pop-up: follow on TikTok + Facebook → Premium for N days (server decides: claim_trial)
 * One trial per person and per device: the server checks the account, this browser's device id, and
 * fingerprint + IP. The device id is kept outside the member namespace (and in a cookie) so a new account
 * on the same phone is recognised. Nothing here grants anything by itself. */
(function () {
  "use strict";
  if (window.kfpTrial) return;

  var LINKS = {
    tiktok: "https://www.tiktok.com/@jao.oxx?_r=1&_t=ZS-9C1C94MFbuy",
    facebook: "https://www.facebook.com/share/1ESvxwSku2/?mibextid=wwXIfr"
  };
  var DEV_KEY = "kfp_device_v1", DONE_KEY = "kfp_trial_done_v1", STEP_KEY = "kfp_trial_steps_v1";
  var esc = function (s) { return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) { return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]; }); };
  function client() { return window.kfpAuth && window.kfpAuth.client && window.kfpAuth.client(); }
  function user() { return window.kfpAuth && window.kfpAuth.user && window.kfpAuth.user(); }
  function realLS() { return window.__kfpRealLocalStorage || window.localStorage; }
  function lsGet(k) { try { return realLS().getItem(k); } catch (_) { return null; } }
  function lsSet(k, v) { try { realLS().setItem(k, v); } catch (_) {} }
  function ssGet(k) { try { return sessionStorage.getItem(k); } catch (_) { return null; } }
  function ssSet(k, v) { try { sessionStorage.setItem(k, v); } catch (_) {} }

  /* ---------- device id (localStorage + cookie, whichever survives) ---------- */
  function cookieGet(name) { var m = document.cookie.match(new RegExp("(?:^|; )" + name + "=([^;]*)")); return m ? decodeURIComponent(m[1]) : null; }
  function deviceId() {
    var ok = function (v) { return v && /^[A-Za-z0-9_-]{16,64}$/.test(v) ? v : null; };
    var id = ok(lsGet(DEV_KEY)) || ok(cookieGet("kfp_did"));
    if (!id) {
      var b = new Uint8Array(18); (window.crypto || window.msCrypto).getRandomValues(b);
      id = "d" + Array.prototype.map.call(b, function (x) { return ("0" + x.toString(16)).slice(-2); }).join("");
    }
    lsSet(DEV_KEY, id);
    try { document.cookie = "kfp_did=" + id + "; Max-Age=63072000; Path=/; SameSite=Lax" + (location.protocol === "https:" ? "; Secure" : ""); } catch (_) {}
    return id;
  }
  // coarse browser fingerprint (same phone model + same network ≈ same device); hashed, nothing personal is sent
  var fpPromise = null;
  function fingerprint() {
    if (fpPromise) return fpPromise;
    var n = navigator, s = window.screen || {};
    var raw = [n.userAgent, n.platform, (n.languages || [n.language]).join(","), (Intl.DateTimeFormat().resolvedOptions() || {}).timeZone,
      s.width + "x" + s.height + "x" + s.colorDepth, window.devicePixelRatio, n.hardwareConcurrency, n.deviceMemory, n.maxTouchPoints].join("|");
    fpPromise = (window.crypto && crypto.subtle ? crypto.subtle.digest("SHA-256", new TextEncoder().encode(raw)).then(function (buf) {
      return Array.prototype.map.call(new Uint8Array(buf), function (x) { return ("0" + x.toString(16)).slice(-2); }).join("").slice(0, 32);
    }) : Promise.resolve("")).catch(function () { return ""; });
    return fpPromise;
  }

  /* ---------- offer ---------- */
  var offer = null, loading = null;
  function rpc(name, args) {
    var c = client(); if (!c) return Promise.reject({ message: "no_client" });
    return Promise.resolve(c.rpc(name, args)).then(function (r) { if (r && r.error) throw r.error; return r ? r.data : null; });
  }
  function loadOffer() {
    if (loading) return loading;
    loading = fingerprint().then(function (fp) { return rpc("get_trial_offer", { p_device: deviceId(), p_fp: fp }); })
      .then(function (o) { offer = o && typeof o === "object" ? o : null; return offer; }, function () { offer = null; return null; })
      .then(function (o) { loading = null; renderBanner(); return o; });
    return loading;
  }
  function visible() {
    if (!offer || !(offer.days > 0) || !offer.eligible) return false;
    if (!user() && lsGet(DONE_KEY)) return false;    // this browser already had a trial (guest view)
    return true;
  }

  /* ---------- banner (pricing page) ---------- */
  function renderBanner() {
    var box = document.getElementById("trialBox"); if (!box) return;
    if (!visible()) { box.hidden = true; box.innerHTML = ""; return; }
    var d = offer.days;
    box.hidden = false;
    box.innerHTML = '<div class="ktr-cta" data-tour="pricing-trial">' +
      '<span class="ktr-gift" aria-hidden="true">🎁</span>' +
      '<div class="ktr-txt"><b>ทดลองใช้ Premium ฟรี ' + d + ' วัน</b><small>ปลดล็อกทุกฟีเจอร์ ไม่ต้องใช้บัตร · รับได้ครั้งเดียว</small></div>' +
      '<button type="button" class="ktr-btn" id="trialBtn">รับสิทธิ์ฟรี</button></div>';
    document.getElementById("trialBtn").addEventListener("click", function () {
      if (!user()) {
        if (window.kfpAuth) window.kfpAuth.open("register", "สมัครสมาชิกฟรี แล้วกลับมากด “รับสิทธิ์ฟรี” เพื่อทดลองใช้ Premium " + d + " วัน");
        return;
      }
      openPopup();
    });
  }

  /* ---------- pop-up: 2 follow steps ---------- */
  var ERR = {
    trial_used: "บัญชีนี้ใช้สิทธิ์ทดลองฟรีไปแล้ว", device_used: "อุปกรณ์นี้เคยใช้สิทธิ์ทดลองฟรีไปแล้ว",
    has_plan: "บัญชีนี้มีแพ็กเกจที่ใช้งานอยู่แล้ว", email_not_verified: "กรุณายืนยันอีเมลก่อน แล้วลองอีกครั้ง",
    trial_off: "ตอนนี้ปิดรับสิทธิ์ทดลองฟรีแล้ว", suspended: "บัญชีนี้ถูกระงับ กรุณาติดต่อผู้ดูแล",
    rate_limited: "ลองหลายครั้งเกินไป กรุณารอสักครู่", steps_incomplete: "กรุณากดติดตามให้ครบทั้ง 2 ช่องทาง",
    email_not_allowed: "อีเมลชั่วคราวใช้รับสิทธิ์ทดลองฟรีไม่ได้ กรุณาใช้อีเมลจริง"
  };
  function errText(e) {
    var m = String((e && (e.message || e.error_description || e.code)) || e || "");
    for (var k in ERR) if (m.indexOf(k) >= 0) return ERR[k];
    return "เชื่อมต่อไม่สำเร็จ กรุณาลองใหม่";
  }
  function stepKey() { var u = user(); return STEP_KEY + ":" + (u && u.id || "-"); }
  function getSteps() { try { var s = JSON.parse(ssGet(stepKey()) || "{}"); return { tiktok: !!s.tiktok, facebook: !!s.facebook }; } catch (_) { return { tiktok: false, facebook: false }; } }
  function setStep(k) { var s = getSteps(); s[k] = true; ssSet(stepKey(), JSON.stringify(s)); return s; }

  var ov = null, claiming = false, lastFocus = null;
  function tile(k, n, name, cls) {
    return '<a class="ktr-step ' + cls + '" href="' + esc(LINKS[k]) + '" target="_blank" rel="noopener noreferrer" data-step="' + k + '">' +
      '<span class="ktr-n">ขั้นที่ ' + n + '</span>' +
      '<span class="ktr-logo" aria-hidden="true"><img alt="" src="assets/social/' + k + '.png" onerror="this.remove()"><span class="ktr-word">' + name + '</span></span>' +
      '<span class="ktr-follow">กดติดตาม ' + name + '</span>' +
      '<span class="ktr-ok" aria-hidden="true">✓</span><span class="sr-only ktr-sr"></span></a>';
  }
  function openPopup() {
    if (ov || !offer) return;
    lastFocus = document.activeElement;
    var d = offer.days;
    ov = document.createElement("div");
    ov.className = "ktr-ov"; ov.setAttribute("role", "dialog"); ov.setAttribute("aria-modal", "true"); ov.setAttribute("aria-labelledby", "ktrTitle");
    ov.innerHTML = '<div class="ktr-card">' +
      '<button type="button" class="ktr-x" aria-label="ปิด">✕</button>' +
      '<p class="ktr-eyebrow">FREE TRIAL · ' + d + ' DAYS</p>' +
      '<h2 id="ktrTitle">ปลดล็อก Premium ฟรี ' + d + ' วัน</h2>' +
      '<p class="ktr-sub">กดติดตามทั้ง 2 ช่องทาง เพื่อปลดล็อกสิทธิ์การทดลองใช้งาน</p>' +
      '<div class="ktr-steps">' + tile("tiktok", 1, "TikTok", "tt") + tile("facebook", 2, "Facebook", "fb") + '</div>' +
      '<div class="ktr-bar" aria-hidden="true"><i></i></div>' +
      '<p class="ktr-msg" role="status" aria-live="polite"></p>' +
      '<button type="button" class="ktr-retry" hidden>ปลดล็อกสิทธิ์</button>' +
      '<p class="ktr-fine">สิทธิ์ทดลองใช้ได้ 1 ครั้งต่อคนและต่ออุปกรณ์ · ครบกำหนดแล้วกลับเป็น Free อัตโนมัติ ไม่มีการเรียกเก็บเงิน</p></div>';
    document.body.appendChild(ov);
    document.documentElement.classList.add("ktr-lock");
    ov.addEventListener("click", function (e) {
      if (e.target === ov || e.target.closest(".ktr-x")) { close(); return; }
      var a = e.target.closest(".ktr-step");
      if (a) { setStep(a.dataset.step); paint(); setTimeout(maybeClaim, 900); return; }   // the link still opens (new tab / app)
      if (e.target.closest(".ktr-retry")) maybeClaim(true);
    });
    document.addEventListener("keydown", onKey);
    paint();
    setTimeout(function () { ov && ov.classList.add("in"); var f = ov && ov.querySelector(".ktr-step:not(.done)") || ov && ov.querySelector(".ktr-x"); try { f && f.focus(); } catch (_) {} }, 20);
    maybeClaim();
  }
  function onKey(e) {
    if (!ov) return;
    if (e.key === "Escape") close();
    if (e.key === "Tab") {
      var f = Array.prototype.filter.call(ov.querySelectorAll("a,button"), function (x) { return !x.hidden && !x.disabled; });
      var i = f.indexOf(document.activeElement);
      if (e.shiftKey && i <= 0) { e.preventDefault(); f[f.length - 1].focus(); }
      else if (!e.shiftKey && i === f.length - 1) { e.preventDefault(); f[0].focus(); }
    }
  }
  function close() {
    if (!ov) return;
    var o = ov; ov = null; o.classList.remove("in");
    document.removeEventListener("keydown", onKey);
    setTimeout(function () { o.remove(); document.documentElement.classList.remove("ktr-lock"); try { lastFocus && lastFocus.focus(); } catch (_) {} }, 200);
  }
  function paint(msg, kind) {
    if (!ov) return;
    var s = getSteps(), n = (s.tiktok ? 1 : 0) + (s.facebook ? 1 : 0);
    ["tiktok", "facebook"].forEach(function (k) {
      var el = ov.querySelector('[data-step="' + k + '"]');
      el.classList.toggle("done", s[k]);
      el.querySelector(".ktr-sr").textContent = s[k] ? " · กดแล้ว" : "";
    });
    ov.querySelector(".ktr-bar i").style.width = (n * 50) + "%";
    var m = ov.querySelector(".ktr-msg");
    m.className = "ktr-msg" + (kind ? " " + kind : "");
    m.textContent = msg || (n === 2 ? "ครบแล้ว! กำลังปลดล็อกสิทธิ์…" : "กดแล้ว " + n + " / 2 ช่องทาง");
  }
  function maybeClaim(force) {
    if (!ov || claiming) return;
    var s = getSteps(); if (!(s.tiktok && s.facebook)) return;
    if (!force && document.hidden) return;       // still in the TikTok / Facebook app — continue when back
    claiming = true;
    ov.querySelector(".ktr-retry").hidden = true;
    paint("ครบแล้ว! กำลังปลดล็อกสิทธิ์…", "busy");
    fingerprint().then(function (fp) { return rpc("claim_trial", { p_device: deviceId(), p_fp: fp, p_steps: { tiktok: true, facebook: true } }); })
      .then(function () {
        claiming = false;
        lsSet(DONE_KEY, String(Date.now()));
        try { sessionStorage.removeItem(stepKey()); } catch (_) {}
        offer = Object.assign({}, offer, { eligible: false, reason: "used" });
        close(); renderBanner();
        var p = window.kfpPlan && window.kfpPlan.refresh ? Promise.resolve(window.kfpPlan.refresh()).catch(function () {}) : Promise.resolve();
        p.then(function () { if (window.kfpNotice) window.kfpNotice.check(); });
        window.dispatchEvent(new CustomEvent("kfp:trial-claimed", { detail: { days: offer.days } }));
      }, function (e) {
        claiming = false;
        var t = errText(e), final = /trial_used|device_used|has_plan|trial_off|suspended|email_not_allowed/.test(String(e && e.message || ""));
        paint(t, "err");
        if (final) { offer = Object.assign({}, offer, { eligible: false }); renderBanner(); }
        else if (ov) ov.querySelector(".ktr-retry").hidden = false;
      });
  }
  document.addEventListener("visibilitychange", function () { if (!document.hidden) setTimeout(maybeClaim, 400); });

  /* ---------- wiring ---------- */
  var t = null;
  function soon(ms) { clearTimeout(t); t = setTimeout(loadOffer, ms); }
  window.addEventListener("kfp:plan", function () { soon(300); });
  window.addEventListener("kfp:auth-ready", function () { soon(300); });
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", function () { soon(600); }); else soon(600);

  window.kfpTrial = { reload: loadOffer, open: openPopup, deviceId: deviceId, offer: function () { return offer; } };
})();
