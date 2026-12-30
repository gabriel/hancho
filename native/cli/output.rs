use anyhow::Result;
use serde::Serialize;
use serde_json::{Value, json};
use std::{
    fmt::Display,
    io::{self, IsTerminal, Write},
    sync::atomic::{AtomicBool, Ordering},
};

#[derive(clap::Args, Clone, Copy, Default)]
pub struct Output {
    /// Print machine-readable JSON (one complete reply per turn)
    #[arg(long, global = true)]
    pub json: bool,
    /// Hide progress and list only IDs in model tables
    #[arg(short, long, global = true)]
    pub quiet: bool,
}

impl Output {
    pub fn warn(self, message: impl Display) {
        if !self.quiet {
            if self.json {
                eprintln!("{}", json!({"warning":message.to_string()}));
            } else {
                eprintln!("hancho: {}", terminal(&message.to_string()));
            }
        }
    }

    pub fn result(self, value: &impl Serialize, human: impl Display) -> Result<()> {
        let mut stdout = io::stdout().lock();
        if self.json {
            writeln!(stdout, "{}", serde_json::to_string(value)?)?;
        } else {
            writeln!(stdout, "{}", terminal(&human.to_string()))?;
        }
        stdout.flush()?;
        Ok(())
    }
}

pub fn size(bytes: u64) -> String {
    if bytes < 1 << 30 {
        format!("{:.1} MiB", bytes as f64 / (1u64 << 20) as f64)
    } else {
        format!("{:.2} GiB", bytes as f64 / (1u64 << 30) as f64)
    }
}

/// Never pass terminal control sequences through from weights, file names or a server.
pub fn terminal(text: &str) -> String {
    text.chars()
        .filter(|c| !c.is_control() || matches!(c, '\n' | '\t'))
        .collect()
}

pub struct Progress {
    enabled: bool,
    visible: AtomicBool,
}

impl Progress {
    pub fn new(out: Output) -> Self {
        Self {
            enabled: !out.json && !out.quiet && io::stderr().is_terminal(),
            visible: AtomicBool::new(false),
        }
    }

    pub fn event(&self, event: &Value) {
        if !self.enabled {
            return;
        }
        let line = match event["type"].as_str() {
            Some("loading") => format!(
                "Loading… {:.0}%",
                event["fraction"].as_f64().unwrap_or(0.) * 100.
            ),
            Some("progress") if event["status"] != "ready" => {
                let total = event["total"].as_u64().unwrap_or(0);
                let done = event["downloaded"].as_u64().unwrap_or(0);
                if event["status"] == "checking" {
                    format!("Checking {}", size(total))
                } else {
                    let rate = event["bytesPerSecond"]
                        .as_u64()
                        .map_or_else(String::new, |n| format!("  {}/s", size(n)));
                    format!("Downloading {} / {}{rate}", size(done), size(total))
                }
            }
            _ => return self.clear(),
        };
        eprint!("\r\x1b[2K{line}");
        self.visible.store(true, Ordering::Relaxed);
    }

    fn clear(&self) {
        if self.visible.swap(false, Ordering::Relaxed) {
            eprint!("\r\x1b[2K");
        }
    }
}

impl Drop for Progress {
    fn drop(&mut self) {
        self.clear();
    }
}
