/*
 * ALBUKHR Mainnet Core Auto-Activation Admin Controls
 * Additive sidecar for admin-core-lifecycle.html.
 *
 * Preserves the existing manual activate_core_project() button and its
 * server-side Super Admin / Finance Admin / Approval Admin permissions.
 * Adds:
 *   - server-authoritative final activation readiness details;
 *   - Super Admin-only pre-liquidity readiness evaluation;
 *   - Super Admin-only global/project activation holds.
 *
 * This file never writes public.projects or any financial ledger directly.
 * The existing pre-liquidity evaluator is called only after an explicit
 * Super Admin action and remains distinct from final activation readiness.
 */
(function (window, document) {
  "use strict";

  const SCHEMA = "albukhr_security";
  const RPC_STATUS = "get_core_project_activation_readiness_status_v1";
  const RPC_PRE_LIQUIDITY_EVALUATE = "evaluate_core_project_readiness_snapshot";
  const RPC_HOLD = "record_core_project_activation_hold_v1";
  const MAINNET = "mainnet";
  const STATUS_CLASS = "core-auto-activation";
  const statuses = new Map();
  const processedCards = new WeakSet();
  let observer = null;
  let refreshInProgress = false;

  const $ = (id) => document.getElementById(id);

  function roles() {
    return Array.isArray(window.__albukhrLifecycleRoles)
      ? window.__albukhrLifecycleRoles.map((x) => String(x).toLowerCase())
      : [];
  }

  function isSuperAdmin() {
    return roles().includes("super_admin");
  }

  function canUseLifecycle() {
    return ["super_admin", "finance_admin", "approval_admin"].some((r) => roles().includes(r));
  }

  function getClient() {
    const env = window.ALBukhrEnvironment;
    const core = window.ALBUKHR_SUPABASE;
    if (!env || typeof env.isKnown !== "function" || !env.isKnown() ||
        typeof env.isMainnet !== "function" || !env.isMainnet()) {
      throw new Error("Core activation controls are available only in the known Mainnet environment.");
    }
    if (!core || !core.client || String(core.network || "").toLowerCase() !== MAINNET ||
        String(core.environment || "").toLowerCase() !== MAINNET) {
      throw new Error("ALBUKHR Mainnet Supabase Core is unavailable.");
    }
    return core.client;
  }

  async function rpc(name, args) {
    const result = await getClient().schema(SCHEMA).rpc(name, args || {});
    if (result.error) throw result.error;
    return Array.isArray(result.data) ? (result.data[0] || null) : result.data;
  }

  function uuid() {
    if (window.crypto && typeof window.crypto.randomUUID === "function") {
      return window.crypto.randomUUID();
    }
    return "xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx".replace(/[xy]/g, (c) => {
      const r = Math.random() * 16 | 0;
      return (c === "x" ? r : (r & 0x3 | 0x8)).toString(16);
    });
  }

  function element(tag, className, text) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text !== undefined) node.textContent = String(text);
    return node;
  }

  function setPageStatus(message, isError) {
    const node = $("pageStatus");
    if (!node) return;
    node.textContent = message || "";
    node.className = "status" + (isError ? " error" : "");
  }

  function addStyles() {
    if ($("coreAutoActivationStyles")) return;
    const style = element("style");
    style.id = "coreAutoActivationStyles";
    style.textContent = `
      .core-auto-activation{margin-top:12px;padding:12px;border:1px solid #d7e8df;border-radius:12px;background:#fbfdfc}
      .core-auto-activation h3{margin:0 0 7px;font-size:12px;color:#173f2d}
      .core-auto-activation p{margin:5px 0;font-size:11px;line-height:1.45;color:#60776d}
      .core-auto-activation .state{display:inline-flex;margin:2px 0;padding:5px 8px;border-radius:99px;background:#eef3f0;color:#486258;font-size:10px;font-weight:900}
      .core-auto-activation .state.ready{background:#e9f7ef;color:#087a3e}
      .core-auto-activation .state.blocked{background:#fff1ef;color:#a62e25}
      .core-auto-activation .actions{display:flex;gap:7px;flex-wrap:wrap;margin-top:8px}
      .core-auto-activation button{border:1px solid #c9ddd2;border-radius:9px;padding:8px 10px;background:#fff;color:#087a3e;font-size:10px;font-weight:850}
      .core-auto-activation button.primary{background:#087a3e;color:#fff;border-color:#087a3e}
      .core-auto-activation button:disabled{opacity:.45}
      .core-auto-activation ul{margin:7px 0 0 17px;padding:0;font-size:10px;color:#8e3027}
      .core-auto-activation .muted{color:#71857b}
      .core-auto-global{margin:14px 0;padding:12px 14px;border:1px solid #d7e8df;border-radius:14px;background:#fff}
      .core-auto-global .head{display:flex;justify-content:space-between;gap:10px;align-items:center;flex-wrap:wrap}
      .core-auto-global strong{font-size:12px;color:#173f2d}
      .core-auto-global .state{display:inline-flex;padding:5px 8px;border-radius:99px;background:#eef3f0;color:#486258;font-size:10px;font-weight:900}
      .core-auto-global button{border:1px solid #c9ddd2;border-radius:9px;padding:8px 10px;background:#fff;color:#087a3e;font-size:10px;font-weight:850}
      .core-auto-global button.primary{background:#087a3e;color:#fff;border-color:#087a3e}
      .core-auto-global button:disabled{opacity:.45}
    `;
    document.head.appendChild(style);
  }

  function blockerLabel(blocker) {
    if (!blocker || typeof blocker !== "object") return String(blocker || "Unknown blocker");
    return (blocker.code ? blocker.code + ": " : "") + (blocker.message || "Readiness requirement is not satisfied.");
  }

  function currentGlobalHold() {
    for (const item of statuses.values()) {
      const blockers = Array.isArray(item && item.blockers) ? item.blockers : [];
      if (blockers.some((b) => b && b.code === "GLOBAL_CORE_ACTIVATION_HOLD")) return true;
    }
    return false;
  }

  function renderBlockers(container, blockers) {
    container.replaceChildren();
    if (!blockers.length) {
      container.appendChild(element("p", "muted", "No activation blockers were returned by the Mainnet readiness service."));
      return;
    }
    const list = element("ul");
    blockers.forEach((blocker) => list.appendChild(element("li", "", blockerLabel(blocker))));
    container.appendChild(list);
  }

  async function refreshCard(card) {
    const projectId = card.dataset.id;
    if (!projectId) return;
    const panel = card.querySelector(".core-auto-activation");
    if (!panel) return;
    const state = panel.querySelector("[data-role='state']");
    const blockers = panel.querySelector("[data-role='blockers']");
    const snapshot = panel.querySelector("[data-role='snapshot']");
    const activateButton = card.querySelector('[data-action="activate"]');

    state.textContent = "CHECKING FINAL ACTIVATION READINESS…";
    state.className = "state";
    try {
      const result = await rpc(RPC_STATUS, { p_project_id: projectId });
      if (!result || result.success !== true || result.authorized !== true ||
          String(result.network || "").toLowerCase() !== MAINNET) {
        throw new Error(result && result.message || "The activation readiness status was not confirmed.");
      }

      statuses.set(projectId, result);
      const list = Array.isArray(result.blockers) ? result.blockers : [];
      const allowed = result.allowed === true && list.length === 0;
      state.textContent = allowed ? "READY FOR ACTIVATION" : "ACTIVATION BLOCKED";
      state.className = "state " + (allowed ? "ready" : "blocked");
      renderBlockers(blockers, list);

      const projectHold = list.some((b) => b && b.code === "PROJECT_CORE_ACTIVATION_HOLD");
      const projectHoldButton = panel.querySelector("[data-role='project-hold']");
      if (projectHoldButton) {
        projectHoldButton.dataset.hold = projectHold ? "false" : "true";
        projectHoldButton.textContent = projectHold ? "Release project activation hold" : "Place project activation hold";
      }

      const latest = result.latest_snapshot;
      snapshot.textContent = latest
        ? "Latest activation snapshot #" + latest.snapshot_no + " · " +
          String(latest.evaluation_state || "").toUpperCase() + " · SHA-256 " +
          String(latest.content_sha256 || "").slice(0, 16) + "…"
        : "No final activation snapshot has been recorded yet.";

      if (activateButton) {
        activateButton.disabled = !allowed;
        activateButton.title = allowed
          ? "All current server-side activation gates pass."
          : "The server reports one or more unresolved activation blockers.";
      }
      updateGlobalHoldPanel();
    } catch (error) {
      statuses.delete(projectId);
      state.textContent = "READINESS STATUS UNAVAILABLE";
      state.className = "state blocked";
      renderBlockers(blockers, [{ code: "STATUS_CHECK_FAILED", message: error && error.message || "The readiness service could not be reached." }]);
      snapshot.textContent = "Final activation status could not be confirmed. Activation must remain fail-closed.";
      if (activateButton) activateButton.disabled = true;
      updateGlobalHoldPanel();
    }
  }

  async function evaluatePreLiquidity(projectId, button) {
    if (!window.confirm(
      "Run the existing Mainnet pre-liquidity readiness evaluator for this Core Project?\n\n" +
      "This records a separate immutable liquidity-readiness snapshot and updates its preparation readiness pointer. " +
      "It does NOT activate the project, move Pi, settle liquidity, create a stake or change financial balances."
    )) return;

    button.disabled = true;
    button.textContent = "Evaluating…";
    setPageStatus("Running the existing Super Admin pre-liquidity readiness evaluation…");
    try {
      const result = await rpc(RPC_PRE_LIQUIDITY_EVALUATE, {
        p_project_id: projectId,
        p_request_id: uuid()
      });
      if (!result || result.success !== true) {
        throw new Error(result && result.message || "The pre-liquidity evaluator did not confirm the snapshot.");
      }

      const blockers = Array.isArray(result.snapshot_payload && result.snapshot_payload.blockers)
        ? result.snapshot_payload.blockers
        : [];
      if (result.authorizes_liquidity === true && blockers.length === 0) {
        setPageStatus("Pre-liquidity readiness passed. Final activation remains independently gated; automatic activation will proceed only when every final gate, Pi wallet evidence and hold check also pass.");
      } else {
        setPageStatus("Pre-liquidity snapshot recorded as BLOCKED. Review the returned preparation, Treasury, custody, reserve, terms and disclosure blockers.");
      }
      await refreshCard(button.closest(".lifecycle-card"));
    } catch (error) {
      console.error("[ALBUKHR CORE AUTO-ACTIVATION] Pre-liquidity evaluation failed:", error);
      setPageStatus(error && error.message || "Pre-liquidity readiness evaluation failed.", true);
    } finally {
      button.disabled = false;
      button.textContent = "Evaluate pre-liquidity readiness";
    }
  }

  async function setHold(projectId, hold, button, globalScope) {
    const scopeText = globalScope ? "all Mainnet Core Projects" : "this Mainnet Core Project";
    const stateText = hold ? "place an activation hold on " : "release the activation hold on ";
    const reason = window.prompt(
      "Enter a reason (at least 10 characters) to " + stateText + scopeText + ".",
      hold ? "Governance hold pending further review." : "Governance review confirms the activation hold can be released."
    );
    if (reason === null) return;
    if (reason.trim().length < 10 || reason.trim().length > 2000) {
      setPageStatus("The hold/release reason must contain between 10 and 2,000 characters.", true);
      return;
    }

    button.disabled = true;
    try {
      const result = await rpc(RPC_HOLD, {
        p_project_id: globalScope ? null : projectId,
        p_hold: hold,
        p_reason: reason.trim(),
        p_request_id: uuid()
      });
      if (!result || result.success !== true) {
        throw new Error(result && result.message || "The activation hold change was not confirmed.");
      }
      setPageStatus(
        (hold ? "Activation hold placed for " : "Activation hold released for ") +
        scopeText + ". This control affects activation only; it does not suspend an already ACTIVE project or move financial funds."
      );
      await refreshAll();
    } catch (error) {
      console.error("[ALBUKHR CORE AUTO-ACTIVATION] Hold operation failed:", error);
      setPageStatus(error && error.message || "The activation hold operation failed.", true);
    } finally {
      button.disabled = false;
    }
  }

  function updateGlobalHoldPanel() {
    const button = $("coreAutoGlobalHoldButton");
    const state = $("coreAutoGlobalHoldState");
    if (!button || !state) return;
    const readyStatusCount = statuses.size;
    if (!readyStatusCount) {
      state.textContent = "Checking global activation hold…";
      button.disabled = true;
      return;
    }
    const held = currentGlobalHold();
    state.textContent = held
      ? "GLOBAL ACTIVATION HOLD IS ACTIVE"
      : "No global activation hold is active";
    button.textContent = held ? "Release global activation hold" : "Place global activation hold";
    button.dataset.hold = held ? "false" : "true";
    button.disabled = false;
  }

  function ensureGlobalPanel() {
    if (!isSuperAdmin() || $("coreAutoGlobalHoldPanel")) return;
    const workspace = document.querySelector(".workspace");
    const records = $("records");
    if (!workspace || !records) return;

    const panel = element("section", "core-auto-global");
    panel.id = "coreAutoGlobalHoldPanel";
    const head = element("div", "head");
    const copy = element("div");
    copy.appendChild(element("strong", "", "Super Admin · Global Core Activation Control"));
    copy.appendChild(element("p", "muted", "A global activation hold blocks both automatic and manual activation of not-yet-active Core Projects. It does not suspend projects already ACTIVE."));
    const state = element("span", "state", "Checking global activation hold…");
    state.id = "coreAutoGlobalHoldState";
    const button = element("button", "primary", "Checking…");
    button.id = "coreAutoGlobalHoldButton";
    button.disabled = true;
    button.addEventListener("click", () => setHold(null, button.dataset.hold === "true", button, true));
    head.append(copy, state);
    panel.append(head, button);
    workspace.insertBefore(panel, records);
  }

  function enhanceCard(card) {
    if (processedCards.has(card)) return;
    const projectId = card.dataset.id;
    const actions = card.querySelector(".actions-row");
    if (!projectId || !actions) return;

    const isReservedHauwal = Number(card.querySelector(".lifecycle-heading small")?.textContent.match(/CORE SLOT\s+(\d+)/i)?.[1]) === 7 ||
      card.querySelector(".lifecycle-heading p")?.textContent.includes("HAUWAL-6552");
    if (isReservedHauwal) {
      // Preserve the entire existing HAUWAL Slot 7 card and manual button:
      // no new status RPC, disabled-state change, hold, panel or evaluator UI.
      processedCards.add(card);
      return;
    }

    processedCards.add(card);
    const panel = element("section", "core-auto-activation");
    panel.dataset.projectId = projectId;
    panel.appendChild(element("h3", "", "Final activation readiness · Mainnet"));
    const state = element("span", "state", "Loading…");
    state.dataset.role = "state";
    panel.appendChild(state);
    const snapshot = element("p", "muted", "Checking the latest immutable activation snapshot…");
    snapshot.dataset.role = "snapshot";
    panel.appendChild(snapshot);
    const blockers = element("div");
    blockers.dataset.role = "blockers";
    panel.appendChild(blockers);

    if (isSuperAdmin()) {
      const buttonRow = element("div", "actions");
      const evaluate = element("button", "", "Evaluate pre-liquidity readiness");
      evaluate.type = "button";
      evaluate.addEventListener("click", () => evaluatePreLiquidity(projectId, evaluate));
      const hold = element("button", "", "Place project activation hold");
      hold.type = "button";
      hold.dataset.role = "project-hold";
      hold.dataset.hold = "true";
      hold.addEventListener("click", () => setHold(projectId, hold.dataset.hold === "true", hold, false));
      buttonRow.append(evaluate, hold);
      panel.appendChild(buttonRow);
    }

    actions.insertAdjacentElement("afterend", panel);
    refreshCard(card);
  }

  async function refreshAll() {
    if (refreshInProgress) return;
    refreshInProgress = true;
    try {
      const cards = Array.from(document.querySelectorAll("#records .lifecycle-card"));
      await Promise.all(cards.map((card) => refreshCard(card)));
    } finally {
      refreshInProgress = false;
    }
  }

  function observeCards() {
    const records = $("records");
    if (!records) return;
    const scan = () => {
      ensureGlobalPanel();
      records.querySelectorAll(".lifecycle-card").forEach(enhanceCard);
      updateGlobalHoldPanel();
    };
    scan();
    if (observer) observer.disconnect();
    if (typeof MutationObserver === "function") {
      observer = new MutationObserver(scan);
      observer.observe(records, { childList: true, subtree: true });
    }
  }

  function init() {
    addStyles();
    ensureGlobalPanel();
    observeCards();
    if (!observer && typeof MutationObserver === "function") {
      observer = new MutationObserver(() => {
        if (!canUseLifecycle()) return;
        ensureGlobalPanel();
        const records = $("records");
        if (records) records.querySelectorAll(".lifecycle-card").forEach(enhanceCard);
        updateGlobalHoldPanel();
      });
      observer.observe(document.body, { childList: true, subtree: true });
    }
  }

  function start() {
    if (document.readyState === "loading") {
      document.addEventListener("DOMContentLoaded", init, { once: true });
    } else {
      init();
    }
  }

  start();
  console.info("[ALBUKHR CORE AUTO-ACTIVATION] Admin controls loaded (additive).");
})(window, document);
