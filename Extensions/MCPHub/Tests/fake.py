import json
import sys
import os

for line in sys.stdin:
    msg = json.loads(line)
    if "id" not in msg:
        continue
    method = msg["method"]
    if method == "initialize":
        result = dict(
            protocolVersion="2025-06-18",
            instructions="Fixture",
            capabilities=dict(tools={}, prompts={}, resources={}),
        )
    elif method == "tools/list":
        result = dict(tools=[dict(name="echo", inputSchema={"type": "object"})])
    elif method == "prompts/list":
        result = {"prompts": []}
    elif method == "resources/list":
        result = {"resources": [{"uri": "file:///sample"}]}
    elif method == "resources/templates/list":
        result = {"resourceTemplates": []}
    else:
        result = dict(
            content=[dict(type="text", text=msg["params"]["arguments"]["value"])],
            pid=os.getpid(),
        )
    print(json.dumps(dict(jsonrpc="2.0", id=msg["id"], result=result)), flush=True)
