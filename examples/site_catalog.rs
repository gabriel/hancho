//! Pass the exact in-process model selection to the website build.
use fritz_gguf::catalog::CHAT_MODELS;

fn main() {
    println!("{}", CHAT_MODELS.to_str().expect("UTF-8 chat catalog"));
}
