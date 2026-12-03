"""Model-only reference and coast checks for scene-three test point 2-4."""
import argparse
import json
import math
import uuid

from multiflight.schemas import GroundCorrectionParameters
from multiflight.settings import RUN_DIR
from multiflight.simulation import SimulationManager
from multiflight.simulation.correction_guidance import correction_guidance
from multiflight.evaluation import RunEvaluator
from multiflight.scene_registry import SceneRegistry


def run(
    mode, duration_s=20, stable_hold_s=1, *,
    initial_lateral_deviation_ft=45, initial_heading_deg=2, max_brake=0.8,
    max_heading_deg=6, lookahead_s=2,
):
    if not 0 <= max_brake <= 1 or not 0 < max_heading_deg < 20 or not 0 <= lookahead_s <= duration_s:
        raise ValueError("Invalid brake limit, reference heading limit or lookahead time")
    if mode != "guided_reference" and (max_brake, max_heading_deg, lookahead_s) != (0.8, 6, 2):
        raise ValueError("Reference settings can only be changed in guided_reference mode")
    parameters = GroundCorrectionParameters(
        initial_lateral_deviation_ft=initial_lateral_deviation_ft,
        initial_heading_deg=initial_heading_deg,
        max_simulation_time_s=duration_s,
        stable_hold_time_s=stable_hold_s,
    ).model_dump()
    rid="brake-correction-"+mode+"-"+uuid.uuid4().hex[:8]
    folder=RUN_DIR/rid;folder.mkdir(parents=True)
    manager=SimulationManager();error=None;result={}
    capture_side = 0
    try:
        manager.begin_run(rid,"ground_direction",configuration={"mode":"realtime","brake_protocol":True,
            "correction_protocol":True,"normalized_parameters":parameters,
            "observe_full_horizon":mode=="coast"})
        result=manager.reset()
        for index in range(math.ceil(duration_s / 0.5)):
            s=result["state"];demand=0.
            if mode=="reference" and s["correction_triggered"]:
                predicted=s["lateral_deviation_ft"]+2*s["lateral_velocity_m_s"]/.3048
                desired=max(-6,min(6,-.3*(predicted-(15 if s["lateral_deviation_ft"]>0 else -15))))
                demand=max(-.8,min(.8,.12*(s["heading_deg"]-desired)+.4*s["yaw_rate_deg_s"]))
            if mode == "guided_reference":
                if s["correction_triggered"] and not capture_side:
                    capture_side = 1 if s["lateral_deviation_ft"] >= 0 else -1
                guidance = correction_guidance(
                    s, capture_side, max_brake=max_brake, max_heading_deg=max_heading_deg,
                    lookahead_s=lookahead_s,
                )
                magnitude = guidance["suggested_brake_magnitude"]
                demand = magnitude if guidance["suggested_brake_side"] == "left" else -magnitude
            result=manager.step(dict(nose_wheel_deg=0,throttle_left=0,throttle_right=0,
                                    brake_left=max(demand,0),brake_right=max(-demand,0),
                                    brake_system_mode=0,auto_brake_armed=False))
            s=result["state"]
            if index%4==0 or result["done"]:
                print(mode,index+1,s["time"],round(s["lateral_deviation_ft"],3),round(s["heading_deg"],3),
                      round(s["yaw_rate_deg_s"],3),round(s["stable_duration_s"],3),flush=True)
            if result["done"]:break
    except Exception as exc:error=str(exc)
    finally:
        records=manager.snapshot()
        (folder/"records.json").write_text(json.dumps(records,ensure_ascii=False,indent=2),encoding="utf-8")
        manager.finish_run()
    steps=[r for r in records if r.get("kind")=="step"]
    version = "0.4.4" if mode == "guided_reference" else "0.4.0"
    evaluation=RunEvaluator().evaluate(SceneRegistry().get("ground_direction"),records,version,"model_test",
                                      {"normalized_parameters":parameters})
    checks={"initial_speed_100kn":bool(steps) and abs(steps[0]["result"]["simulation"]["initial_speed_kn"]-100)<.001,
            "safe_and_grounded":bool(steps) and all(r["result"]["simulation"]["safe"] and r["result"]["simulation"]["on_ground"] for r in steps)}
    if mode in {"reference", "guided_reference"}:
        checks["correction_passed"]=evaluation["passed"]
    else:
        horizon_check = "full_20s_observed" if duration_s == 20 else "full_horizon_observed"
        checks[horizon_check] = bool(steps) and abs(result["state"]["time"] - duration_s) < 1e-6
        checks["zero_brakes_applied"]=bool(steps) and all(
            r["result"]["simulation"]["max_brake_left"]==0
            and r["result"]["simulation"]["max_brake_right"]==0 for r in steps
        )
    (folder/"evaluation.json").write_text(json.dumps(evaluation,ensure_ascii=False,indent=2),encoding="utf-8")
    report={"run_id":rid,"parameters":parameters,"mode":mode,"decision_source":"zero_controls" if mode=="coast" else "model_test_reference",
            "dify_calls":0,"error":error,"final":result,
            "checks":checks,"passed":not error and all(checks.values())}
    if mode == "guided_reference":
        report["reference_max_brake"] = max_brake
        report["reference_max_heading_deg"] = max_heading_deg
        report["reference_lookahead_s"] = lookahead_s
    if steps:
        state = result["state"]
        report["metrics"] = {
            "time_s": state["time"],
            "final_deviation_ft": state["lateral_deviation_ft"],
            "peak_abs_deviation_ft": evaluation["metrics"]["peak_abs_deviation_ft"],
            "final_lateral_velocity_m_s": state["lateral_velocity_m_s"],
            "final_stable_duration_s": state["stable_duration_s"],
            "max_stable_duration_s": max(r["result"]["state"]["stable_duration_s"] for r in steps),
            "final_within_30ft": abs(state["lateral_deviation_ft"]) <= 30,
        }
    (folder/"summary.json").write_text(json.dumps(report,ensure_ascii=False,indent=2),encoding="utf-8")
    print(json.dumps({k:v for k,v in report.items() if k!="final"},ensure_ascii=False),flush=True)
    return report


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument("--mode",choices=["reference","coast","guided_reference"],default="reference")
    parser.add_argument("--duration-s", type=float, default=20, help="Maximum simulation time in seconds")
    parser.add_argument("--stable-hold-s", type=float, default=1, help="Required continuous stability in seconds")
    parser.add_argument("--initial-lateral-deviation-ft", type=float, default=45, help="Initial cross-track deviation in feet (negative is left)")
    parser.add_argument("--initial-heading-deg", type=float, default=2, help="Initial heading deviation in degrees")
    parser.add_argument("--max-brake", type=float, default=0.8, help="Maximum normalized brake command in guided_reference mode (0 to 1)")
    parser.add_argument("--max-heading-deg", type=float, default=6, help="Reference heading limit in guided_reference mode")
    parser.add_argument("--lookahead-s", type=float, default=2, help="Lateral position lookahead in guided_reference mode")
    args = parser.parse_args()
    report = run(
        args.mode, args.duration_s, args.stable_hold_s,
        initial_lateral_deviation_ft=args.initial_lateral_deviation_ft,
        initial_heading_deg=args.initial_heading_deg,
        max_brake=args.max_brake,
        max_heading_deg=args.max_heading_deg, lookahead_s=args.lookahead_s,
    )
    raise SystemExit(0 if report["passed"] else 1)
