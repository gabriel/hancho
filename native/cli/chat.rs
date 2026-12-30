use crate::{
    client::Client,
    output::{Output, Progress, terminal},
    transcript::{Save, Transcript},
};
use anyhow::{Context, Result, bail, ensure};
use fritz_gguf::catalog::ChatCatalog;
use hancho::{ChatOptions, Message, Reply, Role, Session};
use rustyline::{DefaultEditor, error::ReadlineError};
use serde_json::{Value, json};
use std::{
    fs::File,
    io::{self, IsTerminal, Read, Write},
    path::{Path, PathBuf},
    sync::Mutex,
};

const MAX_PROMPT: usize = 2_000_000;

#[derive(clap::Args)]
pub struct Prompt {
    /// Prompt text. With piped input, this precedes the input
    text: Vec<String>,
    /// Append UTF-8 content from this file, or - for stdin
    #[arg(short, long)]
    file: Option<PathBuf>,
    /// Instructions for the model at the start of the conversation
    #[arg(short, long)]
    system: Option<String>,
    /// Maximum number of generated tokens (1–32768)
    #[arg(long, value_parser = clap::value_parser!(u16).range(1..=32768))]
    max_tokens: Option<u16>,
    /// Reasoning level (see 'hancho show'). The Local API supports 'none'
    #[arg(long)]
    pub effort: Option<String>,
    /// Save and resume this conversation in a private plaintext JSON file
    #[arg(long, value_name = "FILE")]
    session: Option<PathBuf>,
    /// Read one prompt per line, even from a pipe. Type /help for commands
    #[arg(short, long, conflicts_with = "file")]
    interactive: bool,
    /// Wait for the complete answer before printing
    #[arg(long)]
    no_stream: bool,
    /// Print timing and token counts to stderr
    #[arg(long)]
    stats: bool,
}

pub enum Backend {
    Local { dir: PathBuf, session: Box<Session> },
    Api(Client),
}

impl Backend {
    pub fn local(dir: PathBuf, pins: ChatCatalog) -> Self {
        Self::Local {
            dir,
            session: Box::new(Session::with_catalog(pins)),
        }
    }

    async fn reply(&mut self, chat: &Transcript, args: &Prompt, out: Output) -> Result<Reply> {
        let stream = !out.json && !args.no_stream;
        let options = ChatOptions {
            effort: args.effort.as_deref(),
            max_tokens: args.max_tokens.map(usize::from),
            system: chat.system.as_deref(),
            ..Default::default()
        };
        let delta = |text: &str| -> Result<()> {
            let mut stdout = io::stdout().lock();
            if stdout.is_terminal() {
                write!(stdout, "{}", terminal(text))?;
            } else {
                stdout.write_all(text.as_bytes())?;
            }
            stdout.flush()?;
            Ok(())
        };
        match self {
            Self::Api(client) => {
                client
                    .reply(&chat.model, &chat.messages, options, stream, delta)
                    .await
            }
            Self::Local { dir, session } => {
                let progress = Progress::new(out);
                // The shared native callback is infallible. Drop inference as
                // soon as a downstream reader closes its end of a pipe.
                let (tx, rx) = tokio::sync::oneshot::channel();
                let sender = Mutex::new(Some(tx));
                let emit = |event: Value| {
                    progress.event(&event);
                    if stream
                        && event["type"] == "delta"
                        && let Some(text) = event["text"].as_str()
                        && let Err(err) = delta(text)
                        && let Some(tx) = sender.lock().unwrap().take()
                    {
                        let _ = tx.send(err);
                    }
                };
                tokio::select! {
                    biased;
                    err = rx => Err(err?),
                    result = session.chat(dir, &chat.model, &chat.messages, options, &emit) => result,
                }
            }
        }
    }
}

fn read_text(input: impl Read) -> Result<String> {
    let mut text = String::new();
    input
        .take(MAX_PROMPT as u64 + 1)
        .read_to_string(&mut text)
        .context("Expected UTF-8 text.")?;
    ensure!(text.len() <= MAX_PROMPT, "Input exceeds 2,000,000 bytes.");
    Ok(text)
}

fn prompt(args: &Prompt) -> Result<Option<String>> {
    let mut text = args.text.join(" ");
    if args.interactive && text.is_empty() {
        return Ok(None);
    }
    let input = match args.file.as_deref() {
        Some(path) if path != Path::new("-") => read_text(
            File::open(path).with_context(|| format!("Could not open {}", path.display()))?,
        )?,
        Some(_) => read_text(io::stdin().lock())?,
        None if !args.interactive && !io::stdin().is_terminal() => read_text(io::stdin().lock())?,
        None if args.text.is_empty() => return Ok(None),
        None => String::new(),
    };
    if !input.is_empty() {
        if !text.is_empty() {
            text.push_str("\n\n");
        }
        text.push_str(&input);
    }
    ensure!(
        !text.trim().is_empty(),
        "Provide a nonempty prompt, a file or piped text."
    );
    Ok(Some(text))
}

fn report(reply: &Reply) {
    let timing = reply.timing;
    let cached = reply
        .usage
        .cached_input_tokens
        .map_or_else(String::new, |n| format!(" ({n} cached)"));
    let first = timing
        .first_text
        .map_or_else(String::new, |t| format!(", first text {:.0} ms", t * 1000.));
    let speed = reply.usage.output_tokens as f64 / timing.elapsed.max(1e-6);
    eprintln!(
        "{} input tokens{cached}, {} output tokens, {:.2} s{first}, {speed:.1} tokens/s",
        reply.usage.input_tokens, reply.usage.output_tokens, timing.elapsed
    );
}

struct Conversation {
    backend: Backend,
    chat: Transcript,
    save: Option<Save>,
    args: Prompt,
    out: Output,
}

impl Conversation {
    async fn send(&mut self, text: String) -> Result<()> {
        ensure!(!text.trim().is_empty(), "The prompt is empty.");
        self.chat.messages.push(Message {
            role: Role::User,
            content: text,
        });
        let result = tokio::select! {
            biased;
            _ = tokio::signal::ctrl_c() => Err(io::Error::new(io::ErrorKind::Interrupted, "Cancelled.").into()),
            result = self.backend.reply(&self.chat, &self.args, self.out) => result,
        };
        let reply = match result {
            Ok(reply) => reply,
            Err(err) => {
                self.chat.messages.pop();
                return Err(err);
            }
        };
        if self.out.json {
            let mut value = json!(reply);
            value["model"] = json!(self.chat.model);
            self.out.result(&value, "")?;
        } else {
            let mut stdout = io::stdout().lock();
            if self.args.no_stream {
                if stdout.is_terminal() {
                    write!(stdout, "{}", terminal(&reply.text))?;
                } else {
                    stdout.write_all(reply.text.as_bytes())?;
                }
            }
            if !reply.text.ends_with('\n') {
                writeln!(stdout)?;
            }
            stdout.flush()?;
            if reply.truncated && !self.out.quiet {
                eprintln!(
                    "hancho: Output limit reached. Increase --max-tokens for a longer reply."
                );
            }
        }
        if self.args.stats {
            report(&reply);
        }
        self.chat.messages.push(Message {
            role: Role::Assistant,
            content: reply.text,
        });
        self.chat.save(&mut self.save)
    }

    async fn interactive(mut self) -> Result<()> {
        let tty = io::stdin().is_terminal();
        let mut editor = if tty && io::stdout().is_terminal() && !self.out.json {
            Some(DefaultEditor::new()?)
        } else {
            None
        };
        if tty && !self.out.quiet {
            eprintln!(
                "{} · /help for commands · Ctrl-D to exit",
                terminal(&self.chat.model)
            );
        }
        loop {
            let input = if let Some(editor) = &mut editor {
                match editor.readline("> ") {
                    Ok(line) => {
                        editor.add_history_entry(line.as_str())?;
                        line
                    }
                    Err(ReadlineError::Interrupted) => continue,
                    Err(ReadlineError::Eof) => break,
                    Err(e) => return Err(e.into()),
                }
            } else {
                if tty {
                    eprint!("> ");
                }
                let mut line = String::new();
                if io::stdin().read_line(&mut line)? == 0 {
                    break;
                }
                line.trim_end_matches(['\r', '\n']).to_owned()
            };
            match input.trim() {
                "" => continue,
                "/exit" | "/quit" | "/bye" => break,
                "/help" => {
                    eprintln!(
                        "/clear  Start over with the same instructions\n/undo   Remove the last exchange\n/stats  Toggle token and timing output\n/exit   End the conversation"
                    );
                    continue;
                }
                "/clear" | "/undo" => {
                    let keep = if input.trim() == "/clear" {
                        0
                    } else {
                        self.chat.messages.len().saturating_sub(2)
                    };
                    self.chat.messages.truncate(keep);
                    self.chat.save(&mut self.save)?;
                    if tty {
                        eprintln!("{} exchanges in context.", keep / 2);
                    }
                    continue;
                }
                "/stats" => {
                    self.args.stats = !self.args.stats;
                    eprintln!("Statistics {}", if self.args.stats { "on" } else { "off" });
                    continue;
                }
                _ => {}
            }
            if let Err(error) = self.send(input).await {
                if !tty
                    || error
                        .downcast_ref::<io::Error>()
                        .is_some_and(|e| e.kind() == io::ErrorKind::BrokenPipe)
                {
                    return Err(error);
                }
                eprintln!("\nhancho: {error}");
            }
        }
        Ok(())
    }
}

pub async fn run(backend: Backend, id: String, mut args: Prompt, out: Output) -> Result<()> {
    if args.system.as_ref().is_some_and(|s| s.trim().is_empty()) {
        bail!("Provide nonempty system instructions.");
    }
    let initial = prompt(&args)?;
    let (chat, save) = Transcript::open(id, args.system.take(), args.session.take())?;
    let mut conversation = Conversation {
        backend,
        chat,
        save,
        args,
        out,
    };
    if let Some(text) = initial {
        conversation.send(text).await?;
        if !conversation.args.interactive {
            return Ok(());
        }
    }
    conversation.interactive().await
}
