from __future__ import annotations

import pytest
from fastapi import HTTPException
from fastapi.testclient import TestClient

from multiflight.main import app, get_compiled_prompt, health, list_scenarios, start_run
from multiflight.schemas import RunRequest


def test_health_does_not_require_matlab_connection() -> None:
    response = health()
    assert response["status"] == "ok"
    assert response["simulation"]["ready"] is False


def test_scene_and_compiled_prompt_endpoints() -> None:
    scenes = list_scenarios()
    assert len(scenes) == 3

    prompt = get_compiled_prompt("engine_failure")
    assert prompt["version"] == "1.0.0"
    assert "单发失效复飞" in prompt["text"]


def test_reserved_scene_cannot_start() -> None:
    with pytest.raises(HTTPException) as caught:
        start_run(RunRequest(scene_id="ground_deceleration"))
    assert caught.value.status_code == 409


def test_workbench_is_served_by_the_same_fastapi_process() -> None:
    client = TestClient(app)
    root = client.get("/", follow_redirects=False)
    assert root.status_code in {302, 307}
    assert root.headers["location"] == "/workbench/"
    response = client.get("/workbench/")
    assert response.status_code == 200
    assert "Multi Flight Simulation Workbench" in response.text
    assert "no-store" in response.headers["cache-control"]
