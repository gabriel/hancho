"""Private line-delimited protocol for one resident, local MLX-LM model."""
import json
import sys

output = sys.stdout
sys.stdout = sys.stderr


def send(**event):
    print(json.dumps(event), file=output, flush=True)


def main():
    import mlx.core as mx
    from mlx_lm import load, stream_generate

    path, context, size = sys.argv[1:]
    metal = mx.device_info()["max_recommended_working_set_size"]
    if int(size) >= metal - max(4 << 30, metal // 4):
        raise ValueError("These weights exceed the Metal budget. Choose a smaller model.")
    model, tokenizer = load(
        path,
        trust_remote_code=False,
        tokenizer_config={"trust_remote_code": False, "local_files_only": True},
    )
    if not tokenizer.has_chat_template:
        raise ValueError("The tokenizer needs a chat template.")
    send(ready=True)
    for line in sys.stdin:
        request = json.loads(line)
        tokens = tokenizer.apply_chat_template(
            request["messages"], tokenize=True, add_generation_prompt=True,
            enable_thinking=False,
        )
        limit = request["limit"]
        required = len(tokens) + limit
        if required > int(context):
            send(required=required)
            continue
        for part in stream_generate(model, tokenizer, prompt=tokens, max_tokens=limit):
            if part.text:
                send(text=part.text)
        send(input_tokens=part.prompt_tokens, output_tokens=part.generation_tokens,
             cached_input_tokens=0, truncated=part.finish_reason == "length")


try:
    main()
except Exception as error:
    send(error=str(error)[:1000] or type(error).__name__)
