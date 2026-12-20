"""Publish a YAML representation of a FastAPI application's OpenAPI schema."""
import os

import yaml
from fastapi import FastAPI, Response


def register_openapi_yaml(app: FastAPI) -> None:
    base_path = os.environ.get("OPENAPI_SERVER_BASE_PATH", "").strip()

    @app.get("/openapi.yaml", include_in_schema=False)
    def openapi_yaml() -> Response:
        schema = app.openapi()
        if base_path:
            other_servers = [
                server for server in schema.get("servers", []) if server.get("url") != base_path
            ]
            schema = {**schema, "servers": [{"url": base_path}, *other_servers]}
        return Response(
            yaml.safe_dump(schema, sort_keys=False, allow_unicode=True),
            media_type="application/yaml",
        )
