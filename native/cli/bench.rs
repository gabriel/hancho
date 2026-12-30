//! A single-user latency comparison. Keep the weights warm and evaluate
//! the entire prompt on each trial, including the unreported warm-up.
use crate::{
    catalog::Catalog,
    output::{Output, Progress, size, terminal},
};
use anyhow::{Result, ensure};
use fritz_gguf::{chat::ChatTiming, native::ModelMemory};
use hancho::{ChatOptions, Message, Role, Session, Usage};
use serde::Serialize;
use std::{collections::HashSet, path::Path, time::Instant};

#[derive(clap::Args)]
pub struct Benchmark {
    /// Installed model IDs or paths. Load one at a time, in the given order
    #[arg(required = true, value_name = "MODEL")]
    models: Vec<String>,
    /// Number of measured replies per model, after one warm-up
    #[arg(long, default_value_t = 3, value_parser = clap::value_parser!(u8).range(1..=100))]
    runs: u8,
    /// Ask every model the same question
    #[arg(
        long,
        default_value = "Explain how a rainbow forms in a short paragraph."
    )]
    prompt: String,
    /// Maximum tokens per reply, including reasoning
    #[arg(long, default_value_t = 128, value_parser = clap::value_parser!(u16).range(1..=32768))]
    max_tokens: u16,
    /// Reasoning level supported by every model in this run
    #[arg(long)]
    effort: Option<String>,
}

#[derive(Serialize)]
struct Trial {
    timing: ChatTiming,
    usage: Usage,
    tokens_per_second: f64,
    truncated: bool,
}

#[derive(Serialize)]
struct ResultRow {
    model: String,
    load_seconds: f64,
    memory: ModelMemory,
    median_first_text_seconds: Option<f64>,
    median_tokens_per_second: f64,
    trials: Vec<Trial>,
}

fn median(mut values: Vec<f64>) -> Option<f64> {
    values.sort_by(f64::total_cmp);
    let mid = values.len() / 2;
    let high = *values.get(mid)?;
    Some(if values.len().is_multiple_of(2) {
        (values[mid - 1] + high) / 2.
    } else {
        high
    })
}

pub async fn run(catalog: Catalog, dir: &Path, args: Benchmark, out: Output) -> Result<()> {
    ensure!(
        !args.prompt.trim().is_empty(),
        "Provide a nonempty benchmark prompt."
    );
    let mut selected = Vec::new();
    let mut seen = HashSet::new();
    for model in &args.models {
        let id = catalog.resolve(dir, model)?;
        let effort = catalog.effort(&id, args.effort.as_deref())?;
        ensure!(seen.insert(id.clone()), "Duplicate model: {model}");
        selected.push((id, effort));
    }
    let messages = [Message {
        role: Role::User,
        content: args.prompt,
    }];
    let mut session = Session::with_catalog(catalog.pins);
    let mut results = Vec::new();
    for (model, effort) in selected {
        let progress = Progress::new(out);
        let started = Instant::now();
        let emit = |event| progress.event(&event);
        session.prepare(dir, &model, &emit).await?;
        let load_seconds = started.elapsed().as_secs_f64();
        let mut trials = Vec::new();
        for index in 0..=args.runs {
            let options = ChatOptions {
                effort,
                max_tokens: Some(args.max_tokens.into()),
                fresh_prompt: true,
                ..Default::default()
            };
            let reply = session.chat(dir, &model, &messages, options, &emit).await?;
            if index > 0 {
                ensure!(
                    reply.usage.cached_input_tokens.unwrap_or_default() == 0,
                    "Unexpected prompt reuse."
                );
                trials.push(Trial {
                    timing: reply.timing,
                    tokens_per_second: reply.usage.output_tokens as f64
                        / reply.timing.elapsed.max(1e-6),
                    usage: reply.usage,
                    truncated: reply.truncated,
                });
            }
        }
        // A long prompt can cause the context to grow during warm-up.
        let memory = session.prepare(dir, &model, &emit).await?;
        session.unload();
        let row = ResultRow {
            model,
            load_seconds,
            memory,
            median_first_text_seconds: median(
                trials.iter().filter_map(|t| t.timing.first_text).collect(),
            ),
            median_tokens_per_second: median(trials.iter().map(|t| t.tokens_per_second).collect())
                .unwrap(),
            trials,
        };
        if !out.json {
            let bytes = memory.weight_bytes + memory.context_bytes + memory.compute_bytes;
            let first = row
                .median_first_text_seconds
                .map_or_else(|| "–".into(), |s| format!("{:.0} ms", s * 1000.));
            out.result(&row, format_args!(
                "{}  load {load_seconds:.2} s  buffers {}  context {}  first text {first}  {:.1} tokens/s (median of {})",
                terminal(&row.model), size(bytes), memory.context_tokens, row.median_tokens_per_second, args.runs
            ))?;
        }
        results.push(row);
    }
    if out.json {
        out.result(&results, "")?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn median_handles_odd_and_even_samples() {
        assert_eq!(median(vec![]), None);
        assert_eq!(median(vec![5., 2., 6.]), Some(5.));
        assert_eq!(median(vec![2., 99., 6., 4.]), Some(5.));
    }
}
