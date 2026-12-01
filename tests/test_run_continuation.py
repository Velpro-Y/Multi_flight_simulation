import threading
import time
from concurrent.futures import ThreadPoolExecutor

import pytest
from fastapi.testclient import TestClient

from multiflight import main
from multiflight.db import JobStore
from multiflight.services import run_service
from multiflight.simulation import manager
from multiflight.simulation import matlab_engine


class FakeFlightEnv:
    def __init__(self, **kwargs):
        self.steps = 0

    def get_state(self):
        return {
            "time": 2 * self.steps,
            "altitude": 500,
            "airspeed": 145,
            "roll": 0,
            "pitch": 0,
            "flight_phase": "SUCCESS" if self.steps == 2 else "GO_AROUND",
        }

    def reset(self):
        return {"done": False, "event": "RESET", "state": self.get_state()}

    def step(self, action):
        self.steps += 1
        done = self.steps == 2
        return {
            "done": done,
            "event": "GO_AROUND_SUCCESS" if done else "SINGLE_ENGINE_GO_AROUND",
            "state": self.get_state(),
        }


@pytest.mark.parametrize(
    "mode", ["resume", "resume_after_idle", "cancel", "timeout", "engine_lost", "no_reset"],
)
def test_run_continues_without_reset(monkeypatch, tmp_path, mode):
    simulator = manager.SimulationManager()
    jobs = JobStore(tmp_path / "jobs.db")
    calls = []
    action = dict(aileron=0, elevator=0, rudder=0, throttle_left=0, throttle_right=0.6)

    class FakeDify:
        def run_agent(self, **kwargs):
            calls.append(kwargs)
            if len(calls) == 1 and mode != "no_reset":
                simulator.reset()
                simulator.step(action)
                if mode == "engine_lost":
                    with pytest.raises(matlab_engine.MatlabUnavailableError):
                        simulator.step(action)
                    status = simulator.status()
                    assert status["ready"] is False
                    assert status["state"]["time"] == 2
            elif mode == "no_reset" and len(calls) == 2:
                assert "reset_simulation" in kwargs["query"]
                simulator.reset()
                simulator.step(action)
                simulator.step(action)
            elif len(calls) > 1 and not (mode == "resume_after_idle" and len(calls) == 2):
                assert simulator.reset()["state"]["time"] == 2
                assert simulator.step(action)["done"] is True
                # Additional calls in the same Dify turn cannot step past done.
                assert simulator.step(action)["state"]["time"] == 4
            return {
                "answer": "agent turn",
                "conversation_id": "original-conversation",
                "message_id": str(len(calls)),
                "events": [{"event": "message_end"}],
            }

    class TestFlightEnv(FakeFlightEnv):
        def step(self, action):
            if mode == "engine_lost" and self.steps == 1:
                raise matlab_engine.MatlabUnavailableError("MATLAB lost during step")
            result = super().step(action)
            if result["done"] and mode == "timeout":
                result["event"] = "TIME_LIMIT_REACHED"
                result["state"]["flight_phase"] = "GO_AROUND"
            return result

    monkeypatch.setattr(manager, "FlightEnv", TestFlightEnv)
    monkeypatch.setattr(run_service, "RUN_DIR", tmp_path / "runs")
    monkeypatch.setattr(main, "jobs", jobs)
    monkeypatch.setattr(main, "simulator", simulator)
    with ThreadPoolExecutor(max_workers=1) as executor:
        service = run_service.RunService(
            jobs=jobs, scenes=main.scenes, prompts=main.prompts,
            compiler=main.compiler, simulator=simulator, dify=FakeDify(),
            evaluator=main.evaluator, executor=executor, execution_lock=threading.Lock(),
        )
        monkeypatch.setattr(main, "run_service", service)
        client = TestClient(main.app)
        response = client.post("/api/runs", json={"scene_id": "engine_failure"})
        assert response.status_code == 202
        run_id = response.json()["id"]
        url = f"/api/runs/{run_id}"

        def wait_for_job():
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                job = client.get(url).json()
                if job["status"] not in {"queued", "running"}:
                    return job
                time.sleep(0.01)
            pytest.fail("Run did not reach paused or terminal status")

        job = wait_for_job()
        if mode == "engine_lost":
            assert job["status"] == "failed"
            assert job["error"] == "MATLAB lost during step"
            assert len(calls) == 1
            assert simulator.status()["active_run_id"] is None
            return
        assert job["status"] == "paused"
        assert len(calls) == 1
        assert job["result"] is None
        assert simulator.status()["steps"] == (0 if mode == "no_reset" else 1)
        assert client.post("/reset").status_code == 409
        assert client.post("/step", json=action).status_code == 409
        assert client.post("/api/runs", json={"scene_id": "engine_failure"}).status_code == 409
        if mode == "cancel":
            assert client.post(url + "/cancel").json()["status"] == "cancelled"
            assert simulator.status()["active_run_id"] is None
            assert client.post(url + "/continue").status_code == 409
            return
        assert client.post(url + "/continue").status_code == 202
        job = wait_for_job()
        if mode == "resume_after_idle":
            assert job["status"] == "paused"
            assert len(calls) == 2
            assert simulator.status()["steps"] == 1
            assert client.post(url + "/continue").status_code == 202
            job = wait_for_job()
        assert job["id"] == run_id
        assert job["status"] in {"succeeded", "completed_with_failures"}, job["error"]
        evaluation = job["result"]["evaluation"]
        assert evaluation["hard_gates"]["completed"] is (mode != "timeout")
        assert ("TIMEOUT" in evaluation["failure_labels"]) is (mode == "timeout")
        assert job["result"]["evaluation"]["metrics"]["steps"] == 2
        assert len(job["result"]["dify"]["events"]) == (3 if mode == "resume_after_idle" else 2)
        assert calls[0]["conversation_id"] == ""
        assert all(call["conversation_id"] == "original-conversation" for call in calls[1:])
        assert all(call["user"] == run_id for call in calls)
        # The job becomes terminal just before the worker's finally cleanup.
        # Wait for that worker to release its lock before asserting teardown.
        assert service.execution_lock.acquire(timeout=5)
        try:
            assert simulator.status()["active_run_id"] is None
        finally:
            service.execution_lock.release()


def test_disconnected_engine_is_removed_from_cache(monkeypatch):
    class DeadEngine:
        def version(self, **kwargs):
            raise RuntimeError("MATLAB terminated")

    monkeypatch.setattr(matlab_engine, "_engine", DeadEngine())
    with pytest.raises(matlab_engine.MatlabUnavailableError):
        with matlab_engine.matlab_operation():
            raise RuntimeError("MATLAB function could not be evaluated")
    assert matlab_engine._engine is None


def test_connect_skips_unreachable_shared_session(monkeypatch):
    class LiveEngine:
        def cd(self, path, **kwargs):
            pass

        def load_system(self, path, **kwargs):
            self.loaded_model = path

    class SharedSessions:
        def __init__(self):
            self.attempts = []
            self.live = LiveEngine()

        def find_matlab(self):
            return ("MATLAB_closed", "MATLAB_reopened")

        def connect_matlab(self, name):
            self.attempts.append(name)
            if name == "MATLAB_closed":
                raise RuntimeError("Cannot connect to session")
            return self.live

    sessions = SharedSessions()
    monkeypatch.setattr(matlab_engine, "matlab_engine", sessions)
    monkeypatch.setattr(matlab_engine, "_engine", None)
    assert matlab_engine.get_engine() is sessions.live
    assert matlab_engine.get_engine() is sessions.live
    assert sessions.attempts == ["MATLAB_closed", "MATLAB_reopened"]
    assert sessions.live.loaded_model == str(matlab_engine.MODEL_FILE)


def test_ground_realtime_uses_ground_worker_and_closes(monkeypatch, tmp_path):
    simulator = manager.SimulationManager()
    jobs = JobStore(tmp_path / "ground.db")
    instances = []

    class GroundWorker(FakeFlightEnv):
        def __init__(self, **kwargs):
            super().__init__(**kwargs)
            self.closed = False
            instances.append(self)
        def close(self):
            self.closed = True

    class Dify:
        def run_agent(self, **kwargs):
            assert "只输出" in kwargs["query"]
            return {"answer": '{"nose_wheel_deg":0,"throttle_left":0.4,"throttle_right":0.4}'}

    class Evaluator:
        def evaluate(self, scene, records, *args, **kwargs):
            assert scene.scene_id == "ground_direction"
            assert len(records) == 3
            assert records[-1]["result"]["done"]
            return {"passed": True, "hard_gates": {"completed": True}, "failure_labels": []}

    monkeypatch.setattr(manager, "GroundRealtimeEnv", GroundWorker)
    monkeypatch.setattr(run_service, "RUN_DIR", tmp_path / "runs")
    jobs.create("ground-test", "run", {"scene_id": "ground_direction"}, "queued")
    with ThreadPoolExecutor(max_workers=1) as executor:
        service = run_service.RunService(
            jobs=jobs, scenes=main.scenes, prompts=main.prompts, compiler=main.compiler,
            simulator=simulator, dify=Dify(), evaluator=Evaluator(),
            executor=executor, execution_lock=threading.Lock(),
        )
        result = service.execute_blocking("ground-test", "ground_direction", "0.2.0", None, allow_pause=True)
    assert result["dify"]["model_calls"] == 2
    assert result["final_simulation"]["done"]
    assert len(instances) == 1 and instances[0].closed
    assert simulator.status()["active_run_id"] is None


def test_ground_start_failure_closes_worker(monkeypatch):
    closed = []
    class BrokenWorker:
        def __init__(self, **kwargs): pass
        def reset(self): raise RuntimeError("worker did not start")
        def close(self): closed.append(True)
    monkeypatch.setattr(manager, "GroundRealtimeEnv", BrokenWorker)
    simulator = manager.SimulationManager()
    simulator.begin_run("broken", "ground_direction", configuration={"mode": "realtime"})
    with pytest.raises(RuntimeError, match="did not start"):
        simulator.reset()
    assert closed == [True]
