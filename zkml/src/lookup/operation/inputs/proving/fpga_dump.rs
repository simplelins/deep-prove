//! FPGA 对拍 dump（M3/M4 CPU 侧测试向量通道）。
//!
//! 纯旁路：由环境变量触发（不进 feature，零编译侵入），dump 任何失败只打
//! stderr 警告，绝不影响证明路径（catch_unwind + Result 全捕获）。
//!
//! 环境变量：
//! - `ZKML_FPGA_DUMP=<dir>`            开启 dump，输出到 `<dir>/linking_<seq>_node<id>/`
//! - `ZKML_FPGA_DUMP_LIMIT=<N>`        最多 dump 前 N 个实例（0/缺省 = 不限）
//! - `ZKML_FPGA_DUMP_MAX_TABLE_ELEMS=<N>` 每张表最多 dump 的元素数（0/缺省 = 不限；
//!   超出时截断并在 meta.txt 标注 truncated=1，截断后外部无法复算全量 MAC）
//!
//! dump 内容（每个 linking sumcheck 实例一组）：
//! - `schedule.txt`  单项式调度表：`coeff <hex256> | polys <逗号分隔 flattened 表索引>`
//!   （与 `to_virtual_polys` 完全一致的标量求值路径；canonical 域 hex）
//! - `tables/t<idx>_<len>.bin`  全局表（witness MLE ++ eq 表 ++ 可选 weight），
//!   每元素 32B = ark Fr 内部 Montgomery 形式 4×u64 limb 的小端字节
//! - `meta.txt`      num_variables / max_degree / num_threads / batching_challenges /
//!   eq 表索引 / claimed_sum（全超立方体直算 MAC）
//! - `rounds.txt`    每轮轮消息（d+1 个 hex，求值形式 g(0..d)）+ 该轮挑战
//! - `final_evals.txt` get_mle_flatten_final_evaluations + sumcheck_point
//!
//! 线程语义（两阶段并行 sumcheck）：CPU 把每张表按 rayon thread 切成 T 段
//! （`as_view_chunks`，thread k 处理行 [k·L/T, (k+1)·L/T)），各 thread 的单项式
//! 调度表相同；轮消息 = 各 thread 部分和之和。因此对 FPGA 的 op05 MAC 语义而言
//! 等价于全表单遍扫描，polys 索引始终指向全局表。

use std::{
    fs::File,
    io::{BufWriter, Write},
    panic::{catch_unwind, AssertUnwindSafe},
    path::PathBuf,
    sync::atomic::{AtomicUsize, Ordering},
};

use ark_ff::PrimeField;
use dp_crypto::{
    poly::dense::DensePolynomial, structs::IOPProof, utils::eval_by_expr_with_instance, Expression,
};

/// 全局实例计数（跨 stream segment / 跨节点递增，保证目录唯一）。
static INSTANCE_SEQ: AtomicUsize = AtomicUsize::new(0);

#[derive(Debug)]
struct DumpCfg {
    dir: PathBuf,
    limit: usize,
    max_table_elems: usize,
}

fn cfg_from_env() -> Option<DumpCfg> {
    let raw = std::env::var_os("ZKML_FPGA_DUMP")?;
    if raw.is_empty() {
        return None;
    }
    let dir = PathBuf::from(raw);
    let limit = std::env::var("ZKML_FPGA_DUMP_LIMIT")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(0);
    let max_table_elems = std::env::var("ZKML_FPGA_DUMP_MAX_TABLE_ELEMS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(0);
    Some(DumpCfg {
        dir,
        limit,
        max_table_elems,
    })
}

fn warn(msg: String) {
    eprintln!("[fpga-dump] {msg}");
}

/// canonical（非 Montgomery）256bit 大端 hex，64 字符零填充。
fn hex_canonical<F: PrimeField>(f: &F) -> String {
    let mut s = String::with_capacity(64);
    for limb in (*f).into_bigint().as_ref().iter().rev() {
        s.push_str(&format!("{limb:016x}"));
    }
    s
}

/// Montgomery 形式 4×u64 limb 的小端字节（32B）——FPGA HBM 契约格式。
/// 内部表示为 x*R mod p (R=2^256, BN254 Fr 4 limb)；通过域乘 x·(R mod p) 得到
/// 该值的 canonical bigint，其 limbs 与内部 Montgomery 存储逐位一致（纯 trait
/// 实现，不依赖 doc-hidden 的 .0 字段）。R 常量由调用方计算一次传入。
fn mont_bytes_le<F: PrimeField>(f: &F, r: &F) -> Vec<u8> {
    let mont = (*f) * r;
    let mut out = Vec::with_capacity(32);
    for limb in mont.into_bigint().as_ref().iter() {
        out.extend_from_slice(&limb.to_le_bytes());
    }
    out
}

/// 单个 linking sumcheck 实例的 dump 数据（prove 前收集，prove 后落盘）。
pub(crate) struct LinkingDump<'a, F: PrimeField> {
    seq: usize,
    node_id: crate::graph::NodeId,
    dir: PathBuf,
    max_table_elems: usize,
    /// 全局表（witness MLE ++ eq 表 ++ 可选 weight），即 either_mles 顺序。
    tables: Vec<&'a [F]>,
    /// eq 表的全局索引。
    eq_indices: Vec<usize>,
    /// weight 表的全局索引（如有）。
    weight_index: Option<usize>,
    /// 已求值的单项式调度表 (coeff, product indices)。
    terms: Vec<(F, Vec<usize>)>,
    batching_challenges: Vec<F>,
    num_vars: usize,
    num_threads: usize,
}

/// 证明路径的旁路入口：prove_linking_sumcheck 在拿到 sumcheck_proof/state 之后
/// 调一次本函数；env 未设置时只有一次 var_os 的开销。
pub(crate) fn maybe_dump<F: PrimeField>(
    node_id: crate::graph::NodeId,
    mles: &[DensePolynomial<F>],
    eq_polys: &[DensePolynomial<F>],
    weight_mle: Option<&DensePolynomial<F>>,
    expression: &Expression<F>,
    batching_challenges: &[F],
    num_vars: usize,
    num_threads: usize,
    proof: &IOPProof<F>,
    state_challenges: &[F],
    final_evals: &[F],
    sumcheck_point: &[F],
) {
    // 收集阶段（可能失败 → 仅警告）
    let dump = match collect(
        node_id,
        mles,
        eq_polys,
        weight_mle,
        expression,
        batching_challenges,
        num_vars,
        num_threads,
    ) {
        Ok(Some(d)) => Some(d),
        Ok(None) => return,
        Err(e) => {
            warn(format!("instance collect skipped: {e}"));
            None
        }
    };
    let Some(dump) = dump else { return };
    // 落盘阶段（panic / io 错误都吞掉，只警告）
    let res = catch_unwind(AssertUnwindSafe(|| {
        write_all(
            dump,
            proof,
            state_challenges,
            final_evals,
            sumcheck_point,
        )
    }));
    match res {
        Ok(Ok(())) => {}
        Ok(Err(e)) => warn(format!("instance write failed: {e}")),
        Err(p) => warn(format!("instance write panicked: {p:?}")),
    }
}

/// prove 前的数据收集：调度表、全局表切片、meta 信息。
fn collect<'a, F: PrimeField>(
    node_id: crate::graph::NodeId,
    mles: &'a [DensePolynomial<F>],
    eq_polys: &'a [DensePolynomial<F>],
    weight_mle: Option<&'a DensePolynomial<F>>,
    expression: &Expression<F>,
    batching_challenges: &[F],
    num_vars: usize,
    num_threads: usize,
) -> Result<Option<LinkingDump<'a, F>>, String> {
    let Some(cfg) = cfg_from_env() else {
        return Ok(None);
    };
    let seq = INSTANCE_SEQ.fetch_add(1, Ordering::Relaxed);
    if cfg.limit != 0 && seq >= cfg.limit {
        return Ok(None);
    }

    // 全局表 = mles ++ eq_polys ++ weight（与 either_mles 顺序一致，
    // WitIn(w) 的 w 即该列表索引 —— 见 VirtualPolynomialsBuilder::lift 的
    // 顺序编号与 to_virtual_polys 的 WitIn→flattened 索引直映射）
    let mut tables: Vec<&'a [F]> = Vec::with_capacity(mles.len() + eq_polys.len() + 1);
    for mle in mles.iter().chain(eq_polys.iter()) {
        tables.push(mle.evals_ref());
    }
    if let Some(w) = weight_mle {
        tables.push(w.evals_ref());
    }
    let eq_indices: Vec<usize> = (mles.len()..mles.len() + eq_polys.len()).collect();
    let weight_index = weight_mle.map(|_| mles.len() + eq_polys.len());

    // 调度表：与 VirtualPolynomialsBuilder::to_virtual_polys 的求值路径
    // 逐行一致（同样的 get_monomial_terms + eval_by_expr_with_instance(空实例)）
    let mut terms: Vec<(F, Vec<usize>)> = Vec::new();
    for t in expression.get_monomial_terms() {
        let scalar = eval_by_expr_with_instance(&[], &[], &[], &[], batching_challenges, &t.scalar);
        let mut product = Vec::with_capacity(t.product.len());
        for p in &t.product {
            match p {
                Expression::WitIn(id) => product.push(*id as usize),
                other => {
                    return Err(format!(
                        "unexpected non-WitIn product term {other:?}; schedule dump skipped"
                    ));
                }
            }
        }
        terms.push((scalar, product));
    }

    // 表长度一致性（linking sumcheck 中所有表等长 = 2^num_vars）
    if let Some(bad) = tables.iter().position(|t| t.len() != tables[0].len()) {
        return Err(format!(
            "table {bad} len {} differs from table 0 len {}",
            tables[bad].len(),
            tables[0].len()
        ));
    }

    Ok(Some(LinkingDump {
        seq,
        node_id,
        dir: cfg.dir,
        max_table_elems: cfg.max_table_elems,
        tables,
        eq_indices,
        weight_index,
        terms,
        batching_challenges: batching_challenges.to_vec(),
        num_vars,
        num_threads,
    }))
}

/// 全超立方体直算 MAC：S = Σ_x Σ_m c_m · Π_j f_j[x]（canonical 域）。
/// 与 op05_mle_mac 的语义一致；只在所有表都为 Normal（未按 thread 复制，
/// 即表长 > thread 数）时有效 —— linking sumcheck 恒成立，其余情形回退
/// round0_extract。
fn claimed_sum_direct<F: PrimeField>(tables: &[&[F]], terms: &[(F, Vec<usize>)]) -> F {
    let len = tables[0].len();
    let mut acc = F::ZERO;
    for i in 0..len {
        let mut row = F::ZERO;
        for (c, prod) in terms {
            let mut v = *c;
            for &j in prod {
                v *= tables[j][i];
            }
            row += v;
        }
        acc += row;
    }
    acc
}

fn write_all<F: PrimeField>(
    dump: LinkingDump<'_, F>,
    proof: &IOPProof<F>,
    state_challenges: &[F],
    final_evals: &[F],
    sumcheck_point: &[F],
) -> Result<(), String> {
    let LinkingDump {
        seq,
        node_id,
        dir,
        max_table_elems,
        tables,
        eq_indices,
        weight_index,
        terms,
        batching_challenges,
        num_vars,
        num_threads,
    } = dump;

    let inst_dir = dir.join(format!("linking_{seq:04}_node{node_id}"));
    std::fs::create_dir_all(&inst_dir).map_err(|e| format!("mkdir {}: {e}", inst_dir.display()))?;
    let tables_dir = inst_dir.join("tables");
    std::fs::create_dir_all(&tables_dir)
        .map_err(|e| format!("mkdir {}: {e}", tables_dir.display()))?;

    let max_degree = terms
        .iter()
        .map(|(_, p)| p.len())
        .max()
        .unwrap_or(0)
        .max(1);
    let table_len = tables.first().map(|t| t.len()).unwrap_or(0);

    // ---- schedule.txt ----
    let mut s = String::new();
    s.push_str(&format!(
        "# deep-prove FPGA dump | linking sumcheck | instance_seq={seq} node={node_id}\n"
    ));
    s.push_str(&format!(
        "# S = sum_(x in {{0,1}}^{num_vars}) sum_terms coeff * prod_j t<poly_j>[x]  (canonical Fr)\n"
    ));
    s.push_str("# polys index = global table index (tables/t<idx>_<len>.bin), same order as final_evals\n");
    s.push_str(&format!(
        "# num_threads={num_threads}: CPU 两阶段并行把每张表切成 T 段 (thread k 处理行 [k*L/T,(k+1)*L/T)),\n"
    ));
    s.push_str("#   各 thread 调度表相同、轮消息 = 各 thread 部分和之和 → FPGA 可全表单遍扫描, 语义不变。\n");
    s.push_str("# coeff 为 canonical hex; tables/*.bin 为 Montgomery 域 (见 meta.txt)。\n");
    for (c, prod) in &terms {
        let polys = prod
            .iter()
            .map(|i| i.to_string())
            .collect::<Vec<_>>()
            .join(",");
        s.push_str(&format!("coeff {} | polys {polys}\n", hex_canonical(c)));
    }
    write_file(&inst_dir.join("schedule.txt"), &s)?;

    // ---- rounds.txt ----
    // 轮消息为求值形式: msg[i] = g_i(X) 在 X=0..max_degree 的 d+1 个值;
    // challenge[i] = 第 i 轮消息被 transcript 吸收后采样的挑战（第 i 轮折叠用）。
    let mut r = String::new();
    r.push_str(&format!(
        "# deep-prove FPGA dump | rounds | instance_seq={seq} node={node_id}\n"
    ));
    r.push_str(&format!(
        "# 每行: round <r> msg <d+1 个 hex, 求值形式 g(0..{max_degree})> ; 随后 challenge 为该轮折叠挑战\n"
    ));
    let phase1_rounds = num_vars.saturating_sub(num_threads.trailing_zeros() as usize);
    r.push_str(&format!(
        "# phase1_rounds={phase1_rounds} phase2_rounds={} (单线程时 phase2=0)\n",
        num_vars - phase1_rounds
    ));
    for (rid, msg) in proof.proofs.iter().enumerate() {
        let evals = msg
            .evaluations
            .iter()
            .map(hex_canonical)
            .collect::<Vec<_>>()
            .join(",");
        r.push_str(&format!("round {rid} msg {evals}\n"));
    }
    for (rid, ch) in state_challenges.iter().enumerate() {
        r.push_str(&format!("round {rid} challenge {}\n", hex_canonical(ch)));
    }
    if proof.proofs.len() != state_challenges.len() {
        r.push_str(&format!(
            "# WARNING: rounds={} challenges={} (数量不一致, 请人工核对)\n",
            proof.proofs.len(),
            state_challenges.len()
        ));
    }
    write_file(&inst_dir.join("rounds.txt"), &r)?;

    // ---- final_evals.txt ----
    let mut fe = String::new();
    fe.push_str(&format!(
        "# deep-prove FPGA dump | final evals | instance_seq={seq} node={node_id}\n"
    ));
    fe.push_str("# 每张全局表在 sumcheck_point 的求值 (canonical hex); 顺序 = schedule 的 polys 索引\n");
    fe.push_str(&format!(
        "sumcheck_point {}\n",
        sumcheck_point
            .iter()
            .map(hex_canonical)
            .collect::<Vec<_>>()
            .join(",")
    ));
    for (idx, ev) in final_evals.iter().enumerate() {
        fe.push_str(&format!("table {idx} eval {}\n", hex_canonical(ev)));
    }
    write_file(&inst_dir.join("final_evals.txt"), &fe)?;

    // ---- tables/ ----
    // t<idx>_<file_len>.bin: 32B LE per element (Montgomery limb).
    let r_mont = F::from(2u64).pow([256u64]); // R mod p
    let mut table_lines = Vec::with_capacity(tables.len());
    for (idx, t) in tables.iter().enumerate() {
        let full_len = t.len();
        let file_len = if max_table_elems != 0 && full_len > max_table_elems {
            max_table_elems
        } else {
            full_len
        };
        let truncated = file_len != full_len;
        let name = format!("t{idx}_{file_len}.bin");
        let path = tables_dir.join(&name);
        let f = File::create(&path).map_err(|e| format!("create {}: {e}", path.display()))?;
        let mut w = BufWriter::with_capacity(1 << 20, f);
        for elem in &t[..file_len] {
            w.write_all(&mont_bytes_le(elem, &r_mont))
                .map_err(|e| format!("write {}: {e}", path.display()))?;
        }
        w.flush().map_err(|e| format!("flush {}: {e}", path.display()))?;
        table_lines.push(format!(
            "table {idx} full_len {full_len} file_len {file_len} truncated {} file {name}",
            truncated as u8
        ));
    }

    // ---- meta.txt ----
    // claimed_sum: 全表直算 MAC。表长 <= thread 数（Phase2Only 可能性）或无表时
    // 回退 round0_extract（外部由 round-0 消息核算: claimed = g(0)+g(1)）。
    let (claimed_sum, mode) = if tables.is_empty() || table_len <= num_threads.max(1) {
        (String::from("none"), "round0_extract")
    } else {
        (
            hex_canonical(&claimed_sum_direct(&tables, &terms)),
            "direct_mac",
        )
    };
    let mut m = String::new();
    m.push_str(&format!(
        "# deep-prove FPGA dump meta | linking sumcheck | instance_seq={seq} node={node_id}\n"
    ));
    m.push_str("# table_domain: ark-bn254 Fr Montgomery 形式 (值 = x*R mod p, R=2^256),\n");
    m.push_str("#   每元素 4×u64 limb 小端字节共 32B —— 与 OP-01/OP-05 HBM 契约一致;\n");
    m.push_str("# scalar_domain: 本文件/schedule/rounds/final_evals 中的标量均为 canonical hex。\n");
    m.push_str("format_version=1\n");
    m.push_str(&format!("field=ark-bn254 Fr\n"));
    m.push_str(&format!("node_id={node_id}\n"));
    m.push_str(&format!("instance_seq={seq}\n"));
    m.push_str(&format!("num_variables={num_vars}\n"));
    m.push_str(&format!("max_degree={max_degree}\n"));
    m.push_str(&format!("num_threads={num_threads}\n"));
    m.push_str(&format!("num_tables={}\n", tables.len()));
    m.push_str(&format!(
        "eq_table_indices={}\n",
        eq_indices
            .iter()
            .map(|i| i.to_string())
            .collect::<Vec<_>>()
            .join(",")
    ));
    m.push_str(&format!(
        "weight_table_index={}\n",
        weight_index
            .map(|i| i.to_string())
            .unwrap_or_else(|| "none".into())
    ));
    m.push_str(&format!("num_rounds={}\n", num_vars));
    m.push_str(&format!("num_round_messages={}\n", proof.proofs.len()));
    m.push_str(&format!("claimed_sum={claimed_sum}\n"));
    m.push_str(&format!("claimed_sum_mode={mode}\n"));
    m.push_str(&format!(
        "batching_challenges={}\n",
        batching_challenges
            .iter()
            .map(hex_canonical)
            .collect::<Vec<_>>()
            .join(",")
    ));
    for line in &table_lines {
        m.push_str(line);
        m.push('\n');
    }
    write_file(&inst_dir.join("meta.txt"), &m)?;

    eprintln!(
        "[fpga-dump] wrote instance {seq} (node {node_id}, nvars={num_vars}, tables={}, len={table_len}) -> {}",
        tables.len(),
        inst_dir.display()
    );
    Ok(())
}

fn write_file(path: &std::path::Path, content: &str) -> Result<(), String> {
    std::fs::write(path, content).map_err(|e| format!("write {}: {e}", path.display()))
}

/// P1：从真实 LogUp 电路导出 Generic 折叠向量（op13 板上复核）。
///
/// env：
/// - `ZKML_FPGA_FOLD_DUMP=<dir>`       开启
/// - `ZKML_FPGA_FOLD_DUMP_LAYERS=<N>`  只导出 `total_layers == N` 的批次
///
/// 输出（与 `vectors/gen_vectors_fold.py` 同约定，值均为 Montgomery 存储值）：
/// - `<dir>/fold_<i>/{n_lo,n_hi,d0_lo,d0_hi,exp_num,exp_den}.hex`
/// - `<dir>/configs.txt`  每行 `g<i> 0 1 <half>`（op13_test 动态配置）
///
/// `exp_*` 用裸模运算（对 Montgomery 存储值）计算 = 硬件输出约定；
/// 并断言与 CPU `next_layer` canonical 值满足 `exp = mont(x)·R`（R² 约定）。
pub(crate) fn maybe_dump_logup_fold<F: PrimeField>(
    circuits: &[crate::lookup::logup_gkr::circuit::LogUpCircuit<F>],
    total_layers: usize,
) {
    let Some(dir) = std::env::var_os("ZKML_FPGA_FOLD_DUMP").map(PathBuf::from) else {
        return;
    };
    if dir.as_os_str().is_empty() {
        return;
    }
    if let Some(want) = std::env::var("ZKML_FPGA_FOLD_DUMP_LAYERS")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
    {
        if total_layers != want {
            return;
        }
    }
    match catch_unwind(AssertUnwindSafe(|| dump_fold_impl(&dir, circuits))) {
        Ok(Ok(n)) => eprintln!(
            "[fpga-fold-dump] wrote {n} generic folds (total_layers={total_layers}) -> {}",
            dir.display()
        ),
        Ok(Err(e)) => eprintln!("[fpga-fold-dump] warning: {e}"),
        Err(_) => eprintln!("[fpga-fold-dump] warning: panic while dumping"),
    }
}

fn dump_fold_impl<F: PrimeField>(
    dir: &std::path::Path,
    circuits: &[crate::lookup::logup_gkr::circuit::LogUpCircuit<F>],
) -> Result<usize, String> {
    use crate::lookup::logup_gkr::circuit::LogUpLayer;

    let Some(circuit) = circuits.first() else {
        return Ok(0);
    };
    let r = F::from(2u64).pow([256u64]);
    let mont = |x: &F| *x * r;
    let mut configs = String::new();
    let mut count = 0usize;

    for (idx, layer) in circuit.layers().iter().enumerate() {
        let LogUpLayer::Generic {
            numerator,
            denominator,
        } = layer
        else {
            continue;
        };
        let Some(LogUpLayer::Generic {
            numerator: next_num,
            denominator: next_den,
        }) = layer.next_layer()
        else {
            continue;
        };
        let half = numerator.len() / 2;
        if half == 0 {
            continue;
        }
        let tag = format!("g{idx}");
        std::fs::create_dir_all(dir).map_err(|e| format!("mkdir {}: {e}", dir.display()))?;

        let nl = &numerator[..half];
        let nh = &numerator[half..];
        let dl = &denominator[..half];
        let dh = &denominator[half..];
        let write = |name: &str, vals: &[F]| -> Result<(), String> {
            let mut s = String::with_capacity(vals.len() * 65);
            for v in vals {
                s.push_str(&hex_canonical(v));
                s.push('\n');
            }
            write_file(&dir.join(format!("{name}_{tag}.hex")), &s)
        };
        // 输入按硬件契约写成 Montgomery 存储值(x·R)，与 gen_vectors_fold.py 一致：
        // RTL 对存储值做裸模乘，故输出 = (x*R)(y*R) = R²·xy，即下面的 exp_*。
        let storage = |vals: &[F]| -> Vec<F> { vals.iter().map(&mont).collect() };
        write("n_lo", &storage(nl))?;
        write("n_hi", &storage(nh))?;
        write("d0_lo", &storage(dl))?;
        write("d0_hi", &storage(dh))?;

        // 硬件约定：对 Montgomery 存储值做裸模分数加法
        let exp_num: Vec<F> = (0..half)
            .map(|k| mont(&nl[k]) * mont(&dh[k]) + mont(&nh[k]) * mont(&dl[k]))
            .collect();
        let exp_den: Vec<F> = (0..half).map(|k| mont(&dl[k]) * mont(&dh[k])).collect();
        debug_assert!(exp_num.iter().zip(next_num.iter()).all(|(e, x)| *e == *x * r * r));
        debug_assert!(exp_den.iter().zip(next_den.iter()).all(|(e, x)| *e == *x * r * r));
        write("exp_num", &exp_num)?;
        write("exp_den", &exp_den)?;

        configs.push_str(&format!("{tag} 0 1 {half}\n"));
        count += 1;
    }

    std::fs::write(dir.join("configs.txt"), configs)
        .map_err(|e| format!("write configs.txt: {e}"))?;
    Ok(count)
}
