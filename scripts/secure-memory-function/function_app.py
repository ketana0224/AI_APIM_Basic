import base64
import binascii
import hashlib
import json
import logging
import os
import re
from functools import lru_cache

import azure.functions as func
from azure.core.exceptions import AzureError
from azure.cosmos import CosmosClient, exceptions
from azure.identity import ManagedIdentityCredential
from azure.keyvault.keys.crypto import CryptographyClient, KeyWrapAlgorithm
from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import AESGCM


app = func.FunctionApp(http_auth_level=func.AuthLevel.FUNCTION)
IDENTIFIER = re.compile(r"[0-9a-f]{32}")
RESPONSE_ID = re.compile(r"resp_[A-Za-z0-9_-]{1,250}")
TRACEPARENT = re.compile(r"00-([0-9a-f]{32})-([0-9a-f]{16})-[0-9a-f]{2}")
PRINCIPAL = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}")
MAX_TURNS = 100
MAX_PROMPT = 16000
MAX_TRANSCRIPT = 128000
SEARCH_PAGE_SIZE = 8


class RequestError(Exception):
    def __init__(self, status: int, code: str):
        super().__init__(code)
        self.status = status
        self.code = code


@lru_cache(maxsize=1)
def credential():
    return ManagedIdentityCredential()


@lru_cache(maxsize=1)
def container():
    account = CosmosClient(os.environ["COSMOS_ENDPOINT"], credential=credential())
    return account.get_database_client("llm-audit").get_container_client("secure-conversations")


@lru_cache(maxsize=16)
def crypto(key_id: str):
    return CryptographyClient(key_id, credential())


def json_bytes(value) -> bytes:
    return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode("utf-8")


def encode(value: bytes) -> str:
    return base64.b64encode(value).decode("ascii")


def decode(value: str) -> bytes:
    return base64.b64decode(value, validate=True)


def associated_data(owner: str, app_id: str, conversation_id: str) -> bytes:
    return json_bytes(["secure-conversation-v1", owner, app_id, conversation_id])


def encrypt(owner: str, app_id: str, conversation_id: str, turns: list) -> dict:
    plaintext = json_bytes(turns)
    if len(plaintext) > MAX_TRANSCRIPT:
        raise RequestError(413, "transcript_too_large")
    key_id = os.environ["MEMORY_KEY_ID"]
    dek = AESGCM.generate_key(bit_length=256)
    nonce = os.urandom(12)
    ciphertext = AESGCM(dek).encrypt(nonce, plaintext, associated_data(owner, app_id, conversation_id))
    wrapped = crypto(key_id).wrap_key(KeyWrapAlgorithm.rsa_oaep_256, dek)
    return {
        "id": conversation_id,
        "owner": owner,
        "appId": app_id,
        "version": 1,
        "keyId": key_id,
        "wrappedKey": encode(wrapped.encrypted_key),
        "nonce": encode(nonce),
        "ciphertext": encode(ciphertext),
    }


def decrypt(owner: str, app_id: str, document: dict) -> list:
    key_id = document["keyId"]
    prefix = os.environ["MEMORY_KEY_ID"].rsplit("/", 1)[0] + "/"
    if document["version"] != 1 or not key_id.startswith(prefix) or not IDENTIFIER.fullmatch(key_id[len(prefix):]):
        raise ValueError("Invalid encrypted document metadata.")
    dek = crypto(key_id).unwrap_key(KeyWrapAlgorithm.rsa_oaep_256, decode(document["wrappedKey"])).key
    plaintext = AESGCM(dek).decrypt(
        decode(document["nonce"]), decode(document["ciphertext"]), associated_data(owner, app_id, document["id"])
    )
    return json.loads(plaintext)


def auth_context(req: func.HttpRequest) -> tuple[str, str]:
    tenant = req.headers.get("x-memory-tenant", "")
    caller = req.headers.get("x-memory-user", "")
    app_id = req.headers.get("x-memory-app", "")
    if not all(PRINCIPAL.fullmatch(value) for value in (tenant, caller, app_id)):
        raise RequestError(403, "invalid_caller")
    return f"{tenant}:{caller}:{app_id}", app_id


def load(owner: str, app_id: str, document_id: str) -> list:
    try:
        document = container().read_item(item=document_id, partition_key=owner)
    except exceptions.CosmosResourceNotFoundError as error:
        raise RequestError(404, "conversation_not_found") from error
    if document["appId"] != app_id:
        raise RequestError(404, "conversation_not_found")
    return decrypt(owner, app_id, document)


def output_text(result: dict) -> str:
    return "".join(
        block["text"]
        for item in result["output"] if item["type"] == "message"
        for block in item["content"] if block["type"] == "output_text"
    )


def response(payload: dict, status: int = 200) -> func.HttpResponse:
    return func.HttpResponse(
        body=json_bytes(payload), status_code=status, mimetype="application/json",
        headers={"Cache-Control": "no-store"},
    )


def sdk_messages(value) -> list[dict]:
    if isinstance(value, str):
        value = [{"role": "user", "content": value}]
    if not isinstance(value, list) or not value or len(value) > MAX_TURNS:
        raise RequestError(400, "invalid_input")
    messages = []
    for message in value:
        if (not isinstance(message, dict) or message.keys() - {"role", "content", "type"}
                or message.get("type", "message") != "message"
                or message.get("role") not in ("user", "assistant", "system", "developer")):
            raise RequestError(400, "unsupported_input_item")
        content = message.get("content")
        if isinstance(content, list) and content and all(
            isinstance(part, dict) and part.keys() == {"type", "text"}
            and part["type"] == "input_text" and isinstance(part["text"], str) for part in content
        ):
            content = "\n".join(part["text"] for part in content)
        if not isinstance(content, str) or not content.strip():
            raise RequestError(400, "invalid_input")
        messages.append({"role": message["role"], "content": content})
    if sum(len(message["content"]) for message in messages) > MAX_PROMPT:
        raise RequestError(413, "input_too_large")
    return messages


def response_document_id(response_id: str) -> str:
    return hashlib.sha256(response_id.encode("ascii")).hexdigest()[:32]


def conversation_trace_id(req: func.HttpRequest) -> str | None:
    value = req.headers.get("x-memory-traceparent", "-")
    if value == "-":
        return None
    match = TRACEPARENT.fullmatch(value)
    if not match or int(match[1], 16) == 0 or int(match[2], 16) == 0:
        raise RequestError(400, "invalid_traceparent")
    return match[1]


def trace_head(owner: str, app_id: str, trace_id: str) -> dict | None:
    try:
        head = container().read_item(item=f"trace_{trace_id}", partition_key=owner)
    except exceptions.CosmosResourceNotFoundError:
        return None
    if head["appId"] != app_id:
        raise ValueError("Unexpected trace head owner.")
    return head


def prepare_responses(req: func.HttpRequest) -> func.HttpResponse:
    owner, app_id = auth_context(req)
    owner = f"responses:{owner}"
    if len(req.get_body()) > MAX_PROMPT * 6 + 4096:
        raise RequestError(413, "request_too_large")
    try:
        body = req.get_json()
    except ValueError as error:
        raise RequestError(400, "invalid_json") from error
    if not isinstance(body, dict) or body.keys() - {
        "model", "input", "previous_response_id", "instructions", "store", "stream"
    }:
        raise RequestError(400, "unsupported_responses_parameters")
    if body.get("model") != os.environ["MEMORY_MODEL"]:
        raise RequestError(400, "unsupported_model")
    if body.get("stream", False) is not False:
        raise RequestError(400, "streaming_not_supported")
    store = body.get("store", True)
    if not isinstance(store, bool):
        raise RequestError(400, "invalid_store")
    instructions = body.get("instructions")
    if instructions is not None and (not isinstance(instructions, str) or len(instructions) > MAX_PROMPT):
        raise RequestError(400, "invalid_instructions")
    messages = sdk_messages(body.get("input"))
    previous = body.get("previous_response_id")
    if previous is not None and (not isinstance(previous, str) or not RESPONSE_ID.fullmatch(previous)):
        raise RequestError(400, "invalid_previous_response_id")
    trace_id = conversation_trace_id(req)
    head = trace_head(owner, app_id, trace_id) if trace_id else None
    if head:
        if previous is not None and previous != head["responseId"]:
            raise RequestError(409, "trace_conversation_changed")
        previous = head["responseId"]
    if previous is not None:
        try:
            history = load(owner, app_id, response_document_id(previous))
        except RequestError as error:
            if error.status != 404:
                raise
            raise RequestError(404, "previous_response_not_found") from error
        messages = history + messages
    if len(messages) >= MAX_TURNS * 2 or len(json_bytes(messages)) > MAX_TRANSCRIPT:
        raise RequestError(413, "transcript_too_large")
    backend = {"model": body["model"], "input": messages, "store": False, "stream": False}
    if instructions is not None:
        backend["instructions"] = instructions
    return response({
        "backend": backend, "store": store, "previous_response_id": previous,
        "traceEtag": head["_etag"] if head else None,
    })


def commit_responses(req: func.HttpRequest) -> func.HttpResponse:
    owner, app_id = auth_context(req)
    owner = f"responses:{owner}"
    payload = req.get_json()
    result = payload["response"]
    if not RESPONSE_ID.fullmatch(result["id"]):
        raise ValueError("Invalid upstream response ID.")
    answer = output_text(result)
    messages = payload["input"]
    history = [*messages, {"role": "assistant", "content": answer}] if answer else messages
    item = encrypt(owner, app_id, response_document_id(result["id"]), history)
    trace_id = conversation_trace_id(req)
    if trace_id is None:
        container().create_item(item)
        return response({}, 201)
    item["traceId"] = trace_id
    head_id = f"trace_{trace_id}"
    head = {"id": head_id, "owner": owner, "appId": app_id, "traceId": trace_id, "responseId": result["id"]}
    etag = payload["traceEtag"]
    update = ("create", (head,)) if etag is None else ("replace", (head_id, head), {"if_match_etag": etag})
    try:
        container().execute_item_batch([update, ("create", (item,))], partition_key=owner)
    except exceptions.CosmosBatchOperationError as error:
        if error.status_code in (409, 412):
            raise RequestError(409, "trace_conversation_changed") from error
        raise
    return response({}, 201)


def read_response_history(req: func.HttpRequest) -> func.HttpResponse:
    owner, app_id = auth_context(req)
    response_id = req.route_params["responseId"]
    if RESPONSE_ID.fullmatch(response_id):
        document_id = response_document_id(response_id)
    elif response_id.startswith("saved_") and IDENTIFIER.fullmatch(response_id[6:]):
        document_id = response_id[6:]
    else:
        raise RequestError(400, "invalid_response_id")
    try:
        history = load(f"responses:{owner}", app_id, document_id)
    except RequestError as error:
        if error.status != 404:
            raise
        raise RequestError(404, "response_not_found") from error
    return response({
        "responseId": response_id,
        "messages": visible_messages(history),
    })


def visible_messages(history: list) -> list[dict]:
    return [
        {"role": message["role"], "content": message["content"]}
        for message in history if message["role"] in ("user", "assistant")
    ]


def search_response_history(req: func.HttpRequest) -> func.HttpResponse:
    owner, app_id = auth_context(req)
    owner = f"responses:{owner}"
    if len(req.get_body()) > 16384:
        raise RequestError(413, "request_too_large")
    try:
        body = req.get_json()
    except ValueError as error:
        raise RequestError(400, "invalid_json") from error
    if not isinstance(body, dict) or body.keys() - {"query", "continuation"}:
        raise RequestError(400, "invalid_search")
    query = body.get("query")
    continuation = body.get("continuation")
    if not isinstance(query, str) or not query.strip() or len(query) > 200:
        raise RequestError(400, "invalid_search")
    if continuation is not None and (not isinstance(continuation, str) or not 1 <= len(continuation) <= 8192):
        raise RequestError(400, "invalid_continuation")
    query = query.strip().casefold()
    pages = container().query_items(
        query="SELECT * FROM c WHERE c.owner = @owner AND c.appId = @app AND IS_DEFINED(c.ciphertext) ORDER BY c._ts DESC",
        parameters=[{"name": "@owner", "value": owner}, {"name": "@app", "value": app_id}],
        partition_key=owner,
        max_item_count=SEARCH_PAGE_SIZE,
    ).by_page(continuation_token=continuation)
    items = []
    try:
        documents = next(pages, ())
        for document in documents:
            messages = visible_messages(decrypt(owner, app_id, document))
            for message in messages:
                text = message["content"]
                if query in text.casefold():
                    items.append({
                        "historyId": f"saved_{document['id']}",
                        "preview": text[:160],
                        "messageCount": len(messages),
                        "savedAt": document["_ts"],
                    })
                    break
    except exceptions.CosmosHttpResponseError as error:
        if continuation is not None and error.status_code == 400:
            raise RequestError(400, "invalid_continuation") from error
        raise
    return response({"items": items, "continuation": pages.continuation_token})


def handle_responses(req, operation) -> func.HttpResponse:
    try:
        return operation(req)
    except RequestError as error:
        return response({"error": {"message": error.code, "type": "invalid_request_error", "code": error.code}}, error.status)
    except (AzureError, InvalidTag, binascii.Error, KeyError, TypeError, ValueError) as error:
        logging.error("Secure Responses storage failed: %s", type(error).__name__)
        return response({"error": {"message": "Secure storage unavailable.", "type": "server_error", "code": "secure_memory_unavailable"}}, 503)


@app.route(route="responses/prepare", methods=["POST"])
def prepare_response(req: func.HttpRequest) -> func.HttpResponse:
    return handle_responses(req, prepare_responses)


@app.route(route="responses/commit", methods=["POST"])
def commit_response(req: func.HttpRequest) -> func.HttpResponse:
    return handle_responses(req, commit_responses)


@app.route(route="responses/{responseId}/history", methods=["GET"])
def response_history(req: func.HttpRequest) -> func.HttpResponse:
    return handle_responses(req, read_response_history)


@app.route(route="history/search", methods=["POST"])
def search_history(req: func.HttpRequest) -> func.HttpResponse:
    return handle_responses(req, search_response_history)
