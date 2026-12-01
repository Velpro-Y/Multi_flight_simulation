"""Single-worker simulation manager used by Dify tool callbacks."""

from __future__ import annotations

import threading
import uuid
from copy import deepcopy
from datetime import datetime, timezone
from typing import Any, Callable, Optional

from .flight_env import FlightEnv
from .ground_env import GroundEnv
from .ground_realtime import GroundRealtimeEnv
from .matlab_engine import MatlabUnavailableError, matlab_operation


ProgressCallback = Callable[[str, int, dict[str, Any]], None]


class SimulationBusyError(RuntimeError):
    pass


class SimulationManager:
    """Own the active FlightEnv and capture auditable decision records.

    The migrated MATLAB engine is a singleton, so the demo intentionally allows
    one active simulation at a time. The outer job service provides the global
    execution lock; this class serializes individual tool callbacks.
    """

    def __init__(self) -> None:
        self._lock = threading.RLock()
        self._env: Optional[FlightEnv] = None
        self._active_run_id: Optional[str] = None
        self._scene_id: Optional[str] = None
        self._configuration: Optional[dict[str, Any]] = None
        self._records: list[dict[str, Any]] = []
        self._progress_callback: Optional[ProgressCallback] = None
        self._paused = False
        self._failure: Optional[str] = None

    def ensure_available(self) -> None:
        with self._lock:
            if self._progress_callback is not None:
                raise SimulationBusyError("已有实验占用仿真器，请先继续或结束该实验")

    def ensure_not_paused(self) -> None:
        with self._lock:
            if self._paused:
                raise SimulationBusyError("已有暂停的实验，请先继续或结束该实验")

    def begin_run(
        self,
        run_id: str,
        scene_id: str,
        progress_callback: Optional[ProgressCallback] = None,
        configuration: Optional[dict[str, Any]] = None,
    ) -> None:
        with self._lock:
            self.ensure_available()
            self._active_run_id = run_id
            self._scene_id = scene_id
            self._configuration = deepcopy(configuration)
            self._env = None
            self._records = []
            self._progress_callback = progress_callback
            self._paused = False
            self._failure = None

    def set_paused(self, paused: bool) -> None:
        with self._lock:
            self._paused = paused

    def ensure_manual_run(self) -> None:
        if self._active_run_id is None:
            self.begin_run(f"manual-{uuid.uuid4().hex[:8]}", "engine_failure")

    def raise_if_failed(self) -> None:
        with self._lock:
            if self._failure is not None:
                raise MatlabUnavailableError(self._failure)

    def reset(self, *, session_id: Optional[str] = None) -> dict[str, Any]:
        with self._lock:
            if session_id is not None and session_id != self._active_run_id:
                raise SimulationBusyError("Session is not active; reset it first")
            if self._paused:
                raise SimulationBusyError("实验已暂停，请从运行页面继续")
            if self._progress_callback is not None:
                self.raise_if_failed()
            if self._progress_callback is not None and self._records:
                # A repeated Agent reset must not rewind a managed experiment.
                return deepcopy(self._records[-1]["result"])
            self.ensure_manual_run()
            try:
                with matlab_operation():
                    env_type = FlightEnv
                    if self._scene_id == "ground_direction":
                        env_type = GroundRealtimeEnv if (self._configuration or {}).get("mode") == "realtime" else GroundEnv
                    env = env_type(
                        run_id=self._active_run_id or "manual",
                        configuration=self._configuration,
                    )
                    try:
                        result = env.reset()
                    except Exception:
                        if hasattr(env, "close"):
                            env.close()
                        raise
            except MatlabUnavailableError as exc:
                self._failure = str(exc)
                raise
            self._env = env
            self._failure = None
            self._records.clear()
            self._records.append(
                {
                    "sequence": 0,
                    "timestamp": _utc_now(),
                    "kind": "reset",
                    "result": deepcopy(result),
                }
            )
            self._notify(result)
            return result

    def step(
        self, action: dict[str, Any], *, session_id: Optional[str] = None
    ) -> dict[str, Any]:
        with self._lock:
            if session_id is not None and session_id != self._active_run_id:
                raise SimulationBusyError("Session is not active; reset it first")
            if self._paused:
                raise SimulationBusyError("实验已暂停，请从运行页面继续")
            self.raise_if_failed()
            if self._env is None:
                raise RuntimeError("Simulation is not reset. Call /reset first.")
            if self._progress_callback is not None and self._records:
                last_result = self._records[-1]["result"]
                if last_result.get("done"):
                    return deepcopy(last_result)
            state_before = deepcopy(self._records[-1]["result"]["state"])
            try:
                with matlab_operation():
                    result = self._env.step(action)
            except MatlabUnavailableError as exc:
                self._failure = str(exc)
                raise
            record = {
                "sequence": len(self._records),
                "timestamp": _utc_now(),
                "kind": "step",
                "state_before": state_before,
                "raw_action": deepcopy(action),
                "applied_action": deepcopy(result.get("applied_action", {})),
                "result": deepcopy(result),
            }
            self._records.append(record)
            self._notify(result)
            return result

    def status(self) -> dict[str, Any]:
        with self._lock:
            state = self._records[-1]["result"].get("state") if self._records else None
            return {
                "active_run_id": self._active_run_id,
                "scene_id": self._scene_id,
                "preparation_id": (
                    self._configuration.get("preparation_id")
                    if self._configuration
                    else None
                ),
                "ready": self._env is not None and self._failure is None,
                "error": self._failure,
                "paused": self._paused,
                "steps": sum(1 for item in self._records if item["kind"] == "step"),
                "state": deepcopy(state) if self._active_run_id else None,
            }

    def snapshot(self) -> list[dict[str, Any]]:
        with self._lock:
            return deepcopy(self._records)

    def finish_run(self, *, session_id: Optional[str] = None) -> None:
        with self._lock:
            if session_id is not None and session_id != self._active_run_id:
                return
            if self._env is not None and hasattr(self._env, "close"):
                self._env.close()
            self._progress_callback = None
            self._active_run_id = None
            self._scene_id = None
            self._configuration = None
            self._env = None
            self._paused = False
            self._failure = None

    def _notify(self, result: dict[str, Any]) -> None:
        if self._progress_callback and self._active_run_id:
            step_count = sum(1 for item in self._records if item["kind"] == "step")
            self._progress_callback(self._active_run_id, step_count, result)


def _utc_now() -> str:
    return datetime.now(timezone.utc).isoformat()
