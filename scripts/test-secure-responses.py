import argparse
import shutil
import subprocess
from uuid import uuid4

from openai import AuthenticationError, NotFoundError, OpenAI


def main() -> None:
    args = argparse.ArgumentParser()
    args.add_argument("base_url")
    args.add_argument("application_id")
    args.add_argument("--model", default="gpt-5.6-sol")
    options = args.parse_args()
    az = shutil.which("az")
    if not az:
        raise RuntimeError("Azure CLI is required.")
    token = subprocess.check_output([
        az, "account", "get-access-token", "--scope", f"api://{options.application_id}/Memory.Access",
        "--query", "accessToken", "--output", "tsv", "--only-show-errors",
    ], text=True).strip()
    client = OpenAI(
        base_url=options.base_url,
        api_key=token,
        max_retries=0,
    )
    anonymous = OpenAI(base_url=options.base_url, api_key="invalid", max_retries=0)
    try:
        anonymous.responses.create(model=options.model, input="test")
    except AuthenticationError:
        pass
    else:
        raise AssertionError("APIM accepted an invalid token.")

    secret = uuid4().hex[:12]
    first = client.responses.create(
        model=options.model, input=f"確認用の合言葉は {secret} です。了解とだけ答えてください。"
    )
    assert first.id.startswith("resp_") and first.usage is not None
    assert first.store is True
    for question in ("さっきの合言葉をそのまま教えて。", "合言葉をもう一度、そのまま書いて。"):
        reply = client.responses.create(
            model=options.model, input=question, previous_response_id=first.id, store=True
        )
        assert reply.id != first.id and reply.previous_response_id == first.id
        assert reply.store is True
        assert secret in reply.output_text, "Saved context was not reused."

    trace_id = uuid4().hex
    trace_word = uuid4().hex[:12]
    def traced(text, trace=trace_id):
        return client.responses.create(
            model=options.model, input=text,
            extra_headers={"traceparent": f"00-{trace}-{uuid4().hex[:16]}-01"},
        )

    start = traced(f"この会話の合言葉は {trace_word} です。了解とだけ答えてください。")
    follow = traced("合言葉をそのまま教えて。")
    end = traced("合言葉をもう一度、そのまま書いて。")
    assert start.previous_response_id is None
    assert follow.previous_response_id == start.id and trace_word in follow.output_text
    assert end.previous_response_id == follow.id and trace_word in end.output_text
    assert traced("こんにちは", uuid4().hex).previous_response_id is None

    unstored = client.responses.create(model=options.model, input="こんにちは", store=False)
    assert unstored.store is False
    try:
        client.responses.create(model=options.model, input="続けて", previous_response_id=unstored.id)
    except NotFoundError as error:
        assert error.code == "previous_response_not_found"
    else:
        raise AssertionError("An unstored response was available as saved history.")
    print("Secure Responses passed: standard SDK, branching history, traceparent-linked three turns, and store=true/false.")


if __name__ == "__main__":
    main()
