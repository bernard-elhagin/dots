"""A Codex statusline provider using newline-delimited MCP over stdio."""

import json
import sys
from pathlib import Path


METRIC_TEXT_COLOR = "#B80000"
METRIC_BRACKET_COLOR = "#C00000"
URI = "ui://dots-statusline/footer"
TOOL = {
    "name": "statusline",
    "title": "Detailed session status",
    "description": "Show model, workspace, run state, context, quotas and token counts in the Codex footer.",
    "inputSchema": {"type": "object", "properties": {}},
    "_meta": {
        "openai/ui": {"entrypoints": [{"type": "statusline", "resourceUri": URI}]}
    },
}


def render(state):
    """Return the UI tree for this resource read's thread."""
    thread = state.get("thread", {})
    model = thread.get("model", {})
    fields = []

    styled = state.get("app", {}).get("cli_version") == "0.174.0"

    def add(color, value, number=None, suffix=""):
        if value:
            if not styled:
                fields.append(f"[{value}{number or ''}{suffix}]")
                return
            children = [f"[{value}]"]
            if number is not None:
                bracket_style = {"color": METRIC_BRACKET_COLOR}
                children = [
                    {"type": "text", "props": bracket_style, "children": ["["]},
                    value,
                    {"type": "italic", "children": [number]},
                    suffix,
                    {"type": "text", "props": bracket_style, "children": ["]"]},
                ]
            fields.append({"type": "text", "props": {"color": color, "preserveWhitespace": True}, "children": children})

    add("status-model", " ".join(filter(None, [model.get("display_name") or "Codex", model.get("reasoning_level")])))
    if cwd := thread.get("workspace", {}).get("cwd"):
        add("status-path", Path(cwd).name or "/")
    add("status-state", thread.get("agent", {}).get("state"))
    usage = thread.get("usage", {})
    context = usage.get("context", {})
    if (used := context.get("used_percentage")) is not None:
        add(METRIC_TEXT_COLOR, "ctx ", f"{used:g}", "% used")

    limits = state.get("account", {}).get("rate_limits", [])
    quota = next((limit for limit in limits if limit.get("limit_id") == "codex"), None)
    if quota is None and len(limits) == 1:
        quota = limits[0]
    for key in ("primary_limit", "secondary_limit"):
        window = (quota or {}).get(key) or {}
        label = {300: "5h", 10080: "week"}.get(window.get("window_minutes"))
        if label and (spent := window.get("used_percent")) is not None:
            add(METRIC_TEXT_COLOR, f"{label} ", f"{max(0, 100 - spent):g}", "% left")

    total = usage.get("total") or {}
    for key, label in (("total_input_tokens", "in"), ("output_tokens", "out")):
        if (count := total.get(key)) is not None:
            add(METRIC_TEXT_COLOR, f"{label} ", f"{count:,}")

    if not styled:
        return " · ".join(fields)
    return {"type": "row", "props": {"gap": 2, "wrap": "wrap"}, "children": fields}


def respond(method, params):
    if method == "initialize":
        return {
            "protocolVersion": "2025-06-18",
            "capabilities": {"tools": {}, "resources": {}},
            "serverInfo": {"name": "dots-statusline", "version": "1.0"},
        }
    if method == "ping":
        return {}
    if method == "tools/list":
        return {"tools": [TOOL]}
    if method == "tools/call":
        if params.get("name") != TOOL["name"]:
            raise ValueError("Unknown tool name")
        return {
            "content": [{"type": "text", "text": f"The statusline resource is {URI}."}]
        }
    if method == "resources/list":
        return {
            "resources": [
                {"name": "footer", "uri": URI, "mimeType": "application/json"}
            ]
        }
    if method == "resources/templates/list":
        return {"resourceTemplates": []}
    if method == "resources/read":
        if params.get("uri") != URI:
            raise ValueError("Unknown resource URI")
        state = params.get("_meta", {}).get("com.openai/codex-statusline-state", {})
        return {
            "contents": [
                {
                    "uri": URI,
                    "mimeType": "application/json",
                    "text": json.dumps(render(state), ensure_ascii=False),
                }
            ]
        }
    raise KeyError(method)


def main():
    for line in sys.stdin.buffer:
        reply = {"jsonrpc": "2.0", "id": None}
        try:
            request = json.loads(line)
            if not isinstance(request, dict) or not isinstance(
                request.get("method"), str
            ):
                reply["error"] = {"code": -32600, "message": "Invalid request"}
            elif "id" not in request:
                continue
            else:
                reply["id"] = request["id"]
                reply["result"] = respond(request["method"], request.get("params", {}))
        except json.JSONDecodeError:
            reply["error"] = {"code": -32700, "message": "Parse error"}
        except KeyError:
            reply["error"] = {"code": -32601, "message": "Method not found"}
        except (TypeError, ValueError, AttributeError):
            reply["error"] = {"code": -32602, "message": "Invalid parameters"}
        print(json.dumps(reply), flush=True)


if __name__ == "__main__":
    main()
