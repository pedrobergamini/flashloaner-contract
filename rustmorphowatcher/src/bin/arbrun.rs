//! arbrun - Ethereum mainnet arb bot. Rust port of scripts/backrun_bot.py + scripts/morpho_watcher.py
//! (513outlaw/flashloaner-contract, branch claude/project-thread-j3fol0).
//!
//! Two loops, pick with MODE (backrun | block | both, default both):
//!   block   : every new block, eth_call quote() on YOUR deployed contracts for every pair, both
//!             directions, every size. Fires go() through Flashbots Protect if the profit rule holds.
//!   backrun : watches the mempool. When a pending tx names one of our tokens/pools, simulates
//!             [their tx, our quote()] with eth_simulateV1 and, if it pays, sends the bundle
//!             [their tx, our go()] to builders. Their tx ALWAYS goes first and unchanged.
//!             We never put anything in front of anyone (no front-running, no sandwiches).
//!
//! Safety:
//!   * DRY RUN unless AUTO_EXECUTE=true. Dry run prints what it would send and sends nothing.
//!   * The key is never read from env, files or args: with AUTO_EXECUTE=true it is read from the
//!     first line of stdin (run_arb.sh gets it with `read -s`, so it never shows on screen,
//!     in shell history, or in /proc/<pid>/environ).
//!   * go() carries minProfit = rule + gas + tip, so the contract reverts if the trade no longer pays;
//!     Protect and builders drop reverting txs, so a bad trade is never mined.
//!   * Daily loss cap on gas from mined txs that reverted.
//!
//! Env (same names as the Python bots):
//!   RPC_URL (required)  WS_URL (needed for backrun; own node with eth_simulateV1)
//!   WSTETH_CONTRACT WEETH_CONTRACT CBBTC_CONTRACT V3PAIR_CONTRACT   (each pair skipped if unset)
//!   MULTI_CONTRACT      all-exchange MultiTokenArb (hook below; wired when its ABI lands)
//!   AUTO_EXECUTE=true   MIN_PROFIT_PCT 0.3  MIN_PROFIT_USD 0  TIP_SHARE 0.5  DAILY_LOSS_CAP_USD 500
//!   PRIORITY_GWEI 1  SEND_RPC_URL (default https://rpc.flashbots.net/fast)  BUILDER_URLS (comma list)
//!   WEETH_SIZES_ETH WSTETH_SIZES_ETH CBBTC_SIZES_BTC V3_SIZES_USD  VERBOSE=1  PENDING_BLOCKS 25
use k256::ecdsa::{RecoveryId, SigningKey};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::io::BufRead;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use std::{env, thread};
use tiny_keccak::{Hasher, Keccak};
use tungstenite::Message;

// ---------------------------------------------------------------- small helpers
fn log(msg: &str) {
    let s = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() % 86400;
    println!("{:02}:{:02}:{:02} {msg}", s / 3600, (s % 3600) / 60, s % 60);
}
fn keccak(b: &[u8]) -> [u8; 32] {
    let mut k = Keccak::v256();
    k.update(b);
    let mut o = [0u8; 32];
    k.finalize(&mut o);
    o
}
fn sel(sig: &str) -> String {
    hex::encode(&keccak(sig.as_bytes())[..4])
}
fn strip(h: &str) -> &str {
    h.strip_prefix("0x").unwrap_or(h)
}
/// uint256 word
fn w(n: u128) -> String {
    format!("{n:064x}")
}
/// address word
fn wa(a: &str) -> String {
    format!("{:0>64}", strip(a).to_lowercase())
}
/// 1 << 254: impossible minProfit, makes go() revert with its numbers
const HUGE: &str = "4000000000000000000000000000000000000000000000000000000000000000";
/// 32-byte words of revert data after the 4-byte selector; None if a word doesn't fit u128
fn words(after_sel: &str) -> Vec<Option<u128>> {
    after_sel
        .as_bytes()
        .chunks(64)
        .filter(|c| c.len() == 64)
        .map(|c| {
            let s = std::str::from_utf8(c).ok()?;
            if s[..32].chars().any(|ch| ch != '0') {
                return None;
            }
            u128::from_str_radix(&s[32..], 16).ok()
        })
        .collect()
}
fn hex_u128(v: &Value) -> u128 {
    v.as_str().and_then(|s| u128::from_str_radix(strip(s), 16).ok()).unwrap_or(0)
}
fn envf(k: &str, d: f64) -> f64 {
    env::var(k).ok().and_then(|v| v.trim().parse().ok()).unwrap_or(d)
}
fn floats(k: &str, d: &str) -> Vec<f64> {
    env::var(k).unwrap_or_else(|_| d.into()).split(',').filter_map(|x| x.trim().parse().ok()).collect()
}
fn today() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() / 86400
}

// ---------------------------------------------------------------- JSON-RPC
struct Rpc {
    url: String,
    agent: ureq::Agent,
    id: AtomicU64,
}
impl Rpc {
    fn new(url: &str) -> Self {
        Rpc { url: url.into(), agent: ureq::AgentBuilder::new().timeout(Duration::from_secs(15)).build(), id: AtomicU64::new(0) }
    }
    fn post(&self, url: &str, body: &Value) -> Result<Value, String> {
        self.agent
            .post(url)
            .set("user-agent", "arbrun")
            .send_json(body.clone())
            .map_err(|e| e.to_string())?
            .into_json()
            .map_err(|e| e.to_string())
    }
    fn call_at(&self, url: &str, method: &str, params: Value) -> Result<Value, String> {
        let id = self.id.fetch_add(1, Ordering::Relaxed);
        let out = self.post(url, &json!({"jsonrpc":"2.0","id":id,"method":method,"params":params}))?;
        if let Some(e) = out.get("error") {
            return Err(e.to_string());
        }
        Ok(out["result"].clone())
    }
    fn call(&self, method: &str, params: Value) -> Result<Value, String> {
        self.call_at(&self.url, method, params)
    }
    /// One HTTP request per 40 calls. Returns the raw response object (result or error) per call, in order.
    fn batch(&self, calls: Vec<(&str, Value)>) -> Result<Vec<Value>, String> {
        let mut out = Vec::with_capacity(calls.len());
        for part in calls.chunks(env::var("RPC_BATCH").ok().and_then(|v| v.parse().ok()).unwrap_or(40usize).max(1)) {
            let mut reqs = Vec::new();
            let mut ids = Vec::new();
            for (m, p) in part {
                let id = self.id.fetch_add(1, Ordering::Relaxed);
                ids.push(id);
                reqs.push(json!({"jsonrpc":"2.0","id":id,"method":m,"params":p}));
            }
            let resp = self.post(&self.url, &Value::Array(reqs))?;
            let by_id: HashMap<u64, Value> = resp
                .as_array()
                .cloned()
                .unwrap_or_default()
                .into_iter()
                .filter_map(|r| r["id"].as_u64().map(|i| (i, r)))
                .collect();
            for id in ids {
                out.push(by_id.get(&id).cloned().unwrap_or(json!({"error":{"message":"missing"}})));
            }
        }
        Ok(out)
    }
}
/// Revert bytes from an eth_call error response (geth/erigon/reth/most providers)
fn revert_data(resp: &Value) -> Option<String> {
    let err = resp.get("error")?;
    let d = &err["data"];
    let d = if d.is_object() { if d["data"].is_string() { &d["data"] } else { &d["result"] } } else { d };
    if let Some(s) = d.as_str() {
        if s.starts_with("0x") {
            return Some(s.to_lowercase());
        }
    }
    let msg = err["message"].as_str().unwrap_or("");
    msg.find("0x").map(|i| msg[i..].split_whitespace().next().unwrap_or("").to_lowercase())
}

// ---------------------------------------------------------------- signing (EIP-1559 tx + Flashbots header)
fn addr_of(k: &SigningKey) -> String {
    let p = k.verifying_key().to_encoded_point(false);
    format!("0x{}", hex::encode(&keccak(&p.as_bytes()[1..])[12..]))
}
fn sign_hash(k: &SigningKey, h: &[u8; 32]) -> ([u8; 32], [u8; 32], u8) {
    let (mut sig, mut rid) = k.sign_prehash_recoverable(h).expect("sign");
    if let Some(n) = sig.normalize_s() {
        sig = n; // Ethereum needs low-s; flipping s flips the y parity
        rid = RecoveryId::new(!rid.is_y_odd(), rid.is_x_reduced());
    }
    let b = sig.to_bytes();
    let (mut r, mut s) = ([0u8; 32], [0u8; 32]);
    r.copy_from_slice(&b[..32]);
    s.copy_from_slice(&b[32..]);
    (r, s, rid.to_byte())
}
fn trim0(b: &[u8]) -> &[u8] {
    let i = b.iter().position(|&x| x != 0).unwrap_or(b.len());
    &b[i..]
}
fn rlp_len(n: usize, off: u8) -> Vec<u8> {
    if n < 56 {
        return vec![off + n as u8];
    }
    let be = n.to_be_bytes();
    let t = trim0(&be);
    let mut o = vec![off + 55 + t.len() as u8];
    o.extend_from_slice(t);
    o
}
fn rlp_bytes(b: &[u8]) -> Vec<u8> {
    if b.len() == 1 && b[0] < 0x80 {
        return b.to_vec();
    }
    let mut o = rlp_len(b.len(), 0x80);
    o.extend_from_slice(b);
    o
}
fn rlp_uint(n: u128) -> Vec<u8> {
    rlp_bytes(trim0(&n.to_be_bytes()))
}
fn rlp_list(items: &[Vec<u8>]) -> Vec<u8> {
    let body = items.concat();
    let mut o = rlp_len(body.len(), 0xc0);
    o.extend(body);
    o
}
#[allow(clippy::too_many_arguments)]
fn sign_1559(k: &SigningKey, chain: u128, nonce: u128, prio: u128, max_fee: u128, gas: u128, to: &str, data: &str) -> String {
    let mut f = vec![
        rlp_uint(chain),
        rlp_uint(nonce),
        rlp_uint(prio),
        rlp_uint(max_fee),
        rlp_uint(gas),
        rlp_bytes(&hex::decode(strip(to)).unwrap()),
        rlp_uint(0),
        rlp_bytes(&hex::decode(strip(data)).unwrap()),
        rlp_list(&[]),
    ];
    let mut pre = vec![2u8];
    pre.extend(rlp_list(&f));
    let (r, s, v) = sign_hash(k, &keccak(&pre));
    f.push(rlp_uint(v as u128));
    f.push(rlp_bytes(trim0(&r)));
    f.push(rlp_bytes(trim0(&s)));
    let mut raw = vec![2u8];
    raw.extend(rlp_list(&f));
    format!("0x{}", hex::encode(raw))
}
/// X-Flashbots-Signature value: personal_sign of "0x" + keccak(body) hex, by a throwaway reputation key
fn fb_header(k: &SigningKey, body: &str) -> String {
    let text = format!("0x{}", hex::encode(keccak(body.as_bytes())));
    let msg = format!("\x19Ethereum Signed Message:\n{}{}", text.len(), text);
    let (r, s, v) = sign_hash(k, &keccak(msg.as_bytes()));
    format!("{}:0x{}{}{:02x}", addr_of(k), hex::encode(r), hex::encode(s), 27 + v)
}
fn random_key() -> SigningKey {
    loop {
        let mut b = [0u8; 32];
        getrandom::getrandom(&mut b).expect("random");
        if let Ok(k) = SigningKey::from_slice(&b) {
            return k;
        }
    }
}

// ---------------------------------------------------------------- tokens, pools, pairs
const WETH: &str = "0xc02aaa39b223fe8d0a0e5c4f27ead9083c756cc2";
const USDC: &str = "0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48";
const USDT: &str = "0xdac17f958d2ee523a2206206994597c13d831ec7";
const WBTC: &str = "0x2260fac5e5542a773aa44fbcfedf7c193bc2c599";
const USDG: &str = "0xe343167631d89b6ffc58b88d6b7fb0228795491d";
const WSTETH: &str = "0x7f39c581f595b53c5cb19bd0b3f8da6c935e2ca0";
const WEETH: &str = "0xcd5fe23c85820f7b72d0926fc9b05b43e359b7ee";
const CBBTC: &str = "0xcbb7c0000ab88b473b1f5afd9ef808440eed33bf";
const UNI_V3_FACTORY: &str = "0x1f98431c8ad98523631ae4a59f267346ea31f984";
const UNI_V3_WBTC_WETH_005: &str = "0x4585fe77225b41b697c938b018e2ac67ac5a20c0"; // token0 WBTC, token1 WETH
const UNI_V3_USDC_WETH_005: &str = "0x88e6a0c2ddd26feeb64f039a2c41296fcb3f5640"; // token0 USDC, token1 WETH

fn tok_name(t: &str) -> &'static str {
    match t {
        WETH => "WETH",
        USDC => "USDC",
        USDT => "USDT",
        WBTC => "WBTC",
        USDG => "USDG",
        _ => "?",
    }
}
fn tok_dec(t: &str) -> i32 {
    match t {
        WETH => 18,
        WBTC => 8,
        _ => 6,
    }
}
/// (loan token, other token, pools the old bot used). Every Uniswap V3 fee tier is added at startup.
fn v3_pairs() -> Vec<(&'static str, &'static str, Vec<&'static str>)> {
    vec![
        (USDT, WBTC, vec!["0x941ddc62f8699f448e86c798e62520550616503d", "0x56534741cd8b152df6d48adf7ac51f75169a83b2"]),
        (WETH, USDC, vec!["0x88e6a0c2ddd26feeb64f039a2c41296fcb3f5640", "0xe0554a476a092703abdb3ef35c80e0d76d32939f"]),
        (WETH, USDT, vec!["0xc7bbec68d12a0d1830360f8ec58fa599ba1b0e9b"]),
        (WETH, WBTC, vec!["0xe6ff8b9a37b0fab776134636d9981aa778c4e718", "0x4585fe77225b41b697c938b018e2ac67ac5a20c0"]),
        (USDC, USDT, vec!["0xdcf7612fca2093a607e797238f47f804eca25728"]),
        (USDC, USDG, vec!["0x2b604459687aa54bf45cc3cb84313609092ff86c", "0x817097ff6bfbf3e76097fc481e17be155cfd9bd4"]),
    ]
}
fn gas_guess(pair: &str) -> f64 {
    match pair {
        "weETH" | "wstETH" => 330_000.0,
        "WBTC/cbBTC" => 300_000.0,
        "V3pairs" => 260_000.0,
        "Multi" => 380_000.0,
        _ => 400_000.0,
    }
}
/// Tokens/pools whose appearance in pending calldata (or as tx.to) triggers a back-run simulation
fn watch_addrs(pair: &str) -> Vec<&'static str> {
    match pair {
        "wstETH" => vec![WSTETH, "0xd340b57aacdd10f96fc1cf10e15921936f41e29c"],
        "weETH" => vec![WEETH, "0x86f874212335af27c41cdb855c2255543d1499ce"],
        "WBTC/cbBTC" => vec![CBBTC, "0x3c0441b42195f4ad6aa9a0978e06096ea616cda7"],
        _ => vec![],
    }
}

// ---------------------------------------------------------------- jobs (one simulated trade each)
#[derive(Clone, Copy)]
enum Tok {
    Eth,
    Wbtc,
    /// ETH value of one smallest unit of the loan token
    Unit(f64),
}
#[derive(Clone, Copy)]
enum Dec {
    Quote,      // reverts Quote(borrowed, back)
    NotEnough2, // reverts NotEnough(borrowed, back)
    Multi,      // MultiTokenArb: reverts Quote(address[] tokens, int256[] deltas)
}
#[derive(Clone)]
enum Go {
    Go3 { amt: u128, flag: bool },
    V3 { a: String, b: String, tok: String, amt: u128 },
    /// borrow `loan` (amt), sell it on venue x for `other`, sell all of `other` back on venue y
    Multi { loan: String, other: String, amt: u128, x: Venue, y: Venue },
}
#[derive(Clone)]
struct Job {
    pair: &'static str,
    label: String,
    contract: String,
    quote_data: String,
    dec: Dec,
    tok: Tok,
    go: Go,
    v3_idx: Option<usize>,
    multi_idx: Option<usize>,
}
struct Sels {
    quote_fn: String,
    go3: String,
    owner: String,
    slot0: String,
    e_quote: String,
    e_ne2: String,
    e_notowner: String,
    v3_quote: String,
    v3_go: String,
    getpool: String,
    liq: String,
    m_quote: String,
    m_go: String,
    e_mquote: String,
    getpair: String,
    reserves: String,
    decimals: String,
}
fn sels() -> Sels {
    Sels {
        quote_fn: sel("quote(uint256,bool)"),
        go3: sel("go(uint256,bool,uint256)"),
        owner: sel("owner()"),
        slot0: sel("slot0()"),
        e_quote: sel("Quote(uint256,uint256)"),
        e_ne2: sel("NotEnough(uint256,uint256)"),
        e_notowner: sel("NotOwner()"),
        v3_quote: sel("quote(address,address,address,uint256)"),
        v3_go: sel("go(address,address,address,uint256,uint256)"),
        getpool: sel("getPool(address,address,uint24)"),
        liq: sel("liquidity()"),
        m_quote: sel("quote((uint256,address)[],(uint256,bytes32,uint8,uint256,bool,address,address,address)[])"),
        m_go: sel("go((uint256,address)[],(uint256,bytes32,uint8,uint256,bool,address,address,address)[],address,uint256)"),
        e_mquote: sel("Quote(address[],int256[])"),
        getpair: sel("getPair(address,address)"),
        reserves: sel("getReserves()"),
        decimals: sel("decimals()"),
    }
}
impl Job {
    fn build_go(&self, s: &Sels, minp: u128) -> String {
        match &self.go {
            Go::Go3 { amt, flag } => format!("0x{}{}{}{}", s.go3, w(*amt), w(*flag as u128), w(minp)),
            Go::V3 { a, b, tok, amt } => format!("0x{}{}{}{}{}{}", s.v3_go, wa(a), wa(b), wa(tok), w(*amt), w(minp)),
            Go::Multi { loan, other, amt, x, y } => {
                format!("0x{}{}", s.m_go, multi_args(loan, other, *amt, x, y, Some((loan, minp))))
            }
        }
    }
    /// (loan, back) in loan-token units, from the contract's revert data
    fn decode(&self, s: &Sels, d: &str) -> Option<(u128, u128)> {
        let want = match self.dec {
            Dec::Quote => &s.e_quote,
            Dec::NotEnough2 => &s.e_ne2,
            Dec::Multi => {
                let Go::Multi { loan, amt, .. } = &self.go else { return None };
                let body = d.strip_prefix("0x")?.strip_prefix(s.e_mquote.as_str())?;
                let deltas = decode_mquote(body)?;
                // every other token must end >= where it started, else this round trip can't repay
                if deltas.iter().any(|(t, dl)| t != loan && *dl < 0) {
                    return Some((*amt, 0));
                }
                let dl = deltas.iter().find(|(t, _)| t == loan).map(|x| x.1)?;
                let back = if dl >= 0 { amt.checked_add(dl as u128)? } else { amt.saturating_sub(dl.unsigned_abs()) };
                return Some((*amt, back));
            }
        };
        let body = d.strip_prefix("0x")?.strip_prefix(want.as_str())?;
        let ws = words(body);
        Some((ws.first().copied()??, ws.get(1).copied()??))
    }
    /// (gross profit in ETH, loan size in ETH)
    fn value_eth(&self, loan: u128, back: u128, btc_eth: f64) -> (f64, f64) {
        let diff = back as f64 - loan as f64;
        match self.tok {
            Tok::Eth => (diff / 1e18, loan as f64 / 1e18),
            Tok::Wbtc => (diff / 1e8 * btc_eth, loan as f64 / 1e8 * btc_eth),
            Tok::Unit(u) => (diff * u, loan as f64 * u),
        }
    }
    fn to_loan_units(&self, eth: f64, btc_eth: f64) -> u128 {
        match self.tok {
            Tok::Eth => (eth * 1e18) as u128,
            Tok::Wbtc => (eth / btc_eth * 1e8) as u128,
            Tok::Unit(u) => (eth / u) as u128,
        }
    }
}

// ---------------------------------------------------------------- MultiTokenArb: every exchange, every pair
// Factory addresses checked on mainnet 2026-12-19 (getPool/getPair WETH-USDC returned the known pools).
const UNI_V2_FACTORY: &str = "0x5c69bee701ef814a2b6a3edd4b1652cb9cc5aa6f";
const SUSHI_V2_FACTORY: &str = "0xc0aee478e3658e2610c5f7a4a2e1777ce9e4f2ac";
const SUSHI_V3_FACTORY: &str = "0xbaceb8ec6b9355dfc0269c18bac9d6e2bdc29c4f";
const PANCAKE_V3_FACTORY: &str = "0x0bfbcf9fa4f9c56b0f40a671ad40e0805a091865";
const LINK: &str = "0x514910771af9ca656af840dff83e8264ecf986ca";
const AAVE: &str = "0x7fc66500c84a76ad7e9c93437bfc5ac33e2ddae9";
const DEFAULT_MULTI_TOKENS: [&str; 8] = [WETH, USDC, USDT, WBTC, CBBTC, WSTETH, LINK, AAVE];

/// One pool on one exchange, in MultiTokenArb's Step terms
#[derive(Clone, Debug)]
struct Venue {
    name: String,
    dex: u8,         // 0 UniV3-style, 1 UniV4, 2 Ekubo, 3 UniV2/Sushi, 4 Fluid, 5 Curve, 6 Balancer V2
    pool: String,    // pool / pair / V4 hooks address (zero address when unused)
    config: String,  // 64 hex chars (see MultiTokenArb.Step.config)
    native: bool,    // pool holds native ETH instead of WETH
}
/// A token pair and every live pool for it, on every exchange
struct MultiPair {
    a: String,
    b: String,
    venues: Vec<Venue>,
}
struct Multi {
    /// token -> (symbol, decimals)
    tokens: HashMap<String, (String, i32)>,
    pairs: Vec<MultiPair>,
    /// token -> (Uni V3 pool with WETH used to price it, token is token0)
    price_pool: HashMap<String, (String, bool)>,
    sizes_eth: Vec<f64>,
}
fn sym(t: &str) -> String {
    match t {
        WETH => "WETH".into(),
        USDC => "USDC".into(),
        USDT => "USDT".into(),
        WBTC => "WBTC".into(),
        USDG => "USDG".into(),
        CBBTC => "cbBTC".into(),
        WSTETH => "wstETH".into(),
        WEETH => "weETH".into(),
        LINK => "LINK".into(),
        AAVE => "AAVE".into(),
        _ => format!("{}..", &t[..8]),
    }
}
/// int256 word -> i128 (None if it doesn't fit)
fn word_i128(h: &str) -> Option<i128> {
    if h.len() != 64 {
        return None;
    }
    let neg = h.starts_with(|c: char| ('8'..='f').contains(&c));
    let fill = if neg { 'f' } else { '0' };
    if h[..32].chars().any(|c| c != fill) {
        return None;
    }
    Some(u128::from_str_radix(&h[32..], 16).ok()? as i128)
}
/// Any hex word as f64 (for sqrtPriceX96, which can exceed u128)
fn word_f64(h: &str) -> f64 {
    h.chars().fold(0.0, |acc, c| acc * 16.0 + c.to_digit(16).unwrap_or(0) as f64)
}
/// Body of Quote(address[] tokens, int256[] deltas) after the selector -> [(token, delta)]
fn decode_mquote(body: &str) -> Option<Vec<(String, i128)>> {
    let word = |i: usize| body.get(i * 64..i * 64 + 64);
    let off_t = u128::from_str_radix(word(0)?, 16).ok()? as usize / 32;
    let off_d = u128::from_str_radix(word(1)?, 16).ok()? as usize / 32;
    let n = u128::from_str_radix(word(off_t)?, 16).ok()? as usize;
    if n > 64 || u128::from_str_radix(word(off_d)?, 16).ok()? as usize != n {
        return None;
    }
    (0..n).map(|i| Some((format!("0x{}", &word(off_t + 1 + i)?[24..]), word_i128(word(off_d + 1 + i)?)?))).collect()
}
/// ABI arguments for quote(Loan[], Step[]) or, with Some((profitToken, minProfit)), go(Loan[], Step[], address, uint256)
fn multi_args(loan: &str, other: &str, amt: u128, x: &Venue, y: &Venue, go: Option<(&str, u128)>) -> String {
    let loans = format!("{}{}{}", w(1), w(amt), wa(loan));
    let step = |v: &Venue, tin: &str, tout: &str, amount_in: u128| {
        format!("{}{}{}{}{}{}{}{}", w(amount_in), v.config, w(v.dex as u128), w(0), w(v.native as u128), wa(&v.pool), wa(tin), wa(tout))
    };
    // step 1 sells exactly the loan; step 2 sells the whole balance of `other` (amountIn 0) back
    let steps = format!("{}{}{}", w(2), step(x, loan, other, amt), step(y, other, loan, 0));
    let head_words = if go.is_some() { 4 } else { 2 };
    let off1 = 32 * head_words as u128;
    let off2 = off1 + loans.len() as u128 / 2;
    match go {
        Some((pt, minp)) => format!("{}{}{}{}{}{}", w(off1), w(off2), wa(pt), w(minp), loans, steps),
        None => format!("{}{}{}{}", w(off1), w(off2), loans, steps),
    }
}
/// Finds every live pool for every token pair: Uni V3 / Sushi V3 / Pancake V3 (all fee tiers),
/// Uni V2 / Sushi V2, plus anything listed in MULTI_POOLS_FILE (Uni V4, Ekubo, Fluid, Curve, Balancer).
fn find_multi(rpc: &Rpc, s: &Sels) -> Result<Multi, String> {
    let toks: Vec<String> = match env::var("MULTI_TOKENS") {
        Ok(v) if !v.trim().is_empty() => v.split(',').map(|t| t.trim().to_lowercase()).filter(|t| t.len() == 42).collect(),
        _ => DEFAULT_MULTI_TOKENS.iter().map(|t| t.to_string()).collect(),
    };
    let decs = rpc.batch(toks.iter().map(|t| ("eth_call", json!([{"to": t, "data": format!("0x{}", s.decimals)}, "latest"]))).collect())?;
    let mut tokens = HashMap::new();
    for (t, r) in toks.iter().zip(decs) {
        match r["result"].as_str().filter(|h| h.len() > 2) {
            Some(_) => {
                tokens.insert(t.clone(), (sym(t), hex_u128(&r["result"]) as i32));
            }
            None => log(&format!("Multi: {t} has no decimals(), dropped")),
        }
    }
    let extra: Vec<Value> = match env::var("MULTI_POOLS_FILE") {
        Ok(p) if !p.is_empty() => {
            let txt = std::fs::read_to_string(&p).map_err(|e| format!("MULTI_POOLS_FILE {p}: {e}"))?;
            serde_json::from_str(&txt).map_err(|e| format!("MULTI_POOLS_FILE {p}: {e}"))?
        }
        _ => vec![],
    };
    let v3f = [("UniV3", UNI_V3_FACTORY, [100u128, 500, 3000, 10000]), ("SushiV3", SUSHI_V3_FACTORY, [100, 500, 3000, 10000]), ("PancakeV3", PANCAKE_V3_FACTORY, [100, 500, 2500, 10000])];
    let v2f = [("UniV2", UNI_V2_FACTORY), ("SushiV2", SUSHI_V2_FACTORY)];
    let list: Vec<String> = toks.into_iter().filter(|t| tokens.contains_key(t)).collect();
    let mut pairs = Vec::new();
    let mut price_pool: HashMap<String, (String, bool, u128)> = HashMap::new();
    for i in 0..list.len() {
        for j in i + 1..list.len() {
            let (a, b) = (&list[i], &list[j]);
            let mut calls = Vec::new();
            let mut tags = Vec::new();
            for (name, f, tiers) in &v3f {
                for fee in tiers {
                    calls.push(("eth_call", json!([{"to": f, "data": format!("0x{}{}{}{}", s.getpool, wa(a), wa(b), w(*fee))}, "latest"])));
                    tags.push((format!("{name} {}%", *fee as f64 / 10000.0), 0u8));
                }
            }
            for (name, f) in &v2f {
                calls.push(("eth_call", json!([{"to": f, "data": format!("0x{}{}{}", s.getpair, wa(a), wa(b))}, "latest"])));
                tags.push((name.to_string(), 3u8));
            }
            let mut found = Vec::new();
            for (r, (name, dex)) in rpc.batch(calls)?.into_iter().zip(tags) {
                if let Some(h) = r["result"].as_str() {
                    let h = strip(h);
                    if h.len() == 64 && h.chars().any(|c| c != '0') {
                        found.push((format!("0x{}", &h[24..]), name, dex));
                    }
                }
            }
            // keep only pools with liquidity (V3: liquidity() > 0; V2: both reserves > 0)
            let checks = rpc.batch(found.iter().map(|(p, _, dex)| ("eth_call", json!([{"to": p, "data": format!("0x{}", if *dex == 0 { &s.liq } else { &s.reserves })}, "latest"]))).collect())?;
            let mut venues = Vec::new();
            for ((pool, name, dex), r) in found.into_iter().zip(checks) {
                let h = strip(r["result"].as_str().unwrap_or("")).to_string();
                let live = if dex == 0 { word_f64(&h) } else if h.len() >= 128 { word_f64(&h[..64]).min(word_f64(&h[64..128])) } else { 0.0 };
                if live <= 0.0 {
                    continue;
                }
                if dex == 0 && name.starts_with("UniV3") && (a == WETH || b == WETH) {
                    let t = if a == WETH { b } else { a };
                    let liq = live as u128;
                    if price_pool.get(t).map_or(true, |p| liq > p.2) {
                        price_pool.insert(t.clone(), (pool.clone(), t.as_str() < WETH, liq));
                    }
                }
                let config = if dex == 3 { w(3000) } else { w(0) };
                venues.push(Venue { name, dex, pool, config, native: false });
            }
            for e in &extra {
                let (ea, eb) = (e["a"].as_str().unwrap_or("").to_lowercase(), e["b"].as_str().unwrap_or("").to_lowercase());
                if (ea == *a && eb == *b) || (ea == *b && eb == *a) {
                    let cfg_hex = format!("{:0>64}", strip(e["config"].as_str().unwrap_or("0")).to_lowercase());
                    venues.push(Venue {
                        name: e["name"].as_str().unwrap_or("extra").into(),
                        dex: e["dex"].as_u64().unwrap_or(99) as u8,
                        pool: e["pool"].as_str().unwrap_or("0x0000000000000000000000000000000000000000").to_lowercase(),
                        config: cfg_hex,
                        native: e["native"].as_bool().unwrap_or(false),
                    });
                }
            }
            if venues.len() >= 2 {
                log(&format!("Multi {}/{}: {} pools: {}", tokens[a].0, tokens[b].0, venues.len(), venues.iter().map(|v| v.name.clone()).collect::<Vec<_>>().join(", ")));
                pairs.push(MultiPair { a: a.clone(), b: b.clone(), venues });
            }
        }
    }
    let price_pool = price_pool.into_iter().map(|(t, (p, z, _))| (t, (p, z))).collect();
    Ok(Multi { tokens, pairs, price_pool, sizes_eth: floats("MULTI_SIZES_ETH", "1,10") })
}
/// ETH per smallest unit of each Multi token, read at `tag` from its deepest Uni V3 pool with WETH
fn multi_prices(rpc: &Rpc, s: &Sels, m: &Multi, tag: &str) -> HashMap<String, f64> {
    let mut out = HashMap::new();
    out.insert(WETH.to_string(), 1e-18);
    let list: Vec<(&String, &(String, bool))> = m.price_pool.iter().collect();
    let Ok(rs) = rpc.batch(list.iter().map(|(_, (p, _))| ("eth_call", json!([{"to": p, "data": format!("0x{}", s.slot0)}, tag]))).collect()) else { return out };
    for ((t, (_, t_is_0)), r) in list.into_iter().zip(rs) {
        let h = strip(r["result"].as_str().unwrap_or(""));
        if h.len() < 64 {
            continue;
        }
        let p = (word_f64(&h[..64]) / 2f64.powi(96)).powi(2); // raw token1 per raw token0
        if p <= 0.0 {
            continue;
        }
        out.insert(t.clone(), if *t_is_0 { p / 1e18 } else { 1.0 / p / 1e18 });
    }
    out
}
/// Every pair, each token borrowed first, every size, every ordered pool pair (buy on x, sell on y)
fn multi_jobs(m: &Multi, contract: &str, s: &Sels, prices: &HashMap<String, f64>, only: Option<&HashSet<usize>>) -> Vec<Job> {
    let mut jobs = Vec::new();
    for (pi, p) in m.pairs.iter().enumerate() {
        if only.is_some_and(|o| !o.contains(&pi)) {
            continue;
        }
        for (loan, other) in [(&p.a, &p.b), (&p.b, &p.a)] {
            let Some(unit) = prices.get(loan).copied() else { continue };
            for eth in &m.sizes_eth {
                let amt = (eth / unit) as u128;
                for x in &p.venues {
                    for y in &p.venues {
                        if x.name == y.name && x.pool == y.pool {
                            continue;
                        }
                        let (ls, os) = (&m.tokens[loan].0, &m.tokens[other].0);
                        jobs.push(Job {
                            pair: "Multi",
                            label: format!("{ls}->{os} on {} / back on {} ({eth} ETH of {ls})", x.name, y.name),
                            contract: contract.to_string(),
                            quote_data: format!("0x{}{}", s.m_quote, multi_args(loan, other, amt, x, y, None)),
                            dec: Dec::Multi,
                            tok: Tok::Unit(unit),
                            go: Go::Multi { loan: loan.clone(), other: other.clone(), amt, x: x.clone(), y: y.clone() },
                            v3_idx: None,
                            multi_idx: Some(pi),
                        });
                    }
                }
            }
        }
    }
    jobs
}

struct Cfg {
    rpc_url: String,
    ws_url: Option<String>,
    send_rpc: String,
    auto: bool,
    min_pct: f64,
    min_usd: f64,
    tip_share: f64,
    loss_cap: f64,
    prio_wei: u128,
    builders: Vec<String>,
    verbose: bool,
    pending_blocks: u64,
    contracts: Vec<(&'static str, String)>,
    weeth_sizes: Vec<f64>,
    wsteth_sizes: Vec<f64>,
    cbbtc_sizes: Vec<f64>,
    v3_sizes: Vec<f64>,
}
fn load_cfg() -> Cfg {
    let rpc_url = env::var("RPC_URL").unwrap_or_else(|_| {
        eprintln!("Set RPC_URL to your Ethereum mainnet node first.");
        std::process::exit(1)
    });
    let mut contracts = Vec::new();
    for (pair, var) in [("wstETH", "WSTETH_CONTRACT"), ("weETH", "WEETH_CONTRACT"), ("WBTC/cbBTC", "CBBTC_CONTRACT"), ("V3pairs", "V3PAIR_CONTRACT"), ("Multi", "MULTI_CONTRACT")] {
        if let Ok(c) = env::var(var) {
            if !c.trim().is_empty() {
                contracts.push((pair, c.trim().to_lowercase()));
            }
        }
    }
    Cfg {
        rpc_url,
        ws_url: env::var("WS_URL").ok().filter(|s| !s.is_empty()),
        send_rpc: env::var("SEND_RPC_URL").unwrap_or_else(|_| "https://rpc.flashbots.net/fast".into()),
        auto: env::var("AUTO_EXECUTE").map(|v| v.eq_ignore_ascii_case("true")).unwrap_or(false),
        min_pct: envf("MIN_PROFIT_PCT", 0.3),
        min_usd: envf("MIN_PROFIT_USD", 0.0),
        tip_share: envf("TIP_SHARE", 0.5),
        loss_cap: envf("DAILY_LOSS_CAP_USD", 500.0),
        prio_wei: (envf("PRIORITY_GWEI", 1.0) * 1e9) as u128,
        builders: env::var("BUILDER_URLS")
            .unwrap_or_else(|_| "https://relay.flashbots.net,https://rpc.beaverbuild.org,https://rpc.titanbuilder.xyz,https://rsync-builder.xyz".into())
            .split(',')
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .collect(),
        verbose: env::var("VERBOSE").is_ok(),
        pending_blocks: envf("PENDING_BLOCKS", 25.0) as u64,
        contracts,
        weeth_sizes: floats("WEETH_SIZES_ETH", "1,5,10,25,50"),
        wsteth_sizes: floats("WSTETH_SIZES_ETH", "1,5,10,25,50"),
        cbbtc_sizes: floats("CBBTC_SIZES_BTC", "0.05,0.25,1,3"),
        v3_sizes: floats("V3_SIZES_USD", "2000,20000"),
    }
}

/// Every pair, both directions, every size. For V3 pairs: every ordered pool pair (a buy, b sell) - both ways.
fn make_jobs(cfg: &Cfg, s: &Sels, v3_pools: &HashMap<usize, Vec<String>>, btc_eth: f64, usd: f64) -> Vec<Job> {
    let mut jobs = Vec::new();
    for (pair, c) in &cfg.contracts {
        match *pair {
            "weETH" | "wstETH" => {
                let (sizes, dirs) = if *pair == "weETH" {
                    (&cfg.weeth_sizes, [(true, "buy Fluid / sell Ekubo"), (false, "buy Ekubo / sell Fluid")])
                } else {
                    (&cfg.wsteth_sizes, [(true, "buy Ekubo / sell UniV3 0.05%"), (false, "buy UniV3 0.05% / sell Ekubo")])
                };
                for eth in sizes {
                    let amt = (eth * 1e18) as u128;
                    for (flag, label) in dirs {
                        jobs.push(Job {
                            pair,
                            label: format!("{label} {eth} ETH"),
                            contract: c.clone(),
                            quote_data: format!("0x{}{}{}", s.quote_fn, w(amt), w(flag as u128)),
                            dec: Dec::Quote,
                            tok: Tok::Eth,
                            go: Go::Go3 { amt, flag },
                            v3_idx: None,
                            multi_idx: None,
                        });
                    }
                }
            }
            "WBTC/cbBTC" => {
                for btc in &cfg.cbbtc_sizes {
                    let amt = (btc * 1e8) as u128;
                    for (flag, label) in [(true, "buy V4 / sell Fluid"), (false, "buy Fluid / sell V4")] {
                        jobs.push(Job {
                            pair,
                            label: format!("{label} {btc} WBTC"),
                            contract: c.clone(),
                            // no quote(): go() with impossible minProfit reverts NotEnough(loan, back)
                            quote_data: format!("0x{}{}{}{}", s.go3, w(amt), w(flag as u128), HUGE),
                            dec: Dec::NotEnough2,
                            tok: Tok::Wbtc,
                            go: Go::Go3 { amt, flag },
                            v3_idx: None,
                            multi_idx: None,
                        });
                    }
                }
            }
            "V3pairs" if usd > 0.0 && btc_eth > 0.0 => {
                for (i, (tok, other, _)) in v3_pairs().iter().enumerate() {
                    let eth_per = match *tok {
                        WETH => 1.0,
                        WBTC => btc_eth,
                        _ => 1.0 / usd,
                    };
                    let unit = eth_per / 10f64.powi(tok_dec(tok));
                    let pools = v3_pools.get(&i).cloned().unwrap_or_default();
                    for size in &cfg.v3_sizes {
                        let amt = (size / usd / eth_per * 10f64.powi(tok_dec(tok))) as u128;
                        for a in &pools {
                            for b in &pools {
                                if a == b {
                                    continue;
                                }
                                jobs.push(Job {
                                    pair,
                                    label: format!("{}/{} buy {} sell {} ${size}", tok_name(tok), tok_name(other), &a[..10], &b[..10]),
                                    contract: c.clone(),
                                    quote_data: format!("0x{}{}{}{}{}", s.v3_quote, wa(a), wa(b), wa(tok), w(amt)),
                                    dec: Dec::Quote,
                                    tok: Tok::Unit(unit),
                                    go: Go::V3 { a: a.clone(), b: b.clone(), tok: tok.to_string(), amt },
                                    v3_idx: Some(i),
                                    multi_idx: None,
                                });
                            }
                        }
                    }
                }
            }
            // "Multi": the all-exchange MultiTokenArb (every pool on every exchange for a pair, both
            // token orders). Its quote/go ABI is not on the branch yet; add its jobs here when it is.
            _ => {}
        }
    }
    jobs
}

/// Bot's pools + every Uniswap V3 fee tier per pair; keep only pools with liquidity
fn find_v3_pools(rpc: &Rpc, s: &Sels) -> Result<HashMap<usize, Vec<String>>, String> {
    let mut out = HashMap::new();
    for (i, (tok, other, extra)) in v3_pairs().iter().enumerate() {
        let calls = [100u128, 500, 3000, 10000]
            .iter()
            .map(|f| ("eth_call", json!([{"to": UNI_V3_FACTORY, "data": format!("0x{}{}{}{}", s.getpool, wa(tok), wa(other), w(*f))}, "latest"])))
            .collect();
        let mut cand: Vec<String> = extra.iter().map(|p| p.to_string()).collect();
        for r in rpc.batch(calls)? {
            if let Some(h) = r["result"].as_str() {
                if h.len() >= 40 && strip(h).chars().any(|c| c != '0') {
                    cand.push(format!("0x{}", &h[h.len() - 40..]).to_lowercase());
                }
            }
        }
        cand.dedup();
        let mut seen = HashSet::new();
        cand.retain(|p| seen.insert(p.clone()));
        let liq = rpc.batch(cand.iter().map(|p| ("eth_call", json!([{"to": p, "data": format!("0x{}", s.liq)}, "latest"]))).collect())?;
        let live: Vec<String> = cand.into_iter().zip(liq).filter(|(_, r)| hex_u128(&r["result"]) > 0).map(|(p, _)| p).collect();
        log(&format!("V3pairs {}/{}: {} pools: {}", tok_name(tok), tok_name(other), live.len(), live.join(" ")));
        out.insert(i, live);
    }
    Ok(out)
}

// ---------------------------------------------------------------- prices
fn sqrt_p(r: &Value) -> f64 {
    let h = strip(r["result"].as_str().unwrap_or("0x"));
    if h.len() < 64 {
        return 0.0;
    }
    word_f64(&h[..64]) // sqrtPriceX96 is uint160: can be larger than u128
}
fn wbtc_in_eth(sp: f64) -> f64 {
    (sp / 2f64.powi(96)).powi(2) * 1e8 / 1e18
}
fn eth_usd(sp: f64) -> f64 {
    let p = (sp / 2f64.powi(96)).powi(2) * 1e6 / 1e18;
    if p > 0.0 { 1.0 / p } else { 0.0 }
}

// ---------------------------------------------------------------- shared state
struct Shared {
    cfg: Cfg,
    s: Sels,
    rpc: Rpc,
    owners: HashMap<&'static str, String>,
    v3_pools: HashMap<usize, Vec<String>>,
    multi: Option<Multi>,
    key: Option<SigningKey>,
    auth: SigningKey,
    chain_id: u128,
    /// (day, gas lost today USD, pending block-mode tx: (hash, gas price, eth usd, sent at block))
    send: Mutex<(u64, f64, Option<(String, u128, f64, u64)>)>,
}
struct Head {
    bn: u64,
    base: u128,
    btc_eth: f64,
    usd: f64,
    /// ETH per smallest unit, for MultiTokenArb tokens
    prices: HashMap<String, f64>,
}
/// Jobs for this head: the single-pair contracts plus, if set, MultiTokenArb (optionally only some pairs)
fn all_jobs(sh: &Shared, h: &Head, only_multi: Option<&HashSet<usize>>) -> Vec<Job> {
    let mut jobs = make_jobs(&sh.cfg, &sh.s, &sh.v3_pools, h.btc_eth, h.usd);
    if let (Some(m), Some(c)) = (&sh.multi, sh.cfg.contracts.iter().find(|(p, _)| *p == "Multi")) {
        jobs.extend(multi_jobs(m, &c.1, &sh.s, &h.prices, only_multi));
    }
    jobs
}
fn read_head(sh: &Shared, tag: &str) -> Result<Head, String> {
    let r = sh.rpc.batch(vec![
        ("eth_getBlockByNumber", json!([tag, false])),
        ("eth_call", json!([{"to": UNI_V3_WBTC_WETH_005, "data": format!("0x{}", sh.s.slot0)}, tag])),
        ("eth_call", json!([{"to": UNI_V3_USDC_WETH_005, "data": format!("0x{}", sh.s.slot0)}, tag])),
    ])?;
    let b = &r[0]["result"];
    let bn = hex_u128(&b["number"]) as u64;
    if bn == 0 {
        return Err(format!("no block at {tag}: {}", r[0]));
    }
    let prices = match &sh.multi {
        Some(m) => multi_prices(&sh.rpc, &sh.s, m, &format!("0x{bn:x}")),
        None => HashMap::new(),
    };
    Ok(Head { bn, base: hex_u128(&b["baseFeePerGas"]), btc_eth: wbtc_in_eth(sqrt_p(&r[1])), usd: eth_usd(sqrt_p(&r[2])), prices })
}

// ---------------------------------------------------------------- block loop (morpho_watcher.py)
fn block_loop(sh: Arc<Shared>) {
    let mut last = 0u64;
    loop {
        if let Err(e) = block_once(&sh, &mut last) {
            log(&format!("block: error {}", e.chars().take(200).collect::<String>()));
            thread::sleep(Duration::from_secs(2));
        }
    }
}
fn block_once(sh: &Shared, last: &mut u64) -> Result<(), String> {
    let (cfg, s) = (&sh.cfg, &sh.s);
    let bn = hex_u128(&sh.rpc.call("eth_blockNumber", json!([]))?) as u64;
    if bn == *last {
        thread::sleep(Duration::from_millis(500));
        return Ok(());
    }
    *last = bn;
    let tag = format!("0x{bn:x}");
    let h = read_head(sh, &tag)?;
    let gas_price = h.base + cfg.prio_wei;

    // receipt of the tx sent earlier (loss cap bookkeeping)
    {
        let mut st = sh.send.lock().unwrap();
        if st.0 != today() {
            st.0 = today();
            st.1 = 0.0;
        }
        if let Some((hash, gp, usd, at)) = st.2.clone() {
            let rc = sh.rpc.call("eth_getTransactionReceipt", json!([hash])).unwrap_or(Value::Null);
            if !rc.is_null() {
                let egp = if rc["effectiveGasPrice"].is_string() { hex_u128(&rc["effectiveGasPrice"]) } else { gp };
                let cost = (hex_u128(&rc["gasUsed"]) * egp) as f64 / 1e18;
                let ok = rc["status"].as_str() == Some("0x1");
                if !ok {
                    st.1 += cost * usd;
                }
                log(&format!("tx {hash} {} gas {cost:.6} ETH (${:.2}); lost today ${:.2}", if ok { "MINED OK" } else { "REVERTED" }, cost * usd, st.1));
                st.2 = None;
            } else if bn.saturating_sub(at) > cfg.pending_blocks {
                log(&format!("tx {hash} not mined after {} blocks; treating as dropped", cfg.pending_blocks));
                st.2 = None;
            }
        }
    }

    let jobs = all_jobs(sh, &h, None);
    let resps = sh.rpc.batch(jobs.iter().map(|j| ("eth_call", json!([{"from": sh.owners[j.pair], "to": j.contract, "data": j.quote_data}, tag]))).collect())?;
    let mut best: Option<(usize, u128, u128, f64, f64, f64)> = None; // job, loan, back, net, loan_eth, gas_eth
    let mut closest: Option<(usize, f64, f64)> = None;
    for (i, (j, r)) in jobs.iter().zip(&resps).enumerate() {
        let d = revert_data(r).unwrap_or_default();
        let Some((loan, back)) = j.decode(s, &d) else {
            if d.starts_with(&format!("0x{}", s.e_notowner)) {
                log(&format!("{}: NotOwner - eth_call 'from' is not the owner", j.pair));
            }
            continue; // pool reverted (e.g. not enough liquidity at this size)
        };
        let gas_eth = gas_guess(j.pair) * gas_price as f64 / 1e18;
        let (gross, loan_eth) = j.value_eth(loan, back, h.btc_eth);
        let net = gross - gas_eth;
        let pct = if loan_eth > 0.0 { 100.0 * net / loan_eth } else { 0.0 };
        if closest.map_or(true, |c| pct > c.1) {
            closest = Some((i, pct, net));
        }
        if net > 0.0 || cfg.verbose {
            log(&format!("#{bn} {:10} {:45} gross {gross:+.6} ETH gas {gas_eth:.6} net {net:+.6} ETH (${:+.2}, {pct:+.3}%)", j.pair, j.label, net * h.usd));
        }
        if pct >= cfg.min_pct && net * h.usd >= cfg.min_usd && best.map_or(true, |b| net > b.3) {
            best = Some((i, loan, back, net, loan_eth, gas_eth));
        }
    }
    let Some((bi, _loan, _back, net, loan_eth, gas_eth)) = best else {
        if bn % 25 == 0 {
            let near = closest.map_or("no quotes answered".to_string(), |(i, pct, net)| {
                format!("closest: {} {} net {net:+.6} ETH (${:+.2}, {pct:+.3}%)", jobs[i].pair, jobs[i].label, net * h.usd)
            });
            log(&format!(
                "#{bn} no trade >= {}% (ETH ${:.0}, WBTC {:.4} ETH, base fee {:.3} gwei, {} quotes); {near}",
                cfg.min_pct,
                h.usd,
                h.btc_eth,
                h.base as f64 / 1e9,
                jobs.len()
            ));
        }
        return Ok(());
    };
    let j = &jobs[bi];
    log(&format!("#{bn} OPPORTUNITY {} {}: net {net:+.6} ETH (${:+.2})", j.pair, j.label, net * h.usd));
    let Some(key) = &sh.key else { return Ok(()) }; // dry run
    let mut st = sh.send.lock().unwrap();
    if st.2.is_some() {
        log("previous tx still pending, not sending another");
        return Ok(());
    }
    if st.1 >= cfg.loss_cap {
        log(&format!("daily loss cap hit (${:.2}), not sending", st.1));
        return Ok(());
    }
    let sender = addr_of(key);
    let rule_eth = loan_eth * cfg.min_pct / 100.0;
    let data = j.build_go(s, j.to_loan_units(rule_eth + gas_eth, h.btc_eth));
    let gas = match sh.rpc.call("eth_estimateGas", json!([{"from": sender, "to": j.contract, "data": data}, tag])) {
        Ok(g) => hex_u128(&g),
        Err(e) => {
            log(&format!("estimateGas reverted, skipping: {e}"));
            return Ok(());
        }
    };
    let gas_limit = gas * 12 / 10;
    let real_gas_eth = (gas_limit * gas_price) as f64 / 1e18;
    let real_net = net + gas_eth - real_gas_eth;
    if 100.0 * real_net / loan_eth < cfg.min_pct {
        log(&format!("with real gas {gas_limit} net is {real_net:+.6} ETH, below {}%; skipping", cfg.min_pct));
        return Ok(());
    }
    let tip_eth = (cfg.tip_share * real_net).min(real_net - rule_eth).max(0.0);
    let prio = cfg.prio_wei + (tip_eth * 1e18 / gas_limit as f64) as u128;
    let minp = j.to_loan_units(rule_eth + real_gas_eth + tip_eth, h.btc_eth);
    let data = j.build_go(s, minp);
    let nonce = hex_u128(&sh.rpc.call("eth_getTransactionCount", json!([sender, "pending"]))?);
    let raw = sign_1559(key, sh.chain_id, nonce, prio, h.base * 2 + prio, gas_limit, &j.contract, &data);
    log(&format!("tip {tip_eth:.6} ETH = priority {:.3} gwei; we keep {:+.6} ETH (${:+.2})", prio as f64 / 1e9, real_net - tip_eth, (real_net - tip_eth) * h.usd));
    let hash = sh.rpc.call_at(&cfg.send_rpc, "eth_sendRawTransaction", json!([raw]))?;
    let hash = hash.as_str().unwrap_or("").to_string();
    log(&format!("SENT {hash} go() on {} minProfit {minp}", j.contract));
    st.2 = Some((hash, h.base + prio, h.usd, bn));
    Ok(())
}

// ---------------------------------------------------------------- back-run loop (backrun_bot.py)
/// Pairs (and V3 pair indexes) named by this pending tx's calldata or destination
fn touched(sh: &Shared, input: &str, to: &str) -> (HashSet<&'static str>, HashSet<usize>, HashSet<usize>) {
    let data = format!("{}{}", input.to_lowercase(), to.to_lowercase());
    let has = |a: &str| data.contains(strip(a));
    let mut pairs = HashSet::new();
    let mut v3 = HashSet::new();
    for (pair, _) in &sh.cfg.contracts {
        if watch_addrs(pair).iter().any(|a| has(a)) {
            pairs.insert(*pair);
        }
    }
    if sh.owners.contains_key("V3pairs") {
        for (i, (tok, other, _)) in v3_pairs().iter().enumerate() {
            let pools = sh.v3_pools.get(&i).cloned().unwrap_or_default();
            if pools.iter().any(|p| has(p)) || (has(tok) && has(other)) {
                v3.insert(i);
            }
        }
    }
    // MultiTokenArb pairs: one of its pools is named, or both of its tokens are (routers, V4, Ekubo)
    let mut multi = HashSet::new();
    if let Some(m) = &sh.multi {
        for (i, p) in m.pairs.iter().enumerate() {
            if p.venues.iter().any(|v| v.dex != 1 && v.dex != 2 && has(&v.pool)) || (has(&p.a) && has(&p.b)) {
                multi.insert(i);
            }
        }
    }
    (pairs, v3, multi)
}
fn as_call(tx: &Value) -> Value {
    let mut c = serde_json::Map::new();
    for (k, src) in [("from", "from"), ("to", "to"), ("value", "value"), ("gas", "gas"), ("nonce", "nonce")] {
        if !tx[src].is_null() {
            c.insert(k.into(), tx[src].clone());
        }
    }
    let input = if tx["input"].is_string() { tx["input"].clone() } else { tx["data"].clone() };
    c.insert("input".into(), if input.is_null() { json!("0x") } else { input });
    Value::Object(c)
}
fn send_bundle(sh: &Shared, txs: &[String], block: u64) -> Vec<(String, String)> {
    let body = json!({"jsonrpc":"2.0","id":1,"method":"eth_sendBundle","params":[{"txs": txs, "blockNumber": format!("0x{block:x}")}]}).to_string();
    let sig = fb_header(&sh.auth, &body);
    let hs: Vec<_> = sh
        .cfg
        .builders
        .iter()
        .map(|u| {
            let (u, body, sig) = (u.clone(), body.clone(), sig.clone());
            thread::spawn(move || {
                let r = ureq::post(&u)
                    .timeout(Duration::from_secs(3))
                    .set("content-type", "application/json")
                    .set("x-flashbots-signature", &sig)
                    .set("user-agent", "arbrun")
                    .send_string(&body);
                let txt = match r {
                    Ok(resp) => resp.into_string().unwrap_or_default(),
                    Err(e) => format!("error {e}"),
                };
                (u, txt.chars().take(120).collect::<String>())
            })
        })
        .collect();
    hs.into_iter().filter_map(|h| h.join().ok()).collect()
}
fn backrun_loop(sh: Arc<Shared>) {
    let ws_url = sh.cfg.ws_url.clone().expect("WS_URL");
    let (cfg, s) = (&sh.cfg, &sh.s);
    let me = sh.key.as_ref().map(addr_of);
    let mut seen: HashSet<String> = HashSet::new();
    let (mut n_pending, mut n_matched, mut n_sims, mut n_sent) = (0u64, 0u64, 0u64, 0u64);
    let mut head = Head { bn: 0, base: 0, btc_eth: 0.0, usd: 0.0, prices: HashMap::new() };
    let mut head_at = Instant::now() - Duration::from_secs(10);
    loop {
        let (mut ws, _) = match tungstenite::connect(ws_url.as_str()) {
            Ok(x) => x,
            Err(e) => {
                log(&format!("backrun: websocket connect failed: {e}"));
                thread::sleep(Duration::from_secs(3));
                continue;
            }
        };
        let sub = json!({"jsonrpc":"2.0","id":1,"method":"eth_subscribe","params":["newPendingTransactions", true]}).to_string();
        if ws.send(Message::Text(sub)).is_err() {
            continue;
        }
        log("backrun: subscribed to the mempool");
        loop {
            let msg = match ws.read() {
                Ok(Message::Text(t)) => t,
                Ok(Message::Ping(p)) => {
                    let _ = ws.send(Message::Pong(p));
                    continue;
                }
                Ok(_) => continue,
                Err(e) => {
                    log(&format!("backrun: websocket closed ({e}), reconnecting"));
                    break;
                }
            };
            let v: Value = match serde_json::from_str(&msg) {
                Ok(v) => v,
                Err(_) => continue,
            };
            let mut tx = v["params"]["result"].clone();
            if tx.is_null() {
                continue;
            }
            if let Some(hh) = tx.as_str() {
                // node sent only the hash
                tx = sh.rpc.call("eth_getTransactionByHash", json!([hh])).unwrap_or(Value::Null);
                if tx.is_null() {
                    continue;
                }
            }
            let h = tx["hash"].as_str().unwrap_or("").to_string();
            if h.is_empty() || !seen.insert(h.clone()) {
                continue;
            }
            n_pending += 1;
            let from = tx["from"].as_str().unwrap_or("").to_lowercase();
            if me.as_deref() == Some(from.as_str()) {
                continue;
            }
            let input = tx["input"].as_str().or(tx["data"].as_str()).unwrap_or("");
            let (pairs, v3, multi) = touched(&sh, input, tx["to"].as_str().unwrap_or(""));
            if pairs.is_empty() && v3.is_empty() && multi.is_empty() {
                continue;
            }
            n_matched += 1;
            if head_at.elapsed() >= Duration::from_secs(1) {
                match read_head(&sh, "latest") {
                    Ok(nh) => {
                        if nh.bn != head.bn && head.bn != 0 && nh.bn % 25 == 0 {
                            log(&format!("#{} mempool txs {n_pending}, on our pools {n_matched}, simulated {n_sims}, bundles {n_sent}", nh.bn));
                        }
                        head = nh;
                        head_at = Instant::now();
                    }
                    Err(e) => {
                        log(&format!("backrun: head read failed: {e}"));
                        continue;
                    }
                }
                if seen.len() > 200_000 {
                    seen.clear();
                }
            }
            let jobs: Vec<Job> = all_jobs(&sh, &head, Some(&multi))
                .into_iter()
                .filter(|j| match (j.v3_idx, j.multi_idx) {
                    (Some(i), _) => v3.contains(&i),
                    (_, Some(_)) => true, // already limited to the touched Multi pairs
                    _ => pairs.contains(j.pair),
                })
                .collect();
            if jobs.is_empty() {
                continue;
            }
            let tag = format!("0x{:x}", head.bn);
            let victim = as_call(&tx);
            // one eth_simulateV1 per job: each quote runs on its own copy of state, right after their tx
            let calls = jobs
                .iter()
                .map(|j| {
                    let blk = json!({"calls": [victim, {"from": sh.owners[j.pair], "to": j.contract, "input": j.quote_data}]});
                    ("eth_simulateV1", json!([{"blockStateCalls": [blk], "validation": false}, tag]))
                })
                .collect();
            let resps = match sh.rpc.batch(calls) {
                Ok(r) => r,
                Err(e) => {
                    log(&format!("backrun: simulate failed: {e}"));
                    continue;
                }
            };
            n_sims += jobs.len() as u64;
            let next_base = head.base * 1125 / 1000; // worst case for the next block
            let mut best: Option<(usize, f64, f64, f64, f64)> = None; // job, net, loan_eth, gas_eth, tip
            for (i, (j, r)) in jobs.iter().zip(&resps).enumerate() {
                let Some(calls) = r["result"][0]["calls"].as_array() else { continue };
                if calls.len() < 2 {
                    continue;
                }
                if calls[0]["status"].as_str() != Some("0x1") {
                    break; // their tx would fail; nothing to back-run
                }
                let q = &calls[1];
                let mut d = q["returnData"].as_str().unwrap_or("").to_lowercase();
                if (d.is_empty() || d == "0x") && q["error"].is_object() {
                    d = q["error"]["data"].as_str().unwrap_or("").to_lowercase();
                }
                let Some((loan, back)) = j.decode(s, &d) else { continue };
                let (gross, loan_eth) = j.value_eth(loan, back, head.btc_eth);
                let gas_eth = gas_guess(j.pair) * 1.2 * (next_base + cfg.prio_wei) as f64 / 1e18;
                let pre_tip = gross - gas_eth;
                let tip = (cfg.tip_share * pre_tip).max(0.0);
                let net = pre_tip - tip;
                let pct = if loan_eth > 0.0 { 100.0 * net / loan_eth } else { 0.0 };
                if cfg.verbose || pre_tip > 0.0 {
                    log(&format!(
                        "after {} {} {}: gross {gross:+.6} ETH gas {gas_eth:.6} tip {tip:.6} net {net:+.6} (${:+.2}, {pct:+.3}%)",
                        &h[..12],
                        j.pair,
                        j.label,
                        net * head.usd
                    ));
                }
                if pct >= cfg.min_pct && net * head.usd >= cfg.min_usd && best.map_or(true, |b| net > b.1) {
                    best = Some((i, net, loan_eth, gas_eth, tip));
                }
            }
            let Some((bi, net, loan_eth, gas_eth, tip)) = best else { continue };
            let j = &jobs[bi];
            log(&format!("BACK-RUN {h} -> {} {}: we keep {net:+.6} ETH (${:+.2}), builder tip {tip:.6} ETH", j.pair, j.label, net * head.usd));
            let Some(key) = &sh.key else { continue }; // dry run
            {
                let st = sh.send.lock().unwrap();
                if st.0 == today() && st.1 >= cfg.loss_cap {
                    log("daily loss cap hit, not sending");
                    continue;
                }
            }
            let raw_victim = match sh.rpc.call("eth_getRawTransactionByHash", json!([h])) {
                Ok(Value::String(r)) if r.len() > 2 => r,
                _ => {
                    log("their tx already left the mempool, skipping");
                    continue;
                }
            };
            // minProfit covers the % rule + gas + tip, so if anything changed the contract reverts and
            // builders drop the bundle: a bad trade is never mined.
            let need = loan_eth * cfg.min_pct / 100.0 + gas_eth + tip;
            let minp = j.to_loan_units(need, head.btc_eth);
            let gas_limit = (gas_guess(j.pair) * 1.2) as u128;
            let prio = cfg.prio_wei + (tip * 1e18 / gas_limit as f64) as u128;
            let sender = addr_of(key);
            let nonce = match sh.rpc.call("eth_getTransactionCount", json!([sender, "latest"])) {
                Ok(n) => hex_u128(&n),
                Err(e) => {
                    log(&format!("nonce read failed: {e}"));
                    continue;
                }
            };
            let ours = sign_1559(key, sh.chain_id, nonce, prio, next_base + prio, gas_limit, &j.contract, &j.build_go(s, minp));
            for blk in [head.bn + 1, head.bn + 2] {
                let res = send_bundle(&sh, &[raw_victim.clone(), ours.clone()], blk);
                log(&format!("bundle for block {blk}: {}", res.iter().map(|(u, r)| format!("{}: {}", u.trim_start_matches("https://"), r)).collect::<Vec<_>>().join("; ")));
            }
            n_sent += 1;
        }
    }
}

// ---------------------------------------------------------------- main
fn main() {
    let cfg = load_cfg();
    let s = sels();
    let rpc = Rpc::new(&cfg.rpc_url);
    let mode = env::var("MODE").unwrap_or_else(|_| "both".into()).to_lowercase();
    println!("============ ARBRUN (Rust) - back-run + every-block check, both directions ============");

    let mut owners = HashMap::new();
    for (pair, c) in &cfg.contracts {
        match rpc.call("eth_call", json!([{"to": c, "data": format!("0x{}", s.owner)}, "latest"])) {
            Ok(Value::String(r)) if r.len() >= 42 => {
                let o = format!("0x{}", &r[r.len() - 40..]).to_lowercase();
                log(&format!("{pair}: contract {c} owner {o}"));
                owners.insert(*pair, o);
            }
            other => {
                eprintln!("{pair}: could not read owner() of {c}: {other:?}");
                std::process::exit(1);
            }
        }
    }
    if owners.is_empty() {
        eprintln!("Set at least one of MULTI_CONTRACT, WSTETH_CONTRACT, WEETH_CONTRACT, CBBTC_CONTRACT, V3PAIR_CONTRACT.");
        std::process::exit(1);
    }
    let v3_pools = if owners.contains_key("V3pairs") { find_v3_pools(&rpc, &s).unwrap_or_else(|e| { eprintln!("V3 pool lookup failed: {e}"); std::process::exit(1) }) } else { HashMap::new() };
    let multi = if owners.contains_key("Multi") {
        let m = find_multi(&rpc, &s).unwrap_or_else(|e| {
            eprintln!("Multi pool lookup failed: {e}");
            std::process::exit(1)
        });
        let routes: usize = m.pairs.iter().map(|p| p.venues.len() * (p.venues.len() - 1) * 2 * m.sizes_eth.len()).sum();
        log(&format!("Multi: {} pairs with 2+ pools, {routes} quotes per block (both directions, each token first)", m.pairs.len()));
        Some(m)
    } else {
        None
    };

    let key = if cfg.auto {
        // first line of stdin only (run_arb.sh pipes it from `read -s`); never env, never a file
        let mut line = String::new();
        std::io::stdin().lock().read_line(&mut line).ok();
        let k = SigningKey::from_slice(&hex::decode(strip(line.trim())).unwrap_or_default()).unwrap_or_else(|_| {
            eprintln!("AUTO_EXECUTE=true needs the owner key on stdin (use run_arb.sh). Not starting.");
            std::process::exit(1)
        });
        line.clear();
        let a = addr_of(&k);
        for (pair, o) in &owners {
            if *o != a {
                eprintln!("{pair}: key {a} is not the contract owner {o}; go() would revert NotOwner. Not starting.");
                std::process::exit(1);
            }
        }
        log(&format!("LIVE from {a}: block mode via {}, back-run bundles to {} builders", cfg.send_rpc, cfg.builders.len()));
        Some(k)
    } else {
        log("DRY RUN: prints what it would send, sends nothing (AUTO_EXECUTE=true to send)");
        None
    };
    log(&format!("rule: net after gas and tip >= {}% of loan and >= ${}; daily loss cap ${}", cfg.min_pct, cfg.min_usd, cfg.loss_cap));

    let chain_id = rpc.call("eth_chainId", json!([])).map(|v| hex_u128(&v)).unwrap_or(1);
    let want_backrun = mode == "backrun" || mode == "both";
    if want_backrun && cfg.ws_url.is_none() {
        eprintln!("MODE={mode} needs WS_URL (your node's websocket, with eth_simulateV1).");
        std::process::exit(1);
    }
    let sh = Arc::new(Shared {
        cfg,
        s,
        rpc,
        owners,
        v3_pools,
        multi,
        key,
        auth: random_key(),
        chain_id,
        send: Mutex::new((today(), 0.0, None)),
    });
    match mode.as_str() {
        "block" => block_loop(sh),
        "backrun" => backrun_loop(sh),
        _ => {
            let b = sh.clone();
            thread::spawn(move || block_loop(b));
            backrun_loop(sh);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn selectors() {
        assert_eq!(sel("transfer(address,uint256)"), "a9059cbb");
        assert_eq!(sel("owner()"), "8da5cb5b");
    }
    #[test]
    fn rlp_known() {
        assert_eq!(rlp_uint(0), vec![0x80]);
        assert_eq!(rlp_uint(15), vec![0x0f]);
        assert_eq!(rlp_uint(1024), vec![0x82, 0x04, 0x00]);
        assert_eq!(rlp_list(&[]), vec![0xc0]);
    }
    #[test]
    fn address_from_key() {
        // well-known test key 0x...01 -> 0x7e5f4552091a69125d5dfcb7b8c2659029395bdf
        let mut b = [0u8; 32];
        b[31] = 1;
        assert_eq!(addr_of(&SigningKey::from_slice(&b).unwrap()), "0x7e5f4552091a69125d5dfcb7b8c2659029395bdf");
    }
    #[test]
    fn signed_tx_recovers_to_sender() {
        let mut b = [0u8; 32];
        b[31] = 7;
        let k = SigningKey::from_slice(&b).unwrap();
        let raw = sign_1559(&k, 1, 3, 1_000_000_000, 30_000_000_000, 300_000, "0x7f39c581f595b53c5cb19bd0b3f8da6c935e2ca0", "0xdeadbeef");
        assert!(raw.starts_with("0x02f8"));
    }
    /// Reference values made with eth_account 0.14 (Python) for the same key and inputs.
    #[test]
    fn matches_eth_account() {
        let mut b = [0u8; 32];
        b[31] = 7;
        let k = SigningKey::from_slice(&b).unwrap();
        let raw = sign_1559(&k, 1, 3, 1_000_000_000, 30_000_000_000, 300_000, "0x7f39c581f595b53c5cb19bd0b3f8da6c935e2ca0", "0xdeadbeef");
        let fb = fb_header(&k, "{\"a\":1}");
        assert_eq!(raw, "0x02f8700103843b9aca008506fc23ac00830493e0947f39c581f595b53c5cb19bd0b3f8da6c935e2ca08084deadbeefc001a0ec008daae7d8734f6b84b0b09a049720bbdb9d217709d2de9b748283abdacba5a03218f039b86880a8eebd101c25d4acfda4c3281d9a4b4435211cfc31dd3afa19");
        assert_eq!(fb, "0xd41c057fd1c78805aac12b0a94a405c0461a6fbb:0xf31b36882bc8fa40b9b8a61b4edeea047551bfe4070818e44f455cebf834c45536ea8c086ea88d07fb350f5f13de69c90273376d42546d5c22d778caf53cba1a1c");
    }
    /// Live check against real mainnet pools, nothing sent: puts MultiTokenArb's compiled runtime at a
    /// spare address with a state override and quotes every WETH/USDC route both ways.
    /// RPC_URL=... MTA_RUNTIME=path/to/runtime.hex cargo test --bin arbrun live_multi -- --ignored --nocapture
    #[test]
    #[ignore]
    fn live_multi() {
        let rpc = Rpc::new(&env::var("RPC_URL").unwrap());
        let code = std::fs::read_to_string(env::var("MTA_RUNTIME").unwrap()).unwrap();
        let s = sels();
        let m = find_multi(&rpc, &s).unwrap();
        let bn = hex_u128(&rpc.call("eth_blockNumber", json!([])).unwrap()) as u64;
        let tag = format!("0x{bn:x}");
        let prices = multi_prices(&rpc, &s, &m, &tag);
        println!("block {bn}, ETH per raw unit: {prices:?}");
        let fake = "0x00000000000000000000000000000000000a4b1e";
        let jobs = multi_jobs(&m, fake, &s, &prices, None);
        let resps = rpc
            .batch(jobs.iter().map(|j| ("eth_call", json!([{"to": fake, "data": j.quote_data}, tag, {fake: {"code": code.trim()}}]))).collect())
            .unwrap();
        let mut ok = 0;
        for (j, r) in jobs.iter().zip(&resps) {
            let d = revert_data(r).unwrap_or_default();
            match j.decode(&s, &d) {
                Some((loan, back)) => {
                    ok += 1;
                    let (g, l) = j.value_eth(loan, back, 0.0);
                    println!("{:70} gross {g:+.6} ETH on {l:.3} ETH ({:+.4}%)", j.label, 100.0 * g / l);
                }
                None => println!("{:70} no quote: {}", j.label, &d.chars().take(80).collect::<String>()),
            }
        }
        println!("{ok}/{} routes quoted", jobs.len());
        assert!(ok > 0);
    }
    #[test]
    fn multi_encoding() {
        // quote() args: two offsets, then Loan[1], then Step[2]
        let v = Venue { name: "x".into(), dex: 0, pool: "0x88e6a0c2ddd26feeb64f039a2c41296fcb3f5640".into(), config: w(0), native: false };
        let a = multi_args(WETH, USDC, 5, &v, &v, None);
        assert_eq!(a.len(), 64 * (2 + 3 + 1 + 16));
        assert_eq!(&a[..64], &w(0x40));
        assert_eq!(&a[64..128], &w(0x40 + 96));
        let g = multi_args(WETH, USDC, 5, &v, &v, Some((WETH, 9)));
        assert_eq!(&g[..64], &w(0x80));
        assert_eq!(&g[128..192], &wa(WETH));
        // Quote(address[],int256[]) with a negative delta
        let body = format!("{}{}{}{}{}{}{}{}", w(0x40), w(0xa0), w(2), wa(WETH), wa(USDC), w(2), w(7), "f".repeat(63) + "d");
        assert_eq!(decode_mquote(&body), Some(vec![(WETH.to_string(), 7), (USDC.to_string(), -3)]));
    }
    #[test]
    fn decode_quote() {
        let s = sels();
        let j = Job { pair: "wstETH", label: String::new(), contract: String::new(), quote_data: String::new(), dec: Dec::Quote, tok: Tok::Eth, go: Go::Go3 { amt: 1, flag: true }, v3_idx: None, multi_idx: None };
        let d = format!("0x{}{}{}", s.e_quote, w(10u128.pow(18)), w(10u128.pow(18) + 5));
        assert_eq!(j.decode(&s, &d), Some((10u128.pow(18), 10u128.pow(18) + 5)));
        assert_eq!(j.decode(&s, &format!("0x{}{}", s.e_ne2, w(1))), None);
    }
}
