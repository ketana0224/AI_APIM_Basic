import json
import unittest
from types import SimpleNamespace
from unittest.mock import patch

import azure.functions as func
from cryptography.exceptions import InvalidTag

import function_app as memory


KEY_ID = "https://example.vault.azure.net/keys/kek/" + "a" * 32
OWNER = "test-owner"
APP = "test-app"
C_ID = "1" * 32


class SecureMemoryTests(unittest.TestCase):
    def test_trace_commit_updates_head_and_records_trace_id_atomically(self):
        trace_id = "a" * 32
        req = func.HttpRequest(
            method="POST", url="/api/responses/commit",
            headers={"x-memory-traceparent": f"00-{trace_id}-{'b' * 16}-01"},
            body=memory.json_bytes({
                "input": [{"role": "user", "content": "続けて"}],
                "response": {"id": "resp_latest", "output": []},
                "traceEtag": "previous-etag",
            }),
        )
        with (
            patch.object(memory, "auth_context", return_value=(OWNER, APP)),
            patch.object(memory, "encrypt", return_value={"ciphertext": "encrypted"}),
            patch.object(memory, "container") as storage,
        ):
            self.assertEqual(memory.commit_response(req).status_code, 201)
        storage.return_value.execute_item_batch.assert_called_once_with([
            ("replace", (f"trace_{trace_id}", {
                "id": f"trace_{trace_id}", "owner": f"responses:{OWNER}", "appId": APP,
                "traceId": trace_id, "responseId": "resp_latest",
            }), {"if_match_etag": "previous-etag"}),
            ("create", ({"ciphertext": "encrypted", "traceId": trace_id},)),
        ], partition_key=f"responses:{OWNER}")

    def test_search_reads_only_caller_partition_and_matches_visible_input_or_output(self):
        req = func.HttpRequest(method="POST", url="/api/history/search",
                               body=memory.json_bytes({"query": "KYOTO", "continuation": "cursor"}))
        page = [{"id": "a" * 32, "_ts": 123}, {"id": "b" * 32, "_ts": 124}]
        with (
            patch.object(memory, "auth_context", return_value=(OWNER, APP)),
            patch.object(memory, "container") as storage,
            patch.object(memory, "decrypt", side_effect=[
                [{"role": "assistant", "content": "Kyoto station"}],
                [{"role": "developer", "content": "Kyoto"}],
            ]),
        ):
            query = storage.return_value.query_items
            pages = query.return_value.by_page.return_value
            pages.__next__.return_value = iter(page)
            pages.continuation_token = "next"
            result = json.loads(memory.search_history(req).get_body())
        self.assertEqual(query.call_args.kwargs["partition_key"], f"responses:{OWNER}")
        query.return_value.by_page.assert_called_once_with(continuation_token="cursor")
        self.assertEqual(result, {"items": [{
            "historyId": "saved_" + "a" * 32, "preview": "Kyoto station", "messageCount": 1, "savedAt": 123,
        }], "continuation": "next"})

    def test_history_returns_only_user_and_assistant_messages_in_order(self):
        response_id = "resp_saved"
        req = func.HttpRequest(method="GET", url="/api/responses/resp_saved/history", body=b"",
                               route_params={"responseId": response_id})
        messages = [
            {"role": "developer", "content": "Not for the display"},
            {"role": "user", "content": "質問"},
            {"role": "assistant", "content": "回答"},
            {"role": "user", "content": "次の質問"},
        ]
        with (
            patch.object(memory, "auth_context", return_value=(OWNER, APP)),
            patch.object(memory, "load", return_value=messages) as load,
        ):
            reply = memory.response_history(req)
        load.assert_called_once_with(f"responses:{OWNER}", APP, memory.response_document_id(response_id))
        self.assertEqual(json.loads(reply.get_body()), {"responseId": response_id, "messages": messages[1:]})

    def test_history_rejects_invalid_and_unknown_response_ids(self):
        for response_id, expected in (("invalid", 400), ("resp_unknown", 404)):
            with (
                self.subTest(response_id=response_id),
                patch.object(memory, "auth_context", return_value=(OWNER, APP)),
                patch.object(memory, "load", side_effect=memory.RequestError(404, "conversation_not_found")) as load,
            ):
                req = func.HttpRequest(method="GET", url="/api/responses/history", body=b"",
                                       route_params={"responseId": response_id})
                self.assertEqual(memory.response_history(req).status_code, expected)
                if expected == 400:
                    load.assert_not_called()

    def test_prepare_loads_history_and_enables_upstream_storage_by_default(self):
        previous = "resp_prior"
        req = func.HttpRequest(method="POST", url="/api/responses", body=memory.json_bytes({
            "model": "pilot", "input": "続けて", "previous_response_id": previous,
        }))
        original = [{"role": "user", "content": "最初の質問"}]
        with (
            patch.dict(memory.os.environ, MEMORY_MODEL="pilot"),
            patch.object(memory, "auth_context", return_value=(OWNER, APP)),
            patch.object(memory, "load", return_value=original) as load,
        ):
            reply = json.loads(memory.prepare_responses(req).get_body())
        new_messages = [*original, {"role": "user", "content": "続けて"}]
        load.assert_called_once_with(f"responses:{OWNER}", APP, memory.response_document_id(previous))
        self.assertEqual(reply["backend"], {"model": "pilot", "input": new_messages, "store": True, "stream": False})
        self.assertIs(reply["store"], True)
        self.assertEqual(reply["previous_response_id"], previous)

    def test_prepare_honors_explicit_storage_choice_for_both_stores(self):
        for store in (True, False):
            with (
                self.subTest(store=store),
                patch.dict(memory.os.environ, MEMORY_MODEL="pilot"),
                patch.object(memory, "auth_context", return_value=(OWNER, APP)),
                patch.object(memory, "container") as storage,
            ):
                req = func.HttpRequest(method="POST", url="/api/responses", body=memory.json_bytes({
                    "model": "pilot", "input": "test", "store": store,
                }))
                reply = json.loads(memory.prepare_responses(req).get_body())
                self.assertIs(reply["backend"]["store"], store)
                self.assertIs(reply["store"], store)
                storage.assert_not_called()

    def test_commit_saves_encrypted_history_under_the_model_response_id(self):
        new_messages = [{"role": "user", "content": "続けて"}]
        req = func.HttpRequest(method="POST", url="/api/responses/commit", body=memory.json_bytes({
            "input": new_messages,
            "response": {
                "id": "resp_latest",
                "output": [{"type": "message", "content": [{"type": "output_text", "text": "回答"}]}],
            },
        }))
        with (
            patch.object(memory, "auth_context", return_value=(OWNER, APP)),
            patch.object(memory, "encrypt", return_value={"encrypted": True}) as encrypt,
            patch.object(memory, "container") as storage,
        ):
            reply = memory.commit_responses(req)
        encrypt.assert_called_once_with(
            f"responses:{OWNER}", APP, memory.response_document_id("resp_latest"),
            [*new_messages, {"role": "assistant", "content": "回答"}],
        )
        storage.return_value.create_item.assert_called_once_with({"encrypted": True})
        self.assertEqual(reply.status_code, 201)

    def test_standard_response_with_store_false_does_not_write(self):
        req = func.HttpRequest(method="POST", url="/api/responses", body=memory.json_bytes({
            "model": "pilot", "input": "test", "store": False,
        }))
        with (
            patch.dict(memory.os.environ, MEMORY_MODEL="pilot"),
            patch.object(memory, "auth_context", return_value=(OWNER, APP)),
            patch.object(memory, "container") as storage,
        ):
            reply = memory.prepare_responses(req)
        result = json.loads(reply.get_body())
        self.assertIs(result["store"], False)
        self.assertIs(result["backend"]["store"], False)
        storage.assert_not_called()

    def test_encrypted_document_cannot_be_read_in_another_partition_or_app(self):
        wrapper = SimpleNamespace(
            wrap_key=lambda _, key: SimpleNamespace(encrypted_key=key[::-1]),
            unwrap_key=lambda _, wrapped: SimpleNamespace(key=wrapped[::-1]),
        )
        turns = [{"input": "昼食は何時？", "output": "正午です。"}]
        with patch.dict(memory.os.environ, MEMORY_KEY_ID=KEY_ID), patch.object(memory, "crypto", return_value=wrapper):
            document = memory.encrypt(OWNER, APP, C_ID, turns)
            self.assertNotIn(turns[0]["input"], json.dumps(document, ensure_ascii=False))
            self.assertEqual(memory.decrypt(OWNER, APP, document), turns)
            with self.assertRaises(InvalidTag):
                memory.decrypt("other-owner", APP, document)
            with self.assertRaises(InvalidTag):
                memory.decrypt(OWNER, "other-app", document)
            with self.assertRaises(InvalidTag):
                memory.decrypt(OWNER, APP, dict(document, ciphertext=memory.encode(b"x" * 32)))

    def test_missing_caller_is_rejected_for_both_operations(self):
        req = func.HttpRequest(method="POST", url="/api/responses/commit", body=b"{}")
        with patch.object(memory, "container") as storage:
            self.assertEqual(memory.prepare_response(req).status_code, 403)
            self.assertEqual(memory.commit_response(req).status_code, 403)
        storage.assert_not_called()
