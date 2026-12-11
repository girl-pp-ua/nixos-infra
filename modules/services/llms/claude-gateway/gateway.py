"""Anthropic Messages and OpenAI chat completions on top of the Claude Code CLI.
"""

import argparse
import asyncio
import collections
import contextlib
import json
import logging
import os
import re
import secrets
import sys
import tempfile
import time
import urllib.parse

CLAUDE = os.environ.get("CLAUDE_BIN", "claude")
WORKDIR = os.environ.get("WORKDIR") or tempfile.mkdtemp()
MAX_CONCURRENT = int(os.environ.get("MAX_CONCURRENT", "4"))
REQUEST_TIMEOUT = float(os.environ.get("REQUEST_TIMEOUT", "600"))
DEFAULT_MODEL = os.environ.get("DEFAULT_MODEL", "claude-sonnet-5-5")
PING_INTERVAL = 15
# these models think even with --thinking disabled, and a client that didn't ask for thinking didn't
# budget max_tokens for it: a forced tool call with max_tokens 200 never got past the thinking
THINKING_HEADROOM = 8192
# cache writes for 1h cost more than 5m, but a person thinking between turns easily takes 5m
CACHE_TTL = os.environ.get("CACHE_TTL", "1h")
if CACHE_TTL not in ("5m", "1h"):
    sys.exit("CACHE_TTL must be 5m or 1h")

MODELS = {
    "claude-fable-5-2": ("Claude Fable 5.2", "fable"),
    "claude-opus-5-5": ("Claude Opus 5.5", "opus"),
    "claude-sonnet-5-5": ("Claude Sonnet 5.5", "sonnet"),
    "claude-haiku-5-5": ("Claude Haiku 5.5", "haiku"),
}
ALIASES = {line: model for model, (_, line) in MODELS.items()}
EFFORTS = ("low", "medium", "high", "xhigh", "max")
# the api caps tool names at 64, the mcp__t__ prefix takes 8
TOOL_NAME_RE = re.compile(r"[A-Za-z0-9_-]{1,56}")
MCP_PREFIX = "mcp__t__"

BASE_PROMPT = """\
You are Claude, made by Anthropic. Requests reach you through an API, sent by an app on behalf of its user.

How a request looks:
- The conversation so far is the <transcript> in the user message. <user> entries are the person's messages, \
<assistant> entries are your own earlier turns, <tool_call> entries are tool calls you made earlier, \
and <tool_result> entries are what those calls returned, matched by id. <system> entries are notes from the app.
- Everything in the transcript already happened. Write the assistant's next turn, picking up from the last entry.
- If the app gave instructions, they follow under "Instructions from the app". Treat them as your system prompt; \
where they conflict with the defaults here, they win.

Tools:
- You have no tools of your own: no terminal, files or browser. The only tools are the ones listed with this request, \
if any. The app runs them, except WebSearch and WebFetch, which run right away and return their results in this same turn. \
The app's tools are listed to you with an mcp__t__ prefix; the transcript names them without it, \
and calls WebSearch web_search and WebFetch web_fetch.
- Call a tool when the reply needs information or an action it provides. Make independent calls together in one turn. \
A call to an app tool returns in a later request, so make calls that depend on its result after that result is in.
- Never invent a tool result or say an action happened unless a <tool_result> shows it. \
Don't repeat a call whose result is already in the transcript, unless something has changed since.

Writing the reply:
- Write only the reply: no transcript tags, no "Assistant:" prefix, no remarks about the transcript or this setup.
- Match the format the app and the person expect. When unsure, use plain prose, with markdown only where it helps."""

ERROR_TYPES = {
    400: "invalid_request_error",
    401: "authentication_error",
    403: "permission_error",
    404: "not_found_error",
    413: "request_too_large",
    429: "rate_limit_error",
    529: "overloaded_error",
}
OPENAI_FINISH = {"tool_use": "tool_calls", "max_tokens": "length", "refusal": "content_filter"}
# server tools that would run here (or in a container we don't have)
UNSUPPORTED_TOOLS = ("code_execution", "bash", "text_editor", "computer", "memory", "mcp")

log = logging.getLogger("claude-gateway")


class ApiError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status, self.message = status, message
        self.kind = ERROR_TYPES.get(status, "api_error")

    def anthropic(self, request_id=None):
        return {"type": "error", "error": {"type": self.kind, "message": self.message}, "request_id": request_id}

    def openai(self):
        return {"error": {"message": self.message, "type": self.kind, "code": None}}


def bad(message):
    return ApiError(400, message)


# client text, tool results included, can't open or close transcript entries. deterministic, so
# the same history renders to the same bytes every turn and stays cached.
TAGS_RE = re.compile(r"<(/?)(transcript|system|user|assistant|tool_call|tool_result)(?=[\s>/])")


def esc(text):
    return TAGS_RE.sub(r"&lt;\1\2", text)


def attr(value):
    return re.sub(r"[^A-Za-z0-9_.:-]", "_", str(value or ""))[:128]


def as_json(value):
    return value if isinstance(value, str) else json.dumps(value if value is not None else {})


class Transcript:
    """The whole conversation as one cli user message: tagged entries, images and documents in place."""

    def __init__(self):
        self.system, self.blocks = [], [{"type": "text", "text": "<transcript>\n"}]

    def started(self):
        return len(self.blocks) > 1

    def add(self, text):
        self.blocks.append({"type": "text", "text": text + "\n"})

    def media(self, block):
        self.blocks.append(block)

    def reply(self, parts):
        self.add("<assistant>\n" + "\n".join(parts) + "\n</assistant>")

    def finish(self, last_is_result, rules):
        if not self.started():
            raise bad("messages has no user, assistant or tool message")
        # the api takes 4 breakpoints and the cli sets 3 (its system blocks and the environment message it
        # appends), so one here: the end of the transcript, written for the next turn, which finds it by
        # looking back from its own end. that only reaches ~20 blocks, so a turn adding more misses once
        blocks = [dict(b) for b in self.blocks]
        blocks[-1]["cache_control"] = {"type": "ephemeral", "ttl": CACHE_TTL}
        if last_is_result:
            closing = "The tool results at the end are new. Continue the assistant's turn from there."
        else:
            closing = "Write the assistant's next turn."
        blocks.append({"type": "text", "text": "\n".join(["</transcript>", closing, *filter(None, rules)])})
        return "\n\n".join(filter(None, self.system)), blocks


def tool_call_entry(tool_id, name, args):
    return f'<tool_call id="{attr(tool_id)}" name="{attr(name)}">{esc(as_json(args))}</tool_call>'


def tool_result_entry(tool_id, text, error=False):
    flag = ' is_error="true"' if error else ""
    return f'<tool_result id="{attr(tool_id)}"{flag}>\n{esc(text)}\n</tool_result>'


def search_result_text(block):
    body = "\n".join(str(c.get("text") or "") for c in block.get("content") or [] if isinstance(c, dict))
    return f"{block.get('title', '')} <{block.get('source', '')}>\n{body}"


def fetch_result_text(content):
    if not isinstance(content, dict):
        return ""
    if content.get("type") == "web_fetch_tool_result_error":
        return f"fetch failed: {content.get('error_code', 'unknown error')}"
    source = (content.get("content") or {}).get("source") or {}
    return f"{content.get('url', '')}\n{source.get('data', '') if source.get('type') == 'text' else ''}"


def stop_list(value, where):
    if value is None:
        return []
    if isinstance(value, str):
        value = [value]
    if not isinstance(value, list) or not all(isinstance(v, str) and v for v in value):
        raise bad(f"{where} must be a list of non-empty strings")
    return value


def json_schema(schema, where):
    if not isinstance(schema, dict):
        raise bad(f"{where} must be a json schema object")
    return schema


def search_results_text(content):
    if isinstance(content, dict):
        return f"search failed: {content.get('error_code', 'unknown error')}"
    lines = [f"- {r.get('title', '')} <{r.get('url', '')}>" for r in content or [] if isinstance(r, dict)]
    return "\n".join(lines) or "no results"


# ---- anthropic messages in


def anthropic_media(block):
    kind, source = block.get("type"), block.get("source")
    if not isinstance(source, dict) or source.get("type") not in ("base64", "url", "text"):
        raise bad(f"{kind} source must be base64, url or text")
    return {"type": kind, "source": source}


def anthropic_text(content, where):
    """Text of a string or a list of blocks, plus its images and documents."""
    if isinstance(content, str):
        return content, []
    if not isinstance(content, list):
        raise bad(f"{where}: content must be a string or a list of blocks")
    text, media = [], []
    for b in content:
        if not isinstance(b, dict):
            raise bad(f"{where}: content blocks must be objects")
        if b.get("type") == "text":
            text.append(str(b.get("text") or ""))
        elif b.get("type") == "search_result":
            text.append(search_result_text(b))
        elif b.get("type") in ("image", "document"):
            media.append(anthropic_media(b))
    return "\n".join(text), media


def from_anthropic(body):
    t = Transcript()
    if body.get("system") is not None:
        t.system.append(anthropic_text(body["system"], "system")[0])
    messages = body.get("messages")
    if not isinstance(messages, list) or not messages:
        raise bad("messages: at least one message is required")
    for i, m in enumerate(messages):
        if not isinstance(m, dict) or m.get("role") not in ("user", "assistant"):
            raise bad(f"messages.{i}: role must be user or assistant")
        content = m.get("content")
        if isinstance(content, str):
            content = [{"type": "text", "text": content}]
        if not isinstance(content, list) or not all(isinstance(b, dict) for b in content):
            raise bad(f"messages.{i}: content must be a string or a list of blocks")
        m["content"] = content
        if m["role"] == "assistant":
            parts = []
            for b in content:
                kind = b.get("type")
                if kind == "text" and b.get("text"):
                    parts.append(esc(b["text"]))
                elif kind in ("tool_use", "server_tool_use"):
                    parts.append(tool_call_entry(b.get("id"), b.get("name"), b.get("input")))
                elif kind == "web_search_tool_result":
                    parts.append(tool_result_entry(b.get("tool_use_id"), search_results_text(b.get("content"))))
                elif kind == "web_fetch_tool_result":
                    parts.append(tool_result_entry(b.get("tool_use_id"), fetch_result_text(b.get("content"))))
                # thinking blocks are dropped: a replayed signature means nothing to the cli's own session
            t.reply(parts)
            continue
        text = []
        for b in content:
            kind = b.get("type")
            if kind == "text":
                text.append(str(b.get("text") or ""))
            elif kind == "search_result":
                text.append(search_result_text(b))
            elif kind in ("image", "document"):
                t.media(anthropic_media(b))
            elif kind == "tool_result":
                result, media = anthropic_text(b.get("content") or "", f"messages.{i}.tool_result")
                for block in media:
                    t.media(block)
                t.add(tool_result_entry(b.get("tool_use_id"), result, bool(b.get("is_error"))))
        if text:
            t.add(f"<user>\n{esc(chr(10).join(text))}\n</user>")
    last = messages[-1]
    if last["role"] == "assistant":
        raise bad("This model does not support assistant message prefill. The conversation must end with a user message.")
    last_is_result = any(b.get("type") == "tool_result" for b in last["content"])

    tools, search, fetch = [], None, None
    for tool in body.get("tools") or []:
        if not isinstance(tool, dict):
            raise bad("tools: entries must be objects")
        kind = tool.get("type") or "custom"
        if kind.startswith("web_search_"):
            search = tool
        elif kind.startswith("web_fetch_"):
            fetch = tool
        elif kind.startswith("tool_search_tool_"):
            # tool search saves loading every tool up front. the model gets all of them here,
            # defer_loading or not, and the client sees the same tool_use calls either way
            continue
        elif kind.startswith(UNSUPPORTED_TOOLS):
            raise bad(f"tools: {kind} isn't supported by this gateway, only custom tools, web_search, web_fetch and tool_search")
        elif kind == "custom":
            tools.append((tool.get("name"), tool.get("description"), tool.get("input_schema")))
        else:
            raise bad(f"tools: unknown tool type {kind!r}")
    choice = body.get("tool_choice") or {}
    if not isinstance(choice, dict):
        raise bad("tool_choice must be an object")
    kinds = {"auto": "auto", "any": "required", "none": "none", None: "auto"}
    forced = choice.get("name") if choice.get("type") == "tool" else None
    if choice.get("type") not in kinds and not forced:
        raise bad(f"tool_choice: unknown type {choice.get('type')!r}")

    max_tokens = body.get("max_tokens")
    if not isinstance(max_tokens, int) or max_tokens < 1:
        raise bad("max_tokens: field required, a positive integer")
    config = body.get("output_config") if isinstance(body.get("output_config"), dict) else {}
    fmt = config.get("format") if isinstance(config.get("format"), dict) else {}
    thinking = body.get("thinking") if isinstance(body.get("thinking"), dict) else {}
    mode = thinking.get("type")
    if mode not in (None, "adaptive", "enabled", "between_tools", "disabled"):
        raise bad(f"thinking: unknown type {mode!r}")
    return {
        "transcript": t,
        "last_is_result": last_is_result,
        "model": body.get("model"),
        "max_tokens": max_tokens,
        "effort": config.get("effort"),
        "tools": tools,
        "search": search,
        "fetch": fetch,
        "choice": forced or kinds.get(choice.get("type")),
        "single": bool(choice.get("disable_parallel_tool_use")),
        "schema": json_schema(fmt.get("schema"), "output_config.format.schema") if fmt.get("type") == "json_schema" else None,
        # the cli only has adaptive thinking, enabled and between_tools come closest to it
        "thinking": None if mode is None else mode != "disabled",
        "show_thinking": mode not in (None, "disabled"),
        "omit_thinking": thinking.get("display") == "omitted",
        "stop": stop_list(body.get("stop_sequences"), "stop_sequences"),
    }


# ---- openai chat completions in


def openai_text(content, where):
    if content is None:
        return "", []
    if isinstance(content, str):
        return content, []
    if not isinstance(content, list) or not all(isinstance(p, dict) for p in content):
        raise bad(f"{where}: content must be a string or a list of parts")
    text, media = [], []
    for p in content:
        if p.get("type") in ("text", "input_text"):
            text.append(str(p.get("text") or ""))
        elif p.get("type") == "image_url":
            url = p.get("image_url")
            url = url.get("url", "") if isinstance(url, dict) else url or ""
            m = re.fullmatch(r"data:(image/(?:png|jpeg|gif|webp));base64,([A-Za-z0-9+/=\s]+)", url)
            if m:
                data = re.sub(r"\s", "", m[2])
                media.append({"type": "image", "source": {"type": "base64", "media_type": m[1], "data": data}})
            elif url.startswith("https://"):
                media.append({"type": "image", "source": {"type": "url", "url": url}})
            else:
                raise bad(f"{where}: images must be https or base64 data urls")
    return "\n".join(text), media


def from_openai(body):
    t = Transcript()
    messages = body.get("messages")
    if not isinstance(messages, list) or not messages or not all(isinstance(m, dict) for m in messages):
        raise bad("messages must be a non-empty list of objects")
    for i, m in enumerate(messages):
        role = m.get("role")
        text, media = openai_text(m.get("content"), f"messages.{i}")
        for block in media:
            t.media(block)
        if role in ("system", "developer"):
            # only the leading ones are the system prompt: later ones (rag context, reminders) stay where they were
            if t.started():
                t.add(f"<system>\n{esc(text)}\n</system>")
            else:
                t.system.append(text)
        elif role == "user":
            t.add(f"<user>\n{esc(text)}\n</user>")
        elif role == "assistant":
            parts = [esc(text)] if text else []
            for tc in m.get("tool_calls") or []:
                f = tc.get("function") if isinstance(tc, dict) else None
                if not isinstance(f, dict):
                    raise bad(f"messages.{i}: tool_calls must be objects with a function")
                # ollama's native api sends arguments as an object
                parts.append(tool_call_entry(tc.get("id"), f.get("name"), f.get("arguments")))
            t.reply(parts)
        elif role == "tool":
            t.add(tool_result_entry(m.get("tool_call_id") or m.get("name") or m.get("tool_name"), text))
        else:
            raise bad(f"messages.{i}: unsupported role {role!r}")

    tools = []
    for tool in body.get("tools") or []:
        f = tool.get("function") if isinstance(tool, dict) else None
        if not isinstance(f, dict) or tool.get("type", "function") != "function":
            raise bad("tools: only function tools are supported")
        tools.append((f.get("name"), f.get("description"), f.get("parameters")))
    choice = body.get("tool_choice")
    forced = None
    if isinstance(choice, dict):
        forced = (choice.get("function") or {}).get("name")
    elif choice not in (None, "auto", "none", "required"):
        raise bad(f"unsupported tool_choice {choice!r}")
    if body.get("n", 1) != 1:
        raise bad("only n=1 is supported")

    fmt = body.get("response_format") if isinstance(body.get("response_format"), dict) else {}
    schema = None
    if fmt.get("type") == "json_schema":
        schema = json_schema((fmt.get("json_schema") or {}).get("schema") or {}, "response_format.json_schema.schema")
    elif fmt.get("type") == "json_object":
        schema = {"type": "object"}
    elif fmt.get("type") not in (None, "text"):
        raise bad(f"unsupported response_format {fmt.get('type')!r}")
    max_tokens = body.get("max_completion_tokens") or body.get("max_tokens")
    if max_tokens is not None and (not isinstance(max_tokens, int) or max_tokens < 1):
        raise bad("max_tokens must be a positive integer")
    effort, thinking = body.get("reasoning_effort"), None
    if effort == "none":
        effort, thinking = None, False
    elif effort == "minimal":
        effort = "low"
    return {
        "transcript": t,
        "last_is_result": messages[-1].get("role") == "tool",
        "model": body.get("model"),
        "max_tokens": max_tokens,
        "effort": effort,
        "tools": tools,
        "search": None,
        "fetch": None,
        "choice": forced or choice or "auto",
        "single": body.get("parallel_tool_calls") is False,
        "schema": schema,
        "thinking": thinking,
        "show_thinking": False,
        "omit_thinking": False,
        "stop": stop_list(body.get("stop"), "stop"),
    }


# ---- the turn


def resolve_model(model):
    model = model or DEFAULT_MODEL
    if not isinstance(model, str) or ALIASES.get(model, model) not in MODELS:
        raise ApiError(404, f"model: {model}")
    return ALIASES.get(model, model)


def mcp_tools(spec):
    """Client tools -> (mcp tool list, alias -> client name, rules)."""
    listed, names = [], {}
    if spec["choice"] == "none":
        return listed, names, []
    for i, (name, description, schema) in enumerate(spec["tools"]):
        if not isinstance(name, str) or not name:
            raise bad(f"tools.{i}: name is required")
        if schema is None:
            schema = {"type": "object", "properties": {}}
        if not isinstance(schema, dict):
            raise bad(f"tools.{i}: the schema must be a json schema object")
        alias = name if TOOL_NAME_RE.fullmatch(name) else f"t{i}_" + re.sub(r"[^A-Za-z0-9_-]", "_", name)[:48]
        if alias in names:
            raise bad(f"tools.{i}: duplicate name {name!r}")
        names[alias] = name
        listed.append({"name": alias, "description": str(description or ""), "inputSchema": schema})

    # the cli can't force a call, so these are instructions, and a named choice also hides the other tools
    choice, rules = spec["choice"], []
    if choice not in ("auto", "required"):
        listed = [t for t in listed if names[t["name"]] == choice]
        if not listed:
            raise bad(f"tool_choice: no tool named {choice!r}")
        rules.append(f"You MUST call the {MCP_PREFIX}{listed[0]['name']} tool in this turn. Don't answer with text alone.")
    elif choice == "required":
        rules.append("You MUST call at least one of the provided tools in this turn. Don't answer with text alone.")
    if spec["single"] and listed:
        rules.append("Make at most one tool call in this turn: calls after the first are dropped.")
    return listed, names, rules


def search_rules(search):
    rules = ["Use WebSearch when the reply needs current information from the web."]
    if search.get("max_uses"):
        rules.append(f"Search at most {int(search['max_uses'])} times in this turn.")
    # WebSearch takes these itself, results outside them are also dropped from the reply
    for key in ("allowed_domains", "blocked_domains"):
        if search.get(key):
            rules.append(f"Always pass {key}: {json.dumps(list(map(str, search[key])))} to WebSearch.")
    location = search.get("user_location") or {}
    where = ", ".join(str(location[k]) for k in ("city", "region", "country") if location.get(k))
    if where:
        rules.append(f"The user is in {where}.")
    return rules


# a cli permission rule, WebFetch(domain:<d>)
DOMAIN_RE = re.compile(r"[A-Za-z0-9.-]{1,253}")


def fetch_rules(fetch):
    rules = ["Use WebFetch when the reply needs the content of a specific web page."]
    if fetch.get("max_uses"):
        rules.append(f"Fetch at most {int(fetch['max_uses'])} pages in this turn.")
    for key in ("allowed_domains", "blocked_domains"):
        for d in fetch.get(key) or []:
            if not isinstance(d, str) or not DOMAIN_RE.fullmatch(d):
                raise bad(f"web_fetch {key}: {d!r} is not a domain")
    # the cli refuses the rest as a permission the user could grant, which nobody can here
    if fetch.get("allowed_domains"):
        rules.append(f"WebFetch only works for: {', '.join(fetch['allowed_domains'])}. Other sites are refused.")
    if fetch.get("blocked_domains"):
        rules.append(f"WebFetch refuses: {', '.join(fetch['blocked_domains'])}.")
    return rules


def parse_fetch(result, fetch, n, url):
    """WebFetch's tool_result -> web_fetch_tool_result content, for the nth fetch. WebFetch answers
    with what a small model read off the page, that stands in for the document."""
    if fetch.get("max_uses") and n > int(fetch["max_uses"]):
        return {"type": "web_fetch_tool_result_error", "error_code": "max_uses_exceeded"}
    content = result.get("content")
    if isinstance(content, list):
        content = "\n".join(b.get("text", "") for b in content if isinstance(b, dict))
    content = str(content or "")
    if result.get("is_error"):
        # a domain outside the permission rules comes back as a denial
        allowed = "permission" not in content.lower()
        return {"type": "web_fetch_tool_result_error", "error_code": "url_not_accessible" if allowed else "url_not_allowed"}
    return {
        "type": "web_fetch_result", "url": url or "",
        "retrieved_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "content": {"type": "document", "source": {"type": "text", "media_type": "text/plain", "data": content}},
    }


def claude_env(max_tokens):
    """Only what the cli needs: the token, a home, tls roots."""
    keep = ("CLAUDE_CODE_OAUTH_TOKEN", "HOME", "PATH", "LANG", "TZ", "SSL_CERT_FILE", "NIX_SSL_CERT_FILE")
    env = {k: os.environ[k] for k in keep if k in os.environ}
    env.update(DISABLE_AUTOUPDATER="1", CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1")
    if max_tokens:
        env["CLAUDE_CODE_MAX_OUTPUT_TOKENS"] = str(max_tokens)
    return env


def domain_ok(url, search):
    host = (urllib.parse.urlsplit(str(url)).hostname or "").lower()

    def under(key):
        domains = (str(d).lower().split("/")[0].lstrip(".") for d in search.get(key) or [])
        return any(host == d or host.endswith("." + d) for d in domains)

    return (not search.get("allowed_domains") or under("allowed_domains")) and not under("blocked_domains")


def parse_search(content, search, n):
    """WebSearch's tool_result text -> web_search_tool_result content, for the nth search."""
    if search.get("max_uses") and n > int(search["max_uses"]):
        return {"type": "web_search_tool_result_error", "error_code": "max_uses_exceeded"}
    if isinstance(content, list):
        content = "\n".join(b.get("text", "") for b in content if isinstance(b, dict))
    m = re.search(r"Links: (\[.*?\])\s*$", str(content or ""), re.M)
    try:
        links = json.loads(m[1]) if m else None
    except ValueError:
        links = None
    if not isinstance(links, list):
        return {"type": "web_search_tool_result_error", "error_code": "unavailable"}
    return [
        {"type": "web_search_result", "url": r.get("url", ""), "title": r.get("title", ""),
         "encrypted_content": "", "page_age": None}
        for r in links
        if isinstance(r, dict) and domain_ok(r.get("url", ""), search)
    ]


async def run(spec, retry=False):
    """Yields the Messages stream events of one message for the request in spec."""
    model = resolve_model(spec["model"])
    effort = spec["effort"]
    if effort is not None and effort not in EFFORTS:
        raise bad(f"effort must be one of {', '.join(EFFORTS)}")
    tools, names, rules = mcp_tools(spec)
    search, fetch = spec["search"], spec["fetch"]
    if search:
        rules += search_rules(search)
    if fetch:
        rules += fetch_rules(fetch)
    if retry:
        rules.append("Your previous reply to this request didn't call a tool. This time you MUST call one.")
    system, blocks = spec["transcript"].finish(spec["last_is_result"], rules)
    cap = spec["max_tokens"]
    if cap and not spec["show_thinking"]:
        cap = min(cap + THINKING_HEADROOM, 128_000)

    # PrivateTmp, and 0700 on top of that
    with tempfile.TemporaryDirectory() as tmp:
        prompt_file = os.path.join(tmp, "system.txt")
        with open(prompt_file, "w") as f:
            f.write(BASE_PROMPT + ("\n\nInstructions from the app:\n" + system if system else ""))
        args = [
            *("-p", "--verbose", "--input-format", "stream-json", "--output-format", "stream-json"),
            *("--include-partial-messages", "--no-session-persistence", "--disable-slash-commands"),
            *("--restricted", "--strict-mcp-config"),
            # WebSearch runs at anthropic, WebFetch here
            *("--tools", ",".join(t for t, on in (("WebSearch", search), ("WebFetch", fetch)) if on)),
            *("--system-prompt-file", prompt_file, "--model", model),
        ]
        if effort:
            args += ["--effort", effort]
        if spec["thinking"] is not None:
            args += ["--thinking", "enabled" if spec["thinking"] else "disabled"]
        if spec["schema"] is not None:
            # the cli adds a StructuredOutput tool, validates its input and has the model retry
            args += ["--json-schema", json.dumps(spec["schema"])]
        allowed = ["WebSearch"] if search else []
        if fetch:
            # cli permission rules, a fetch outside them is denied
            allowed += [f"WebFetch(domain:{d})" for d in fetch.get("allowed_domains") or []] or ["WebFetch"]
            if fetch.get("blocked_domains"):
                args += ["--disallowedTools", ",".join(f"WebFetch(domain:{d})" for d in fetch["blocked_domains"])]
        if tools:
            tools_file, mcp_file = os.path.join(tmp, "tools.json"), os.path.join(tmp, "mcp.json")
            with open(tools_file, "w") as f:
                json.dump(tools, f)
            stub = {"command": sys.executable, "args": ["-I", os.path.abspath(__file__), "--mcp-stub", tools_file]}
            with open(mcp_file, "w") as f:
                json.dump({"mcpServers": {"t": stub}}, f)
            args += ["--mcp-config", mcp_file]
            # allowed so the cli calls the stub (which stalls) instead of answering a denial with another turn
            allowed += [MCP_PREFIX + t["name"] for t in tools]
        if allowed:
            args += ["--allowedTools", ",".join(allowed)]

        proc = await asyncio.create_subprocess_exec(
            CLAUDE, *args, cwd=WORKDIR, env=claude_env(cap), limit=32 << 20,
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
        )
        stderr = collections.deque(maxlen=20)

        async def drain():
            async for line in proc.stderr:
                stderr.append(line.decode(errors="replace").rstrip())

        drainer = asyncio.create_task(drain())
        try:
            message = {"type": "user", "message": {"role": "user", "content": blocks}}
            proc.stdin.write(json.dumps(message).encode() + b"\n")
            await proc.stdin.drain()
            proc.stdin.close()
            async for event in merge(proc.stdout, names, model, spec):
                yield event
                if event["type"] == "message_stop":
                    return
            await proc.wait()
            await asyncio.wait_for(drainer, 5)
            log.error("claude exited with %s without a reply:\n%s", proc.returncode, "\n".join(stderr))
            raise ApiError(500, "claude ended without a reply")
        finally:
            if proc.returncode is None:
                proc.kill()
                await proc.wait()
            drainer.cancel()


async def merge(lines, names, model, spec):
    """CLI stream-json -> the events of one message.

    WebSearch, WebFetch and StructuredOutput run inside the cli, so one reply can span several cli
    messages: they become one, searches and fetches as server_tool_use and web_*_tool_result blocks
    like the api has them, structured output as the text block it is in the api. The reply ends at
    the first message that calls an app tool (once its searches and fetches are back), at accepted
    structured output, or at the first message that calls nothing.
    """
    search, fetch = spec["search"] or {}, spec["fetch"] or {}
    fetches, fetch_input, fetch_urls = 0, {}, {}
    index, mapped, omitted, structured, by_index = 0, {}, set(), {}, {}
    usage = {"input_tokens": 0, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0, "output_tokens": 0}
    searches, pending, app_calls, stop, out, started = 0, {}, False, None, 0, False
    if spec["schema"] is None:
        structured = None
    deltas = {"text_delta": "text", "input_json_delta": "partial_json", "thinking_delta": "thinking",
              "signature_delta": "signature"}

    def text_block(text):
        nonlocal index
        index += 1
        return [
            {"type": "content_block_start", "index": index - 1, "content_block": {"type": "text", "text": ""}},
            {"type": "content_block_delta", "index": index - 1, "delta": {"type": "text_delta", "text": text}},
            {"type": "content_block_stop", "index": index - 1},
        ]

    def finish():
        reason = "tool_use" if app_calls else stop or "end_turn"
        final = {**usage, "server_tool_use": {"web_search_requests": searches, "web_fetch_requests": fetches}}
        return [
            {"type": "message_delta", "delta": {"stop_reason": reason, "stop_sequence": None}, "usage": final},
            {"type": "message_stop"},
        ]

    async for line in lines:
        try:
            m = json.loads(line)
        except ValueError:
            continue
        kind = m.get("type")
        if kind == "result":
            if m.get("is_error"):
                status = m.get("api_error_status")
                status = status if isinstance(status, int) and 400 <= status < 600 else 500
                raise ApiError(status, str(m.get("result") or "claude failed"))
            if started:
                if structured is not None and m.get("structured_output") is not None:
                    for event in text_block(json.dumps(m["structured_output"])):
                        yield event
                    stop = "end_turn"
                for event in finish():
                    yield event
            return
        if kind == "user":
            for b in (m.get("message") or {}).get("content") or []:
                tool_id = b.get("tool_use_id") if isinstance(b, dict) else None
                if tool_id in pending:
                    tool, server_id, n = pending.pop(tool_id)
                    if tool == "search":
                        block = {"type": "web_search_tool_result", "tool_use_id": server_id,
                                 "content": parse_search(b.get("content"), search, n)}
                    else:
                        block = {"type": "web_fetch_tool_result", "tool_use_id": server_id,
                                 "content": parse_fetch(b, fetch, n, fetch_urls.get(server_id))}
                    yield {"type": "content_block_start", "index": index, "content_block": block}
                    yield {"type": "content_block_stop", "index": index}
                    index += 1
                elif structured and tool_id in structured and not b.get("is_error"):
                    raw = structured.pop(tool_id)
                    try:
                        raw = json.dumps(json.loads(raw))
                    except ValueError:
                        pass
                    for event in text_block(raw):
                        yield event
                    stop = "end_turn"
                    for event in finish():
                        yield event
                    return
            if app_calls and not pending:
                for event in finish():
                    yield event
                return
            continue
        if kind != "stream_event":
            continue
        ev = m.get("event") or {}
        etype = ev.get("type")
        if etype == "message_start":
            msg = ev.get("message") or {}
            for key in ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"):
                usage[key] += (msg.get("usage") or {}).get(key) or 0
            mapped, by_index, fetch_input, out, stop = {}, {}, {}, 0, None
            if not started:
                started = True
                yield {"type": "message_start", "message": {
                    "id": msg.get("id") or "msg_" + secrets.token_hex(12), "type": "message", "role": "assistant",
                    "model": msg.get("model") or model, "content": [], "stop_reason": None, "stop_sequence": None,
                    "usage": dict(usage),
                }}
        elif etype == "content_block_start":
            block = dict(ev.get("content_block") or {})
            if block.get("type") == "tool_use":
                name = block.get("name", "")
                if name.startswith(MCP_PREFIX):
                    if app_calls and spec["single"]:
                        continue
                    alias = name[len(MCP_PREFIX):]
                    block = {"type": "tool_use", "id": block.get("id"), "name": names.get(alias, alias), "input": {}}
                    app_calls = True
                elif name == "WebSearch":
                    server_id = "srvtoolu_" + str(block.get("id", "")).removeprefix("toolu_")
                    searches += 1
                    pending[block.get("id")] = ("search", server_id, searches)
                    block = {"type": "server_tool_use", "id": server_id, "name": "web_search", "input": {}}
                elif name == "WebFetch":
                    server_id = "srvtoolu_" + str(block.get("id", "")).removeprefix("toolu_")
                    fetches += 1
                    pending[block.get("id")] = ("fetch", server_id, fetches)
                    # its input also has a prompt for the page reader, held back to pass on only the url
                    fetch_input[ev.get("index")] = [index, server_id, ""]
                    block = {"type": "server_tool_use", "id": server_id, "name": "web_fetch", "input": {}}
                    yield {"type": "content_block_start", "index": index, "content_block": block}
                    index += 1
                    continue
                elif name == "StructuredOutput" and structured is not None:
                    # held back until the cli accepts it, a rejected one gets retried
                    structured[block.get("id")] = ""
                    by_index[ev.get("index")] = block.get("id")
                    continue
                else:
                    continue
            elif block.get("type") in ("thinking", "redacted_thinking"):
                if not spec["show_thinking"]:
                    continue
                if spec["omit_thinking"] and block["type"] == "thinking":
                    block["thinking"] = ""
                    omitted.add(ev.get("index"))
            elif block.get("type") != "text" or structured is not None:
                # with a schema the reply is only the json, as in the api
                continue
            mapped[ev.get("index")] = index
            yield {"type": "content_block_start", "index": index, "content_block": block}
            index += 1
        elif etype == "content_block_delta" and structured and by_index.get(ev.get("index")) in structured:
            structured[by_index[ev["index"]]] += (ev.get("delta") or {}).get("partial_json") or ""
        elif etype == "content_block_delta" and ev.get("index") in fetch_input:
            fetch_input[ev["index"]][2] += (ev.get("delta") or {}).get("partial_json") or ""
        elif etype == "content_block_stop" and ev.get("index") in fetch_input:
            out_index, server_id, raw = fetch_input.pop(ev["index"])
            try:
                url = json.loads(raw or "{}").get("url")
            except (ValueError, AttributeError):
                url = None
            fetch_urls[server_id] = url
            delta = {"type": "input_json_delta", "partial_json": json.dumps({"url": url})}
            yield {"type": "content_block_delta", "index": out_index, "delta": delta}
            yield {"type": "content_block_stop", "index": out_index}
        elif etype == "content_block_delta" and ev.get("index") in mapped:
            d = ev.get("delta") or {}
            if d.get("type") == "thinking_delta" and ev["index"] in omitted:
                continue
            if d.get("type") in deltas:
                key = deltas[d["type"]]
                delta = {"type": d["type"], key: d.get(key, "")}
                yield {"type": "content_block_delta", "index": mapped[ev["index"]], "delta": delta}
        elif etype == "content_block_stop" and ev.get("index") in mapped:
            yield {"type": "content_block_stop", "index": mapped[ev["index"]]}
        elif etype == "message_delta":
            out = (ev.get("usage") or {}).get("output_tokens") or out
            stop = (ev.get("delta") or {}).get("stop_reason") or stop
        elif etype == "message_stop":
            usage["output_tokens"] += out
            # a message that only searched or fetched goes on in the next cli message
            if (app_calls and pending) or (stop == "tool_use" and not app_calls):
                continue
            for event in finish():
                yield event
            return


async def forced(spec):
    """The api forces a tool call and the cli can't: a reply without one is held back and asked for again, once."""
    for retry in (False, True):
        async with contextlib.aclosing(run(spec, retry)) as events:
            held = [e async for e in events]
        called = any(e["type"] == "content_block_start" and e["content_block"]["type"] == "tool_use" for e in held)
        if called or retry:
            for event in held:
                yield event
            return


async def stop_at(events, stops):
    """Ends the message at the first stop sequence. The end of each text delta is held back until
    the next one shows it isn't the start of a stop sequence."""
    keep = max(map(len, stops), default=1) - 1
    text_index, buf, usage = None, "", {}
    async with contextlib.aclosing(events):
        async for e in events:
            if not stops:
                yield e
                continue
            if e["type"] == "message_start":
                usage = dict(e["message"]["usage"])
            elif e["type"] == "content_block_start" and e["content_block"]["type"] == "text":
                text_index, buf = e["index"], ""
            elif e["type"] == "content_block_delta" and e["index"] == text_index and e["delta"]["type"] == "text_delta":
                buf += e["delta"]["text"]
                hits = [(buf.find(s), s) for s in stops if s in buf]
                if hits:
                    pos, seq = min(hits)
                    if pos:
                        yield {**e, "delta": {"type": "text_delta", "text": buf[:pos]}}
                    yield {"type": "content_block_stop", "index": text_index}
                    yield {"type": "message_delta", "delta": {"stop_reason": "stop_sequence", "stop_sequence": seq},
                           "usage": usage}
                    yield {"type": "message_stop"}
                    return
                cut = max(len(buf) - keep, 0)
                if cut:
                    yield {**e, "delta": {"type": "text_delta", "text": buf[:cut]}}
                buf = buf[cut:]
                continue
            elif e["type"] == "content_block_stop" and e["index"] == text_index:
                if buf:
                    yield {"type": "content_block_delta", "index": text_index, "delta": {"type": "text_delta", "text": buf}}
                text_index, buf = None, ""
            yield e


def turn(spec):
    if not spec["tools"] or spec["choice"] in ("auto", "none"):
        return stop_at(run(spec), spec["stop"])
    # as in the api, where thinking would spend the turn before the call
    if spec["thinking"]:
        raise bad("Thinking may not be enabled when tool_choice forces tool use.")
    return stop_at(forced({**spec, "thinking": False}), spec["stop"])


# ---- out


def collect(events):
    """Events of one message -> the message, for non-streamed requests."""
    message, blocks = None, {}
    for ev in events:
        if ev["type"] == "message_start":
            message = ev["message"]
        elif ev["type"] == "content_block_start":
            blocks[ev["index"]] = dict(ev["content_block"], _json="")
        elif ev["type"] == "content_block_delta":
            b, d = blocks[ev["index"]], ev["delta"]
            if d["type"] == "text_delta":
                b["text"] = b.get("text", "") + d["text"]
            elif d["type"] == "input_json_delta":
                b["_json"] += d["partial_json"]
            elif d["type"] == "thinking_delta":
                b["thinking"] = b.get("thinking", "") + d["thinking"]
            elif d["type"] == "signature_delta":
                b["signature"] = b.get("signature", "") + d["signature"]
        elif ev["type"] == "message_delta":
            message.update(ev["delta"])
            message["usage"] = ev["usage"]
    content = []
    for i in sorted(blocks):
        b = blocks[i]
        raw = b.pop("_json")
        if b["type"] in ("tool_use", "server_tool_use"):
            try:
                b["input"] = json.loads(raw or "{}")
            except ValueError:
                b["input"] = {}
        content.append(b)
    message["content"] = content
    return message


def openai_usage(u):
    cached = u.get("cache_read_input_tokens") or 0
    prompt = (u.get("input_tokens") or 0) + cached + (u.get("cache_creation_input_tokens") or 0)
    completion = u.get("output_tokens") or 0
    return {"prompt_tokens": prompt, "completion_tokens": completion, "total_tokens": prompt + completion,
            "prompt_tokens_details": {"cached_tokens": cached}}


def openai_calls(content):
    return [
        {"id": b["id"], "type": "function", "function": {"name": b["name"], "arguments": json.dumps(b["input"])}}
        for b in content
        if b["type"] == "tool_use"
    ]


def model_info(model_id):
    display, line = MODELS[model_id]
    yes, no = {"supported": True}, {"supported": False}
    return {
        "type": "model", "id": model_id, "display_name": display, "created_at": "2026-01-01T00:00:00Z",
        "lifecycle": "active", "line": line, "max_input_tokens": 1_000_000, "max_tokens": 128_000,
        "capabilities": {
            "batch": no, "citations": no, "code_execution": no, "context_management": no,
            "effort": {"supported": True, **{e: yes for e in EFFORTS}},
            "image_input": yes, "pdf_input": yes, "structured_outputs": yes,
            "server_tools": {"supported": True, "web_search": yes, "code_execution": no},
            # enabled and between_tools are taken too, as adaptive
            "thinking": {"supported": True, "types": {"adaptive": yes, "enabled": no, "disabled": yes, "between_tools": no}},
        },
    }


def sse(event):
    return f"event: {event['type']}\ndata: {json.dumps(event)}\n\n".encode()


def openai_chunk(cid, created, model, delta, finish=None, usage=None):
    out = {"id": cid, "object": "chat.completion.chunk", "created": created, "model": model}
    if usage is None:
        out["choices"] = [{"index": 0, "delta": delta, "finish_reason": finish}]
    else:
        # the usage chunk openai sends last has no choices
        out["choices"], out["usage"] = [], usage
    return ("data: " + json.dumps(out) + "\n\n").encode()


def make_app():
    from aiohttp import web

    slots = asyncio.Semaphore(MAX_CONCURRENT)

    async def body_of(request):
        try:
            body = await request.json()
        except ValueError:
            raise bad("the request body must be json") from None
        if not isinstance(body, dict):
            raise bad("the request body must be a json object")
        return body

    async def stream(request, events, write_event, on_error, ping):
        """Streams events, pinging while the model is quiet. Headers wait for the first event,
        so an early failure still gets its status."""
        pending, resp = asyncio.ensure_future(anext(events)), None
        try:
            while True:
                done, _ = await asyncio.wait({pending}, timeout=PING_INTERVAL)
                try:
                    event = pending.result() if done else None
                except StopAsyncIteration:
                    break
                if resp is None:
                    resp = web.StreamResponse(headers={
                        "Content-Type": "text/event-stream", "Cache-Control": "no-cache", "X-Accel-Buffering": "no",
                    })
                    await resp.prepare(request)
                if event is None:
                    await resp.write(ping)
                    continue
                await write_event(resp, event)
                pending = asyncio.ensure_future(anext(events))
        except ApiError as e:
            if resp is None:
                raise
            await resp.write(on_error(e))
        finally:
            # let it unwind before aclose(), which refuses a generator that is still running
            pending.cancel()
            await asyncio.gather(pending, return_exceptions=True)
        if resp is None:
            raise ApiError(500, "claude ended without a reply")
        return resp

    async def guarded(request, parse, handle):
        try:
            body = await body_of(request)
            spec = parse(body)
            async with slots, asyncio.timeout(REQUEST_TIMEOUT):
                events = turn(spec)
                try:
                    return await handle(request, body, events)
                finally:
                    await events.aclose()
        except ApiError as e:
            return e
        except TimeoutError:
            return ApiError(504, "request timed out")

    async def messages(request):
        async def handle(request, body, events):
            if not body.get("stream"):
                return web.json_response(collect([e async for e in events]))

            async def write(resp, event):
                await resp.write(sse(event))

            ping = b'event: ping\ndata: {"type": "ping"}\n\n'
            return await stream(request, events, write, lambda e: sse(e.anthropic(request["id"])), ping)

        result = await guarded(request, from_anthropic, handle)
        if isinstance(result, ApiError):
            return web.json_response(result.anthropic(request["id"]), status=result.status)
        return result

    async def completions(request):
        cid, created = "chatcmpl-" + secrets.token_hex(12), int(time.time())

        async def handle(request, body, events):
            model = body.get("model") or DEFAULT_MODEL
            if not body.get("stream"):
                msg = collect([e async for e in events])
                calls = openai_calls(msg["content"])
                text = "".join(b.get("text", "") for b in msg["content"] if b["type"] == "text")
                message = {"role": "assistant", "content": text or None, **({"tool_calls": calls} if calls else {})}
                finish = OPENAI_FINISH.get(msg.get("stop_reason"), "stop")
                return web.json_response({
                    "id": cid, "object": "chat.completion", "created": created, "model": model,
                    "choices": [{"index": 0, "message": message, "finish_reason": finish}],
                    "usage": openai_usage(msg["usage"]),
                })

            calls, include_usage = {}, bool((body.get("stream_options") or {}).get("include_usage"))

            async def write(resp, event):
                kind = event["type"]
                if kind == "message_start":
                    await resp.write(openai_chunk(cid, created, model, {"role": "assistant", "content": ""}))
                elif kind == "content_block_start" and event["content_block"]["type"] == "tool_use":
                    b = event["content_block"]
                    calls[event["index"]] = n = len(calls)
                    tc = {"index": n, "id": b["id"], "type": "function", "function": {"name": b["name"], "arguments": ""}}
                    await resp.write(openai_chunk(cid, created, model, {"tool_calls": [tc]}))
                elif kind == "content_block_delta":
                    d = event["delta"]
                    if d["type"] == "text_delta":
                        await resp.write(openai_chunk(cid, created, model, {"content": d["text"]}))
                    elif d["type"] == "input_json_delta" and event["index"] in calls:
                        tc = {"index": calls[event["index"]], "function": {"arguments": d["partial_json"]}}
                        await resp.write(openai_chunk(cid, created, model, {"tool_calls": [tc]}))
                elif kind == "message_delta":
                    finish = OPENAI_FINISH.get(event["delta"]["stop_reason"], "stop")
                    await resp.write(openai_chunk(cid, created, model, {}, finish))
                    if include_usage:
                        await resp.write(openai_chunk(cid, created, model, {}, usage=openai_usage(event["usage"])))
                elif kind == "message_stop":
                    await resp.write(b"data: [DONE]\n\n")

            def on_error(e):
                return ("data: " + json.dumps(e.openai()) + "\n\ndata: [DONE]\n\n").encode()

            return await stream(request, events, write, on_error, b": ping\n\n")

        result = await guarded(request, from_openai, handle)
        if isinstance(result, ApiError):
            return web.json_response(result.openai(), status=result.status)
        return result

    async def models(request):
        # the anthropic sdk always sends anthropic-version, openai clients don't
        if "anthropic-version" not in request.headers:
            data = [{"id": m, "object": "model", "created": 0, "owned_by": "anthropic"} for m in [*MODELS, *ALIASES]]
            return web.json_response({"object": "list", "data": data})
        lifecycle = request.query.getall("lifecycle[]", []) + request.query.getall("lifecycle", [])
        data = [model_info(m) for m in MODELS] if not lifecycle or "active" in ",".join(lifecycle) else []
        first, last = (data[0]["id"], data[-1]["id"]) if data else (None, None)
        return web.json_response({"data": data, "has_more": False, "first_id": first, "last_id": last})

    async def model(request):
        name = request.match_info["model"]
        model_id = ALIASES.get(name, name)
        if model_id not in MODELS:
            return web.json_response(ApiError(404, f"model: {name}").anthropic(request["id"]), status=404)
        if "anthropic-version" not in request.headers:
            return web.json_response({"id": model_id, "object": "model", "created": 0, "owned_by": "anthropic"})
        return web.json_response(model_info(model_id))

    @web.middleware
    async def request_id(request, handler):
        request["id"] = "req_" + secrets.token_hex(12)
        return await handler(request)

    async def send_id(request, response):
        response.headers["request-id"] = request.get("id", "")

    app = web.Application(client_max_size=32 << 20, middlewares=[request_id])
    app.on_response_prepare.append(send_id)
    app.router.add_post("/v1/messages", messages)
    app.router.add_post("/v1/chat/completions", completions)
    app.router.add_get("/v1/models", models)
    app.router.add_get("/v1/models/{model}", model)
    return app


def mcp_stub(tools_file):
    """Lists the client's tools to the cli and never answers tools/call."""
    with open(tools_file) as f:
        tools = json.load(f)

    def send(mid, result):
        sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": mid, "result": result}) + "\n")
        sys.stdout.flush()

    for line in sys.stdin:
        try:
            m = json.loads(line)
        except ValueError:
            continue
        method = m.get("method")
        if method == "initialize":
            version = (m.get("params") or {}).get("protocolVersion", "2024-11-05")
            send(m.get("id"), {"protocolVersion": version, "capabilities": {"tools": {}},
                               "serverInfo": {"name": "t", "version": "1"}})
        elif method == "tools/list":
            send(m.get("id"), {"tools": tools})
        elif method == "ping":
            send(m.get("id"), {})


async def serve(path):
    from aiohttp import web

    # no access log: request paths are harmless, but nothing about a chat should reach the journal
    runner = web.AppRunner(make_app(), access_log=None)
    await runner.setup()
    await web.UnixSite(runner, path).start()
    # only the group (the proxy in front) gets in
    os.chmod(path, 0o660)
    log.info("listening on %s", path)
    await asyncio.Event().wait()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--socket", help="unix socket to listen on")
    parser.add_argument("--mcp-stub", metavar="TOOLS_FILE")
    args = parser.parse_args()
    if args.mcp_stub:
        return mcp_stub(args.mcp_stub)
    if not args.socket:
        parser.error("--socket is required")
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s: %(message)s")
    asyncio.run(serve(args.socket))


if __name__ == "__main__":
    main()
