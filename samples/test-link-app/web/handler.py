"""web-fn: the Lambda that serves the Horta do Bairro page (index.html in this folder).

Accepts Lambda function URL / API Gateway v2 events and ALB events. /api/* goes to the service, not here.
"""

from pathlib import Path

PAGE = Path(__file__).resolve().parent / "index.html"
HTML = "text/html; charset=utf-8"


def _reply(status, content_type, body, head=False):
    return {
        "statusCode": status,
        "headers": {"content-type": content_type, "cache-control": "no-cache"},
        "body": "" if head else body,
    }


def handler(event, context):
    method = (event.get("httpMethod") or event.get("requestContext", {}).get("http", {}).get("method", "")).upper()
    path = event.get("rawPath") or event.get("path") or "/"
    if method not in ("GET", "HEAD"):
        return _reply(405, "text/plain; charset=utf-8", "use GET")
    if path not in ("/", "/index.html"):
        return _reply(404, "text/plain; charset=utf-8", "not found", method == "HEAD")
    try:
        page = PAGE.read_text(encoding="utf-8")
    except OSError as error:
        return _reply(500, "text/plain; charset=utf-8", f"page unavailable: {type(error).__name__}", method == "HEAD")
    return _reply(200, HTML, page, method == "HEAD")
