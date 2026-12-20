//! rustmorphowatcher - WATCH ONLY. Lists Morpho (Base) loans near liquidation and warns on Telegram.
//! It never signs or sends a transaction and holds no keys.
//! Config file (KEY=VALUE lines): TG_TOKEN, TG_CHAT, MIN_DEBT (5000), WATCH_HF (1.03),
//! ALERT_HF (1.005), POLL_SECS (30), COLLATERALS (comma list).
use serde_json::{json, Value};
use std::collections::HashMap;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use std::{fs, thread};

const API: &str = "https://blue-api.morpho.org/graphql";
const DOLLAR_LOANS: [&str; 5] = ["USDC", "USDT", "EURC", "USDS", "DAI"];
const DEFAULT_COLL: &str = "cbBTC,WETH,cbETH,wstETH,weETH,cbXRP,LBTC,tBTC,WBTC,rETH,ezETH,AERO,cbDOGE,cbLTC,cbADA,VIRTUAL,uSOL";

struct Row {
    hf: f64,
    debt: f64,
    coll: String,
    loan: String,
    lltv: f64,
    user: String,
}

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs()
}
fn hms(t: u64) -> String {
    let s = t % 86400;
    format!("{:02}:{:02}:{:02}Z", s / 3600, (s % 3600) / 60, s % 60)
}
fn load_cfg(path: &str) -> HashMap<String, String> {
    let mut m = HashMap::new();
    if let Ok(txt) = fs::read_to_string(path) {
        for line in txt.lines() {
            let line = line.trim();
            if line.starts_with('#') {
                continue;
            }
            if let Some((k, v)) = line.split_once('=') {
                m.insert(k.trim().to_string(), v.trim().trim_matches('"').to_string());
            }
        }
    }
    m
}
fn num(m: &HashMap<String, String>, k: &str, d: f64) -> f64 {
    m.get(k).and_then(|v| v.parse().ok()).unwrap_or(d)
}
fn money(v: f64) -> String {
    let n = v.round() as i64;
    let s = n.to_string();
    let mut out = String::new();
    for (i, c) in s.chars().enumerate() {
        if i > 0 && (s.len() - i) % 3 == 0 {
            out.push(',');
        }
        out.push(c);
    }
    format!("${out}")
}
fn short(a: &str) -> String {
    if a.len() > 12 {
        format!("{}..{}", &a[..8], &a[a.len() - 4..])
    } else {
        a.to_string()
    }
}
fn tg(token: &str, chat: &str, text: &str) {
    if token.is_empty() || chat.is_empty() {
        return;
    }
    let url = format!("https://api.telegram.org/bot{token}/sendMessage");
    if ureq::post(&url)
        .timeout(Duration::from_secs(15))
        .send_json(json!({"chat_id": chat, "text": text}))
        .is_err()
    {
        println!("  (telegram send failed)");
    }
}
fn fetch(max_hf: f64) -> Result<Vec<Value>, String> {
    let mut all = Vec::new();
    let mut skip = 0;
    loop {
        let q = format!(
            "query {{ marketPositions(first: 500, skip: {skip}, orderBy: BorrowShares, orderDirection: Desc, where: {{chainId_in:[8453], healthFactor_lte: {max_hf}}}) {{ items {{ healthFactor user{{address}} market{{lltv collateralAsset{{symbol}} loanAsset{{symbol}}}} state{{borrowAssetsUsd}} }} }} }}"
        );
        let resp: Value = ureq::post(API)
            .set("user-agent", "rustmorphowatcher/0.1")
            .timeout(Duration::from_secs(40))
            .send_json(json!({ "query": q }))
            .map_err(|e| e.to_string())?
            .into_json()
            .map_err(|e| e.to_string())?;
        let items = resp["data"]["marketPositions"]["items"]
            .as_array()
            .cloned()
            .unwrap_or_default();
        if items.is_empty() && resp.get("errors").is_some() {
            return Err(resp["errors"].to_string());
        }
        let n = items.len();
        all.extend(items);
        if n < 500 || skip >= 7500 {
            break;
        }
        skip += 500;
    }
    Ok(all)
}

fn main() {
    let path = std::env::args().nth(1).unwrap_or_else(|| "config.txt".to_string());
    let c = load_cfg(&path);
    let token = c.get("TG_TOKEN").cloned().unwrap_or_default();
    let chat = c.get("TG_CHAT").cloned().unwrap_or_default();
    let min_debt = num(&c, "MIN_DEBT", 5000.0);
    let watch_hf = num(&c, "WATCH_HF", 1.03);
    let alert_hf = num(&c, "ALERT_HF", 1.005);
    let poll = num(&c, "POLL_SECS", 30.0).max(10.0) as u64;
    let colls: Vec<String> = c
        .get("COLLATERALS")
        .cloned()
        .unwrap_or_else(|| DEFAULT_COLL.to_string())
        .split(',')
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();
    println!("============ RUST MORPHO WATCHER v0.1 (WATCH ONLY - never sends) ============");
    println!(
        "loans >= {} | list within health {watch_hf} | Telegram warn at health <= {alert_hf} | every {poll} s | telegram {}",
        money(min_debt),
        if token.is_empty() || chat.is_empty() { "OFF (no TG_TOKEN/TG_CHAT)" } else { "ON" }
    );
    println!("collateral watched: {}", colls.join(", "));
    let mut last_alert: HashMap<String, (u64, u8)> = HashMap::new();
    let mut first = true;
    loop {
        let t = now();
        match fetch(watch_hf) {
            Err(e) => println!("[{}] API error: {}", hms(t), e.chars().take(160).collect::<String>()),
            Ok(items) => {
                let mut rows: Vec<Row> = Vec::new();
                for it in &items {
                    let hf = match it["healthFactor"].as_f64() {
                        Some(v) => v,
                        None => continue,
                    };
                    let debt = it["state"]["borrowAssetsUsd"].as_f64().unwrap_or(0.0);
                    let coll = it["market"]["collateralAsset"]["symbol"].as_str().unwrap_or("").to_string();
                    let loan = it["market"]["loanAsset"]["symbol"].as_str().unwrap_or("").to_string();
                    if debt < min_debt || !DOLLAR_LOANS.contains(&loan.as_str()) || !colls.contains(&coll) {
                        continue;
                    }
                    let lltv = it["market"]["lltv"].as_str().and_then(|s| s.parse::<f64>().ok()).unwrap_or(0.0) / 1e18;
                    let user = it["user"]["address"].as_str().unwrap_or("").to_string();
                    rows.push(Row { hf, debt, coll, loan, lltv, user });
                }
                rows.sort_by(|a, b| a.hf.partial_cmp(&b.hf).unwrap());
                let total: f64 = rows.iter().map(|r| r.debt).sum();
                let near: Vec<&Row> = rows.iter().filter(|r| r.hf <= alert_hf).collect();
                println!(
                    "[{}] {} loans within health {watch_hf}, debt {} | at or under {alert_hf}: {} loans, {}",
                    hms(t),
                    rows.len(),
                    money(total),
                    near.len(),
                    money(near.iter().map(|r| r.debt).sum())
                );
                for r in rows.iter().take(12) {
                    let drop = if r.hf >= 1.0 { format!("{:.2}% drop", 100.0 * (1.0 - 1.0 / r.hf)) } else { "OPEN NOW".to_string() };
                    println!(
                        "   {:<7.4} {:<11} {:>11}  {:<14} lltv {:<3.0} {}",
                        r.hf,
                        drop,
                        money(r.debt),
                        format!("{}/{}", r.coll, r.loan),
                        r.lltv * 100.0,
                        short(&r.user)
                    );
                }
                let mut csv = String::from("ts,health,debt_usd,collateral,loan,lltv,borrower\n");
                for r in &rows {
                    csv.push_str(&format!("{t},{:.5},{:.0},{},{},{:.3},{}\n", r.hf, r.debt, r.coll, r.loan, r.lltv, r.user));
                }
                let _ = fs::write("near.csv", csv);
                if first {
                    first = false;
                    let head = rows
                        .iter()
                        .take(5)
                        .map(|r| format!("{} {}/{} health {:.4}", money(r.debt), r.coll, r.loan, r.hf))
                        .collect::<Vec<_>>()
                        .join("\n");
                    tg(&token, &chat, &format!("Rust Morpho Watcher is up (watch only).\n{} loans over {} within health {watch_hf}, debt {}.\nClosest:\n{head}", rows.len(), money(min_debt), money(total)));
                }
                for r in &rows {
                    let level: u8 = if r.hf < 1.0 { 2 } else if r.hf <= alert_hf { 1 } else { 0 };
                    if level == 0 {
                        continue;
                    }
                    let key = format!("{}|{}|{}", r.user, r.coll, r.loan);
                    let again = match last_alert.get(&key) {
                        Some((when, lv)) => level > *lv || t - *when > 1800,
                        None => true,
                    };
                    if again {
                        last_alert.insert(key, (t, level));
                        let msg = if level == 2 {
                            format!("OPEN NOW: {} {}/{} health {:.4}\nborrower {}", money(r.debt), r.coll, r.loan, r.hf, r.user)
                        } else {
                            format!("NEAR: {} {}/{} health {:.4} ({:.2}% price drop away)\nborrower {}", money(r.debt), r.coll, r.loan, r.hf, 100.0 * (1.0 - 1.0 / r.hf), r.user)
                        };
                        println!("   ALERT -> {}", msg.replace('\n', " | "));
                        tg(&token, &chat, &msg);
                    }
                }
            }
        }
        thread::sleep(Duration::from_secs(poll));
    }
}
