"""Mock company enrichment API for tests and demos.

Endpoints:
  GET  /health            liveness check, no API key
  POST /v1/enrich         {"domain": "..."} -> company description and contacts
  GET  /_mock/mode        current response mode
  PUT  /_mock/mode        {"mode": "...", "times": N, "retry_after": S}
  GET  /_mock/calls       number of /v1/enrich calls per domain
  DELETE /_mock/calls     reset the call counters

Modes: success, error_500, rate_limit_429, invalid_422.
With "times", the mode applies to the next N enrich calls and then
switches back to success.
"""

import os
import threading

from flask import Flask, jsonify, request

app = Flask(__name__)

API_KEY = os.environ["MOCK_API_KEY"]
MODES = {"success", "error_500", "rate_limit_429", "invalid_422"}

_lock = threading.Lock()
_state = {"mode": "success", "remaining": None, "retry_after": 5}
_calls = {}


def _authorized():
    return request.headers.get("X-API-Key") == API_KEY


def _unauthorized():
    return jsonify(error="invalid_api_key"), 401


def _take_mode():
    with _lock:
        mode = _state["mode"]
        retry_after = _state["retry_after"]
        if _state["remaining"] is not None:
            _state["remaining"] -= 1
            if _state["remaining"] <= 0:
                _state["mode"] = "success"
                _state["remaining"] = None
        return mode, retry_after


@app.get("/health")
def health():
    return jsonify(status="ok")


@app.post("/v1/enrich")
def enrich():
    if not _authorized():
        return _unauthorized()

    body = request.get_json(silent=True) or {}
    domain = body.get("domain")
    if not isinstance(domain, str) or not domain.strip():
        return jsonify(error="domain_required"), 422
    domain = domain.strip().lower()

    with _lock:
        _calls[domain] = _calls.get(domain, 0) + 1

    mode, retry_after = _take_mode()

    if mode == "error_500":
        return jsonify(error="internal_error"), 500
    if mode == "rate_limit_429":
        response = jsonify(error="rate_limited")
        response.status_code = 429
        response.headers["Retry-After"] = str(retry_after)
        return response
    if mode == "invalid_422":
        return jsonify(error="unprocessable_domain"), 422

    stem = domain.split(".")[0]
    return jsonify(
        domain=domain,
        description=f"Business software company {stem}, profile from the mock enrichment API",
        contacts=[
            {"full_name": "Alex Morgan", "title": "CEO", "email": f"alex.morgan@{domain}"},
            {"full_name": "Sam Lee", "title": "CTO", "email": f"sam.lee@{domain}"},
        ],
    )


@app.get("/_mock/mode")
def get_mode():
    if not _authorized():
        return _unauthorized()
    with _lock:
        return jsonify(_state)


@app.put("/_mock/mode")
def set_mode():
    if not _authorized():
        return _unauthorized()

    body = request.get_json(silent=True) or {}
    mode = body.get("mode")
    times = body.get("times")
    retry_after = body.get("retry_after", 5)

    if mode not in MODES:
        return jsonify(error="invalid_mode", allowed=sorted(MODES)), 400
    if times is not None and (not isinstance(times, int) or times < 1):
        return jsonify(error="invalid_times"), 400
    if not isinstance(retry_after, int) or retry_after < 0:
        return jsonify(error="invalid_retry_after"), 400

    with _lock:
        _state["mode"] = mode
        _state["remaining"] = times
        _state["retry_after"] = retry_after
        return jsonify(_state)


@app.get("/_mock/calls")
def get_calls():
    if not _authorized():
        return _unauthorized()
    with _lock:
        return jsonify(_calls)


@app.delete("/_mock/calls")
def reset_calls():
    if not _authorized():
        return _unauthorized()
    with _lock:
        _calls.clear()
    return "", 204