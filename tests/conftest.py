import os
import signal
import socket
import subprocess
import sys
import tempfile
import time

# testcontainers normally starts its own "Reaper" (Ryuk) container as a
# safety net - it bind-mounts the Docker socket into itself so it can clean
# up containers if this process dies abnormally (a plain `with` block's
# __exit__, which we do rely on, only covers *normal* termination). Docker
# Desktop's file-sharing restrictions reject that exact bind mount on this
# setup (verified: "Mounts denied: .../docker.sock is not shared from the
# host"), so Ryuk can never actually start - disabling it is the documented
# workaround, not a hack. Must be set before testcontainers is imported
# below, since it's read at import/first-use time. Trade-off this accepts:
# a hard crash mid-suite could leak a container - `docker rm -f` it by hand
# if that ever happens; a normal pass/fail/Ctrl-C still cleans up fine via
# the `with` blocks in _test_db below.
os.environ.setdefault("TESTCONTAINERS_RYUK_DISABLED", "true")

import asyncio

import httpx
import pytest_asyncio
from httpx import ASGITransport, AsyncClient
from testcontainers.core.container import DockerContainer
from testcontainers.mongodb import MongoDbContainer
from testcontainers.redis import RedisContainer

from ucenik.core.config import settings

# Dedicated test database name - never touch a real "ucenik" db. Which
# *Mongo instance* settings.mongodb_url actually points at is decided in
# _test_db below (a throwaway testcontainers container, not whatever
# docker-compose happens to have running) - this only fixes the db name
# within whichever instance that ends up being.
settings.mongodb_db_name = "ucenik_test"

# A global per-IP rate limit would otherwise trip against the test suite's
# own rapid-fire requests, which all come from the same IP under
# ASGITransport. test_rate_limit.py re-enables it explicitly to verify the
# limiter itself.
settings.rate_limit_enabled = False

import ucenik.core.db as db_module  # noqa: E402  (import after the settings patch above)
from ucenik.core.redis import close_redis, init_redis  # noqa: E402
from ucenik.core.security import hash_password  # noqa: E402
from ucenik.core.storage import init_storage  # noqa: E402
from ucenik.enum.user_role import UserRole  # noqa: E402
from ucenik.llm.proxy_client import CompletionResult, StreamedCompletion, UsageInfo  # noqa: E402
from ucenik.models import ALL_DOCUMENT_MODELS as ALL_MODELS  # noqa: E402
from ucenik.models.users import User  # noqa: E402


MINIO_USER = "minioadmin"
MINIO_PASSWORD = "minioadmin"


def _chroma_container() -> DockerContainer:
    # Generic DockerContainer rather than testcontainers' own chroma module:
    # that module's extra pulls in the `chromadb-client` package, which ships
    # the same `chromadb` import namespace as the full `chromadb` package this
    # project already depends on - the two would overwrite each other's files.
    return DockerContainer("chromadb/chroma").with_exposed_ports(8000)


def _minio_container() -> DockerContainer:
    return (
        DockerContainer("pgsty/minio")
        .with_command("server /data")
        .with_env("MINIO_ROOT_USER", MINIO_USER)
        .with_env("MINIO_ROOT_PASSWORD", MINIO_PASSWORD)
        .with_exposed_ports(9000)
    )


def _base_url(container: DockerContainer, port: int) -> str:
    return f"http://{container.get_container_host_ip()}:{container.get_exposed_port(port)}"


async def _wait_for_http(url: str, timeout: float = 60) -> None:
    """Polls `url` until it answers 200. A container being *started* doesn't
    mean the server inside it is *ready* - Chroma and MinIO both take a few
    seconds to boot after Docker reports them running.
    """
    deadline = time.monotonic() + timeout
    async with AsyncClient() as client:
        while time.monotonic() < deadline:
            try:
                response = await client.get(url, timeout=2)
                if response.status_code == 200:
                    return
            except httpx.HTTPError:
                pass
            await asyncio.sleep(1)
    raise RuntimeError(f"{url} did not become ready within {timeout}s")


@pytest_asyncio.fixture(scope="session", autouse=True)
async def _test_db():
    """Spins up throwaway Mongo, Redis, Chroma and MinIO containers for this
    test session via testcontainers, rather than assuming docker-compose.yaml's
    dev infra is already running - the suite is fully self-contained (no
    manual `docker compose up` step first, locally or in CI, and no risk of
    colliding with dev data). Host ports are picked at random, so this also
    runs fine alongside a dev stack already bound to 8000/9000/27017/6379.
    Each container is destroyed at the end of the session; nothing persists
    between runs. Same images docker-compose.yaml uses, for consistency.
    """
    with (
        MongoDbContainer("mongo:8") as mongo,
        RedisContainer("redis:8") as redis_container,
        _chroma_container() as chroma,
        _minio_container() as minio,
    ):
        settings.mongodb_url = mongo.get_connection_url()
        redis_host = redis_container.get_container_host_ip()
        redis_port = redis_container.get_exposed_port(redis_container.port)
        settings.redis_url = f"redis://{redis_host}:{redis_port}"

        settings.chroma_host = chroma.get_container_host_ip()
        settings.chroma_port = int(chroma.get_exposed_port(8000))
        await _wait_for_http(f"{_base_url(chroma, 8000)}/api/v2/heartbeat")

        settings.s3_endpoint_url = _base_url(minio, 9000)
        settings.s3_access_key = MINIO_USER
        settings.s3_secret_key = MINIO_PASSWORD
        await _wait_for_http(f"{settings.s3_endpoint_url}/minio/health/live")

        await db_module.init_db(document_models=ALL_MODELS)
        await init_storage()
        await init_redis()
        yield
        await db_module.mongodb_client.drop_database(settings.mongodb_db_name)
        await db_module.mongodb_client.close()
        await close_redis()


# Embedding model the test embedding_service loads - a small stand-in for
# production's BAAI/bge-m3. bge-m3 needs 2-4GB of RAM once loaded, and on the
# CI runner (alongside the Mongo/Redis/Chroma/MinIO containers above) that
# got the subprocess OOM-killed. all-MiniLM-L6-v2 is ~90MB and needs ~200MB
# of RAM. Fine for tests: they check that the pipeline works end to end, not
# how good the retrieval is - the one real-embedding ranking assertion
# (test_full_ingest_pipeline_end_to_end's "mitosis" query) is English
# and easy. Its vectors are 384-dim instead of 1024, which is fine since the
# Chroma container starts empty every session.
#
# Only the embedding service subprocess gets this - the app's own
# settings.embedding_model (used by rag/chunker.py for its *tokenizer*, a
# light download) stays bge-m3, so chunk sizes match production.
#
# Override to test against the real model: TEST_EMBEDDING_MODEL=BAAI/bge-m3
TEST_EMBEDDING_MODEL = os.environ.get("TEST_EMBEDDING_MODEL", "sentence-transformers/all-MiniLM-L6-v2")


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


@pytest_asyncio.fixture(scope="session", autouse=True)
async def _embedding_service():
    """Spins up a real embedding_service subprocess for this test session.
    Document-ingest/retrieval tests call embed_documents()/embed_query()
    for real (no mocking - same "test the real thing" philosophy already
    used everywhere else real embedding is exercised), and since
    rag/embedder.py became an HTTP client to this service rather than
    loading the model in-process, something has to actually be listening
    for those calls to succeed.

    A dynamically-picked free port (not .env.example's default 4001) so
    this never collides with a `make embedding-service` you might already
    have running in another terminal for manual testing at the same time -
    same reasoning as testcontainers auto-assigning host ports for the
    Mongo/Redis containers above, just done by hand since this is our own
    code, not a prebuilt image testcontainers can pull and manage.

    Uses the already-running interpreter (sys.executable - the same venv
    pytest itself is running under, via uvicorn directly) rather than
    shelling out through `uv run` again - one less process layer, and
    avoids depending on the `fastapi` CLI's own subprocess-invocation
    behavior when a plain module invocation does the same job.
    """
    port = _free_port()
    # stderr goes to a temp file rather than DEVNULL so that, if the service
    # dies during startup, the failure message below can show *why* (a
    # traceback, a model download error...) instead of just "it exited".
    with tempfile.TemporaryFile() as log_file:
        process = await asyncio.create_subprocess_exec(
            sys.executable,
            "-m",
            "uvicorn",
            "ucenik.embedding_service.main:app",
            "--port",
            str(port),
            stdout=subprocess.DEVNULL,
            stderr=log_file,
            # Env vars beat .env in pydantic-settings, so this wins over
            # whatever EMBEDDING_MODEL a local .env sets.
            env={**os.environ, "EMBEDDING_MODEL": TEST_EMBEDDING_MODEL},
        )
        settings.embedding_service_url = f"http://127.0.0.1:{port}"

        # Generous: covers a first-run model download, and loading the real
        # bge-m3 if TEST_EMBEDDING_MODEL overrides it.
        deadline = time.monotonic() + 60
        try:
            async with AsyncClient() as client:
                while time.monotonic() < deadline:
                    if process.returncode is not None:
                        raise RuntimeError(_describe_early_exit(process.returncode, log_file))
                    try:
                        response = await client.get(f"{settings.embedding_service_url}/health", timeout=2)
                        if response.status_code == 200 and response.json().get("model_loaded"):
                            break
                    except httpx.HTTPError:
                        pass
                    await asyncio.sleep(1)
                else:
                    raise RuntimeError("embedding_service did not become ready within the timeout")

            yield
        finally:
            # Only signal a process that's still running - terminate() on one
            # that already exited raises ProcessLookupError, which would replace
            # the real startup error above in pytest's output.
            if process.returncode is None:
                process.terminate()
                try:
                    await asyncio.wait_for(process.wait(), timeout=10)
                except TimeoutError:
                    process.kill()


def _describe_early_exit(returncode: int, log_file) -> str:
    """Builds the error message for an embedding_service that died before
    becoming ready: the exit reason plus the tail of its stderr.

    A negative returncode means the process was killed by that signal
    (asyncio's convention): -9 is SIGKILL, which during model loading almost
    always means the kernel OOM killer - the machine ran out of RAM.
    """
    if returncode < 0:
        sig = signal.Signals(-returncode).name
        reason = f"was killed by {sig}"
        if sig == "SIGKILL":
            reason += " (most likely the OOM killer - not enough free RAM to load the model)"
    else:
        reason = f"exited with code {returncode}"

    log_file.seek(0)
    tail = log_file.read().decode(errors="replace")[-3000:].strip()
    return f"embedding_service subprocess {reason} before becoming ready.\n--- stderr tail ---\n{tail or '(empty)'}"


@pytest_asyncio.fixture(autouse=True)
async def _clean_collections():
    yield
    for model in ALL_MODELS:
        await model.find_all().delete()


@pytest_asyncio.fixture
async def client():
    from ucenik.main import app

    transport = ASGITransport(app=app)
    async with AsyncClient(transport=transport, base_url="http://test") as c:
        yield c


@pytest_asyncio.fixture
async def make_user():
    """Factory fixture: create a User with a known plaintext password, return (user, password)."""

    async def _make(email: str, role: UserRole, password: str = "password123", full_name: str = "Test User") -> User:
        user = User(email=email, password_hash=hash_password(password), full_name=full_name, role=role)
        await user.insert()
        return user

    return _make


async def login(client: AsyncClient, email: str, password: str) -> dict:
    response = await client.post("/auth/login", json={"email": email, "password": password})
    assert response.status_code == 200, response.text
    return response.json()


def auth_headers(tokens: dict) -> dict:
    return {"Authorization": f"Bearer {tokens['access_token']}"}


def fake_completion(content: str, total_tokens: int = 42) -> CompletionResult:
    """Builds a CompletionResult for mocking ucenik.rag.contextualizer.complete -
    llm/proxy_client.complete() returns this, not a plain string.
    """
    return CompletionResult(
        content=content,
        prompt_tokens=total_tokens - 10,
        completion_tokens=10,
        total_tokens=total_tokens,
        model="test-model",
    )


def fake_stream_completion(tokens: list[str], total_tokens: int = 42) -> StreamedCompletion:
    """Builds a StreamedCompletion for mocking ucenik.rag.generator.stream_complete -
    llm/proxy_client.stream_complete() returns this: async-iterating yields
    `tokens` in order, then `.usage` is populated, same shape the real thing
    exposes once its stream is exhausted.
    """
    result = StreamedCompletion(model="test-model")

    async def _agen():
        for token in tokens:
            yield token
        result.usage = UsageInfo(prompt_tokens=total_tokens - 10, completion_tokens=10, total_tokens=total_tokens)

    result._agen = _agen()
    return result
