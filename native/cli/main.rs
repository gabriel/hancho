//! Terminal frontend for the same catalog, session and API as Hancho.app.
mod bench;
mod catalog;
mod chat;
mod client;
mod discovery;
mod models;
mod output;
mod storage;
mod transcript;

use anyhow::{Context, Result, ensure};
use clap::{Args, CommandFactory, Parser, Subcommand};
use serde_json::json;
use std::{
    env, fs,
    io::{self, Read, Write},
    num::NonZeroU32,
    os::unix::process::CommandExt,
    path::{Path, PathBuf},
    process::{Command, ExitCode},
};
use tokio::signal::unix::{SignalKind, signal};

use catalog::Catalog;
use output::{Output, Progress};

#[derive(Parser)]
#[command(
    name = "hancho",
    version,
    about = "Find, run and serve local GGUF, Safetensors and MLX models on your Mac.",
    after_help = "\
Examples:
  hancho search --recommended --limit 5
  hancho search qwen --limit 5
  hancho pull qwen3.5-2b-q4_k_m
  hancho run qwen3.5-2b-q4_k_m \"Write a haiku\"
  hancho run ./model.gguf
  hancho run ./mlx-model
  cat notes.txt | hancho chat \"Summarize these notes\"

Run and chat start an interactive conversation when given no prompt on a terminal.
Chat and status use HANCHO_API_KEY from Hancho → Settings → Local API."
)]
struct Cli {
    #[command(subcommand)]
    command: Action,

    /// Override the app’s model folder (default ~/Models)
    #[arg(long, env = "HANCHO_MODELS_DIR", global = true, value_name = "DIR")]
    models_dir: Option<PathBuf>,

    #[command(flatten)]
    output: Output,
}

#[derive(Subcommand)]
enum Action {
    #[command(flatten)]
    Local(LocalAction),
    /// List downloadable single-file GGUFs from a public Hugging Face repository
    Lookup { repository: String },
    /// Download and verify a GGUF from a public Hugging Face repository
    Import {
        repository: String,
        /// Exact path from 'hancho lookup'
        file: String,
        /// Pin a 40-character commit ID (default: resolve the current revision)
        #[arg(long)]
        revision: Option<String>,
    },
    /// Check for a newer signed model catalog
    Update,
    /// Chat with the model already loaded in Hancho or 'hancho serve'
    #[command(visible_alias = "ask")]
    Chat {
        /// Require the running model to match this ID
        #[arg(short, long)]
        model: Option<String>,
        #[command(flatten)]
        connection: Connection,
        #[command(flatten)]
        prompt: chat::Prompt,
    },
    /// Show the model and context currently loaded in the Local API
    #[command(visible_alias = "ps")]
    Status(Connection),
    /// Generate a fresh bearer key for 'hancho serve' (does not register an app key)
    Keygen,
    /// Sample unified memory once per second with the bundled hancho-memory helper
    Memory {
        #[arg(default_value = "1")]
        samples: NonZeroU32,
    },
    /// Print shell completions to standard output
    Completions { shell: clap_complete::Shell },
}

/// Only these commands read the installed catalog and model folder.
#[derive(Subcommand)]
enum LocalAction {
    /// List installed models, GGUF files and MLX folders in the model folder
    #[command(visible_aliases = ["ls", "models"])]
    List {
        /// Include catalog entries that are not installed, even archived variants
        #[arg(short, long)]
        all: bool,
    },
    /// Search the offline catalog by name, family, repository, ID or quantization
    Search(models::Search),
    /// Show details for a catalog ID or inspect a GGUF or Safetensors model
    #[command(visible_alias = "inspect")]
    Show { model: String },
    /// Download or resume a catalog model and check its SHA-256
    #[command(visible_alias = "download")]
    Pull { model: String },
    /// Check the size and SHA-256 of installed weights, including every shard
    Verify { model: String },
    /// Remove installed weights by catalog ID or verified Hugging Face import ID
    #[command(visible_alias = "remove")]
    Rm {
        model: String,
        /// Skip the confirmation prompt (required in scripts)
        #[arg(short, long)]
        yes: bool,
    },
    /// Run an installed model ID or local model path directly, without the app
    Run {
        model: String,
        #[command(flatten)]
        prompt: chat::Prompt,
    },
    /// Compare load time, memory and inference speed of local models
    #[command(visible_alias = "benchmark")]
    Bench(bench::Benchmark),
    /// Serve one model in the foreground on authenticated IPv4 loopback
    Serve {
        model: String,
        #[command(flatten)]
        connection: Connection,
    },
}

#[derive(Args)]
struct Connection {
    /// Local API port (0 selects an unused port for 'serve')
    #[arg(long, env = "HANCHO_PORT", default_value_t = 11437)]
    port: u16,
    /// Read the bearer key from this file instead of HANCHO_API_KEY
    #[arg(long, env = "HANCHO_API_KEY_FILE", value_name = "FILE")]
    key_file: Option<PathBuf>,
}

impl Connection {
    fn secret(&self) -> Result<String> {
        let key = if let Some(path) = &self.key_file {
            let mut input = String::new();
            fs::File::open(path)
                .context("Could not open key file")?
                .take(4097)
                .read_to_string(&mut input)
                .context("Could not read key file")?;
            ensure!(input.len() <= 4096, "Expected a single Hancho API key.");
            input.trim().to_owned()
        } else {
            env::var("HANCHO_API_KEY").context(
                "Set HANCHO_API_KEY or use --key-file. Create a client key in Settings → Local API, or use 'hancho keygen' for 'hancho serve'.",
            )?
        };
        ensure!(
            key.strip_prefix("hch_")
                .is_some_and(|s| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit())),
            "Expected a Hancho key (hch_ followed by 64 hexadecimal digits)."
        );
        Ok(key)
    }
}

fn memory_helper() -> Result<PathBuf> {
    let helper = env::current_exe()?
        .canonicalize()?
        .with_file_name("hancho-memory");
    ensure!(
        helper.is_file(),
        "Missing hancho-memory. Use the CLI in Hancho.app or build both commands with 'mise run build-cli'."
    );
    Ok(helper)
}

fn directory(explicit: Option<PathBuf>) -> Result<PathBuf> {
    if let Some(dir) = explicit {
        ensure!(!dir.as_os_str().is_empty(), "Choose a model folder.");
        return Ok(std::path::absolute(dir)?);
    }
    if let Some(dir) = catalog::model_preference() {
        return Ok(dir);
    }
    Ok(env::home_dir()
        .context("Set HANCHO_MODELS_DIR to choose a model folder.")?
        .join("Models"))
}

async fn serve(
    directory: &Path,
    catalog: Catalog,
    model: &str,
    connection: Connection,
    output: Output,
) -> Result<()> {
    let secret = connection.secret()?;
    let id = catalog.resolve(directory, model)?;
    let session = hancho::Session::with_catalog(catalog.pins);
    let progress = Progress::new(output);
    let emit = |event| progress.event(&event);
    let mut terminate = signal(SignalKind::terminate())?;
    let server = tokio::select! {
        result = session.listen(directory, &id, connection.port, &secret, &emit) => result?,
        _ = terminate.recv() => return Ok(()),
        _ = tokio::signal::ctrl_c() => return Ok(()),
    };
    drop(progress);
    let url = format!("http://127.0.0.1:{}", server.port);
    output.result(
        &json!({"model": server.model, "url": url, "port": server.port}),
        format_args!(
            "Serving {} on {url} (OpenAI {url}/v1). Press Ctrl-C to stop.",
            server.model
        ),
    )?;
    tokio::select! {
        _ = server.run() => {},
        _ = terminate.recv() => {},
        _ = tokio::signal::ctrl_c() => {},
    }
    Ok(())
}

async fn run(cli: Cli) -> Result<()> {
    let out = cli.output;
    match cli.command {
        Action::Completions { shell } => {
            let mut bytes = Vec::new();
            clap_complete::generate(shell, &mut Cli::command(), "hancho", &mut bytes);
            io::stdout().write_all(&bytes)?;
        }
        Action::Memory { samples } => {
            let mut command = Command::new(memory_helper()?);
            command.env_remove("HANCHO_API_KEY");
            if out.json {
                command.arg("--json");
            }
            return Err(command.arg(samples.to_string()).exec().into());
        }
        Action::Keygen => {
            let mut random = [0; 32];
            getrandom::fill(&mut random).context("Could not generate a key")?;
            let key = format!("hch_{}", hex::encode(random));
            out.result(&json!({"key":key}), &key)?;
        }
        Action::Status(connection) => client::Client::new(connection)?.status(out).await?,
        Action::Chat {
            model,
            connection,
            prompt,
        } => {
            let client = client::Client::new(connection)?;
            let id = client.require_model(model.as_deref()).await?;
            chat::run(chat::Backend::Api(client), id, prompt, out).await?;
        }
        Action::Lookup { repository } => models::lookup(&repository, out).await?,
        Action::Import {
            repository,
            file,
            revision,
        } => {
            models::import(
                &directory(cli.models_dir)?,
                &repository,
                &file,
                revision,
                out,
            )
            .await?;
        }
        Action::Update => catalog::update(out).await?,
        Action::Local(action) => {
            let dir = directory(cli.models_dir)?;
            let catalog = Catalog::open(out)?;
            match action {
                LocalAction::List { all } => models::list(&catalog, &dir, all, out)?,
                LocalAction::Search(search) => models::search(&catalog, &dir, search, out)?,
                LocalAction::Bench(args) => tokio::select! {
                    result = bench::run(catalog, &dir, args, out) => result?,
                    _ = tokio::signal::ctrl_c() => return Err(io::Error::from(io::ErrorKind::Interrupted).into()),
                },
                LocalAction::Show { model } => models::show(&catalog, &dir, &model, out).await?,
                LocalAction::Pull { model } => storage::pull(&catalog, &dir, &model, out).await?,
                LocalAction::Verify { model } => {
                    storage::verify(&catalog, &dir, &model, out).await?
                }
                LocalAction::Rm { model, yes } => {
                    storage::remove(&catalog, &dir, &model, yes, out)?
                }
                LocalAction::Run { model, mut prompt } => {
                    let id = catalog.resolve(&dir, &model)?;
                    prompt.effort = catalog
                        .effort(&id, prompt.effort.as_deref())?
                        .map(str::to_owned);
                    let backend = chat::Backend::local(dir, catalog.pins);
                    chat::run(backend, id, prompt, out).await?;
                }
                LocalAction::Serve { model, connection } => {
                    serve(&dir, catalog, &model, connection, out).await?
                }
            }
        }
    }
    Ok(())
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> ExitCode {
    let cli = Cli::parse();
    let output = cli.output;
    match run(cli).await {
        Ok(()) => ExitCode::SUCCESS,
        Err(error)
            if error
                .downcast_ref::<io::Error>()
                .is_some_and(|e| e.kind() == io::ErrorKind::BrokenPipe) =>
        {
            ExitCode::SUCCESS
        }
        Err(error)
            if error
                .downcast_ref::<io::Error>()
                .is_some_and(|e| e.kind() == io::ErrorKind::Interrupted) =>
        {
            ExitCode::from(130)
        }
        Err(error) => {
            if output.json {
                eprintln!("{}", json!({"error":error.to_string()}));
            } else {
                eprintln!("hancho: {}", output::terminal(&error.to_string()));
            }
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clap_arguments_are_consistent() {
        Cli::command().debug_assert();
    }
}
