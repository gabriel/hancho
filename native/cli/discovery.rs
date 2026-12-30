//! Mirror FritzChatCore's fit checks and FritzChatUI's recommended variants.
use crate::{catalog::Model, memory_helper};
use anyhow::{Result, ensure};
use serde::Deserialize;
use serde_json::Value;
use std::{cmp::Reverse, collections::HashMap, path::Path, process::Command};

pub const GIB: u64 = 1 << 30;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Memory {
    chip: String,
    total: u64,
    host_estimate: u64,
    metal_recommendation: u64,
}

impl Memory {
    pub fn sample() -> Result<Self> {
        let result = Command::new(memory_helper()?)
            .env_remove("HANCHO_API_KEY")
            .arg("--json")
            .output()?;
        ensure!(
            result.status.success(),
            "Cannot measure available memory. Try --max-ram instead."
        );
        Ok(serde_json::from_slice(&result.stdout)?)
    }

    // Match the system and Metal reserves in FritzChatCore.LocalModelHardware.
    // A CLI run cannot reclaim a model already loaded by another process.
    fn budget(&self) -> u64 {
        let metal = self.metal_recommendation;
        (self.total / 4 * 3)
            .min(self.host_estimate.saturating_sub(2 * GIB))
            .min(metal.saturating_sub((4 * GIB).max(metal / 4)))
    }

    pub fn fits(&self, m: &Model, allow_smaller: bool) -> bool {
        let minimum = m.info.get("memory_gb").and_then(Value::as_u64).unwrap_or(0);
        let budget = self.budget();
        if self.total / GIB < minimum || m.resident_bytes() >= budget {
            return false;
        }
        if m.estimated_ram() < budget {
            return true;
        }
        if !allow_smaller {
            return false;
        }
        let Some(cache) = m.info.get("kv_cache_estimate") else {
            return false;
        };
        let Some(tokens) = cache["tokens"].as_u64().filter(|n| *n > 0) else {
            return false;
        };
        let Some(standard) = cache["standard_bytes"].as_u64() else {
            return false;
        };
        let bytes = cache["quantized_bytes"]
            .as_u64()
            .unwrap_or(standard)
            .min(standard);
        let initial = fritz_gguf::chat::ChatWindow::initial(m.context);
        let scaled = (u128::from(bytes) * initial.minimum as u128).div_ceil(tokens.into());
        scaled < u128::from(budget - m.resident_bytes())
    }

    pub fn recommended<'a>(&self, matches: Vec<&'a Model>, dir: &Path) -> Vec<&'a Model> {
        let mut best = HashMap::new();
        for m in matches {
            let Some(rank) = self.rank(m, dir) else {
                continue;
            };
            let key = (m.label(), m.repository.as_str());
            if best.get(&key).is_none_or(|(prior, _)| rank > *prior) {
                best.insert(key, (rank, m));
            }
        }
        best.into_values().map(|(_, model)| model).collect()
    }

    fn rank<'a>(&self, m: &'a Model, dir: &Path) -> Option<Rank<'a>> {
        if !self.fits(m, false) || m.info.get("runtime_verified") == Some(&Value::Bool(false)) {
            return None;
        }
        // Only the three chat tasks from this suite are comparable in both apps.
        let checks = m
            .info
            .get("local_evaluation")
            .filter(|e| e["suite"] == "2026-12-14")
            .and_then(|e| e["passed"].as_array())
            .map(|passed| {
                ["handoff", "revision", "departure"]
                    .iter()
                    .filter(|task| passed.iter().any(|s| s == **task))
                    .count()
            });
        if checks.is_some_and(|n| n < 2) {
            return None;
        }
        let tested_here = m
            .info
            .get("hardware_verifications")
            .and_then(Value::as_array)
            .is_some_and(|runs| {
                runs.iter().any(|run| {
                    run["chip"] == self.chip
                        && run["memory_gb"] == self.total / GIB
                        && run["measurements"]
                            .as_array()
                            .is_some_and(|a| !a.is_empty())
                })
            });
        let precision = m
            .quant()
            .split(|c: char| !c.is_ascii_digit())
            .find(|s| !s.is_empty())
            .and_then(|s| s.parse().ok())
            .unwrap_or(0);
        Some(Rank {
            checks: checks.unwrap_or(0),
            tested_here,
            headroom: self.budget() - m.estimated_ram() >= GIB,
            precision: precision.min(4),
            installed: m.installed(dir),
            resident: Reverse(m.resident_bytes()),
            size: Reverse(m.weights.size),
            id: Reverse(&m.id),
        })
    }
}

// Field order is the preference order. For variants of the same base model
// on the same chip, less resident weight traffic predicts faster generation.
#[derive(Eq, PartialEq, Ord, PartialOrd)]
struct Rank<'a> {
    checks: usize,
    tested_here: bool,
    headroom: bool,
    precision: u8,
    installed: bool,
    resident: Reverse<u64>,
    size: Reverse<u64>,
    id: Reverse<&'a str>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn mac() -> Memory {
        Memory {
            chip: "Apple M4".into(),
            total: 32 * GIB,
            host_estimate: 16 * GIB,
            metal_recommendation: 24 * GIB,
        }
    }

    fn variant(quant: &str, size: u64) -> Model {
        serde_json::from_value(json!({
            "id": quant, "name": "Example", "quantization": quant,
            "family": "Example", "repository": "vendor/example", "architecture": "test",
            "context": 8192, "file": format!("{quant}.gguf"), "sha256": "", "size": size,
            "kv_cache_estimate": {"standard_bytes": 4 * GIB, "quantized_bytes": 2 * GIB, "tokens": 8192}
        })).unwrap()
    }

    #[test]
    fn fit_uses_overlapping_memory_budgets() {
        let mut mac = mac();
        assert_eq!(mac.budget(), 14 * GIB);
        mac.host_estimate = 28 * GIB;
        assert_eq!(mac.budget(), 18 * GIB);
        mac.metal_recommendation = 7 * GIB;
        assert_eq!(mac.budget(), 3 * GIB);
        mac.host_estimate = GIB;
        assert_eq!(mac.budget(), 0);
    }

    #[test]
    fn runnable_can_shrink_the_cache_but_not_the_weights() {
        let mac = mac();
        let mut m = variant("Q4", 12 * GIB);
        assert!(!mac.fits(&m, false));
        assert!(mac.fits(&m, true)); // At 4096 tokens the 8-bit cache needs 1 GiB.
        m.weights.size = 13 * GIB;
        assert!(!mac.fits(&m, true)); // No headroom at exactly the budget.
        m.info
            .insert("disk_backed_weight_bytes".into(), json!(4 * GIB));
        assert!(mac.fits(&m, false));
        m.info.insert("memory_gb".into(), json!(64));
        assert!(!mac.fits(&m, true));
    }

    #[test]
    fn recommendations_weigh_chat_evidence_then_prefer_a_small_four_bit_variant() {
        let mac = mac();
        let dir = tempfile::tempdir().unwrap();
        let mut q3 = variant("UD-IQ3_XXS", 3 * GIB);
        let mut q4 = variant("Q4_K_M", 4 * GIB);
        let q8 = variant("Q8", 8 * GIB);
        let pick = |items: Vec<&Model>| {
            mac.recommended(items, dir.path())
                .into_iter()
                .map(|m| m.id.clone())
                .collect::<Vec<_>>()
        };
        assert_eq!(pick(vec![&q3, &q4, &q8]), ["Q4_K_M"]);
        q3.info.insert(
            "local_evaluation".into(),
            json!({"suite":"2026-12-14", "passed":["handoff", "revision"]}),
        );
        assert_eq!(pick(vec![&q4, &q8, &q3]), ["UD-IQ3_XXS"]);
        q3.info.insert("runtime_verified".into(), json!(false));
        q4.info.insert(
            "local_evaluation".into(),
            json!({"suite":"2026-12-14", "passed":["handoff", "tools"]}),
        );
        assert!(pick(vec![&q3, &q4]).is_empty());
    }
}
