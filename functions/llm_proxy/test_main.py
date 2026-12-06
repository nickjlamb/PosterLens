"""Run: cd functions/llm_proxy && python3 -m pytest -q"""
import json
from unittest import mock

import pytest
from flask import Flask

import main

app = Flask(__name__)


def call(path, body=None, headers=None, method="POST"):
    with app.test_request_context(path, method=method, data=json.dumps(body) if body is not None else None,
                                  content_type="application/json", headers=headers or {}):
        from flask import request
        return main.llm_proxy(request)


def upstream(status=200, payload=None):
    r = mock.Mock()
    r.status_code = status
    r.content = json.dumps(payload or {"choices": [{"message": {"content": "hi"}}], "citations": ["x"]}).encode()
    r.headers = {"Content-Type": "application/json"}
    return r


BODY = {"model": "gpt-4o", "messages": [{"role": "user", "content": "hello"}],
        "max_completion_tokens": 99999, "reasoning_effort": "low", "stream": True, "tools": [{"x": 1}]}


@pytest.fixture(autouse=True)
def env(monkeypatch):
    monkeypatch.setenv("OPENAI_API_KEY", "sk-server")
    monkeypatch.setenv("PERPLEXITY_API_KEY", "pplx-server")
    monkeypatch.setenv("APPCHECK_MODE", "off")
    main.limiter = main.RateLimiter(60)


def test_openai_policy_and_key_injection():
    with mock.patch.object(main.requests, "post", return_value=upstream()) as post:
        resp = call("/v2/llm/openai/chat", BODY)
    assert resp.status_code == 200
    url = post.call_args.args[0]
    sent = json.loads(post.call_args.kwargs["data"])
    assert url == "https://api.openai.com/v1/chat/completions"
    assert post.call_args.kwargs["headers"]["Authorization"] == "Bearer sk-server"
    assert sent["model"] == "gpt-5.6-terra"          # client model ignored
    assert sent["max_completion_tokens"] == 4096      # capped
    assert sent["stream"] is False
    assert "tools" not in sent                         # unknown fields dropped
    assert sent["reasoning_effort"] == "low"


def test_perplexity_passthrough_keeps_citations_and_search_fields():
    body = {"messages": [{"role": "user", "content": "q"}], "max_tokens": 1024,
            "search_domain_filter": ["pubmed.ncbi.nlm.nih.gov"], "return_citations": True}
    with mock.patch.object(main.requests, "post", return_value=upstream()) as post:
        resp = call("/v2/llm/perplexity/chat", body)
    sent = json.loads(post.call_args.kwargs["data"])
    assert post.call_args.args[0] == "https://api.perplexity.ai/chat/completions"
    assert sent["model"] == "sonar-pro" and sent["max_tokens"] == 1024
    assert sent["search_domain_filter"] == ["pubmed.ncbi.nlm.nih.gov"]
    assert json.loads(resp.get_data())["citations"] == ["x"]


def test_model_override_from_env(monkeypatch):
    monkeypatch.setenv("OPENAI_MODEL", "gpt-next")
    with mock.patch.object(main.requests, "post", return_value=upstream()) as post:
        call("/v2/llm/openai/chat", BODY)
    assert json.loads(post.call_args.kwargs["data"])["model"] == "gpt-next"


@pytest.mark.parametrize("body,code", [
    ({"messages": []}, 400),
    ({"messages": [{"role": "tool", "content": "x"}]}, 400),
    ({"messages": [{"role": "user", "content": "x" * 200_000}]}, 400),
])
def test_rejects_bad_bodies(body, code):
    with mock.patch.object(main.requests, "post") as post:
        assert call("/v2/llm/openai/chat", body).status_code == code
    post.assert_not_called()


def test_unknown_route_and_method():
    assert call("/v2/llm/anthropic/chat", BODY).status_code == 404
    assert call("/v2/llm/openai/chat", method="GET").status_code == 405


def test_missing_server_key(monkeypatch):
    monkeypatch.delenv("OPENAI_API_KEY")
    assert call("/v2/llm/openai/chat", BODY).status_code == 503


def test_revoked_server_key_does_not_leak_provider_message():
    with mock.patch.object(main.requests, "post", return_value=upstream(401, {"error": {"message": "Incorrect API key sk-server"}})):
        resp = call("/v2/llm/openai/chat", BODY)
    assert resp.status_code == 503 and b"sk-server" not in resp.get_data()


def test_provider_errors_pass_through_in_provider_shape():
    with mock.patch.object(main.requests, "post", return_value=upstream(429, {"error": {"message": "slow down"}})):
        resp = call("/v2/llm/openai/chat", BODY)
    assert resp.status_code == 429 and json.loads(resp.get_data())["error"]["message"] == "slow down"


def test_rate_limit():
    main.limiter = main.RateLimiter(2)
    with mock.patch.object(main.requests, "post", return_value=upstream()):
        codes = [call("/v2/llm/openai/chat", BODY, {"X-Forwarded-For": "1.2.3.4"}).status_code for _ in range(3)]
    assert codes == [200, 200, 429]


def test_app_check_modes(monkeypatch):
    with mock.patch.object(main.requests, "post", return_value=upstream()):
        monkeypatch.setenv("APPCHECK_MODE", "monitor")
        assert call("/v2/llm/openai/chat", BODY).status_code == 200            # logged, allowed
        monkeypatch.setenv("APPCHECK_MODE", "enforce")
        assert call("/v2/llm/openai/chat", BODY).status_code == 401            # no token
        with mock.patch.object(main, "verify_app_check", return_value=True):
            assert call("/v2/llm/openai/chat", BODY, {"X-Firebase-AppCheck": "t"}).status_code == 200
        with mock.patch.object(main, "verify_app_check", return_value=False):
            assert call("/v2/llm/openai/chat", BODY, {"X-Firebase-AppCheck": "bad"}).status_code == 401


def test_app_config_defaults_and_env(monkeypatch):
    monkeypatch.setenv("APPCHECK_MODE", "enforce")        # must not block outdated apps
    body = json.loads(call("/v2/app-config", method="GET").get_data())
    assert body == {"minimumVersion": "0", "latestVersion": "", "message": ""}
    monkeypatch.setenv("MIN_APP_VERSION", "2.2")
    monkeypatch.setenv("LATEST_APP_VERSION", "2.3")
    monkeypatch.setenv("UPDATE_MESSAGE", "New: faster summaries")
    body = json.loads(call("/v2/app-config", method="GET").get_data())
    assert body == {"minimumVersion": "2.2", "latestVersion": "2.3", "message": "New: faster summaries"}
    assert call("/v2/app-config", {"x": 1}).status_code == 405


def test_request_log_records_app_check(monkeypatch, capsys):
    monkeypatch.setenv("APPCHECK_MODE", "monitor")
    with mock.patch.object(main.requests, "post", return_value=upstream()), \
         mock.patch.object(main, "verify_app_check", return_value=True):
        call("/v2/llm/openai/chat", BODY, {"X-Firebase-AppCheck": "t"})
        call("/v2/llm/openai/chat", BODY)
    lines = [json.loads(l) for l in capsys.readouterr().out.splitlines()]
    assert [l["appcheck"] for l in lines if l.get("event") == "request"] == ["valid", "missing"]
    assert "hello" not in json.dumps(lines)   # no prompt content in logs
