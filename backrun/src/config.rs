//! Settings read from environment variables, plus the fixed token / pool addresses.
//! Nothing secret lives here: the wallet key is typed in at start (hidden) or read from the env.

use alloy::primitives::{Address, address};
use anyhow::{Context, Result, bail};
use std::env;

pub const WETH: Address = address!("c02aaa39b223fe8d0a0e5c4f27ead9083c756cc2");
pub const USDC: Address = address!("a0b86991c6218b36c1d19d4a2e9eb0ce3606eb48");
pub const USDT: Address = address!("dac17f958d2ee523a2206206994597c13d831ec7");
pub const WBTC: Address = address!("2260fac5e5542a773aa44fbcfedf7c193bc2c599");
pub const USDG: Address = address!("e343167631d89b6ffc58b88d6b7fb0228795491d");
pub const WSTETH: Address = address!("7f39c581f595b53c5cb19bd0b3f8da6c935e2ca0");
pub const WEETH: Address = address!("cd5fe23c85820f7b72d0926fc9b05b43e359b7ee");

/// Uniswap V3 wstETH/WETH 0.05%, the sell/buy pool of WstethEkuboUniArb.
pub const UNI_WSTETH_005: Address = address!("d340b57aacdd10f96fc1cf10e15921936f41e29c");
/// Fluid weETH/ETH, one side of WeethFluidEkuboArb.
pub const FLUID_WEETH: Address = address!("86f874212335af27c41cdb855c2255543d1499ce");
pub const UNI_V3_FACTORY: Address = address!("1f98431c8ad98523631ae4a59f267346ea31f984");
/// Price pools (read every block): token0 WBTC / token1 WETH, and token0 USDC / token1 WETH.
pub const UNI_WBTC_WETH_005: Address = address!("4585fe77225b41b697c938b018e2ac67ac5a20c0");
pub const UNI_USDC_WETH_005: Address = address!("88e6a0c2ddd26feeb64f039a2c41296fcb3f5640");

pub fn decimals(t: Address) -> u32 {
    match t {
        WETH => 18,
        WBTC => 8,
        _ => 6, // USDC, USDT, USDG
    }
}

pub fn symbol(t: Address) -> &'static str {
    match t {
        WETH => "WETH",
        USDC => "USDC",
        USDT => "USDT",
        WBTC => "WBTC",
        USDG => "USDG",
        _ => "?",
    }
}

/// (loan token, other token, pools the live bot 0x654fae4aa229d104cabead47e56703f58b174be4 used).
/// Every Uniswap V3 fee tier for the pair is added at start-up from the factory.
pub fn v3_pairs() -> Vec<(Address, Address, Vec<Address>)> {
    vec![
        (
            USDT,
            WBTC,
            vec![
                address!("941ddc62f8699f448e86c798e62520550616503d"),
                address!("56534741cd8b152df6d48adf7ac51f75169a83b2"),
            ],
        ),
        (
            WETH,
            USDC,
            vec![
                address!("88e6a0c2ddd26feeb64f039a2c41296fcb3f5640"),
                address!("e0554a476a092703abdb3ef35c80e0d76d32939f"),
            ],
        ),
        (
            WETH,
            USDT,
            vec![address!("c7bbec68d12a0d1830360f8ec58fa599ba1b0e9b")],
        ),
        (
            WETH,
            WBTC,
            vec![
                address!("e6ff8b9a37b0fab776134636d9981aa778c4e718"),
                address!("4585fe77225b41b697c938b018e2ac67ac5a20c0"),
            ],
        ),
        (
            USDC,
            USDT,
            vec![address!("dcf7612fca2093a607e797238f47f804eca25728")],
        ),
        (
            USDC,
            USDG,
            vec![
                address!("2b604459687aa54bf45cc3cb84313609092ff86c"),
                address!("817097ff6bfbf3e76097fc481e17be155cfd9bd4"),
            ],
        ),
    ]
}

pub struct Config {
    pub rpc_url: String,
    pub ws_url: String,
    pub wsteth_contract: Option<Address>,
    pub weeth_contract: Option<Address>,
    pub v3pair_contract: Option<Address>,
    pub auto_execute: bool,
    pub min_profit_pct: f64,
    pub min_profit_usd: f64,
    pub tip_share: f64,
    pub priority_wei: u128,
    pub builders: Vec<String>,
    pub wsteth_sizes_eth: Vec<f64>,
    pub weeth_sizes_eth: Vec<f64>,
    pub v3_sizes_usd: Vec<f64>,
    pub verbose: bool,
}

fn opt_addr(name: &str) -> Result<Option<Address>> {
    match env::var(name) {
        Ok(v) if !v.trim().is_empty() => Ok(Some(
            v.trim().parse().with_context(|| format!("{name} is not an address"))?,
        )),
        _ => Ok(None),
    }
}

fn num(name: &str, default: f64) -> Result<f64> {
    match env::var(name) {
        Ok(v) if !v.trim().is_empty() => v
            .trim()
            .parse()
            .with_context(|| format!("{name} is not a number")),
        _ => Ok(default),
    }
}

fn list(name: &str, default: &str) -> Result<Vec<f64>> {
    let raw = env::var(name).unwrap_or_else(|_| default.to_string());
    raw.split(',')
        .filter(|s| !s.trim().is_empty())
        .map(|s| {
            s.trim()
                .parse::<f64>()
                .with_context(|| format!("{name}: bad number {s}"))
        })
        .collect()
}

impl Config {
    pub fn from_env() -> Result<Self> {
        let rpc_url = env::var("RPC_URL").context("set RPC_URL to your own node (http)")?;
        let ws_url = env::var("WS_URL").context("set WS_URL to your own node's websocket")?;
        let builders = env::var("BUILDER_URLS")
            .unwrap_or_else(|_| {
                "https://relay.flashbots.net,https://rpc.beaverbuild.org,\
                 https://rpc.titanbuilder.xyz,https://rsync-builder.xyz"
                    .to_string()
            })
            .split(',')
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .collect();
        let cfg = Config {
            rpc_url,
            ws_url,
            wsteth_contract: opt_addr("WSTETH_CONTRACT")?,
            weeth_contract: opt_addr("WEETH_CONTRACT")?,
            v3pair_contract: opt_addr("V3PAIR_CONTRACT")?,
            auto_execute: env::var("AUTO_EXECUTE")
                .map(|v| v.eq_ignore_ascii_case("true"))
                .unwrap_or(false),
            min_profit_pct: num("MIN_PROFIT_PCT", 0.3)?,
            min_profit_usd: num("MIN_PROFIT_USD", 0.0)?,
            tip_share: num("TIP_SHARE", 0.5)?,
            priority_wei: (num("PRIORITY_GWEI", 1.0)? * 1e9) as u128,
            builders,
            wsteth_sizes_eth: list("WSTETH_SIZES_ETH", "1,5,10,25,50")?,
            weeth_sizes_eth: list("WEETH_SIZES_ETH", "1,5,10,25,50")?,
            v3_sizes_usd: list("V3_SIZES_USD", "2000,20000")?,
            verbose: env::var("VERBOSE").is_ok(),
        };
        if cfg.wsteth_contract.is_none()
            && cfg.weeth_contract.is_none()
            && cfg.v3pair_contract.is_none()
        {
            bail!("set at least one of WSTETH_CONTRACT, WEETH_CONTRACT, V3PAIR_CONTRACT");
        }
        if !(0.0..1.0).contains(&cfg.tip_share) {
            bail!("TIP_SHARE must be between 0 and 1");
        }
        Ok(cfg)
    }
}
