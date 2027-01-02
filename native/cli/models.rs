use crate::{
    catalog::{Catalog, Model, import_hash, local_path},
    discovery::{GIB, Memory},
    output::{Output, Progress, size, terminal},
};
use anyhow::{Context, Result, ensure};
use clap::{Args, ValueEnum};
use fritz_gguf::{hugging_face, native::gguf_metadata};
use serde::Serialize;
use serde_json::{Value, json};
use std::{
    collections::HashSet,
    fs,
    io::{self, Write},
    num::NonZeroUsize,
    path::{Path, PathBuf},
};

#[derive(Args)]
pub struct Search {
    /// Match all words, ignoring case
    query: Vec<String>,
    /// Include archived models
    #[arg(short, long)]
    all: bool,
    /// Show only downloaded models
    #[arg(long)]
    installed: bool,
    /// Match a model family
    #[arg(long)]
    family: Option<String>,
    /// Match a quantization such as Q4_K_M
    #[arg(long)]
    quant: Option<String>,
    /// Only include reference windows likely to fit this Mac now
    #[arg(long, group = "memory")]
    fits: bool,
    /// Include models likely to fit with a smaller context or 8-bit cache
    #[arg(long, group = "memory")]
    runnable: bool,
    /// Choose one likely fit per model and publisher on this Mac
    #[arg(long, group = "memory")]
    recommended: bool,
    /// Limit estimated weights and cache in GiB
    #[arg(long, group = "memory", value_name = "GIB")]
    max_ram: Option<f64>,
    /// Sort by size (default), name or highest score (default with --recommended)
    #[arg(long, value_enum)]
    sort: Option<Sort>,
    /// Maximum number of results
    #[arg(short, long)]
    limit: Option<NonZeroUsize>,
}

#[derive(Clone, Copy, ValueEnum)]
enum Sort {
    Size,
    Name,
    Score,
}

#[derive(Serialize)]
struct Row {
    id: String,
    path: PathBuf,
    name: String,
    size: u64,
    installed: bool,
    quantization: Option<String>,
    estimated_ram: Option<u64>,
    context: Option<usize>,
    score: Option<f64>,
}

impl Row {
    fn catalog(m: &Model, dir: &Path) -> Self {
        Self {
            id: m.id.clone(),
            name: m.label().to_owned(),
            path: dir.join(&m.weights.file),
            size: m.weights.size,
            installed: m.installed(dir),
            quantization: Some(m.quant().to_owned()),
            estimated_ram: Some(m.estimated_ram()),
            context: Some(m.context),
            score: m.score(),
        }
    }
}

fn print_rows(rows: &[Row], out: Output, empty: impl std::fmt::Display) -> Result<()> {
    if out.json {
        return out.result(&rows, "");
    }
    let mut stdout = io::stdout().lock();
    if rows.is_empty() && !out.quiet {
        writeln!(stdout, "{empty}")?;
    } else if out.quiet {
        for row in rows {
            writeln!(stdout, "{}", terminal(&row.id))?;
        }
    } else {
        let width = rows
            .iter()
            .map(|m| m.name.chars().count())
            .max()
            .unwrap_or(0)
            .clamp(8, 30);
        let quant = rows
            .iter()
            .filter_map(|m| m.quantization.as_ref().map(String::len))
            .max()
            .unwrap_or_default()
            .max(5);
        writeln!(
            stdout,
            "{:<width$}  {:<quant$}  {:>10}  {:>10}  {:>5}  {:<9}  ID",
            "MODEL", "QUANT", "SIZE", "EST. RAM", "SCORE", "STATE"
        )?;
        for row in rows {
            let mut name = terminal(&row.name);
            if name.chars().count() > width {
                name = name.chars().take(width - 1).chain(['…']).collect();
            }
            let ram = row.estimated_ram.map_or_else(|| "-".into(), size);
            let score = row.score.map_or_else(|| "-".into(), |s| format!("{s:.1}"));
            let state = if row.installed {
                "installed"
            } else {
                "available"
            };
            writeln!(
                stdout,
                "{name:<width$}  {:<quant$}  {:>10}  {ram:>10}  {score:>5}  {state}  {}",
                row.quantization.as_deref().unwrap_or("-"),
                size(row.size),
                terminal(&row.id)
            )?;
        }
    }
    Ok(())
}

pub fn list(catalog: &Catalog, dir: &Path, all: bool, out: Output) -> Result<()> {
    let mut rows = Vec::new();
    let mut names = HashSet::new();
    for m in &catalog.models {
        names.extend(m.files().iter().map(|part| part.file.as_str()));
        if all || m.installed(dir) {
            rows.push(Row::catalog(m, dir));
        }
    }
    if dir.try_exists()? {
        for file in fs::read_dir(dir).context("Cannot read the model folder.")? {
            let file = file?;
            let path = file.path();
            let name = file.file_name();
            let Some(name) = name.to_str() else { continue };
            if file.file_type()?.is_dir() {
                if let Ok(bundle) = hancho::mlx::inspect(&path) {
                    rows.push(Row {
                        id: path.to_string_lossy().into_owned(),
                        path,
                        name: name.to_owned(),
                        size: bundle.size,
                        installed: true,
                        quantization: None,
                        estimated_ram: None,
                        context: Some(bundle.context as usize),
                        score: None,
                    });
                }
                continue;
            }
            if names.contains(name)
                || !file.file_type()?.is_file()
                || !path
                    .extension()
                    .is_some_and(|e| e.eq_ignore_ascii_case("gguf"))
            {
                continue;
            }
            let import = name
                .strip_suffix(".gguf")
                .filter(|id| import_hash(id).is_some());
            rows.push(Row {
                id: import
                    .unwrap_or_else(|| path.to_str().unwrap_or(name))
                    .to_owned(),
                path,
                name: if import.is_some() {
                    "Hugging Face GGUF"
                } else {
                    name
                }
                .to_owned(),
                size: file.metadata()?.len(),
                installed: true,
                quantization: None,
                estimated_ram: None,
                context: None,
                score: None,
            });
        }
    }
    rows.sort_by(|a, b| a.id.cmp(&b.id));
    print_rows(
        &rows,
        out,
        format_args!(
            "No installed models in {}. Try 'hancho search' and 'hancho pull <ID>'.",
            dir.display()
        ),
    )
}

pub fn search(catalog: &Catalog, dir: &Path, search: Search, out: Output) -> Result<()> {
    if let Some(gib) = search.max_ram {
        ensure!(
            gib.is_finite() && gib > 0.,
            "Choose a positive amount of RAM in GiB."
        );
    }
    let words = search.query.join(" ").to_lowercase();
    let mut matches = Vec::new();
    for m in &catalog.models {
        if !search.all && !search.installed && m.info.get("archived") == Some(&Value::Bool(true))
            || search
                .family
                .as_ref()
                .is_some_and(|s| !m.family.eq_ignore_ascii_case(s))
            || search
                .quant
                .as_ref()
                .is_some_and(|s| !m.quant().eq_ignore_ascii_case(s))
            || search
                .max_ram
                .is_some_and(|limit| m.estimated_ram() as f64 > limit * GIB as f64)
            || search.installed && !m.installed(dir)
        {
            continue;
        }
        let terms = [
            m.label(),
            &m.name,
            &m.id,
            &m.family,
            &m.repository,
            &m.weights.file,
            m.quant(),
        ]
        .join(" ")
        .to_lowercase();
        if words.split_whitespace().all(|term| terms.contains(term)) {
            matches.push(m);
        }
    }
    if search.recommended {
        matches = Memory::sample()?.recommended(matches, dir);
    } else if search.fits || search.runnable {
        let mac = Memory::sample()?;
        matches.retain(|m| mac.fits(m, search.runnable));
    }
    let mut rows: Vec<_> = matches.into_iter().map(|m| Row::catalog(m, dir)).collect();
    let sort = search.sort.unwrap_or(if search.recommended {
        Sort::Score
    } else {
        Sort::Size
    });
    rows.sort_by(|a, b| {
        match sort {
            Sort::Size => a.size.cmp(&b.size),
            Sort::Name => a.name.cmp(&b.name),
            Sort::Score => b
                .score
                .partial_cmp(&a.score)
                .unwrap_or(std::cmp::Ordering::Equal)
                .then(a.size.cmp(&b.size)),
        }
        .then(a.id.cmp(&b.id))
    });
    if let Some(limit) = search.limit {
        rows.truncate(limit.get());
    }
    print_rows(
        &rows,
        out,
        "No matching models. Try a shorter search or --all.",
    )
}

pub async fn show(catalog: &Catalog, dir: &Path, id: &str, out: Output) -> Result<()> {
    if let Some(path) = local_path(dir, id)? {
        let (architecture, context, bytes) = if Path::new(&path).is_dir() {
            let bundle = hancho::mlx::inspect(Path::new(&path))?;
            (bundle.architecture, bundle.context as usize, bundle.size)
        } else {
            let (architecture, context) = gguf_metadata(Path::new(&path)).await?;
            (architecture, context as usize, fs::metadata(&path)?.len())
        };
        return out.result(&json!({"path":path,"architecture":architecture,"context":context,"size":bytes}),
            terminal(&format!("{path}\nArchitecture  {architecture}\nContext       {context} tokens\nSize          {}",size(bytes))));
    }
    let m = catalog.find(id)?;
    let row = Row::catalog(m, dir);
    let mut info = json!(m);
    info["installed"] = json!(row.installed);
    info["path"] = json!(row.path);
    info["estimated_ram"] = json!(m.estimated_ram());
    let state = if row.installed {
        "Installed"
    } else {
        "Available"
    };
    let mut details = format!(
        "{}\n{}\n\nID            {}\nArchitecture  {}\nQuantization  {}\nContext       {} tokens\nDownload      {}\nEst. RAM      {}\nSource        {}\n{state:<14}{}",
        m.name,
        info["description"].as_str().unwrap_or(""),
        m.id,
        m.architecture,
        m.quant(),
        m.context,
        size(m.weights.size),
        size(m.estimated_ram()),
        m.repository,
        row.path.display()
    );
    if let Some(option) = info["reasoning_options"]
        .as_array()
        .and_then(|options| options.iter().find(|o| o["default"].is_string()))
    {
        let efforts = if option["type"] == "toggle" {
            "none, on".into()
        } else {
            strings(&option["values"])
        };
        details += &format!(
            "\nEffort        {efforts} (default {})",
            option["default"].as_str().unwrap_or_default()
        );
    }
    if info["capabilities"].is_array() {
        details += &format!("\nCapabilities  {}", strings(&info["capabilities"]));
    }
    for part in m.files() {
        details += &format!("\nSHA-256       {}  {}", part.sha256, part.file);
    }
    out.result(&info, terminal(&details))
}

fn strings(value: &Value) -> String {
    value
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .collect::<Vec<_>>()
        .join(", ")
}

pub async fn lookup(repository: &str, out: Output) -> Result<()> {
    let result = hugging_face::lookup(repository).await?;
    let mut display = format!(
        "{} at {}",
        result["repository"]
            .as_str()
            .context("Missing repository name.")?,
        result["revision"]
            .as_str()
            .context("Missing repository revision.")?
    );
    for file in result["files"]
        .as_array()
        .context("No GGUF files returned.")?
    {
        let bytes = file["size"].as_u64().context("Missing file size.")?;
        let path = file["path"].as_str().context("Missing GGUF file name.")?;
        display += &format!("\n{:>10}  {path}", size(bytes));
    }
    out.result(&result, terminal(&display))
}

pub async fn import(
    dir: &Path,
    repo: &str,
    file: &str,
    revision: Option<String>,
    out: Output,
) -> Result<()> {
    let revision = match revision {
        Some(rev) => rev,
        None => hugging_face::lookup(repo).await?["revision"]
            .as_str()
            .context("Missing repository revision.")?
            .to_owned(),
    };
    let pin = hugging_face::resolve(repo, &revision, file).await?;
    let progress = Progress::new(out);
    let (architecture, context) = pin
        .install_with_verification(
            dir,
            fritz_gguf::download::Verification::SizeOnly,
            &|event| progress.event(&event),
        )
        .await?;
    let path = dir.join(pin.filename());
    out.result(&json!({"id":pin.id,"path":path,"name":pin.name,"repository":pin.repository,
        "revision":pin.revision,"size":pin.size,"sha256":pin.sha256,"architecture":architecture,"context":context}),
        format_args!("Imported {}. Run 'hancho run {}'.", path.display(), pin.id))
}
