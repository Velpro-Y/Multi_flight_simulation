"""One-click Dify-driven experiment execution."""

from __future__ import annotations

import json
import math
from pathlib import Path
import threading
import uuid
from concurrent.futures import ThreadPoolExecutor
from functools import partial
from typing import Any, Callable, Optional

from ..db import JobStore
from ..dify_client import DifyClient
from ..evaluation import RunEvaluator
from ..prompts import PromptCompiler, PromptStore
from ..prompts.compiler import PromptArtifact
from ..scene_registry import SceneRegistry, SceneSpec
from ..settings import RUN_DIR
from ..simulation import SimulationManager
from ..simulation.ground_realtime import GroundRealtimeAction
from ..simulation.manager import SimulationBusyError


DEFAULT_QUERY = (
    "立即执行一次完整实验。首先调用 reset_simulation，然后严格按照场景提示词，"
    "连续调用 step_simulation，直到工具返回 done=true。不要等待用户确认。"
)


class RunService:
    def __init__(
        self,
        *,
        jobs: JobStore,
        scenes: SceneRegistry,
        prompts: PromptStore,
        compiler: PromptCompiler,
        simulator: SimulationManager,
        dify: DifyClient,
        evaluator: RunEvaluator,
        executor: ThreadPoolExecutor,
        execution_lock: threading.Lock,
    ) -> None:
        self.jobs = jobs
        self.scenes = scenes
        self.prompts = prompts
        self.compiler = compiler
        self.simulator = simulator
        self.dify = dify
        self.evaluator = evaluator
        self.executor = executor
        self.execution_lock = execution_lock
        # Accessed under execution_lock. The live FlightEnv stays in the manager.
        self._paused: Optional[tuple[str, Callable[[], dict[str, Any]]]] = None

    def start(
        self,
        scene_id: str,
        prompt_version: Optional[str] = None,
        query: Optional[str] = None,
        preparation: Optional[dict[str, Any]] = None,
    ) -> dict[str, Any]:
        self.simulator.ensure_not_paused()
        run_id = f"run-{uuid.uuid4().hex[:12]}"
        payload = {
            "scene_id": scene_id,
            "prompt_version": prompt_version,
            "query": query,
            "preparation_id": (
                preparation.get("preparation_id") if preparation else None
            ),
            "parameters": (
                preparation.get("normalized_parameters") if preparation else None
            ),
        }
        job = self.jobs.create(run_id, "run", payload, "等待执行")
        self.executor.submit(
            self.execute_blocking,
            run_id,
            scene_id,
            prompt_version,
            query,
            preparation,
            allow_pause=True,
        )
        return job

    def execute_blocking(
        self,
        run_id: str,
        scene_id: str,
        prompt_version: Optional[str],
        query: Optional[str],
        preparation: Optional[dict[str, Any]] = None,
        *,
        allow_pause: bool = False,
    ) -> dict[str, Any]:
        try:
            with self.execution_lock:
                return self._execute_locked(
                    run_id, scene_id, prompt_version, query, preparation, allow_pause
                )
        except Exception as exc:
            self.jobs.update(
                run_id,
                status="failed",
                progress=1.0,
                message="实验执行失败",
                error=str(exc),
            )
            raise

    def _execute_locked(
        self,
        run_id: str,
        scene_id: str,
        prompt_version: Optional[str],
        query: Optional[str],
        preparation: Optional[dict[str, Any]] = None,
        allow_pause: bool = False,
    ) -> dict[str, Any]:
        scene = self.scenes.get(scene_id)
        if scene.status != "enabled":
            raise ValueError(scene.unavailable_reason or f"Scene {scene_id} is unavailable")

        version_record = self.prompts.get(scene_id, prompt_version)
        artifact = self.compiler.compile(
            scene,
            version_record["version"],
            version_record.get("addendum", ""),
            runtime_context=preparation,
        )
        self.jobs.update(
            run_id,
            status="running",
            progress=0.02,
            message=f"已加载提示词 {artifact.version}，等待Dify Agent调用仿真工具",
        )
        self.simulator.begin_run(
            run_id,
            scene_id,
            self._on_progress,
            configuration=({"mode": "realtime"} if scene_id == "ground_direction" and artifact.version.startswith("0.2.") else preparation),
        )

        return self._drive(
            run_id, scene, artifact, preparation, query or DEFAULT_QUERY,
            {"answer": "", "conversation_id": "", "message_id": "", "events": []},
            allow_pause,
        )

    def continue_run(self, run_id: str, *, cancel: bool = False) -> dict[str, Any]:
        if not self.execution_lock.acquire(blocking=False):
            raise SimulationBusyError("仿真正在处理其他操作，请稍后重试")
        try:
            job = self.jobs.get(run_id)
            if job["status"] != "paused" or self._paused is None or self._paused[0] != run_id:
                raise SimulationBusyError("当前实验没有可继续的仿真状态")
            if cancel:
                job = self.jobs.update(run_id, status="cancelled", message="已手动结束未完成的实验")
                self._paused = None
                self.simulator.finish_run()
                return job
            job = self.jobs.update(run_id, status="running", message="正在从暂停位置继续")
            try:
                self.executor.submit(self._resume, run_id)
            except RuntimeError:
                self.jobs.update(run_id, status="paused", message="未能启动续跑，请重试")
                raise
            return job
        finally:
            self.execution_lock.release()

    def _resume(self, run_id: str) -> None:
        with self.execution_lock:
            assert self._paused is not None and self._paused[0] == run_id
            advance = self._paused[1]
            self._paused = None
            try:
                self.simulator.set_paused(False)
                advance()
            except Exception as exc:
                self.jobs.update(run_id, status="failed", message="续跑失败", error=str(exc))

    def _drive_ground(self, run_id, artifact, preparation):
        folder = RUN_DIR / run_id; folder.mkdir(exist_ok=True, parents=True)
        (folder / "compiled_prompt.md").write_text(artifact.text, encoding="utf-8")
        existing = self.simulator.snapshot()
        result = existing[-1]["result"] if existing else self.simulator.reset()
        decision_file = folder / "decisions.json"
        decisions = json.loads(decision_file.read_text(encoding="utf-8")) if decision_file.exists() else []
        replay_path = (preparation or {}).get("replay_decisions_file")
        replay = json.loads(Path(replay_path).read_text(encoding="utf-8")) if replay_path else []
        try:
            for index in range(len(decisions), 40):
                observation = {k: round(v, 4) if isinstance(v, float) else v
                               for k, v in result["state"].items()}
                if index < len(replay):
                    saved = replay[index]
                    for key in ("time", "speed_kn", "heading_deg", "wheel_deg", "x_m", "y_m"):
                        if not math.isclose(float(saved["state"][key]), float(result["state"][key]), abs_tol=1e-4):
                            raise ValueError(f"Saved Dify decision state mismatch: {key}")
                    decision = saved["dify"]
                else:
                    decision = self.dify.run_agent(
                        scene_prompt=artifact.text,
                        query=artifact.text + "\n本次仅请求地面控制JSON，后端已reset，不要执行空中单发失效任务。\n最新真实状态：" + json.dumps(observation, ensure_ascii=False) +
                              "。只输出下一步三个控制字段的JSON。",
                        user=run_id,
                    )
                (folder / f"decision_{index+1:03d}.json").write_text(_json(decision), encoding="utf-8")
                answer = decision["answer"].strip()
                if answer.startswith("```"):
                    answer = answer.split("\n", 1)[1].rsplit("```", 1)[0].strip()
                action = GroundRealtimeAction.model_validate_json(answer)
                decisions.append({"index": index+1, "state": result["state"], "dify": decision,
                                  "action": action.model_dump(),
                                  "source": "reused_dify_after_state_match" if index < len(replay) else "live_dify"})
                result = self.simulator.step(action.model_dump())
                if result["done"]: break
        finally:
            # Keep actual model decisions even if a later call/step fails.
            folder = RUN_DIR / run_id; folder.mkdir(exist_ok=True, parents=True)
            (folder / "decisions.json").write_text(_json(decisions), encoding="utf-8")
            (folder / "records.partial.json").write_text(_json(self.simulator.snapshot()), encoding="utf-8")
        dify_result = {"mode": "per_step_decision", "decisions": len(decisions),
                       "model_calls": sum(d["source"] == "live_dify" for d in decisions),
                       "reused_decisions": sum(d["source"] != "live_dify" for d in decisions),
                       "decisions_file": str(RUN_DIR / run_id / "decisions.json")}
        return dify_result

    def _drive(
        self,
        run_id: str,
        scene: SceneSpec,
        artifact: PromptArtifact,
        preparation: Optional[dict[str, Any]],
        query: str,
        dify_result: dict[str, Any],
        allow_pause: bool,
    ) -> dict[str, Any]:
        try:
            self.simulator.raise_if_failed()
            if scene.scene_id == "ground_direction" and artifact.version.startswith("0.2."):
                dify_result = self._drive_ground(run_id, artifact, preparation)
            else:
                try:
                    turn = self.dify.run_agent(
                        scene_prompt=artifact.text,
                        query=query,
                        user=run_id,
                        conversation_id=dify_result["conversation_id"],
                    )
                finally:
                    self.simulator.raise_if_failed()
                dify_result["answer"] = "\n\n".join(
                    part for part in (dify_result["answer"], turn["answer"]) if part
                )
                dify_result["events"].extend(turn["events"])
                dify_result["conversation_id"] = turn["conversation_id"]
                dify_result["message_id"] = turn["message_id"]
            records = self.simulator.snapshot()
            last = records[-1]["result"] if records else None
            if allow_pause and not (last and last.get("done")):
                if last:
                    query = (
                        "继续当前实验。仿真已初始化，不要调用 reset_simulation。"
                        "以下是后端真实的最新结果，高度单位 ft，速度单位 ft/s。"
                        "请立即根据它调用 step_simulation，并连续推进到 done=true。"
                        "只描述下一步不会推进仿真。\n"
                        + json.dumps(last, ensure_ascii=False)
                    )
                self.simulator.set_paused(True)
                self.jobs.update(
                    run_id,
                    status="paused",
                    message="本轮 Dify 已返回，点击「继续运行」开始下一轮。",
                )
                self._paused = (
                    run_id,
                    partial(
                        self._drive, run_id, scene, artifact, preparation,
                        query, dify_result, allow_pause,
                    ),
                )
                return {}
            evaluation = self.evaluator.evaluate(
                scene,
                records,
                artifact.version,
                artifact.prompt_hash,
                runtime_context=preparation,
            )
            last_event = last.get("event") if last else None
            if scene.scene_id == "engine_failure" and not evaluation["hard_gates"]["completed"] and last_event != "TIME_LIMIT_REACHED":
                evaluation["failure_labels"] = [
                    label for label in evaluation["failure_labels"] if label != "TIMEOUT"
                ] + ["AGENT_STOPPED_EARLY" if records else "SIMULATION_NOT_STARTED"]
            result = {
                "run_id": run_id,
                "scene_id": scene.scene_id,
                "preparation_id": (
                    preparation.get("preparation_id") if preparation else None
                ),
                "parameters": (
                    preparation.get("normalized_parameters") if preparation else None
                ),
                "trim": preparation.get("trim") if preparation else None,
                "prompt": {
                    "version": artifact.version,
                    "prompt_hash": artifact.prompt_hash,
                    "protected_hash": artifact.protected_hash,
                    "block_hashes": artifact.block_hashes,
                },
                "dify": dify_result,
                "evaluation": evaluation,
                "final_simulation": last,
                "artifacts": self._write_artifacts(
                    run_id, artifact.text, records, evaluation, dify_result
                ),
            }
            status = "succeeded" if evaluation["passed"] else "completed_with_failures"
            self.jobs.update(
                run_id,
                status=status,
                progress=1.0,
                message=(
                    "飞行目标已达到，已生成评估报告"
                    if evaluation["hard_gates"]["completed"]
                    else "试验未完成，已生成评估报告"
                ),
                result=result,
            )
            return result
        finally:
            folder = RUN_DIR / run_id
            folder.mkdir(parents=True, exist_ok=True)
            (folder / "records.partial.json").write_text(_json(self.simulator.snapshot()), encoding="utf-8")
            if self._paused is None:
                self.simulator.finish_run()

    def _on_progress(
        self, run_id: str, step_count: int, result: dict[str, Any]
    ) -> None:
        try:
            scene_id = self.jobs.get(run_id)["payload"]["scene_id"]
            max_steps = self.scenes.get(scene_id).safety.max_steps
            progress = min(0.90, 0.05 + 0.80 * step_count / max_steps)
            phase = result.get("state", {}).get("flight_phase", "UNKNOWN")
            self.jobs.update(
                run_id,
                status="running",
                progress=progress,
                message=f"仿真第{step_count}步，当前阶段：{phase}",
            )
        except Exception:
            # Progress reporting must never interrupt the tool callback.
            return

    @staticmethod
    def _write_artifacts(
        run_id: str,
        prompt_text: str,
        records: list[dict[str, Any]],
        evaluation: dict[str, Any],
        dify_result: dict[str, Any],
    ) -> dict[str, str]:
        run_dir = RUN_DIR / run_id
        run_dir.mkdir(parents=True, exist_ok=True)
        paths = {
            "prompt": run_dir / "compiled_prompt.md",
            "records": run_dir / "records.json",
            "evaluation": run_dir / "evaluation.json",
            "dify": run_dir / "dify_result.json",
        }
        paths["prompt"].write_text(prompt_text, encoding="utf-8")
        paths["records"].write_text(_json(records), encoding="utf-8")
        paths["evaluation"].write_text(_json(evaluation), encoding="utf-8")
        paths["dify"].write_text(_json(dify_result), encoding="utf-8")
        return {name: str(path) for name, path in paths.items()}


def _json(value: Any) -> str:
    return json.dumps(value, ensure_ascii=False, indent=2)

