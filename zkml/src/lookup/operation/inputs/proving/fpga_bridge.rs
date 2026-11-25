//! M4 FPGA 桥 (v1): linking sumcheck 轮消息计算下发 op07_round kernel。
//!
//! 纯旁路:由 `ZKML_FPGA_BRIDGE=<dir>` 环境变量触发,transcript 吸收/挑战采样/
//! 折叠调度全部留在 CPU(红线);kernel 只算"当前轮已折叠表 → D+1 个轮消息求值"。
//! 纯 CPU 路径(env 未设置)零影响。
//!
//! ## 协议(独立 C++ host 进程 + 文件握手,demo 简单性优先)
//!
//! ```text
//! Rust(prover)                          C++ host (op_round_host)
//!   | 每轮: 写 round_<gseq>/tables/*.bin (Montgomery 32B LE)
//!   |        sched_b<b>.bin (2*M word: C_m·R^{-t_m}, {t,pid0..5})
//!   |        task.txt 最后 rename (原子出现)
//!   | ---- poll done.txt ---->  轮询 task.txt → op07_round kernel(逐 batch)
//!   | <---- result_b<b>.bin ---  写结果(D+1 个 32B LE) + done.txt
//!   | 吸收轮消息 → 采样挑战 → CPU fix_low → 下一轮
//! ```
//!
//! ## 语义(与真实 CPU prover 逐位一致,已用 fpga_dump 真实存档 6 实例全轮验证)
//!
//! 1. 两阶段分布式 sumcheck(T 线程)的轮消息/挑战序列 == 全表虚拟单线程轮循环
//!    (每轮:全表轮消息 → transcript 吸收 → 采样挑战 → 全表 fix_low)。
//!    依据:worker 切片连续且等宽,逐 worker 轮消息之和 = 全表轮消息;
//!    逐 worker 折叠 = 全表折叠;phase2 合并表 = worker 终值拼接。
//! 2. op07 语义 = 对存储 Montgomery 词做裸模运算;调度标量需预缩放
//!    C_m = c_m·R^{-t_m}(R = 2^256 mod p,t_m = 单项式表数),使输出 =
//!    canonical 域轮消息(裸模积携带 R^{t_m},标量缩放精确抵消)。
//! 3. 表折叠在 CPU 用 canonical Fr 做 fix_low(ark 语义)。
//!
//! ## 对拍
//!
//! 桥内每轮同时计算纯 CPU 轮消息(影子基准,与 sumcheck_code_gen! 宏逐项同构:
//! 轮消息 = 求值形式 g(u), u=0..D,线性因子 a_j + (i-1)·δ_j 的乘积和),
//! 与 FPGA 结果逐位比对,写入 `<dir>/verdict.txt`。transcript 吸收 FPGA 结果
//! (一致时);不一致时吸收 CPU 值并在 verdict 记 FAIL(保证后续证明仍有效)。
//!
//! ## 回退(v1 范围)
//!
//! 实例不满足 kernel 约束(表数/单项式数超限、Phase2Only/短表、D>6 等)时,
//! 在第一次 transcript 写入之前回退纯 CPU prove(返回 None)。桥已在轮中
//! (transcript 已写字节)后发生的错误直接报错 —— 此时回退会破坏 transcript
//! 链,静默回退比失败更糟。

use std::{
    collections::BTreeSet,
    fs,
    io::Write,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{
        atomic::{AtomicUsize, Ordering},
        Mutex,
    },
    time::Instant,
};

use ark_ff::PrimeField;
use dp_crypto::{
    arkyper::transcript::Transcript,
    poly::dense::DensePolynomial,
    structs::{IOPProof, IOPProverMessage},
    utils::eval_by_expr_with_instance,
    Expression,
};

/// 全局实例计数(跨 stream segment / 跨节点递增)。
static INSTANCE_SEQ: AtomicUsize = AtomicUsize::new(0);
/// 全局轮调用计数(host 按 round_<gseq> 单调轮询)。
static ROUND_SEQ: AtomicUsize = AtomicUsize::new(0);
/// 命中 `ZKML_FPGA_BRIDGE_GKR_LAYERS` 过滤后的批次计数(`_GKR_SKIP` 用)。
static GKR_MATCH_SEQ: AtomicUsize = AtomicUsize::new(0);

/// 每个 LogUp 批量证明调用开始时调用:决定本批是否下沉 op07。
/// - `ZKML_FPGA_BRIDGE_GKR_LAYERS=<n>`: 只桥 `total_layers == n` 的批次。
/// - `ZKML_FPGA_BRIDGE_GKR_SKIP=<k>`: 跳过前 k 个命中批次。
/// - `ZKML_FPGA_BRIDGE_GKR_ONCE=1` : 在命中批次中只桥第 k 个(其余纯 CPU,便于单实例验收)。
pub(crate) fn begin_logup_batch(total_layers: usize) -> bool {
    if cfg_from_env().is_none() {
        return false;
    }
    if let Some(want) = std::env::var("ZKML_FPGA_BRIDGE_GKR_LAYERS")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
    {
        if total_layers != want {
            return false;
        }
    }
    let skip = std::env::var("ZKML_FPGA_BRIDGE_GKR_SKIP")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(0usize);
    let idx = GKR_MATCH_SEQ.fetch_add(1, Ordering::Relaxed);
    if idx < skip {
        return false;
    }
    std::env::var_os("ZKML_FPGA_BRIDGE_GKR_ONCE").is_none() || idx == skip
}

/// 常驻 host 进程句柄(每进程至多 spawn 一次,xclbin 只加载一次)。
static HOST_PROC: Mutex<Option<Child>> = Mutex::new(None);

#[derive(Debug)]
struct BridgeCfg {
    dir: PathBuf,
    limit: usize,
    timeout_secs: u64,
    xclbin: PathBuf,
    host_bin: PathBuf,
    launch_script: PathBuf,
}

fn cfg_from_env() -> Option<BridgeCfg> {
    let raw = std::env::var_os("ZKML_FPGA_BRIDGE")?;
    if raw.is_empty() {
        return None;
    }
    let dir = PathBuf::from(raw);
    let limit = std::env::var("ZKML_FPGA_BRIDGE_LIMIT")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(0);
    let timeout_secs = std::env::var("ZKML_FPGA_BRIDGE_TIMEOUT_SECS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(7200);
    // 默认路径按本仓库布局(与 CARGO_MANIFEST_DIR 同级的 fpga/)。
    let repo = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .map(|p| p.to_path_buf())
        .unwrap_or_default();
    let xclbin = std::env::var_os("ZKML_FPGA_BRIDGE_XCLBIN")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            repo.join("fpga/build/op07_emu/op07_round_hw_emu.xclbin")
        });
    let host_bin = std::env::var_os("ZKML_FPGA_BRIDGE_HOST_BIN")
        .map(PathBuf::from)
        .unwrap_or_else(|| repo.join("fpga/host/op_round_host"));
    let launch_script = std::env::var_os("ZKML_FPGA_BRIDGE_LAUNCH")
        .map(PathBuf::from)
        .unwrap_or_else(|| repo.join("fpga/host/run_op_round_host.sh"));
    Some(BridgeCfg {
        dir,
        limit,
        timeout_secs,
        xclbin,
        host_bin,
        launch_script,
    })
}

fn bridge_log(msg: &str) {
    eprintln!("[fpga-bridge] {msg}");
}

/// bridge 证明结果:与 `IOPProverState::prove` 的产出逐位等价。
pub(crate) struct BridgeResult<F: PrimeField> {
    pub proof: IOPProof<F>,
    /// = get_mle_flatten_final_evaluations()(表序拼接,每表 1 个终值)。
    pub final_evals: Vec<F>,
    /// = collect_raw_challenges()(轮序)。
    pub challenges: Vec<F>,
    pub instance_seq: usize,
    /// 每轮对拍结果 (round, matched)。
    pub round_matches: Vec<(usize, bool)>,
}

/// 通用 sumcheck 桥产出(linking 与 LogUp GKR 逐层共用)。
/// 字段语义与 `IOPProverState::prove` + `IOPProverState` 完全一致:
/// - `proof.proofs` = 每轮 `IOPProverMessage`(求值形式 g(0..D))
/// - `final_evals` = get_mle_flatten_final_evaluations()(表序,每表 1 个终值)
/// - `challenges`  = collect_raw_challenges()(轮序,共 num_vars 个)
pub(crate) struct BridgedSumcheck<F: PrimeField> {
    pub proof: IOPProof<F>,
    pub final_evals: Vec<F>,
    pub challenges: Vec<F>,
    pub round_matches: Vec<(usize, bool)>,
    pub instance_seq: usize,
}

/// canonical Fr → 32B LE limb(与 fpga_dump 的 hex/bytes 约定一致)。
fn fr_le_bytes<F: PrimeField>(f: &F) -> [u8; 32] {
    let mut out = [0u8; 32];
    for (i, limb) in (*f).into_bigint().as_ref().iter().enumerate() {
        if i * 8 + 8 > 32 {
            break; // BN254 Fr 恒 4 limb;更大的字段只保留低 32B(demo 范围)
        }
        out[i * 8..i * 8 + 8].copy_from_slice(&limb.to_le_bytes());
    }
    out
}

/// Montgomery 形式 32B LE(x·R mod p 的 bigint limbs = ark 内部存储)。
fn mont_le_bytes<F: PrimeField>(f: &F, r: &F) -> [u8; 32] {
    fr_le_bytes(&(*f * r))
}

/// 32B LE → canonical Fr(域内已约减,kernel 输出恒 < p)。
fn fr_from_le<F: PrimeField>(bytes: &[u8]) -> F {
    F::from_le_bytes_mod_order(bytes)
}

struct TableState<F: PrimeField> {
    /// 当前折叠态 evals(满表:unpadded == padded,逐轮 fix_low)。
    evals: Vec<F>,
}

impl<F: PrimeField> TableState<F> {
    /// fix_low(CPU 折叠,ark 语义:z'[i] = z[2i] + r·(z[2i+1] − z[2i]))。
    fn fix_low(&mut self, r: &F) {
        let n = self.evals.len();
        if n == 1 {
            self.evals[0] *= F::ONE - *r;
            return;
        }
        let half = n / 2;
        for i in 0..half {
            let lo = self.evals[2 * i];
            let hi = self.evals[2 * i + 1];
            self.evals[i] = lo + *r * (hi - lo);
        }
        self.evals.truncate(half);
    }
}

/// 单项式调度表 (scalar canonical, product = 全局表索引)。
type Terms<F> = Vec<(F, Vec<usize>)>;

/// 纯 CPU 影子轮消息:与 sumcheck_code_gen! 宏逐项同构的直接求值实现。
/// 满表(regime 1):msg[u] = Σ_m c_m·Σ_{x<2^{k-1}} Π_j (a_j + u·δ_j),
/// 其中 a_j = f_j[2x], δ_j = f_j[2x+1] − f_j[2x],u = 0..=D。
/// 宏先算 X=0..t 再重心外推;域上精确运算下直接求值逐位相等
/// (gen_vectors_round.py implA/implB/implC 三方互检即该等价性)。
fn cpu_round_msg<F: PrimeField>(
    tables: &[TableState<F>],
    terms: &Terms<F>,
    max_degree: usize,
) -> Vec<F> {
    let mut msg = vec![F::ZERO; max_degree + 1];
    for (c, pids) in terms {
        let t = pids.len();
        // 满表:对数 = 每表 evals 长度(桥内所有单顶式表等长,add_monomial_terms
        // 的 all_equal 断言保证)
        let cur_len = tables[pids[0]].evals.len();
        let npairs = cur_len / 2;
        // 单项式行和(未乘标量):rows[u] = Σ_x Π_j (a_j + u·δ_j)
        let mut rows = vec![F::ZERO; max_degree + 1];
        for x in 0..npairs {
            let a: Vec<F> = pids.iter().map(|&p| tables[p].evals[2 * x]).collect();
            let d: Vec<F> = pids
                .iter()
                .map(|&p| tables[p].evals[2 * x + 1] - tables[p].evals[2 * x])
                .collect();
            for (u, row) in rows.iter_mut().enumerate() {
                let mut prod = F::ONE;
                for j in 0..t {
                    prod *= a[j] + F::from(u as u64) * d[j];
                }
                *row += prod;
            }
        }
        for (u, row) in rows.into_iter().enumerate() {
            msg[u] += *c * row;
        }
    }
    msg
}

/// 单项式批(≤8 单项式、≤8 个不同表槽 —— op07 kernel 资源上限)。
struct Batch {
    monomial_indices: Vec<usize>,
    /// 批内用到的全局表索引(kernel slot 序,升序)。
    slots: Vec<usize>,
}

fn build_batches<F0: PrimeField>(terms: &[(F0, Vec<usize>)]) -> Vec<Batch> {
    // v1 emu 实证: 同一 kernel run 内 M ≥ 2 (多 pass) × 槽 ≥ 3 时, pass 边界
    // 会打断仍在途的读 burst (读引擎 prefetch 与 pass_start 竞争), emu 互连
    // 丢数据 → 输出全 0 (xsim 行为级 HBM 宽容, 板级/emu 严格 —— 见交付报告
    // RTL bug #2)。规避: 每个 batch 只放 1 个单项式 (M=1 → 单 pass, 无 pass
    // 边界); 代价 = 每单项式一趟表扫描, demo 规模可接受。
    (0..terms.len())
        .map(|mi| Batch {
            slots: {
                let s: BTreeSet<usize> = terms[mi].1.iter().copied().collect();
                s.into_iter().collect()
            },
            monomial_indices: vec![mi],
        })
        .collect()
}

/// 单个 batch 的调度表字节(2*M 个 32B word)。
fn sched_bytes<F: PrimeField>(
    terms: &Terms<F>,
    batch: &Batch,
    inv_r: &F,
) -> Vec<u8> {
    // pid = 批内槽序
    let slot_of: std::collections::HashMap<usize, usize> = batch
        .slots
        .iter()
        .enumerate()
        .map(|(s, &g)| (g, s))
        .collect();
    let mut out = Vec::with_capacity(batch.monomial_indices.len() * 64);
    for &mi in &batch.monomial_indices {
        let (c, pids) = &terms[mi];
        // C_m = c_m · R^{-t_m}:mont 表词裸模积携带 R^{t_m},标量精确抵消
        let mut cw = *c;
        for _ in 0..pids.len() {
            cw *= inv_r;
        }
        out.extend_from_slice(&fr_le_bytes(&cw));
        // meta word: {t(8b), pid0..pid5(8b each)} —— 32B word 的低 8B(RTL 取 [63:0])
        let mut meta: u64 = pids.len() as u64;
        for j in 0..6usize {
            let pid = if j < pids.len() {
                slot_of.get(&pids[j]).copied().unwrap_or(0) as u64
            } else {
                0
            };
            meta |= pid << (8 + 8 * j);
        }
        let mut word = [0u8; 32];
        word[..8].copy_from_slice(&meta.to_le_bytes());
        out.extend_from_slice(&word);
    }
    out
}

/// spawn 常驻 host 进程(幂等;失败返回 Err)。
fn ensure_host(cfg: &BridgeCfg) -> Result<(), String> {
    let mut guard = HOST_PROC.lock().unwrap();
    if guard.is_some() {
        return Ok(());
    }
    fs::create_dir_all(&cfg.dir)
        .map_err(|e| format!("mkdir {}: {e}", cfg.dir.display()))?;
    // emconfig.json 放到 bridge_dir(host 进程 CWD);hw_emu 必需
    if let Some(parent) = cfg.xclbin.parent() {
        let src = parent.join("emconfig.json");
        if src.is_file() {
            let dst = cfg.dir.join("emconfig.json");
            if !dst.exists() {
                fs::copy(&src, &dst)
                    .map_err(|e| format!("copy emconfig.json: {e}"))?;
            }
        }
    }
    bridge_log(&format!(
        "spawn host: {} {} {}",
        cfg.launch_script.display(),
        cfg.xclbin.display(),
        cfg.dir.display()
    ));
    let child = Command::new("bash")
        .arg(&cfg.launch_script)
        .arg(&cfg.xclbin)
        .arg(&cfg.dir)
        .current_dir(&cfg.dir)
        // ZKML_FPGA_EMU_MODE=hw_emu → 启动脚本转发为 XCL_EMULATION_MODE
        // (hw_emu xclbin 必须在仿真模式下加载, 否则按硬件 xclbin 上板 → EINVAL)
        .env("ZKML_FPGA_EMU_MODE", "hw_emu")
        .stdout(Stdio::inherit())
        .stderr(Stdio::inherit())
        .spawn()
        .map_err(|e| format!("spawn host: {e}"))?;
    *guard = Some(child);
    Ok(())
}

fn host_alive() -> bool {
    let mut guard = HOST_PROC.lock().unwrap();
    match guard.as_mut() {
        Some(child) => match child.try_wait() {
            Ok(Some(_)) => false,
            Ok(None) => true,
            Err(_) => false,
        },
        None => false,
    }
}

/// 轮询一轮任务完成,返回 (done 文件内容)。失败/超时返回 Err。
fn wait_done(done: &Path, timeout_secs: u64) -> Result<String, String> {
    let start = Instant::now();
    loop {
        if !host_alive() {
            return Err("host process exited unexpectedly (见 <dir> 下 host 输出)".into());
        }
        if done.exists() {
            return fs::read_to_string(done)
                .map_err(|e| format!("read {}: {e}", done.display()));
        }
        if start.elapsed().as_secs() > timeout_secs {
            return Err(format!(
                "timeout waiting {} ({}s); hw_emu 可用 ZKML_FPGA_BRIDGE_TIMEOUT_SECS 调大",
                done.display(),
                timeout_secs
            ));
        }
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
}

/// 一轮的 FPGA 计算:写任务 → host 执行 → 读结果求和 → D+1 个 Fr。
#[allow(clippy::too_many_arguments)]
fn fpga_round_msg<F: PrimeField>(
    cfg: &BridgeCfg,
    round_dir: &Path,
    tables: &[TableState<F>],
    terms: &Terms<F>,
    max_degree: usize,
    r_mont: &F,
    inv_r: &F,
) -> Result<Vec<F>, String> {
    let batches = build_batches(terms);
    fs::create_dir_all(round_dir.join("tables"))
        .map_err(|e| format!("mkdir {}: {e}", round_dir.display()))?;

    // 表文件(本轮已折叠态,Montgomery 32B LE)—— 批间共享
    for (gid, t) in tables.iter().enumerate() {
        let path = round_dir.join("tables").join(format!("t{gid}.bin"));
        let mut f = fs::File::create(&path)
            .map_err(|e| format!("create {}: {e}", path.display()))?;
        let mut buf = Vec::with_capacity(t.evals.len() * 32);
        for e in &t.evals {
            buf.extend_from_slice(&mont_le_bytes(e, r_mont));
        }
        f.write_all(&buf).map_err(|e| format!("write {}: {e}", path.display()))?;
    }

    let mut task = String::new();
    task.push_str(&format!(
        "# op07 round task | seq={}\n",
        ROUND_SEQ.load(Ordering::Relaxed)
    ));
    let nvars = tables[0].evals.len().trailing_zeros();
    task.push_str(&format!("nvars {nvars}\nmax_degree {max_degree}\n"));
    for (b, batch) in batches.iter().enumerate() {
        let sched_bytes = sched_bytes(terms, batch, inv_r);
        let sched_path = round_dir.join(format!("sched_b{b}.bin"));
        fs::write(&sched_path, &sched_bytes)
            .map_err(|e| format!("write {}: {e}", sched_path.display()))?;
        task.push_str(&format!(
            "batch {b} num_mono {} sched sched_b{b}.bin out result_b{b}.bin\n",
            batch.monomial_indices.len()
        ));
        for (slot, &gid) in batch.slots.iter().enumerate() {
            task.push_str(&format!("tbl {slot} tables/t{gid}.bin\n"));
        }
    }
    // task.txt 最后 rename(原子出现 = host 的开始信号)
    let task_tmp = round_dir.join("task.txt.tmp");
    fs::write(&task_tmp, &task).map_err(|e| format!("write task: {e}"))?;
    fs::rename(&task_tmp, round_dir.join("task.txt"))
        .map_err(|e| format!("rename task: {e}"))?;

    // 轮询完成
    let done = round_dir.join("done.txt");
    let content = wait_done(&done, cfg.timeout_secs)?;
    if !content.starts_with("OK") {
        return Err(format!("round failed: {}", content.trim()));
    }

    // 读结果求和(批间模加;op07 输出 = 裸模域 g(0..D) = canonical 轮消息)
    let mut msg = vec![F::ZERO; max_degree + 1];
    for b in 0..batches.len() {
        let path = round_dir.join(format!("result_b{b}.bin"));
        let data = fs::read(&path).map_err(|e| format!("read {}: {e}", path.display()))?;
        if data.len() != (max_degree + 1) * 32 {
            return Err(format!(
                "result {} size {} != {}",
                path.display(),
                data.len(),
                (max_degree + 1) * 32
            ));
        }
        for (u, m) in msg.iter_mut().enumerate() {
            *m += fr_from_le::<F>(&data[u * 32..(u + 1) * 32]);
        }
    }
    Ok(msg)
}

/// 写 verdict(全局追加;label 区分 linking / logup)。
fn write_verdict<F: PrimeField>(
    cfg: &BridgeCfg,
    label: &str,
    node_id: Option<crate::graph::NodeId>,
    res: &BridgedSumcheck<F>,
    meta: &str,
) {
    let matched = res.round_matches.iter().filter(|(_, m)| *m).count();
    let rounds = res.round_matches.len();
    let verdict = if matched == rounds { "PASS" } else { "FAIL" };
    let node = node_id.map(|n| format!(" node {n}")).unwrap_or_default();
    let mut lines = String::new();
    lines.push_str(&format!(
        "== {label} instance {}{node} {meta} rounds {rounds} matched {matched} verdict {verdict}\n",
        res.instance_seq
    ));
    for (r, m) in &res.round_matches {
        lines.push_str(&format!("round {r} match {}\n", if *m { "PASS" } else { "FAIL" }));
    }
    let _ = fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(cfg.dir.join("verdict.txt"))
        .and_then(|mut f| f.write_all(lines.as_bytes()));
    bridge_log(&format!(
        "{label} instance {}: {verdict} ({matched}/{rounds} rounds bit-exact)",
        res.instance_seq
    ));
}

/// kernel 资格检查 + 调度表(全部在任何 transcript 写入之前完成)。
/// 不适配返回 None(调用方回退纯 CPU)。
#[allow(clippy::too_many_arguments)]
fn prepare_terms<F: PrimeField>(
    seq: usize,
    label: &str,
    tables: &[Vec<F>],
    expression: &Expression<F>,
    batching_challenges: &[F],
    num_vars: usize,
    num_threads: usize,
) -> Option<Terms<F>> {
    let n = num_vars;
    if n == 0 || tables.is_empty() {
        return None;
    }
    if !num_threads.is_power_of_two() {
        return None;
    }
    let log2_t = num_threads.trailing_zeros() as usize;
    if log2_t >= n {
        // 表会成 Phase2Only(按线程复制不切片)—— 回退纯 CPU
        return None;
    }
    if tables.iter().any(|t| t.len() != 1usize << n) {
        bridge_log(&format!(
            "{label} instance {seq}: table length != 2^num_vars ({n}), fallback CPU"
        ));
        return None;
    }

    // 调度表(与 fpga_dump::collect 一致的标量求值路径)
    let mut terms: Terms<F> = Vec::new();
    for t in expression.get_monomial_terms() {
        let scalar = eval_by_expr_with_instance(&[], &[], &[], &[], batching_challenges, &t.scalar);
        let mut product = Vec::with_capacity(t.product.len());
        for p in &t.product {
            match p {
                Expression::WitIn(id) => {
                    let id = *id as usize;
                    if id >= tables.len() {
                        bridge_log(&format!(
                            "{label} instance {seq}: product pid {id} out of range, fallback CPU"
                        ));
                        return None;
                    }
                    product.push(id);
                }
                other => {
                    bridge_log(&format!(
                        "{label} instance {seq}: non-WitIn product {other:?}, fallback CPU"
                    ));
                    return None;
                }
            }
        }
        terms.push((scalar, product));
    }
    if terms.is_empty() {
        return None;
    }
    let max_degree = terms.iter().map(|(_, p)| p.len()).max().unwrap();
    if max_degree == 0 || max_degree > 6 {
        bridge_log(&format!(
            "{label} instance {seq}: max_degree {max_degree} out of kernel range, fallback CPU"
        ));
        return None;
    }
    Some(terms)
}

/// 虚拟单线程轮循环:transcript 序列与 prove() 逐字节一致。
/// 每轮同时算 CPU 影子轮消息与 FPGA 轮消息,逐位对拍;不一致时吸收 CPU 值。
#[allow(clippy::too_many_arguments)]
fn run_bridge<F: PrimeField, T: Transcript>(
    cfg: &BridgeCfg,
    seq: usize,
    label: &str,
    tables_in: &[Vec<F>],
    terms: &Terms<F>,
    num_vars: usize,
    transcript: &mut T,
) -> Result<BridgedSumcheck<F>, String> {
    let n = num_vars;
    let max_degree = terms.iter().map(|(_, p)| p.len()).max().unwrap();
    let mut tables: Vec<TableState<F>> = tables_in
        .iter()
        .map(|t| TableState { evals: t.clone() })
        .collect();

    // prove(): append (num_vars - log2T + log2T) 与 max_degree(均 usize LE)
    transcript.append_bytes(&n.to_le_bytes());
    transcript.append_bytes(&max_degree.to_le_bytes());

    let r_mont = F::from(2u64).pow([256u64]); // R mod p(2^256)
    let inv_r = r_mont.inverse().expect("R invertible");
    // 全局轮序号:本实例占 n 个(下个实例从 gseq0+n 继续, host 单调轮询)
    let gseq0 = ROUND_SEQ.fetch_add(n, Ordering::Relaxed);

    let mut challenges: Vec<F> = Vec::with_capacity(n);
    let mut proofs: Vec<IOPProverMessage<F>> = Vec::with_capacity(n);
    let mut round_matches: Vec<(usize, bool)> = Vec::with_capacity(n);
    let mut fpga_elems: usize = 0;

    for r in 0..n {
        let expected = n - r; // 本轮表变量数(表长 2^expected)
        debug_assert!(tables.iter().all(|t| t.evals.len() == 1usize << expected));

        // 影子 CPU 基准(与宏逐项同构)
        let cpu_msg = cpu_round_msg(&tables, terms, max_degree);
        // FPGA 轮消息。`ZKML_FPGA_BRIDGE_FAKE=1` 时不碰板卡, 直接用 CPU 影子,
        // 仅用于无板环境下校验表构造/transcript 语义(不验证 kernel)。
        let fpga_msg = if std::env::var("ZKML_FPGA_BRIDGE_FAKE").is_ok() {
            cpu_msg.clone()
        } else {
            let round_dir = cfg.dir.join(format!("round_{}", gseq0 + r));
            fpga_round_msg(
                cfg, &round_dir, &tables, terms, max_degree, &r_mont, &inv_r,
            )?
        };
        fpga_elems += tables[0].evals.len();

        let matched = fpga_msg == cpu_msg;
        if !matched {
            let first = fpga_msg
                .iter()
                .zip(cpu_msg.iter())
                .position(|(a, b)| a != b)
                .unwrap_or(0);
            bridge_log(&format!(
                "{label} instance {seq} round {r}: MISMATCH at u={first} (吸收 CPU 值, verdict 记 FAIL)"
            ));
        }
        round_matches.push((r, matched));

        let msg = if matched { fpga_msg } else { cpu_msg };
        transcript.append_scalars(&msg);
        proofs.push(IOPProverMessage {
            evaluations: msg,
        });
        let chal = transcript.append_and_sample(b"Internal round");
        challenges.push(chal);
        for t in tables.iter_mut() {
            t.fix_low(&chal);
        }
    }

    // 终值:每表 1 个元素(= prove() 末次 fix_var 后 get_mle_final_evaluations)
    let final_evals: Vec<F> = tables
        .iter()
        .flat_map(|t| t.evals.iter().copied())
        .collect();

    bridge_log(&format!(
        "{label} instance {seq}: nvars {n} max_degree {max_degree} tables {} monomials {} fpga_elems {fpga_elems}",
        tables.len(),
        terms.len()
    ));

    Ok(BridgedSumcheck {
        proof: IOPProof { proofs },
        final_evals,
        challenges,
        round_matches,
        instance_seq: seq,
    })
}

/// proving.rs 的桥入口:返回
/// - `None`            : env 未开 / 实例不适配(尚未写 transcript)→ 纯 CPU
/// - `Some(Ok(res))`   : 桥完成,产出与 prove() 逐位等价
/// - `Some(Err(e))`    : 桥在中途失败(transcript 已写字节)→ 调用方报错
#[allow(clippy::too_many_arguments)]
pub(crate) fn maybe_prove_linking<F, T>(
    node_id: crate::graph::NodeId,
    mles: &[DensePolynomial<F>],
    eq_polys: &[DensePolynomial<F>],
    weight_mle: Option<&DensePolynomial<F>>,
    expression: &Expression<F>,
    batching_challenges: &[F],
    num_vars: usize,
    num_threads: usize,
    transcript: &mut T,
) -> Option<Result<BridgeResult<F>, String>>
where
    F: PrimeField,
    T: Transcript,
{
    let cfg = cfg_from_env()?;
    // P1 联调：只测 LogUp GKR 时用 ZKML_FPGA_BRIDGE_LINKING=0 关掉 linking 桥。
    if matches!(
        std::env::var("ZKML_FPGA_BRIDGE_LINKING").as_deref(),
        Ok("0") | Ok("off") | Ok("false")
    ) {
        return None;
    }
    let seq = INSTANCE_SEQ.fetch_add(1, Ordering::Relaxed);
    if cfg.limit != 0 && seq >= cfg.limit {
        return None;
    }

    // 满表检查:链路 sumcheck 的表恒为满表;短表/Phase2Only 走纯 CPU
    let mut tables: Vec<Vec<F>> = Vec::new();
    for mle in mles
        .iter()
        .chain(eq_polys.iter())
        .chain(weight_mle.into_iter())
    {
        let (padded, unpadded) = (mle.len(), mle.unpadded_len());
        if padded != unpadded {
            bridge_log(&format!(
                "linking instance {seq}: table {} not full (padded={padded} unpadded={unpadded}), fallback CPU",
                tables.len()
            ));
            return None;
        }
        tables.push(mle.evals());
    }

    let terms = prepare_terms(
        seq,
        "linking",
        &tables,
        expression,
        batching_challenges,
        num_vars,
        num_threads,
    )?;

    // host 进程(spawn 失败 → 纯 CPU;此刻尚未写 transcript,回退安全)
    if let Err(e) = ensure_host(&cfg) {
        bridge_log(&format!("linking instance {seq}: host spawn failed ({e}), fallback CPU"));
        return None;
    }

    let bridged = match run_bridge(
        &cfg,
        seq,
        "linking",
        &tables,
        &terms,
        num_vars,
        transcript,
    ) {
        Ok(b) => b,
        Err(e) => return Some(Err(e)),
    };

    let n = num_vars;
    let max_degree = terms.iter().map(|(_, p)| p.len()).max().unwrap();
    let log2_t = num_threads.trailing_zeros() as usize;
    let fpga_elems: usize = tables.iter().map(|t| t.len()).sum::<usize>() * n;
    write_verdict(
        &cfg,
        "linking",
        Some(node_id),
        &bridged,
        &format!(
            "nvars {n} max_degree {max_degree} tables {} monomials {} log2_threads {log2_t} fpga_elems {fpga_elems}",
            tables.len(),
            terms.len()
        ),
    );

    Some(Ok(BridgeResult {
        proof: bridged.proof,
        final_evals: bridged.final_evals,
        challenges: bridged.challenges,
        instance_seq: seq,
        round_matches: bridged.round_matches,
    }))
}

/// LogUp GKR 单层桥入口:轮消息下发 op07_round,CPU 保留 transcript 吸收/
/// 挑战采样/表折叠;每层与纯 CPU `IOPProverState::prove` 逐位对拍。
///
/// 返回:
/// - `None`         : env 未开 / 该层不适配 / host 启动失败(尚未写 transcript)→ 调用方回退纯 CPU prove
/// - `Some(Ok(res))`: 桥完成,产出与该层 prove() 逐位等价
/// - `Some(Err(e))` : 桥中途失败(transcript 已写字节)→ 调用方必须报错
#[allow(clippy::too_many_arguments)]
pub(crate) fn maybe_prove_logup_layer<F, T>(
    label: &str,
    layer_vars: usize,
    tables_in: &[Vec<F>],
    expression: &Expression<F>,
    batching_challenges: &[F],
    transcript: &mut T,
) -> Option<Result<BridgedSumcheck<F>, String>>
where
    F: PrimeField,
    T: Transcript,
{
    let cfg = cfg_from_env()?;
    let seq = INSTANCE_SEQ.fetch_add(1, Ordering::Relaxed);
    if cfg.limit != 0 && seq >= cfg.limit {
        return None;
    }
    // 与 new_batch_multiple_sizes_prove 内的调用保持同一线程数选择
    let num_threads = dp_crypto::util::optimal_sumcheck_threads(layer_vars);

    let terms = prepare_terms(
        seq,
        label,
        tables_in,
        expression,
        batching_challenges,
        layer_vars,
        num_threads,
    )?;

    if std::env::var("ZKML_FPGA_BRIDGE_FAKE").is_err() {
        if let Err(e) = ensure_host(&cfg) {
            bridge_log(&format!("{label} instance {seq}: host spawn failed ({e}), fallback CPU"));
            return None;
        }
    }

    let bridged = match run_bridge(
        &cfg,
        seq,
        label,
        tables_in,
        &terms,
        layer_vars,
        transcript,
    ) {
        Ok(b) => b,
        Err(e) => return Some(Err(e)),
    };

    let max_degree = terms.iter().map(|(_, p)| p.len()).max().unwrap();
    write_verdict(
        &cfg,
        label,
        None,
        &bridged,
        &format!(
            "layer_vars {layer_vars} max_degree {max_degree} tables {} monomials {}",
            tables_in.len(),
            terms.len()
        ),
    );
    Some(Ok(bridged))
}
