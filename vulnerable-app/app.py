"""Lab 07 application with constrained inputs and no shell/eval deserialization."""

import ast
from contextlib import closing
import json
import logging
import math
import operator
import os
from pathlib import Path
import sqlite3
import subprocess

from flask import Flask, Response, abort, jsonify, make_response, request
from markupsafe import escape
from werkzeug.exceptions import HTTPException


BASE_DIR = Path(__file__).resolve().parent
DATA_DIR = Path(os.environ.get("APP_DATA_DIR", str(BASE_DIR / "data")))

app = Flask(__name__)
app.config.update(
    DEBUG=False,
    MAX_CONTENT_LENGTH=64 * 1024,
    DATABASE=os.environ.get("APP_DB_PATH", str(DATA_DIR / "app.db")),
    DATA_DIR=DATA_DIR,
    PUBLIC_DIR=BASE_DIR / "public",
)
logging.basicConfig(level=logging.INFO)

ALLOWED_READ_FILES = frozenset({"readme.txt"})
ALLOWED_PING_HOSTS = frozenset({"127.0.0.1", "::1"})
ARITHMETIC_OPERATORS = {
    ast.Add: operator.add,
    ast.Sub: operator.sub,
    ast.Mult: operator.mul,
    ast.Div: operator.truediv,
}


def get_db():
    database = Path(app.config["DATABASE"])
    database.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    connection = sqlite3.connect(str(database), timeout=5)
    connection.row_factory = sqlite3.Row
    try:
        connection.execute(
            "CREATE TABLE IF NOT EXISTS users "
            "(id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE, email TEXT)"
        )
        connection.commit()
    except Exception:
        connection.close()
        raise
    return connection


def calculate(expression):
    """Evaluate bounded arithmetic, never names, calls, attributes or powers."""
    if not expression or len(expression) > 200:
        raise ValueError("Invalid expression length")
    tree = ast.parse(expression, mode="eval")
    if sum(1 for _ in ast.walk(tree)) > 64:
        raise ValueError("Expression too complex")

    def bounded(value):
        if type(value) not in (int, float):
            raise ValueError("Only numbers are accepted")
        if not math.isfinite(value) or abs(value) > 10**12:
            raise ValueError("Number out of range")
        return value

    def evaluate_node(node, depth=0):
        if depth > 12:
            raise ValueError("Expression too deep")
        if isinstance(node, ast.Constant):
            return bounded(node.value)
        if isinstance(node, ast.UnaryOp) and type(node.op) in (ast.UAdd, ast.USub):
            value = evaluate_node(node.operand, depth + 1)
            return bounded(value if isinstance(node.op, ast.UAdd) else -value)
        if isinstance(node, ast.BinOp) and type(node.op) in ARITHMETIC_OPERATORS:
            left = evaluate_node(node.left, depth + 1)
            right = evaluate_node(node.right, depth + 1)
            return bounded(ARITHMETIC_OPERATORS[type(node.op)](left, right))
        raise ValueError("Unsupported expression")

    return evaluate_node(tree.body)


def validate_json_structure(payload):
    if not isinstance(payload, (dict, list)):
        abort(400)
    pending = [(payload, 0)]
    count = 0
    while pending:
        value, depth = pending.pop()
        count += 1
        if count > 1000 or depth > 16:
            abort(400)
        if isinstance(value, dict):
            pending.extend((child, depth + 1) for child in value.values())
        elif isinstance(value, list):
            pending.extend((child, depth + 1) for child in value)
        elif isinstance(value, float) and not math.isfinite(value):
            abort(400)


@app.before_request
def limit_request_body():
    limit = app.config["MAX_CONTENT_LENGTH"]
    if request.content_length is not None and request.content_length > limit:
        abort(413)


@app.after_request
def response_headers(response):
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["Content-Security-Policy"] = (
        "default-src 'none'; frame-ancestors 'none'"
    )
    response.headers["Cache-Control"] = "no-store"
    return response


@app.errorhandler(HTTPException)
def http_error(error):
    return jsonify(error=error.name), error.code


@app.errorhandler(Exception)
def internal_error(_error):
    app.logger.error("Internal request error")
    return jsonify(error="Internal server error"), 500


@app.route("/")
def index():
    return "Service available"


@app.route("/user")
def get_user():
    username = request.args.get("name", "")
    if len(username) > 128:
        abort(400)
    with closing(get_db()) as connection:
        rows = connection.execute(
            "SELECT id, name, email FROM users WHERE name = ?", (username,)
        ).fetchall()
    return jsonify(result=[dict(row) for row in rows])


@app.route("/search")
def search():
    query = request.args.get("q", "")
    if len(query) > 500:
        abort(400)
    return make_response(f"<h1>Results for: {escape(query)}</h1>", 200)


@app.route("/ping")
def ping():
    host = request.args.get("host", "127.0.0.1")
    if host not in ALLOWED_PING_HOSTS:
        abort(400)
    try:
        result = subprocess.run(
            ["ping", "-c", "1", "-W", "2", host],
            shell=False,
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )
    except FileNotFoundError:
        return jsonify(error="Diagnostic utility unavailable"), 503
    except subprocess.TimeoutExpired:
        return jsonify(error="Diagnostic timed out"), 504
    return jsonify(host=host, reachable=result.returncode == 0), (
        200 if result.returncode == 0 else 502
    )


@app.route("/backup", methods=["POST"])
def backup():
    if request.args.get("target", "backup.sqlite3") != "backup.sqlite3":
        abort(400)
    backup_dir = Path(app.config["DATA_DIR"]) / "backups"
    backup_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    with closing(get_db()) as source:
        with closing(sqlite3.connect(str(backup_dir / "backup.sqlite3"))) as destination:
            source.backup(destination)
    return jsonify(backup="backup.sqlite3", status="created"), 201


@app.route("/read")
def read_file():
    filename = request.args.get("path", "readme.txt")
    if filename not in ALLOWED_READ_FILES:
        abort(400)
    public_dir = Path(app.config["PUBLIC_DIR"]).resolve()
    target = (public_dir / filename).resolve()
    if not target.is_relative_to(public_dir):
        abort(403)
    if not target.is_file():
        abort(404)
    if target.stat().st_size > 64 * 1024:
        abort(413)
    return Response(target.read_text(encoding="utf-8"), mimetype="text/plain")


@app.route("/load", methods=["POST"])
def load():
    if not request.is_json:
        abort(415)
    limit = app.config["MAX_CONTENT_LENGTH"]
    raw = request.stream.read(limit + 1)
    if len(raw) > limit:
        abort(413)
    try:
        payload = json.loads(raw)
    except (ValueError, UnicodeDecodeError, RecursionError):
        abort(400)
    validate_json_structure(payload)
    return jsonify(result=payload)


@app.route("/calc")
def calc():
    expression = request.args.get("expr", "1+1")
    try:
        result = calculate(expression)
    except (ValueError, SyntaxError, ZeroDivisionError, OverflowError, RecursionError):
        abort(400)
    return Response(str(result), mimetype="text/plain")


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=8080, debug=False, use_reloader=False)
