import "../components/ps-button.js";
import "../components/ps-select.js";
import "../components/ps-toggle.js";
import "../components/ps-segmented.js";
import "../components/ps-command.js";
import "../components/ps-banner.js";
import "../components/ps-skeleton.js";
import { get, post, endpoints } from "../core/api.js";
import { app, readOnly } from "../core/store.js";
import { announce } from "../core/announce.js";

function node(tag, text, attributes = {}) {
  const el = document.createElement(tag);
  if (text) el.textContent = text;
  for (const [key, value] of Object.entries(attributes)) el.setAttribute(key, value);
  return el;
}

function notice(text, severity = "info") {
  return node("ps-banner", "", { text, severity });
}

function choice(label, options, value, tag = "ps-segmented") {
  const el = node(tag, "", { label });
  if (value) el.setAttribute("value", value);
  el.options = options.map(([value, label]) => ({ value, label }));
  return el;
}

export async function render(container, params, signal) {
  const view = node("section", "", { class: "view directives", "data-density": "cockpit" });
  view.append(node("h1", "Install directives"));
  const grid = node("div", "", { class: "di-grid" });
  grid.append(node("ps-skeleton", "", { lines: "5" }));
  view.append(grid);
  container.replaceChildren(view);
  let catalog;
  try {
    catalog = await get(endpoints.directives, { signal });
  } catch (error) {
    if (signal.aborted) return;
    const retry = node("ps-button", "Retry");
    retry.addEventListener("click", () => render(container, params, signal));
    grid.replaceChildren(notice(error.message, "danger"), retry);
    return;
  }
  if (signal.aborted) return;
  const left = node("div", "", { class: "di-form" });
  const right = node("section", "", { class: "di-review" });
  const heading = node("h2", "Preview", { tabindex: "-1" });
  const output = node("div", "", { class: "di-output" });
  right.append(heading, output);
  grid.replaceChildren(left, right);
  const scope = choice("Scope", [["project", "Project"], ["user", "User"]], "project");
  const target = params[0] || catalog.project;
  const project = choice("Project", catalog.projects.map(id => [id, id]), catalog.projects.includes(target) ? target : null, "ps-select");
  project.setAttribute("placeholder", "Choose a project");
  const harness = choice("Harness", Object.keys(catalog.harnesses).map(id => [id, id === "claude" ? "Claude Code" : "Codex"]), null, "ps-select");
  harness.setAttribute("placeholder", "Choose a harness");
  const delivery = choice("Delivery", [["auto", "Recommended"], ["prose", "Agent prose"], ["hooks", "Hooks"], ["both", "Both"]], "auto");
  delivery.classList.add("di-delivery");
  const hint = node("p", "Use each directive’s delivery. Keep guidance for unverified hooks.", { class: "di-hint" });
  const selection = choice("Selection", [["all", "All directives"], ["pick", "Choose opcodes"]], "all");
  const userNotice = notice("Affects all projects for this user.", "warn");
  const count = node("p", "", { class: "di-hint", "aria-live": "polite" });
  const list = node("div", "", { class: "di-list" });
  const filter = node("input", "", { type: "search", placeholder: "Filter by opcode, rule, mode, or status", "aria-label": "Filter directives" });
  const review = node("ps-button", "Preview changes", { write: "", "busy-label": "Preparing preview" });
  const confirm = node("ps-button", "Confirm installation", { write: "", "busy-label": "Installing", variant: "primary" });
  const formStatus = node("div");
  const scopeRow = node("div", "", { class: "di-field" });
  scopeRow.append(node("span", "Scope"), scope);
  left.append(node("h2", "Target"), scopeRow, project, userNotice, harness, node("h2", "Delivery"), delivery, hint,
    node("h2", "Directives"), selection, filter, count, list, formStatus, review);
  let revision = 0;
  let plan;
  let busy = false;
  let selected = new Set();

  function items() {
    return catalog.harnesses[harness.value] || [];
  }

  function chosen() {
    return items().filter(row => selection.value === "all" || selected.has(row.opcode));
  }

  function refresh() {
    const rows = chosen();
    const problem = readOnly() ? "This server is read-only." : app.get().offline ? "Reconnect to continue." :
      scope.value === "project" && !project.value ? (catalog.projects.length ? "Choose a project." : "Register a project or select user scope.") :
      !harness.value ? "Choose a harness." : !rows.length ? "Select at least one directive." :
      delivery.value === "hooks" && !rows.some(row => row.hook) ? "No standalone hooks are available for this selection." : "";
    formStatus.replaceChildren(...(problem ? [node("p", problem, { class: "di-hint" })] : []));
    formStatus.hidden = !problem;
    review.setAttribute("variant", plan ? "secondary" : "primary");
    review.toggleAttribute("disabled", Boolean(problem) || busy);
    confirm.toggleAttribute("disabled", Boolean(problem) || busy || !plan);
    hint.hidden = delivery.value !== "auto";
    count.textContent = harness.value ? rows.length + " of " + items().length + " selected · " + rows.filter(r => r.hook).length + " standalone hooks available" : "";
    project.hidden = scope.value !== "project";
    userNotice.hidden = !project.hidden;
  }

  function populate() {
    list.replaceChildren();
    filter.hidden = items().length < 8;
    filter.value = "";
    for (const row of items()) {
      const line = node("div", "", { class: "di-item" });
      const control = node("ps-toggle", "", { label: row.opcode });
      control.checked = selection.value === "all" || selected.has(row.opcode);
      control.toggleAttribute("disabled", selection.value === "all");
      control.addEventListener("ps-change", () => {
        if (control.checked) selected.add(row.opcode);
        else selected.delete(row.opcode);
      });
      const detail = node("div", row.rule);
      const intent = { both: "Both", hook: "Hook", prose: "Prose" }[row.delivery];
      const info = node("details", "", { class: "di-evidence" });
      const verification = row.delivery === "prose" || row.status === "verified" ? "" : "Unverified";
      const summary = [intent, row.mode, row.status, verification].filter(Boolean).join(" · ");
      info.append(node("summary", summary, { "aria-label": row.opcode + " · " + summary }));
      if (row.route) info.append(node("code", "Route · " + row.route));
      if (row.detail !== row.route && row.detail !== row.standalone) info.append(node("p", row.detail, { class: "di-hint" }));
      if (row.probe) info.append(node("p", "Probe · " + row.probe, { class: "di-hint" }));
      if (row.delivery !== "prose") info.append(node("p", row.hook ? "Standalone hook available" : "No standalone install · " + row.standalone, { class: "di-hint" }));
      detail.append(info);
      line.append(control, detail);
      list.append(line);
    }
  }

  function reset() {
    revision++;
    plan = null;
    output.replaceChildren(node("p", "Review the files and hooks before installing. Nothing changes until you confirm.", { class: "di-hint" }));
    refresh();
  }

  function show(result) {
    output.replaceChildren(node("strong", result.harness + " · " + result.scope + " · " + (result.delivery === "auto" ? "Recommended" : result.delivery)),
      node("code", result.target));
    for (const outcome of new Set(Object.values(result.outcomes))) {
      const codes = result.opcodes.filter(code => result.outcomes[code] === outcome);
      output.append(node("p", outcome + " · " + codes.join(", "), { class: "di-hint" }));
    }
    const prefix = result.target + "/";
    if (result.changes.length) output.append(node("h3", "Files"));
    for (const change of result.changes) {
      const path = change.path.startsWith(prefix) ? change.path.slice(prefix.length) : change.path;
      output.append(node("code", change.action + "  " + path));
    }
    if (result.hooks.length) output.append(node("h3", "Hooks"));
    for (const hook of result.hooks) output.append(node("code", hook.opcode + " · " + hook.event + " " + hook.matcher + "\n" + hook.command));
    for (const warning of result.warnings) output.append(notice(warning, "warn"));
    if (!result.changes.length) output.append(result.warnings.length ? node("p", "No files will change.") : notice("Already up to date. No changes needed.", "ok"));
    else if (result.applied) output.append(notice("Installed. Start a new session to load the changes.", "ok"));
    else output.append(confirm);
    output.append(node("h3", "Equivalent command"), node("ps-command", "", { command: result.command }));
    heading.focus();
    announce(result.applied ? "Installation complete" : "Preview ready");
  }

  async function submit(apply) {
    if (busy || (apply && !plan) || readOnly() || app.get().offline) return;
    const version = revision;
    const body = { scope: scope.value, harness: harness.value, delivery: delivery.value, directives: chosen().map(row => row.opcode) };
    if (scope.value === "project") body.project = project.value;
    if (apply) body.confirm = plan.digest;
    const button = apply ? confirm : review;
    busy = true;
    button.setAttribute("busy", "");
    left.inert = apply;
    refresh();
    try {
      const result = await post(apply ? endpoints.directiveApply : endpoints.directivePreview, body, { signal });
      if (signal.aborted || version !== revision) return;
      plan = apply || !result.changes.length ? null : result;
      show(result);
    } catch (error) {
      if (signal.aborted || version !== revision) return;
      plan = null;
      output.replaceChildren(notice(error.message, "danger"));
      heading.focus();
    } finally {
      busy = false;
      button.removeAttribute("busy");
      left.inert = false;
      refresh();
    }
  }

  filter.addEventListener("input", () => {
    const query = filter.value.trim().toLowerCase();
    Array.from(list.children).forEach((line, i) => {
      const { opcode, rule, mode, status, delivery } = items()[i];
      line.hidden = ![opcode, rule, mode, status, delivery].join(" ").toLowerCase().includes(query);
    });
  });
  left.addEventListener("ps-change", event => {
    if (event.target === harness) selected.clear();
    if (event.target === harness || event.target === selection) populate();
    reset();
  });
  review.addEventListener("click", () => submit(false));
  confirm.addEventListener("click", () => submit(true));
  signal.addEventListener("abort", app.subscribe(refresh), { once: true });
  populate();
  reset();
}
