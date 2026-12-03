"""Reference feedback for the 0.4.4 ground correction experiment."""


def correction_guidance(state, capture_side, *, max_brake=0.8, max_heading_deg=6, lookahead_s=2):
    """Return a reference heading and a suggested normalized brake command."""
    predicted_deviation = (
        state["lateral_deviation_ft"] + lookahead_s * state["lateral_velocity_m_s"] / 0.3048
    )
    target_heading = max(
        -max_heading_deg, min(max_heading_deg, -0.3 * (predicted_deviation - 15 * capture_side))
    )
    heading_error = state["heading_deg"] + (0.4 / 0.12) * state["yaw_rate_deg_s"] - target_heading
    demand = max(-max_brake, min(max_brake, 0.12 * heading_error)) if capture_side else 0
    magnitude = round(abs(demand), 3)
    side = ("left" if demand > 0 else "right") if magnitude else "release"
    return {
        "reference_heading_deg": round(target_heading, 4),
        "projected_heading_error_deg": round(heading_error, 4),
        "suggested_brake_side": side,
        "suggested_brake_magnitude": magnitude,
    }
