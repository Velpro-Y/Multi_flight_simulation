const STORAGE_KEY = "multiflight-workbench-v2";
const TERMINAL = new Set(["succeeded", "completed_with_failures", "failed", "cancelled"]);
const sceneStatus = {
  enabled: ["可运行", "enabled"], reserved: ["接口保留", "reserved"], planned: ["开发中", "planned"],
};

const state = {
  health: null, scenarios: [], scene: null, schema: null, preparation: null,
  preparationStatus: "idle",
  runId: null, run: null, pollTimer: null, telemetry: [], trace: [], apiOfflineNotified: false,
  pollInFlight: false, runActionPending: false, pollSequence: 0, pollRequest: 0,
};
const $ = id => document.getElementById(id);

async function api(path, options = {}) {
  let response;
  try { response = await fetch(path, { cache: "no-store", ...options }); }
  catch (cause) {
    const error = new Error("无法连接本地 FastAPI（127.0.0.1:8000），请检查服务进程是否仍在运行");
    error.code = "API_UNREACHABLE"; error.cause = cause; throw error;
  }
  let data;
  try { data = await response.json(); } catch { data = null; }
  if (!response.ok) {
    const raw = data?.detail ?? data;
    let detail;
    if (Array.isArray(raw)) {
      detail = {
        code: "PARAMETER_VALIDATION_FAILED",
        message: "参数格式、范围或参数关系不符合后端要求",
        field_errors: raw.map(item => ({
          field: (item.loc || []).filter(part => part !== "body" && part !== "parameters").join("."),
          code: item.type || "VALIDATION_ERROR", message: item.msg || "参数无效",
        })),
        retryable: false,
      };
    } else if (raw && typeof raw === "object") {
      detail = { field_errors: [], retryable: response.status >= 500, ...raw };
    } else {
      detail = { code: `HTTP_${response.status}`, message: typeof raw === "string" ? raw : `HTTP ${response.status}`, field_errors: [], retryable: response.status >= 500 };
    }
    const error = new Error(detail.message || `HTTP ${response.status}`);
    error.status = response.status; error.code = detail.code; error.detail = detail; throw error;
  }
  return data;
}

function toast(message, isError = false) {
  const node = $("toast"); node.textContent = message; node.className = `toast show${isError ? " error" : ""}`;
  clearTimeout(toast.timer); toast.timer = setTimeout(() => node.className = "toast", 3800);
}
function escapeHtml(value) { const node = document.createElement("div"); node.textContent = String(value ?? ""); return node.innerHTML; }
function fmt(value, digits = 3) { return value === undefined || value === null || value === "" || Number.isNaN(Number(value)) ? "—" : Number(value).toFixed(digits); }
function statusLabel(status) { return sceneStatus[status]?.[0] || status; }
function setService(dot, label, ok, text) { $(dot).className = ok === true ? "ok" : ok === false ? "bad" : ""; $(label).textContent = text; }

function saveWorkspace() {
  localStorage.setItem(STORAGE_KEY, JSON.stringify({ scene_id: state.scene?.scene_id || null, preparation_id: state.preparation?.preparation_id || null, run_id: state.runId }));
}
function savedWorkspace() { try { return JSON.parse(localStorage.getItem(STORAGE_KEY) || "{}"); } catch { return {}; } }

async function loadHealth(showToast = false) {
  try {
    state.health = await api("/health"); state.apiOfflineNotified = false;
    setService("apiDot", "apiStatus", true, "在线");
    setService("difyDot", "difyStatus", state.health.dify_configured, state.health.dify_configured ? "已配置" : "未配置");
    const simulation = state.health.simulation || {};
    setService("simDot", "simStatus", simulation.ready ? true : null, simulation.ready ? "运行中" : "待连接");
    if (showToast) toast("服务状态已更新");
  } catch (error) {
    setService("apiDot", "apiStatus", false, "离线"); setService("difyDot", "difyStatus", false, "未知"); setService("simDot", "simStatus", false, "未知");
    if (showToast || !state.apiOfflineNotified) toast(error.message, true); state.apiOfflineNotified = true;
  }
}

async function bootstrap() {
  await loadHealth();
  try {
    state.scenarios = await api("/api/scenarios");
    let saved = savedWorkspace();
    const requestedRun = new URLSearchParams(window.location.search).get("run");
    if (requestedRun) {
      const job = await api(`/api/runs/${encodeURIComponent(requestedRun)}`);
      saved = { scene_id: job.payload?.scene_id, preparation_id: job.payload?.preparation_id, run_id: job.id };
    }
    const preferred = state.scenarios.find(item => item.scene_id === saved.scene_id) || state.scenarios.find(item => item.scene_id === "engine_failure") || state.scenarios[0];
    if (preferred) await selectScene(preferred.scene_id, false);
    await restoreWorkspace(saved);
  } catch (error) { toast(`工作台初始化失败：${error.message}`, true); }
  drawChart(state.telemetry);
}

async function restoreWorkspace(saved) {
  if (!state.scene) return;
  if (saved.preparation_id) {
  try {
    const job = await api(`/api/simulations/preparations/${encodeURIComponent(saved.preparation_id)}`);
    if (job.status === "succeeded" && job.result?.scene_id === state.scene.scene_id) { state.preparation = job.result; renderPreparation(); }
  } catch { state.preparation = null; }
  }
  if (!saved.run_id) return;
  try {
    const job = await api(`/api/runs/${encodeURIComponent(saved.run_id)}`);
    state.runId = saved.run_id; state.run = job; openRun(); await pollRun();
    if (!TERMINAL.has(state.run.status)) startPolling();
  } catch { state.runId = null; saveWorkspace(); }
}

function renderSceneCards() {
  $("sceneGrid").innerHTML = state.scenarios.map((scene, index) => `
    <button class="scene-card ${state.scene?.scene_id === scene.scene_id ? "selected" : ""}" data-scene="${escapeHtml(scene.scene_id)}">
      <div class="top"><code>${String(index + 1).padStart(2, "0")} / ${escapeHtml(scene.scene_id)}</code><span class="badge ${escapeHtml(scene.status)}">${escapeHtml(statusLabel(scene.status))}</span></div>
      <h3>${escapeHtml(scene.name)}</h3><p>${escapeHtml(scene.description)}</p>
    </button>`).join("");
  document.querySelectorAll(".scene-card").forEach(button => button.onclick = () => selectScene(button.dataset.scene, true));
}

async function selectScene(sceneId, clearWorkspace = true) {
  if (clearWorkspace && state.preparationStatus === "preparing") {
    return toast("正在计算配平，请等待结果", true);
  }
  if (clearWorkspace && (state.runActionPending || (state.run && !TERMINAL.has(state.run.status)))) {
    return toast("当前实验尚未结束，请回到运行页查看", true);
  }
  state.scene = await api(`/api/scenarios/${encodeURIComponent(sceneId)}`);
  if (clearWorkspace) { state.schema = null; state.preparation = null; resetPreparation(); resetRun(); saveWorkspace(); }
  renderSceneCards(); renderSceneDetail();
}

function renderSceneDetail() {
  const scene = state.scene; if (!scene) return;
  $("sceneId").textContent = scene.scene_id; $("sceneName").textContent = scene.name; $("sceneDescription").textContent = scene.description; $("sceneVersion").textContent = scene.version || "—";
  $("phaseTrack").innerHTML = (scene.phases || []).length ? scene.phases.map((phase, index) => `<div class="phase-item supported"><small>${String(index + 1).padStart(2, "0")}</small><b>${escapeHtml(phase.id)}</b><span>${escapeHtml(phase.description)}</span></div>`).join("") : '<div class="empty-state">当前场景尚未交付阶段定义。</div>';
  const unavailable = scene.status !== "enabled";
  $("sceneWarning").classList.toggle("hidden", !unavailable); $("sceneWarning").textContent = unavailable ? (scene.unavailable_reason || "当前场景不可运行") : "";
  $("configureButton").disabled = unavailable; $("configureButton").textContent = unavailable ? statusLabel(scene.status) : (isGround() ? "进入地面仿真 →" : "配置参数 →");
}

async function openPrepare() {
  if (!state.scene || state.scene.status !== "enabled") return;
  if (isGround()) return openRun();
  showView("prepare");
  if (state.schema) return;
  $("schemaVersion").textContent = "读取中"; $("prepareButton").disabled = true; clearFieldErrors();
  try { state.schema = await api(`/api/scenarios/${encodeURIComponent(state.scene.scene_id)}/parameters`); renderParameterSchema(); }
  catch (error) { showFieldErrors(error); toast(error.message, true); }
}

function renderParameterSchema() {
  const schema = state.schema;
  $("schemaVersion").textContent = schema.schema_version || "—";
  $("schemaNote").textContent = schema.reason || "绿色字段可编辑并会真实传入 MATLAB 动态配平；红色字段为后端预留能力。";
  $("parameterForm").innerHTML = (schema.groups || []).map(group => `<section class="parameter-group"><h3>${escapeHtml(group.label)}</h3><div class="field-grid">${group.fields.map(renderField).join("")}</div></section>`).join("");
  $("prepareButton").disabled = !schema.runnable;
  updatePreparationAvailability();
}

function renderField(field) {
  const editable = field.capability === "supported"; const range = `${field.minimum}–${field.maximum}`;
  const value = state.preparation?.normalized_parameters?.[field.name] ?? field.default;
  return `<div class="field" data-capability="${escapeHtml(field.capability)}">
    <label for="field-${escapeHtml(field.name)}">${escapeHtml(field.label)}<span>${escapeHtml(field.unit || "")}</span></label>
    <input id="field-${escapeHtml(field.name)}" data-parameter="${escapeHtml(field.name)}" type="number" value="${escapeHtml(value)}" min="${escapeHtml(field.minimum)}" max="${escapeHtml(field.maximum)}" step="any" ${editable ? "" : "disabled"}>
    <div class="field-meta"><span class="cap ${escapeHtml(field.capability)}">${escapeHtml(field.capability)}</span><span title="${escapeHtml(field.reason || "")}">${escapeHtml(field.reason || range)}</span></div>
  </div>`;
}

function collectParameters() { const result = {}; document.querySelectorAll("[data-parameter]").forEach(input => result[input.dataset.parameter] = Number(input.value)); return result; }

function isGround() { return state.scene?.scene_id === "ground_direction"; }

function hasCurrentPreparation() {
  if (isGround()) return state.scene.status === "enabled";
  if (state.preparationStatus !== "ready" || !state.preparation?.trim?.converged) return false;
  const normalized = state.preparation.normalized_parameters || {};
  return Object.entries(collectParameters()).every(([name, value]) => normalized[name] === value);
}

function updatePreparationAvailability() {
  const current = hasCurrentPreparation();
  $("goRunButton").disabled = !current;
  $("prepContent").classList.toggle("hidden", !current);
  $("prepEmpty").classList.toggle("hidden", current);
  const status = state.preparationStatus;
  const label = { idle: "等待提交", preparing: "计算中", failed: "本次配平失败", ready: current ? "READY" : "参数已修改" };
  const note = {
    idle: "完成校验后，这里会显示配平结果。",
    preparing: "正在计算当前提交的参数。",
    failed: "请根据错误信息调整参数后重新配平。",
    ready: "当前参数有改动，请重新计算配平。",
  };
  $("prepStatus").textContent = label[status];
  $("prepEmpty").textContent = note[status];
  updateRunAction(state.run);
}

async function prepareSimulation() {
  if (state.preparationStatus === "preparing") return;
  clearFieldErrors();
  state.preparationStatus = "preparing";
  updatePreparationAvailability();
  $("prepareButton").disabled = true;
  $("prepareButton").textContent = "MATLAB 正在计算三组配平…";
  try {
    state.preparation = await api("/api/simulations/prepare", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ scene_id: state.scene.scene_id, parameters: collectParameters() }) });
    renderPreparation(); saveWorkspace(); await loadHealth(); toast("参数校验与三阶段动态配平完成");
  } catch (error) {
    state.preparationStatus = "failed";
    updatePreparationAvailability();
    showFieldErrors(error);
    toast(error.message, true);
  }
  finally { $("prepareButton").textContent = "重新校验并计算配平"; $("prepareButton").disabled = false; }
}

function renderPreparation() {
  const prep = state.preparation; const trim = prep.trim || {}; const profiles = trim.profiles || {};
  state.preparationStatus = "ready";
  $("preparationId").textContent = prep.preparation_id;
  $("trimConverged").textContent = trim.converged ? "已收敛" : "未收敛"; $("trimProfileCount").textContent = `${Object.keys(profiles).length} 组`; $("trimSolver").textContent = trim.solver || "—"; $("trimModelVersion").textContent = trim.model_version || "—";
  const labels = { twin_descent: "双发下降", engine_out_descent: "单发下降", engine_out_climb: "单发复飞" };
  $("trimProfiles").innerHTML = Object.entries(profiles).map(([name, profile]) => `<article><small>${escapeHtml(labels[name] || name)}</small><b>${fmt(profile.airspeed, 2)} ft/s</b><span>垂速 ${fmt(profile.vertical_speed, 2)} · 俯仰 ${fmt(profile.pitch, 3)} rad</span></article>`).join("");
  $("normalizedParameters").innerHTML = Object.entries(prep.normalized_parameters || {}).map(([name, value]) => `<dt>${escapeHtml(name)}</dt><dd>${escapeHtml(value)}</dd>`).join("");
  const notes = [...(prep.validation?.warnings || [])]; if (trim.message) notes.push(trim.message);
  $("prepWarnings").innerHTML = notes.map(item => `<li>${escapeHtml(item)}</li>`).join("");
  updatePreparationAvailability();
}

function showFieldErrors(error) {
  const detail = error.detail || {}; const items = detail.field_errors || [];
  $("fieldErrors").classList.remove("hidden");
  $("fieldErrors").innerHTML = `<b>${escapeHtml(detail.code || "REQUEST_FAILED")}</b><p>${escapeHtml(detail.message || error.message)}</p><ul>${items.map(item => `<li>${escapeHtml(item.field ? `${item.field}：${item.message}` : item.message)}</li>`).join("")}</ul>`;
}
function clearFieldErrors() { $("fieldErrors").classList.add("hidden"); $("fieldErrors").innerHTML = ""; }
function resetPreparation() {
  state.schema = null;
  state.preparation = null;
  state.preparationStatus = "idle";
  clearFieldErrors();
  updatePreparationAvailability();
}

function openRun() {
  if (!state.run && !hasCurrentPreparation()) return;
  showView("run");
  $("runScene").textContent = state.scene.name;
  const ground = isGround();
  ["altitude", "airspeed", "verticalSpeed"].forEach((key, i) => {
    $(key + "Label").textContent = (ground ? ["航向", "地速", "前轮转角"] : ["高度", "空速", "垂直速度"])[i];
    $(key + "Unit").textContent = (ground ? ["deg", "kn", "deg"] : ["ft", "ft/s", "ft/s"])[i];
  });
  $("chartLabel1").textContent = ground ? "航向" : "高度";
  $("chartLabel2").textContent = ground ? "地速" : "空速";
  $("telemetryChart").setAttribute("aria-label", ground ? "航向和地速曲线" : "高度和空速曲线");
  $("runModeNote").textContent = ground ? "固定右转工况：地速目标 5 kn，前轮最大 75°。每步 0.5 秒，最多 40 步；无需空中配平。" : "Dify 一轮结束但未 done 时，点击继续运行，沿用当前 MATLAB 状态。";
  $("runPreparation").textContent = state.run?.payload?.preparation_id || state.preparation?.preparation_id || "—";
  updateRunAction(state.run);
}

async function startRun() {
  if (state.runActionPending) return;
  if (state.run?.status === "paused") return changePausedRun("continue");
  if (state.run && !TERMINAL.has(state.run.status)) return;
  if (!hasCurrentPreparation()) return;
  state.runActionPending = true;
  state.pollSequence = ++state.pollRequest;
  $("startRunButton").disabled = true; $("jobStatus").textContent = "SUBMITTING"; $("jobMessage").textContent = "正在创建仿真实验";
  state.telemetry = []; state.trace = []; clearReport();
  try {
    const job = await api("/api/runs", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ scene_id: state.scene.scene_id, preparation_id: state.preparation?.preparation_id || null, prompt_version: null }) });
    state.runId = job.id; state.run = job; saveWorkspace(); renderJob(job, null); startPolling();
    toast("实验已入队，开始第一轮 Dify 仿真");
  } catch (error) { $("jobStatus").textContent = "FAILED"; $("jobMessage").textContent = error.message; toast(error.message, true); }
  finally { state.runActionPending = false; updateRunAction(state.run); await pollRun(); }
}

async function changePausedRun(action) {
  if (state.runActionPending || state.run?.status !== "paused") return;
  if (action === "cancel" && !window.confirm("结束本次实验后将无法继续，确定结束？")) return;
  state.runActionPending = true;
  state.pollSequence = ++state.pollRequest;
  updateRunAction(state.run);
  try {
    const job = await api(`/api/runs/${encodeURIComponent(state.runId)}/${action}`, { method: "POST" });
    state.run = job;
    renderJob(job, null);
    startPolling();
  } catch (error) {
    toast(error.message, true);
  } finally {
    state.runActionPending = false;
    updateRunAction(state.run);
    await pollRun();
  }
}

function startPolling() { clearInterval(state.pollTimer); state.pollTimer = setInterval(pollRun, 1800); }

async function pollRun() {
  if (!state.runId || state.runActionPending || state.pollInFlight) return;
  state.pollInFlight = true;
  const runId = state.runId;
  const sequence = ++state.pollRequest;
  try {
    const [job, simulation] = await Promise.all([api(`/api/runs/${encodeURIComponent(runId)}`), api("/status").catch(() => null)]);
    if (runId !== state.runId || sequence < state.pollSequence || state.runActionPending) return;
    state.pollSequence = sequence;
    state.apiOfflineNotified = false; setService("apiDot", "apiStatus", true, "在线"); state.run = job; renderJob(job, simulation); saveWorkspace();
    if (TERMINAL.has(job.status)) { clearInterval(state.pollTimer); state.pollTimer = null; if (job.result) renderReport(job.result); if (job.error) toast(job.error, true); }
  } catch (error) {
    if (runId !== state.runId || sequence < state.pollSequence || state.runActionPending) return;
    state.pollSequence = sequence;
    if (error.code === "API_UNREACHABLE") {
      setService("apiDot", "apiStatus", false, "离线"); $("jobStatus").textContent = "API OFFLINE"; $("jobMessage").textContent = "FastAPI 已断开；页面保留最后状态，服务恢复后将继续轮询 SQLite 任务";
      if (!state.apiOfflineNotified) toast(error.message, true); state.apiOfflineNotified = true; return;
    }
    toast(error.message, true);
  } finally { state.pollInFlight = false; }
}

function renderJob(job, simulation) {
  $("runPreparation").textContent = job.payload?.preparation_id || "—";
  $("runId").textContent = job.id; $("jobStatus").textContent = String(job.status).toUpperCase(); $("jobMessage").textContent = job.message || "—";
  $("progressFill").style.width = `${Math.max(0, Math.min(100, Number(job.progress || 0) * 100))}%`;
  const active = simulation?.active_run_id === job.id;
  const current = job.result?.final_simulation?.state || (active ? simulation.state : null);
  if (current) appendTelemetry(current, job.result?.evaluation?.metrics?.steps ?? simulation?.steps ?? 0);
  const latest = state.telemetry.at(-1) || {};
  $("liveEvent").textContent = latest.flight_phase || (active ? "INITIALIZING" : String(job.status).toUpperCase());
  $("altitudeValue").textContent = fmt(isGround() ? latest.heading_deg : latest.altitude); $("airspeedValue").textContent = fmt(isGround() ? latest.speed_kn : latest.airspeed); $("verticalSpeedValue").textContent = fmt(isGround() ? latest.wheel_deg : latest.vertical_speed); $("stepValue").textContent = latest.step ?? (active ? simulation.steps : job.result?.evaluation?.metrics?.steps) ?? 0;
  setService("simDot", "simStatus", active ? true : null, active ? (job.status === "paused" ? "已暂停" : "运行中") : "待连接");
  const traceKey = `${job.status}|${job.message}|${latest.flight_phase || ""}`;
  if (state.trace.at(-1)?.key !== traceKey) state.trace.push({ key: traceKey, title: latest.flight_phase || String(job.status).toUpperCase(), detail: job.message || "—" });
  $("eventTrace").innerHTML = state.trace.slice(-40).map((item, index) => `<li><i></i><div><b>${index + 1}. ${escapeHtml(item.title)}</b><small>${escapeHtml(item.detail)}</small></div></li>`).join("");
  renderCompletion(job); updateRunAction(job);
}

function appendTelemetry(current, steps) {
  const sample = { ...current, step: steps }; const previous = state.telemetry.at(-1);
  if (!previous || previous.step !== sample.step || previous.time !== sample.time) { state.telemetry.push(sample); state.telemetry = state.telemetry.slice(-160); drawChart(state.telemetry); }
}

function renderCompletion(job) {
  const box = $("completionDiagnostic");
  if (!TERMINAL.has(job.status)) { box.classList.add("hidden"); return; }
  box.classList.remove("hidden", "failure", "success"); box.classList.add(job.status === "succeeded" ? "success" : "failure");
  $("completionCode").textContent = String(job.status).toUpperCase(); $("completionReason").textContent = job.error || job.message || "实验已进入终态";
}

function updateRunAction(job) {
  const button = $("startRunButton");
  const paused = job?.status === "paused";
  $("cancelRun").classList.toggle("hidden", !paused);
  $("cancelRun").disabled = state.runActionPending;
  if (paused) button.textContent = "继续运行";
  else if (!job) button.textContent = "启动完整实验";
  else if (TERMINAL.has(job.status)) button.textContent = "启动新实验";
  else button.textContent = job.status === "queued" ? "等待仿真资源" : "实验执行中";
  button.disabled = state.runActionPending || (!paused && (!hasCurrentPreparation() || Boolean(job && !TERMINAL.has(job.status))));
}

function drawChart(rows) {
  if (!$("chartGrid").innerHTML) $("chartGrid").innerHTML = Array.from({ length: 6 }, (_, i) => `<line x1="0" y1="${i * 52}" x2="800" y2="${i * 52}" stroke="#28445a"/><line x1="${i * 160}" y1="0" x2="${i * 160}" y2="260" stroke="#28445a"/>`).join("");
  $("altitudePath").setAttribute("d", linePath(rows, isGround() ? "heading_deg" : "altitude")); $("airspeedPath").setAttribute("d", linePath(rows, isGround() ? "speed_kn" : "airspeed"));
}

function linePath(rows, key) {
  const values = rows.map(row => Number(row[key])).filter(Number.isFinite); if (!values.length) return "";
  const rawMin = Math.min(...values); const rawMax = Math.max(...values); const padding = Math.max((rawMax - rawMin) * 0.12, 1); const min = rawMin - padding; const max = rawMax + padding;
  return rows.map((row, i) => { const x = rows.length < 2 ? 0 : i * 800 / (rows.length - 1); const y = 260 - (Number(row[key]) - min) / (max - min) * 260; return `${i ? "L" : "M"}${x.toFixed(1)},${y.toFixed(1)}`; }).join(" ");
}

function renderReport(result) {
  const evaluation = result.evaluation || {};
  $("reportEmpty").classList.add("hidden"); $("reportContent").classList.remove("hidden"); $("reportStatus").textContent = evaluation.passed ? "PASSED" : "ATTENTION";
  $("reportVerdict").textContent = evaluation.passed ? "试验通过" : (evaluation.hard_gates?.completed ? "达到飞行目标，但评估未通过" : "试验未完成"); $("reportVerdict").style.color = evaluation.passed ? "var(--green)" : "var(--amber)";
  const failures = evaluation.failure_labels || [];
  $("reportNote").textContent = failures.length ? `失败标签：${failures.join("、")}` : `自动评价得分 ${evaluation.metrics?.score ?? "—"}，全部硬门槛通过。`;
  $("gateGrid").innerHTML = Object.entries(evaluation.hard_gates || {}).map(([name, passed]) => `<div class="gate ${passed ? "pass" : "fail"}"><small>${escapeHtml(name)}</small><b>${passed ? "PASS" : "FAIL"}</b></div>`).join("");
  $("phaseResult").innerHTML = (evaluation.phase_trace || []).map((phase, index, all) => `<span>${escapeHtml(phase)}</span>${index < all.length - 1 ? "<i>→</i>" : ""}`).join("") || "—";
  $("metricList").innerHTML = Object.entries(evaluation.metrics || {}).map(([name, value]) => `<dt>${escapeHtml(name)}</dt><dd>${escapeHtml(value ?? "—")}</dd>`).join("");
  $("difyAnswer").textContent = result.dify?.answer || JSON.stringify(result.dify || {}, null, 2) || "无最终文本摘要";
}

function clearReport() { $("reportEmpty").classList.remove("hidden"); $("reportContent").classList.add("hidden"); $("reportStatus").textContent = "未生成"; }

function resetRun() {
  clearInterval(state.pollTimer); state.pollTimer = null; state.runId = null; state.run = null; state.telemetry = []; state.trace = [];
  $("runId").textContent = "not-started"; $("jobStatus").textContent = "IDLE"; $("jobMessage").textContent = "等待启动"; $("progressFill").style.width = "0";
  $("completionDiagnostic").classList.add("hidden"); $("startRunButton").textContent = "启动完整实验"; $("startRunButton").disabled = true; clearReport(); drawChart([]);
  $("cancelRun").classList.add("hidden");
}

function showView(name) {
  document.querySelectorAll(".view").forEach(view => view.classList.toggle("active", view.id === `${name}View`));
  document.querySelectorAll(".rail-step").forEach(button => button.classList.toggle("active", button.dataset.view === name));
  window.scrollTo({ top: 0, behavior: "smooth" });
}

document.querySelectorAll(".rail-step").forEach(button => {
  button.onclick = () => { const target = button.dataset.view; if (target === "prepare") return openPrepare(); if (target === "run") return (state.run || hasCurrentPreparation()) ? openRun() : toast("请先完成参数校验与动态配平", true); showView(target); };
});
$("parameterForm").addEventListener("input", updatePreparationAvailability);
document.querySelectorAll("[data-view-target]").forEach(button => button.onclick = () => showView(button.dataset.viewTarget));
$("configureButton").onclick = openPrepare; $("prepareButton").onclick = prepareSimulation; $("goRunButton").onclick = openRun;
$("startRunButton").onclick = startRun; $("refreshRun").onclick = pollRun; $("refreshHealth").onclick = () => loadHealth(true);
$("cancelRun").onclick = () => changePausedRun("cancel");
document.querySelector(".brand").onclick = event => { event.preventDefault(); showView("scene"); };

bootstrap();
