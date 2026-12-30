import json, sys
from pathlib import Path
from mlx_lm.models.llama import Model, ModelArgs
from mlx.utils import tree_flatten
import mlx.core as mx
import mlx.nn as nn
from tokenizers import Tokenizer, models, pre_tokenizers
from transformers import PreTrainedTokenizerFast

config = dict(model_type="llama", hidden_size=64, num_hidden_layers=1,
              intermediate_size=128, num_attention_heads=4, rms_norm_eps=1e-5,
              vocab_size=4, max_position_embeddings=128, eos_token_id=3)
mx.random.seed(2)
model = Model(ModelArgs.from_dict(config))
tok = Tokenizer(models.WordLevel({"hello":0,"user":1,"assistant":2,"[EOS]":3},unk_token="hello"))
tok.pre_tokenizer = pre_tokenizers.Whitespace()
fast = PreTrainedTokenizerFast(tokenizer_object=tok, eos_token="[EOS]")
fast.chat_template = "{% for m in messages %}{{ m.role + ' ' + m.content + ' ' }}{% endfor %}assistant"
for kind in ["plain", "quantized"]:
    path = Path(sys.argv[1]) / kind
    path.mkdir(parents=True, exist_ok=True)
    fast.save_pretrained(path)
    if kind == "quantized":
        config["quantization"] = dict(group_size=64, bits=4)
        nn.quantize(model, **config["quantization"])
    (path / "config.json").write_text(json.dumps(config))
    mx.save_safetensors(str(path / "model.safetensors"), dict(tree_flatten(model.parameters())))
