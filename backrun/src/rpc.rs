//! Plain JSON-RPC over HTTP to your own node (single calls and batches), plus revert-data helpers.

use anyhow::{Result, anyhow};
use serde_json::{Value, json};
use std::sync::atomic::{AtomicU64, Ordering};

pub struct Rpc {
    url: String,
    http: reqwest::Client,
    id: AtomicU64,
}

impl Rpc {
    pub fn new(url: &str) -> Result<Self> {
        let http = reqwest::Client::builder()
            .tcp_nodelay(true)
            .pool_max_idle_per_host(8)
            .timeout(std::time::Duration::from_secs(10))
            .build()?;
        Ok(Rpc {
            url: url.to_string(),
            http,
            id: AtomicU64::new(1),
        })
    }

    pub async fn call(&self, method: &str, params: Value) -> Result<Value> {
        let id = self.id.fetch_add(1, Ordering::Relaxed);
        let body = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
        let resp: Value = self.http.post(&self.url).json(&body).send().await?.json().await?;
        if let Some(e) = resp.get("error") {
            return Err(anyhow!("{method}: {e}"));
        }
        resp.get("result")
            .cloned()
            .ok_or_else(|| anyhow!("{method}: no result"))
    }

    /// Sends all calls in one HTTP request. Returns each raw response object, in order.
    pub async fn batch(&self, calls: Vec<(&str, Value)>) -> Result<Vec<Value>> {
        if calls.is_empty() {
            return Ok(vec![]);
        }
        let first = self.id.fetch_add(calls.len() as u64, Ordering::Relaxed);
        let reqs: Vec<Value> = calls
            .iter()
            .enumerate()
            .map(|(i, (m, p))| json!({"jsonrpc": "2.0", "id": first + i as u64, "method": m, "params": p}))
            .collect();
        let resp: Value = self.http.post(&self.url).json(&reqs).send().await?.json().await?;
        let arr = resp
            .as_array()
            .ok_or_else(|| anyhow!("batch: node did not answer with a list: {resp}"))?;
        let mut out = vec![json!({"error": "missing"}); calls.len()];
        for r in arr {
            if let Some(id) = r.get("id").and_then(Value::as_u64) {
                if id >= first && ((id - first) as usize) < out.len() {
                    out[(id - first) as usize] = r.clone();
                }
            }
        }
        Ok(out)
    }
}

pub fn hex_u128(v: &Value) -> Option<u128> {
    u128::from_str_radix(v.as_str()?.trim_start_matches("0x"), 16).ok()
}
