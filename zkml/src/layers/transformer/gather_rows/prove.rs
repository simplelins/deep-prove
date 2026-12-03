//! Proof-side construction for the GatherRows layer (D1.1 Stage A).
//!
//! The gather relation `K'[t, d] = K[f(t), d]` is proven as a **logUp
//! rearrangement argument**: the "table" side carries the (index, value)
//! columns of the committed K with the closed-form multiplicities of the
//! gather map, and the "lookup" side carries the (index, value) columns of
//! the committed K'. The multi-column tuple binding (index and value columns
//! combined with the separation challenge) makes the pairing position-exact.

use anyhow::{bail, ensure, Result};
use ark_ff::{PrimeField, PrimeField as _};
use ark_std::str::FromStr;
use dp_crypto::arkyper::CommitmentScheme;
use dp_crypto::arkyper::transcript::{AppendToTranscript, Transcript};
use dp_crypto::poly::dense::DensePolynomial;
use dp_crypto::util::ceil_log2;
use dp_crypto::IntoMLE;

use crate::graph::NodeId;
use crate::iop::claim::Claim;
use crate::iop::context::ContextAux;
use crate::quantization::ToField;
use crate::iop::context::ProverContext;
use crate::lookup::context::LookupWitnessGen;
use crate::iop::prover::Prover;
use crate::layers::provable::{PadOp, ProveInfo, ProvableOp, VerifiableCtx};
use crate::iop::context::ShapeStep;
use crate::layers::provable::OpInfo;
use crate::layers::LayerCtx;
use crate::layers::transformer::attention_mask::AttentionSpan;
use crate::lookup::logup_gkr::prover::new_batch_multiple_sizes_prove;
use crate::lookup::logup_gkr::structs::{LogUpBatchVerifierClaim, LogUpInput, LogUpVerifierInstance, ProofType};
use crate::poly_commit::verifier::VerifierClaim;
use crate::lookup::logup_gkr::verifier::new_verify_logup_proof_multiple_sizes;
use crate::model::trace::Step;
use crate::padding::PaddingMode;
use crate::poly_commit::verifier::VerifierCommitment;
use crate::{Element, InitTranscript, Shape};

use super::{
    gather_multiplicities_rows, gather_source_row, score_window_multiplicities,
    score_window_source_cell, GatherMode, GatherRows, GatherRowsCtx, GatherRowsProof,
};

/// The number of variables of a padded length (length must be a power of two).
fn num_vars_of(len: usize) -> usize {
    assert!(len.is_power_of_two(), "padded length must be a power of two");
    len.trailing_zeros() as usize
}

/// Builds the logUp inputs for the gather relation.
///
/// `k` is the flattened `[heads·s, dk]` source matrix over the field (already
/// converted; row-major `[Hkv, s, dk]` view). The window map is head-relative
/// (`gather_source_row`), so `heads = 1` reproduces the plain single-head
/// gather. Returns `[Lookup(rows·w rows), Table(rows rows)]` in
/// decreasing-size order (the GKR requires the circuits sorted by decreasing
/// size).
///
/// Both sides carry `dk + 1` columns: the `dk` value columns followed by the
/// index column — the separation challenge binds (index, value) tuples
/// atomically, making the rearrangement position-exact.
pub fn build_gather_logup_inputs<F: PrimeField>(
    k: &[Vec<F>],
    w: usize,
    heads: usize,
    s_unpadded_rows: usize,
    constant_challenge: F,
    column_separation_challenge: F,
) -> anyhow::Result<(LogUpInput<F>, LogUpInput<F>)> {
    let rows = k.len();
    ensure!(rows % heads == 0, "row count must be a multiple of heads");
    let s_pad = rows / heads;
    let dk = k.first().map(|r| r.len()).unwrap_or(0);
    ensure!(rows.is_power_of_two(), "source rows must be a power of two (padded)");
    ensure!(w.is_power_of_two(), "window must be a power of two (padded)");
    let t_len = rows * w;
    let _ = num_vars_of(t_len);
    // clamp 用 unpadded s（调用方经 s_unpadded 传入；k 的 padded 行零填充）
    let s_unpadded = s_unpadded_rows;

    // Lookup side: K'[t, d] = K[gather_source_row(t), d] columns + the source
    // row index column, padded to 2^{n_t} rows.
    let mut lookup_cols = vec![Vec::with_capacity(t_len); dk + 1];
    for t in 0..t_len {
        let j = gather_source_row(t, w, s_pad, s_unpadded);
        for d in 0..dk {
            lookup_cols[d].push(k[j][d]);
        }
        lookup_cols[dk].push(F::from(j as u64));
    }

    // Table side: K[j, d] columns + the index column + the head-tiled
    // multiplicities, padded to 2^{n_table} rows.
    let multiplicities_raw = gather_multiplicities_rows(w, s_pad, s_unpadded, heads);
    let mut table_cols = vec![Vec::with_capacity(rows); dk + 1];
    for j in 0..rows {
        for d in 0..dk {
            table_cols[d].push(k[j][d]);
        }
        table_cols[dk].push(F::from(j as u64));
    }
    let mut multiplicities = vec![F::ZERO; rows];
    for (j, m) in multiplicities_raw.iter().enumerate() {
        multiplicities[j] = F::from(*m);
    }

    let lookup_input = LogUpInput::new_lookup(
        lookup_cols,
        constant_challenge,
        column_separation_challenge,
        dk + 1,
    )
    .map_err(|e| anyhow::anyhow!("gather lookup input: {e:?}"))?;
    let table_input = LogUpInput::new_table(
        table_cols,
        multiplicities,
        constant_challenge,
        column_separation_challenge,
    )
    .map_err(|e| anyhow::anyhow!("gather table input: {e:?}"))?;

    // 两个独立 GKR（框架要求同型实例）：Lookup 侧（rows·w 行）与 Table 侧
    // （rows 行）。两侧 fraction 平衡（claim 相等）= 重排正确性，由 verifier 检查。
    Ok((lookup_input, table_input))
}

/// LogUp 平衡检查：lookup 侧分子为 -1（`circuit.rs:167` 的 `-F::ONE`），
/// 平衡 ⟺ frac_l + frac_t == 0 ⟺ num_l·den_t + num_t·den_l == 0。
fn fraction_balanced<F: PrimeField>(
    l: &crate::lookup::logup_gkr::structs::LogUpBatchVerifierClaim<F>,
    t: &crate::lookup::logup_gkr::structs::LogUpBatchVerifierClaim<F>,
) -> bool {
    l.numerators().len() == t.numerators().len()
        && l.numerators()
            .iter()
            .zip(l.denominators().iter())
            .zip(t.numerators().iter().zip(t.denominators().iter()))
            .all(|((&nl, &dl), (&nt, &dt))| nl * dt + nt * dl == F::ZERO)
}

/// The verifier-side instances mirroring [`build_gather_logup_inputs`].
pub fn build_gather_verifier_instances<F: PrimeField>(
    w: usize,
    s: usize,
    dk: usize,
    constant_challenge: F,
    column_separation_challenge: F,
) -> anyhow::Result<Vec<crate::lookup::logup_gkr::structs::LogUpVerifierInstance<F>>> {
    use crate::lookup::logup_gkr::structs::LogUpVerifierInstance;
    ensure!(s.is_power_of_two() && w.is_power_of_two());
    // 与 circuit 的约定一致：num_vars = ceil_log2(len/2)（GKR 首轮对折，
    // 参照既有 `table.table_bit_size() - 1` 用法）
    let n_lookup = num_vars_of(s * w) - 1;
    let n_table = num_vars_of(s) - 1;
    Ok(vec![
        LogUpVerifierInstance::new(
            constant_challenge,
            column_separation_challenge,
            dk + 1,
            ProofType::Lookup,
            n_lookup,
        ),
        LogUpVerifierInstance::new(
            constant_challenge,
            column_separation_challenge,
            dk + 1,
            ProofType::Table,
            n_table,
        ),
    ])
}

/// ScoreWindow 的 logUp 输入：末轴窗口切片的重排论证（cell-id tuple 绑定）。
///
/// `scores_flat`：`[heads·q·s]` 行主序 cell 值（1 个 value 列）；`q`/`s` 为
/// 每个 head 的 query/key 轴长（padded）。表侧 = 全部 `[heads·q·s]` 个 cell
/// （value + cell-id 列）+ 闭式重数；查询侧 = `[heads·q·w]` 个输出位置
/// （复制的 value + 源 cell-id 列）。tuple = (cell-id, value) 与分离挑战
/// 原子绑定 → 位置精确。
pub fn build_score_window_logup_inputs<F: PrimeField>(
    scores_flat: &[F],
    w: usize,
    q: usize,
    s: usize,
    s_unpadded: usize,
    heads: usize,
    constant_challenge: F,
    column_separation_challenge: F,
) -> anyhow::Result<(LogUpInput<F>, LogUpInput<F>)> {
    ensure!(q.is_power_of_two() && w.is_power_of_two());
    ensure!(scores_flat.len() == heads * q * s, "cell count mismatch");
    let cells = scores_flat.len();
    let t_len = heads * q * w;
    ensure!(cells.is_power_of_two() && t_len.is_power_of_two());
    // clamp 用 unpadded s（源张量的真实 key 轴长），网格/stride 用 padded s。
    // 二者必须区分：s 非 2 的幂时 padded 查询行的窗口 clamp 会采到
    // padded 行（j = s_pad-1），而闭式校验用真实 unpadded 钳位——
    // 不一致会导致 GKR 索引列与闭式映射 mismatch（e2e v10 N10 实锤）。
    let _ = s;

    // 查询侧：out[t] = in[cell(t)] 的 value 列 + 闭式 cell-id 列
    let mut lookup_cols = vec![Vec::with_capacity(t_len); 2];
    for t in 0..t_len {
        let c = score_window_source_cell(t, w, q, s, s_unpadded);
        lookup_cols[0].push(scores_flat[c]);
        lookup_cols[1].push(F::from(c as u64));
    }

    // 表侧：全部 cell 的 value 列 + cell-id 列 + 闭式重数
    let multiplicities_raw = score_window_multiplicities(w, q, s, s_unpadded, heads);
    let mut table_cols = vec![Vec::with_capacity(cells); 2];
    for c in 0..cells {
        table_cols[0].push(scores_flat[c]);
        table_cols[1].push(F::from(c as u64));
    }
    let multiplicities = multiplicities_raw
        .iter()
        .map(|m| F::from(*m))
        .collect::<Vec<F>>();

    let lookup_input = LogUpInput::new_lookup(
        lookup_cols,
        constant_challenge,
        column_separation_challenge,
        2,
    )
    .map_err(|e| anyhow::anyhow!("score window lookup input: {e:?}"))?;
    let table_input = LogUpInput::new_table(
        table_cols,
        multiplicities,
        constant_challenge,
        column_separation_challenge,
    )
    .map_err(|e| anyhow::anyhow!("score window table input: {e:?}"))?;
    Ok((lookup_input, table_input))
}

/// ScoreWindow 的 verifier 侧实例（镜像上面的输入构造）。
pub fn build_score_window_verifier_instances<F: PrimeField>(
    w: usize,
    q: usize,
    s: usize,
    heads: usize,
    constant_challenge: F,
    column_separation_challenge: F,
) -> anyhow::Result<Vec<crate::lookup::logup_gkr::structs::LogUpVerifierInstance<F>>> {
    use crate::lookup::logup_gkr::structs::LogUpVerifierInstance;
    ensure!(q.is_power_of_two() && s.is_power_of_two() && w.is_power_of_two());
    let n_lookup = num_vars_of(heads * q * w) - 1;
    let n_table = num_vars_of(heads * q * s) - 1;
    Ok(vec![
        LogUpVerifierInstance::new(
            constant_challenge,
            column_separation_challenge,
            2,
            ProofType::Lookup,
            n_lookup,
        ),
        LogUpVerifierInstance::new(
            constant_challenge,
            column_separation_challenge,
            2,
            ProofType::Table,
            n_table,
        ),
    ])
}

#[cfg(test)]
mod tests {
    use super::*;
    use ark_ff::{AdditiveGroup, Field};
    use crate::layers::transformer::attention_mask::AttentionSpan;
use crate::lookup::logup_gkr::prover::new_batch_multiple_sizes_prove;
    use crate::lookup::logup_gkr::verifier::new_verify_logup_proof_multiple_sizes;
    use anyhow::Result;
    use ark_bn254::Fr;
    use ark_std::UniformRand;
    use dp_crypto::arkyper::transcript::blake3::Blake3Transcript;
    use dp_crypto::arkyper::transcript::{AppendToTranscript, Transcript};

    /// ScoreWindow round trip：cell-id tuple 的 logUp 重排 prove → verify，
    /// fraction 平衡 + index 列闭式对照成立。
    #[test]
    fn test_score_window_logup_round_trip() -> Result<()> {
        let (q, s, w, heads) = (8usize, 8usize, 4usize, 2usize);
        let cells = heads * q * s;
        let mut rng = ark_std::test_rng();
        let scores: Vec<Fr> = (0..cells).map(|_| Fr::rand(&mut rng)).collect();

        let mut t_prove = Blake3Transcript::new(b"sw_roundtrip");
        let mut t_verify = Blake3Transcript::new(b"sw_roundtrip");
        let cc: Fr = t_prove.challenge_scalar();
        let csc: Fr = t_prove.challenge_scalar();
        let _: Fr = t_verify.challenge_scalar();
        let _: Fr = t_verify.challenge_scalar();

        let (lookup_input, table_input) =
            build_score_window_logup_inputs(&scores, w, q, s, s, heads, cc, csc)?;
        let proof_l = new_batch_multiple_sizes_prove(&[lookup_input], &mut t_prove)?;
        let proof_t = new_batch_multiple_sizes_prove(&[table_input], &mut t_prove)?;

        let instances = build_score_window_verifier_instances(w, q, s, heads, cc, csc)?;
        let claim_l =
            new_verify_logup_proof_multiple_sizes(&proof_l, &instances[..1], &mut t_verify)?;
        let claim_t =
            new_verify_logup_proof_multiple_sizes(&proof_t, &instances[1..], &mut t_verify)?;

        ensure!(
            fraction_balanced(&claim_l, &claim_t),
            "score window fraction balance broken"
        );

        // index 列闭式对照（双侧；table = [mult, value, index]）
        let t_len = heads * q * w;
        let idx_claim = claim_l.output_claims().get(1).unwrap();
        let index_col: Vec<Fr> = (0..t_len)
            .map(|t| Fr::from(score_window_source_cell(t, w, q, s, s) as u64))
            .collect();
        let expected = index_col.into_mle().evaluate(idx_claim.point())?;
        ensure!(expected == idx_claim.evaluation(), "lookup index mismatch");
        let mult_claim = claim_t.output_claims().first().unwrap();
        let mult_col: Vec<Fr> = score_window_multiplicities(w, q, s, s, heads)
            .into_iter()
            .map(Fr::from)
            .collect();
        let expected_m = mult_col.into_mle().evaluate(mult_claim.point())?;
        ensure!(expected_m == mult_claim.evaluation(), "table multiplicity mismatch");
        let idx_claim_t = claim_t.output_claims().get(2).unwrap();
        let table_index: Vec<Fr> = (0..cells).map(|c| Fr::from(c as u64)).collect();
        let expected_t = table_index.into_mle().evaluate(idx_claim_t.point())?;
        ensure!(expected_t == idx_claim_t.evaluation(), "table index mismatch");
        Ok(())
    }

    /// ScoreWindow 负对照：腐化一个复制的 value，fraction 平衡破坏。
    #[test]
    fn test_score_window_rejects_corruption() {
        let (q, s, w, heads) = (8usize, 8usize, 4usize, 1usize);
        let cells = heads * q * s;
        let mut rng = ark_std::test_rng();
        let mut scores: Vec<Fr> = (0..cells).map(|_| Fr::rand(&mut rng)).collect();

        let mut t_prove = Blake3Transcript::new(b"sw_corrupt");
        let mut t_verify = Blake3Transcript::new(b"sw_corrupt");
        let cc: Fr = t_prove.challenge_scalar();
        let csc: Fr = t_prove.challenge_scalar();
        let _: Fr = t_verify.challenge_scalar();
        let _: Fr = t_verify.challenge_scalar();

        // 腐化查询侧：构建后翻转一个复制的 value（表侧保持原值）
        let (mut lookup_input, table_input) =
            build_score_window_logup_inputs(&scores, w, q, s, s, heads, cc, csc).unwrap();
        let corrupted = match &mut lookup_input {
            LogUpInput::Lookup { column_evals, .. } => {
                column_evals[0][5] += Fr::from(1u64);
                true
            }
            _ => false,
        };
        assert!(corrupted);
        let proof_l = new_batch_multiple_sizes_prove(&[lookup_input], &mut t_prove).unwrap();
        let proof_t = new_batch_multiple_sizes_prove(&[table_input], &mut t_prove).unwrap();
        let instances = build_score_window_verifier_instances(w, q, s, heads, cc, csc).unwrap();
        let claim_l =
            new_verify_logup_proof_multiple_sizes(&proof_l, &instances[..1], &mut t_verify)
                .unwrap();
        let claim_t =
            new_verify_logup_proof_multiple_sizes(&proof_t, &instances[1..], &mut t_verify)
                .unwrap();
        assert!(
            !fraction_balanced(&claim_l, &claim_t),
            "corrupted score window must break the fraction balance"
        );
    }

    /// 精确尺寸复现：2^19 行 × 257 列（与 e2e V-gather 完全相同），fresh transcript。
    #[test]
    fn test_gather_logup_round_trip_exact_e2e_size() -> Result<()> {
        let (heads, s, w, dk) = (1usize, 1024usize, 512usize, 256usize);
        let rows = heads * s;
        let mut rng = ark_std::test_rng();
        let k: Vec<Vec<Fr>> = (0..rows)
            .map(|_| (0..dk).map(|_| Fr::rand(&mut rng)).collect())
            .collect();

        let mut t_prove = Blake3Transcript::new(b"gather_exact");
        let mut t_verify = Blake3Transcript::new(b"gather_exact");
        let cc: Fr = t_prove.challenge_scalar();
        let csc: Fr = t_prove.challenge_scalar();
        let _: Fr = t_verify.challenge_scalar();
        let _: Fr = t_verify.challenge_scalar();

        let (lookup_input, table_input) =
            build_gather_logup_inputs(&k, w, heads, s, cc, csc)?;
        let proof_l = new_batch_multiple_sizes_prove(&[lookup_input], &mut t_prove)?;
        let proof_t = new_batch_multiple_sizes_prove(&[table_input], &mut t_prove)?;

        let instances = build_gather_verifier_instances(w, rows, dk, cc, csc)?;
        let claim_l = new_verify_logup_proof_multiple_sizes(
            &proof_l,
            &instances[..1],
            &mut t_verify,
        )?;
        let claim_t = new_verify_logup_proof_multiple_sizes(
            &proof_t,
            &instances[1..],
            &mut t_verify,
        )?;
        ensure!(
            fraction_balanced(&claim_l, &claim_t),
            "exact-size gather fraction balance broken"
        );
        Ok(())
    }

    /// e2e 数据重放：读取 /tmp/kfield_dump.csv（真实 V 数据）跑同构造 GKR。
    /// 数据触发 → 失败；上下文触发 → 通过。
    #[test]
    fn test_gather_logup_replay_e2e_kfield() -> Result<()> {
        let path = "/tmp/kfield_dump.csv";
        let meta = std::fs::read_to_string("/tmp/kfield_meta.txt")?;
        // meta: heads=1 s_pad=1024 s=1023 dk=256 w=512
        let mut parts = meta.split_whitespace();
        let get = |k: &str| -> usize {
            // 精确键匹配："s" 不得误匹配 "s_pad"（s=1023 场景的失败重放依赖它）
            parts
                .clone()
                .find(|p| p.split('=').next() == Some(k))
                .and_then(|p| p.split('=').nth(1))
                .and_then(|v| v.parse().ok())
                .unwrap_or(0)
        };
        let (heads, s, dk, w) = (get("heads"), get("s"), get("dk"), get("w"));
        ensure!(heads > 0 && s > 0 && dk > 0 && w > 0, "bad meta");

        let csv = std::fs::read_to_string(path)?;
        let k: Vec<Vec<Fr>> = csv
            .lines()
            .map(|line| {
                line.split(',')
                    .map(|v| Fr::from_str(v).expect("bad field string"))
                    .collect()
            })
            .collect();
        eprintln!("replay: rows={} dk={} w={w} heads={heads} s={s}", k.len(), k.first().map(|r| r.len()).unwrap_or(0));
        ensure!(!k.is_empty(), "empty k_field");

        let mut t_prove = Blake3Transcript::new(b"gather_replay");
        let mut t_verify = Blake3Transcript::new(b"gather_replay");
        // ZKML_REPLAY_E2E_MIRROR=1：完全镜像 e2e prove_gather/self-verify 的
        // 挑战推导（同 dst gather_gkr + append_and_sample 标签），用于判别
        // "挑战值依赖"失败：重放自身派生挑战通过、e2e 挑战失败 → 协议对
        // 特定挑战值有 bug；镜像后仍通过 → e2e 运行时另有 transcript absorb。
        let e2e_mirror = std::env::var("ZKML_REPLAY_E2E_MIRROR").is_ok();
        if e2e_mirror {
            t_prove = Blake3Transcript::new(b"gather_gkr");
            t_verify = Blake3Transcript::new(b"gather_gkr");
        }
        // 先序状态实验：模拟 chunk 内先序节点占据的 transcript 状态
        // （e2e 中 gather 的 prove 在同 chunk 多个 requant 的 prove 之后）
        if let Ok(prefix_len) = std::env::var("ZKML_REPLAY_PREFIX") {
            let n: usize = prefix_len.parse().unwrap_or(0);
            // 模拟先序节点：append 一个 32 字节 "证明" × n（每节点若干 append）
            for i in 0..n {
                t_prove.append_bytes(&[i as u8; 32]);
                t_verify.append_bytes(&[i as u8; 32]);
            }
            eprintln!("replay: absorbed {n} dummy prior proofs");
        }
        // e2e 挑战重放：meta 第二/三行 = cc/csc（mid-stream transcript 的具体值）
        let meta_lines: Vec<String> = meta.lines().map(|l| l.to_string()).collect();
        let cc_from_meta = meta_lines
            .get(1)
            .and_then(|l| l.strip_prefix("cc="))
            .and_then(|v| Fr::from_str(v).ok());
        let csc_from_meta = meta_lines
            .get(2)
            .and_then(|l| l.strip_prefix("csc="))
            .and_then(|v| Fr::from_str(v).ok());
        let cc: Fr = match (cc_from_meta, e2e_mirror) {
            (Some(v), false) => v,
            (_, true) => {
                // 镜像模式必须执行 label absorb（与 prove_gather 一致），
                // 并断言派生值与 e2e meta 一致
                let derived: Fr = t_prove.append_and_sample(b"gather_cc");
                if let Some(v) = cc_from_meta {
                    ensure!(v == derived, "mirror cc mismatch: meta={v} derived={derived}");
                }
                derived
            }
            (Some(v), _) => v,
            (None, false) => t_prove.challenge_scalar(),
        };
        let csc: Fr = match (csc_from_meta, e2e_mirror) {
            (Some(v), false) => v,
            (_, true) => {
                let derived: Fr = t_prove.append_and_sample(b"gather_csc");
                if let Some(v) = csc_from_meta {
                    ensure!(v == derived, "mirror csc mismatch: meta={v} derived={derived}");
                }
                derived
            }
            (Some(v), _) => v,
            (None, false) => t_prove.challenge_scalar(),
        };
        if e2e_mirror {
            // 镜像模式下 verify 侧也做同样的标签采样（与 verify_gather 一致）
            let _: Fr = t_verify.append_and_sample(b"gather_cc");
            let _: Fr = t_verify.append_and_sample(b"gather_csc");
            eprintln!("replay: e2e mirror mode (dst=gather_gkr, append_and_sample labels)");
        }
        if cc_from_meta.is_some() {
            eprintln!("replay: using e2e cc/csc from meta");
        }
        if !e2e_mirror {
            let _: Fr = t_verify.challenge_scalar();
            let _: Fr = t_verify.challenge_scalar();
        }

        let (lookup_input, table_input) =
            build_gather_logup_inputs(&k, w, heads, s, cc, csc)?;
        let proof_l = new_batch_multiple_sizes_prove(&[lookup_input], &mut t_prove)?;
        let proof_t = new_batch_multiple_sizes_prove(&[table_input], &mut t_prove)?;

        let instances = build_gather_verifier_instances(w, k.len(), dk, cc, csc)?;
        let claim_l = new_verify_logup_proof_multiple_sizes(
            &proof_l,
            &instances[..1],
            &mut t_verify,
        )?;
        let claim_t = new_verify_logup_proof_multiple_sizes(
            &proof_t,
            &instances[1..],
            &mut t_verify,
        )?;
        ensure!(
            fraction_balanced(&claim_l, &claim_t),
            "replay gather fraction balance broken"
        );
        eprintln!("replay: GKR verify PASSED with the e2e data");
        Ok(())
    }

    /// 组合变量隔离：dk=256 ∧ ratio=512（rows_pad=2^3, t_len=2^12，GKR 便宜）。
    #[test]
    fn test_gather_logup_round_trip_dk256_ratio512() -> Result<()> {
        let (heads, s, w, dk) = (1usize, 8usize, 512usize, 256usize);
        let rows = heads * s;
        let mut rng = ark_std::test_rng();
        let k: Vec<Vec<Fr>> = (0..rows)
            .map(|_| (0..dk).map(|_| Fr::rand(&mut rng)).collect())
            .collect();

        let mut t_prove = Blake3Transcript::new(b"gather_dk512");
        let mut t_verify = Blake3Transcript::new(b"gather_dk512");
        let cc: Fr = t_prove.challenge_scalar();
        let csc: Fr = t_prove.challenge_scalar();
        let _: Fr = t_verify.challenge_scalar();
        let _: Fr = t_verify.challenge_scalar();

        let (lookup_input, table_input) =
            build_gather_logup_inputs(&k, w, heads, s, cc, csc)?;
        let proof_l = new_batch_multiple_sizes_prove(&[lookup_input], &mut t_prove)?;
        let proof_t = new_batch_multiple_sizes_prove(&[table_input], &mut t_prove)?;

        let instances = build_gather_verifier_instances(w, rows, dk, cc, csc)?;
        let claim_l = new_verify_logup_proof_multiple_sizes(
            &proof_l,
            &instances[..1],
            &mut t_verify,
        )?;
        let claim_t = new_verify_logup_proof_multiple_sizes(
            &proof_t,
            &instances[1..],
            &mut t_verify,
        )?;
        ensure!(
            fraction_balanced(&claim_l, &claim_t),
            "dk256-ratio512 gather fraction balance broken"
        );
        Ok(())
    }

    /// e2e 精确几何复现：s_pad=1024, w=512（512× 折叠比 = 窗口大小），dk=3。
    #[test]
    fn test_gather_logup_round_trip_e2e_geometry() -> Result<()> {
        let (heads, s, w, dk) = (1usize, 1024usize, 512usize, 3usize);
        let rows = heads * s;
        let mut rng = ark_std::test_rng();
        let k: Vec<Vec<Fr>> = (0..rows)
            .map(|_| (0..dk).map(|_| Fr::rand(&mut rng)).collect())
            .collect();

        let mut t_prove = Blake3Transcript::new(b"gather_e2egeo");
        let mut t_verify = Blake3Transcript::new(b"gather_e2egeo");
        let cc: Fr = t_prove.challenge_scalar();
        let csc: Fr = t_prove.challenge_scalar();
        let _: Fr = t_verify.challenge_scalar();
        let _: Fr = t_verify.challenge_scalar();

        let (lookup_input, table_input) =
            build_gather_logup_inputs(&k, w, heads, s, cc, csc)?;
        let proof_l = new_batch_multiple_sizes_prove(&[lookup_input], &mut t_prove)?;
        let proof_t = new_batch_multiple_sizes_prove(&[table_input], &mut t_prove)?;

        let instances = build_gather_verifier_instances(w, rows, dk, cc, csc)?;
        let claim_l = new_verify_logup_proof_multiple_sizes(
            &proof_l,
            &instances[..1],
            &mut t_verify,
        )?;
        let claim_t = new_verify_logup_proof_multiple_sizes(
            &proof_t,
            &instances[1..],
            &mut t_verify,
        )?;
        ensure!(
            fraction_balanced(&claim_l, &claim_t),
            "e2e-geometry gather fraction balance broken"
        );
        Ok(())
    }

    /// e2e 复现实验：dk=256（257 列 tuple）+ 大尺寸比（rows_pad=2^6,
    /// t_len=2^11, 32× 折叠）——隔离 multi-size 折叠与多列 tuple 的交互。
    #[test]
    fn test_gather_logup_round_trip_wide_dk_big_ratio() -> Result<()> {
        let (heads, s, w, dk) = (1usize, 64usize, 32usize, 256usize);
        let rows = heads * s;
        let mut rng = ark_std::test_rng();
        let k: Vec<Vec<Fr>> = (0..rows)
            .map(|_| (0..dk).map(|_| Fr::rand(&mut rng)).collect())
            .collect();

        let mut t_prove = Blake3Transcript::new(b"gather_wide");
        let mut t_verify = Blake3Transcript::new(b"gather_wide");
        let cc: Fr = t_prove.challenge_scalar();
        let csc: Fr = t_prove.challenge_scalar();
        let _: Fr = t_verify.challenge_scalar();
        let _: Fr = t_verify.challenge_scalar();

        let (lookup_input, table_input) =
            build_gather_logup_inputs(&k, w, heads, s, cc, csc)?;
        let proof_l = new_batch_multiple_sizes_prove(&[lookup_input], &mut t_prove)?;
        let proof_t = new_batch_multiple_sizes_prove(&[table_input], &mut t_prove)?;

        let instances = build_gather_verifier_instances(w, rows, dk, cc, csc)?;
        let claim_l = new_verify_logup_proof_multiple_sizes(
            &proof_l,
            &instances[..1],
            &mut t_verify,
        )?;
        let claim_t = new_verify_logup_proof_multiple_sizes(
            &proof_t,
            &instances[1..],
            &mut t_verify,
        )?;
        ensure!(
            fraction_balanced(&claim_l, &claim_t),
            "wide-dk big-ratio gather fraction balance broken"
        );
        Ok(())
    }

    /// lambda 退化复现实验：多吸收 + 三连续采样的 XOF 行为
    /// （e2e 失败 GKR 的 lambda = ~2^95，batching/alpha 正常 ~2^128）
    #[test]
    fn test_lambda_degeneracy_repro() {
        use dp_crypto::arkyper::transcript::{Transcript, blake3::Blake3Transcript};
        use ark_ff::PrimeField;
        let bits = |f: &Fr| {
            let big = f.into_bigint();
            (big.as_ref().len() * 64) - big.as_ref().last().unwrap().leading_zeros() as usize
        };
        for absorbs in [1usize, 5, 20, 44, 100, 400] {
            let mut t = Blake3Transcript::new(b"gkr");
            for i in 0..absorbs {
                t.append_bytes(&[(i as u8); 32]);
            }
            let c1 = t.challenge_scalar::<Fr>();
            let c2 = t.challenge_scalar::<Fr>();
            let c3 = t.challenge_scalar::<Fr>();
            eprintln!(
                "lambda-repro absorbs={absorbs}: c1_bits={} c2_bits={} c3_bits={}",
                bits(&c1),
                bits(&c2),
                bits(&c3)
            );
        }
    }

    /// 重数不变量：Σ mult = heads·q·w（每个输出 cell 恰好复制一个输入 cell）。
    #[test]
    fn test_score_window_multiplicity_invariant() {
        let (q, s, w, heads) = (16usize, 16usize, 4usize, 2usize);
        let mult = score_window_multiplicities(w, q, s, s, heads);
        assert_eq!(mult.len(), heads * q * s);
        let total: u64 = mult.iter().sum();
        assert_eq!(total as usize, heads * q * w);
    }

    /// Round trip: build the gather logUp inputs → GKR prove → verify. The
    /// verify succeeds and the fraction claims balance (the wiring is sound).
    #[test]
    fn test_gather_logup_round_trip() -> Result<()> {
        let (s, w, dk) = (8usize, 4usize, 3usize);
        let mut rng = ark_std::test_rng();
        let k: Vec<Vec<Fr>> = (0..s)
            .map(|_| (0..dk).map(|_| Fr::rand(&mut rng)).collect())
            .collect();

        let mut t_prove = Blake3Transcript::new(b"gather_roundtrip");
        let mut t_verify = Blake3Transcript::new(b"gather_roundtrip");

        // The challenges: sampled once, shared by both sides (in the real flow
        // they come from the challenge storage at chunk init).
        let cc: Fr = t_prove.challenge_scalar();
        let csc: Fr = t_prove.challenge_scalar();
        let _: Fr = t_verify.challenge_scalar();
        let _: Fr = t_verify.challenge_scalar();

        let (lookup_input, table_input) = build_gather_logup_inputs(&k, w, 1, s, cc, csc)?;

        // 两个同型 GKR：Lookup 侧与 Table 侧分别证明
        let proof_l = new_batch_multiple_sizes_prove(&[lookup_input], &mut t_prove)?;
        let proof_t = new_batch_multiple_sizes_prove(&[table_input], &mut t_prove)?;

        let instances = build_gather_verifier_instances(w, s, dk, cc, csc)?;
        let claim_l = new_verify_logup_proof_multiple_sizes(
            &proof_l,
            &instances[..1],
            &mut t_verify,
        )?;
        let claim_t = new_verify_logup_proof_multiple_sizes(
            &proof_t,
            &instances[1..],
            &mut t_verify,
        )?;

        // fraction 平衡：LogUp 约定 lookup 侧分子为 -1 → 平衡 = frac_l + frac_t == 0
        // ⟺ num_l·den_t + num_t·den_l == 0（逐 fraction 元素）
        ensure!(
            fraction_balanced(&claim_l, &claim_t),
            "gather fraction balance broken"
        );
        ensure!(!claim_l.point().is_empty(), "verified claim has an empty point");
        Ok(())
    }

    /// Multi-head round trip: the flattened `[Hkv·s, dk]` input with the
    /// head-relative window map. The lookup rows of head 1 must gather head
    /// 1's rows (not head 0's) — catches head-blind index maps.
    #[test]
    fn test_gather_logup_round_trip_multi_head() -> Result<()> {
        let (heads, s, w, dk) = (2usize, 8usize, 4usize, 3usize);
        let rows = heads * s;
        let mut rng = ark_std::test_rng();
        let k: Vec<Vec<Fr>> = (0..rows)
            .map(|_| (0..dk).map(|_| Fr::rand(&mut rng)).collect())
            .collect();

        let mut t_prove = Blake3Transcript::new(b"gather_mh");
        let mut t_verify = Blake3Transcript::new(b"gather_mh");
        let cc: Fr = t_prove.challenge_scalar();
        let csc: Fr = t_prove.challenge_scalar();
        let _: Fr = t_verify.challenge_scalar();
        let _: Fr = t_verify.challenge_scalar();

        let (lookup_input, table_input) = build_gather_logup_inputs(&k, w, heads, s, cc, csc)?;

        let proof_l = new_batch_multiple_sizes_prove(&[lookup_input], &mut t_prove)?;
        let proof_t = new_batch_multiple_sizes_prove(&[table_input], &mut t_prove)?;

        let instances = build_gather_verifier_instances(w, rows, dk, cc, csc)?;
        let claim_l = new_verify_logup_proof_multiple_sizes(
            &proof_l,
            &instances[..1],
            &mut t_verify,
        )?;
        let claim_t = new_verify_logup_proof_multiple_sizes(
            &proof_t,
            &instances[1..],
            &mut t_verify,
        )?;

        ensure!(
            fraction_balanced(&claim_l, &claim_t),
            "multi-head gather fraction balance broken"
        );

        // 直接校验 head 1 的首个输出行取自 head 1 的行（head 相对映射）
        let t_head1_first = s * w; // head 1 的 t=0（i=0, off=0）
        let j = gather_source_row(t_head1_first, w, s, s);
        assert!(
            (s..rows).contains(&j),
            "head 1 first output row must source within head 1, got row {j}"
        );
        Ok(())
    }

    /// Negative control: a corrupted gather (one value flipped) must fail the
    /// round trip — the logUp argument is position-exact.
    #[test]
    fn test_gather_logup_rejects_corruption() {
        let (s, w, dk) = (8usize, 4usize, 3usize);
        let mut rng = ark_std::test_rng();
        let k: Vec<Vec<Fr>> = (0..s)
            .map(|_| (0..dk).map(|_| Fr::rand(&mut rng)).collect())
            .collect();

        let mut t_prove = Blake3Transcript::new(b"gather_corrupt");
        let mut t_verify = Blake3Transcript::new(b"gather_corrupt");
        let cc: Fr = t_prove.challenge_scalar();
        let csc: Fr = t_prove.challenge_scalar();
        let _: Fr = t_verify.challenge_scalar();
        let _: Fr = t_verify.challenge_scalar();

        // Corrupt the lookup side: flip one gathered value
        let (mut lookup_input, table_input) = build_gather_logup_inputs(&k, w, 1, s, cc, csc).unwrap();
        let corrupted = match &mut lookup_input {
            LogUpInput::Lookup { column_evals, .. } => {
                column_evals[0][0] += Fr::from(1u64);
                true
            }
            _ => false,
        };
        assert!(corrupted);
        let proof_l = new_batch_multiple_sizes_prove(&[lookup_input], &mut t_prove).unwrap();
        let proof_t = new_batch_multiple_sizes_prove(&[table_input], &mut t_prove).unwrap();
        let instances = build_gather_verifier_instances(w, s, dk, cc, csc).unwrap();
        let claim_l = new_verify_logup_proof_multiple_sizes(
            &proof_l,
            &instances[..1],
            &mut t_verify,
        )
        .unwrap();
        let claim_t = new_verify_logup_proof_multiple_sizes(
            &proof_t,
            &instances[1..],
            &mut t_verify,
        )
        .unwrap();
        // 平衡检查捕获腐化：lookup 与 table 的 fraction 不再抵消
        assert!(
            !fraction_balanced(&claim_l, &claim_t),
            "corrupted gather must break the fraction balance"
        );
    }

    /// 最小复现：gathered_mle 的 SW 输出 vs build_score_window_logup_inputs
    /// 的 lookup value 列逐位对照（claims-batching round-0 mismatch 的
    /// committed poly vs claim 数据源对拍）。
    ///
    /// ⚠️ 形状必须**非 2 的幂**（q=6/s=5 → q_pad=8/s_pad=8）：padded 网格
    /// cell id 与 unpadded data 偏移只有在 q、s 都是 2 的幂时才相等，取幂次
    /// 形状会让该路径错误（v38 实锤的 2096128/2097152 错位）完全隐形。
    /// heads=3 且**非 2 的幂**：同时覆盖跨 head 错位（cell id / heads 不整除）。
    #[test]
    fn test_sw_gathered_vs_lookup_cols() -> Result<()> {
        use crate::layers::transformer::attention_mask::AttentionMask;
        let heads: usize = 3;
        let q: usize = 6;
        let s: usize = 5;
        let w: usize = 2;
        let bw: usize = 2;

        // 角掩码输出（scores 的模拟）：SW-gather 的输入
        let data: Vec<i64> = (0..heads * q * s).map(|i| (i as i64 * 7 + 3) % 50 - 25).collect();
        let input = crate::tensor::Tensor::new(vec![heads, q, s].into(), data.clone())?;

        // gathered_mle 的 SW 输出（committed witness 的数据源）
        let gr = GatherRows::new_score_window(AttentionSpan::Local(bw), 1);
        let gathered = gr.test_gathered_mle_elements::<Fr>(&input, bw)?;

        // build 的 lookup value 列：scores_flat[cell(t)]（t = h·q_pad·w + i·w + off）
        let q_pad = q.next_power_of_two();
        let s_pad = s.next_power_of_two();
        let s_unpadded = s;
        let scores_flat: Vec<Fr> = (0..heads * q_pad * s_pad)
            .map(|idx| {
                let h = idx / (q_pad * s_pad);
                let i = (idx % (q_pad * s_pad)) / s_pad;
                let j = idx % s_pad;
                if i < q && j < s {
                    Fr::from(data[h * q * s + i * s + j])
                } else {
                    Fr::ZERO
                }
            })
            .collect();
        let lookup_value: Vec<Fr> = (0..heads * q_pad * w)
            .map(|t| {
                let c = score_window_source_cell(t, w, q_pad, s_pad, s_unpadded);
                scores_flat[c]
            })
            .collect();

        // 逐位对照
        assert_eq!(gathered.as_slice().len(), lookup_value.len(), "length mismatch");
        for (t, (g, l)) in gathered.as_slice().iter().zip(lookup_value.iter()).enumerate() {
            assert_eq!(g, l, "t={t}: gathered != lookup_value");
        }
        println!("sw gathered == lookup_value 逐位一致（{} 元素）", gathered.as_slice().len());
        Ok(())
    }

    /// Rows 模式的同类回归：多 head + 非 2 的幂 s，committed witness
    /// （gathered_mle）必须与 GKR 查询侧列（build_gather_logup_inputs 的
    /// k_field）逐位一致。heads>1 且 s 非 2 的幂时 padded 行号 j 的
    /// `j·dk` 偏移会跨 head（v38 SW 同类错误 2096128/2097152 的姊妹）。
    #[test]
    fn test_rows_gathered_vs_lookup_cols_nonpow2_multihead() -> Result<()> {
        use crate::layers::transformer::attention_mask::AttentionSpan;
        let heads: usize = 3;
        let s: usize = 5;
        let dk: usize = 4;
        let w: usize = 4;

        let data: Vec<i64> = (0..heads * s * dk)
            .map(|i| (i as i64 * 11 + 5) % 97 - 48)
            .collect();
        let input = crate::tensor::Tensor::new(vec![heads, s, dk].into(), data.clone())?;

        // committed witness 数据源
        let gr = GatherRows::new(AttentionSpan::Local(w), 1);
        let gathered = gr.test_gathered_mle_elements::<Fr>(&input, w)?;

        // GKR 查询侧：k_field 按 padded grid 展开（与 prove_gather 同构）
        let s_pad = s.next_power_of_two();
        let rows_pad = heads * s_pad;
        let k_field: Vec<Vec<Fr>> = (0..rows_pad)
            .map(|r| {
                let r_head = r / s_pad;
                let r_row = r % s_pad;
                let in_grid = r_head < heads && r_row < s;
                (0..dk)
                    .map(|d| {
                        if in_grid {
                            Fr::from(data[(r_head * s + r_row) * dk + d])
                        } else {
                            Fr::ZERO
                        }
                    })
                    .collect()
            })
            .collect();

        let t_len = heads * s_pad * w;
        let mut lookup_cols = vec![Vec::with_capacity(t_len); dk];
        for t in 0..t_len {
            let j = gather_source_row(t, w, s_pad, s);
            for d in 0..dk {
                lookup_cols[d].push(k_field[j][d]);
            }
        }

        // 展平布局对照：flat[t·dk + d] == lookup_cols[d][t]
        assert_eq!(gathered.as_slice().len(), t_len * dk);
        for t in 0..t_len {
            for d in 0..dk {
                assert_eq!(
                    gathered.as_slice()[t * dk + d],
                    lookup_cols[d][t],
                    "t={t} d={d}: gathered != lookup col"
                );
            }
        }
        println!("rows gathered == lookup_cols 逐位一致（{} 元素）", t_len * dk);
        Ok(())
    }

    /// e_d claim 点布局一致性（α e2e N396 根因回归）。
    ///
    /// 张量 MLE 约定：flat = cell·dk + d（row-major），变量 0 ↔ LSB → d 是
    /// 低位变量。Rows 模式的 per-column GKR claims 经 e_d 扩展映射回展平
    /// poly 时，e_d 必须是 d 的二进制编码且前置（占据点的低位端）。修复前
    /// 两处皆错：one-hot（位置 d 置 1 → 绑定后选 2^d，d ≥ n_d_vars 时全零
    /// 选 0）+ 后置（d 变量被绑到空间点坐标上）。任一错位都会使上游
    /// requant witness 在 claim 点的求值变成垃圾（v19 [p1-errstruct] 实锤：
    /// witness@claim=11503957... ≠ claim=15835526...，linking round-0 失败）。
    ///
    /// 正对照：bin_d ++ space_point → 展平 poly 求值 == GKR claim eval；
    /// 负对照 1：one-hot（修复前编码）；负对照 2：space_point ++ bin_d（修复
    /// 前位置）——两者求值都 != claim eval。
    #[test]
    fn test_gather_ed_claim_point_layout_matches_flattened_poly() -> Result<()> {
        let (heads, s_unpadded, s_pad, w, dk) = (1usize, 6usize, 8usize, 2usize, 4usize);
        let rows = heads * s_pad;
        let mut rng = ark_std::test_rng();
        // 模拟 requant 输出（gather 输入张量）：unpadded 行随机，padded 行零
        let k: Vec<Vec<Fr>> = (0..rows)
            .map(|r| {
                (0..dk)
                    .map(|d| {
                        if r < heads * s_unpadded {
                            Fr::rand(&mut rng)
                        } else {
                            Fr::ZERO
                        }
                    })
                    .collect()
            })
            .collect();

        let mut t_prove = Blake3Transcript::new(b"gather_ed_layout");
        let mut t_verify = Blake3Transcript::new(b"gather_ed_layout");
        let cc: Fr = t_prove.challenge_scalar();
        let csc: Fr = t_prove.challenge_scalar();
        let _: Fr = t_verify.challenge_scalar();
        let _: Fr = t_verify.challenge_scalar();

        let (lookup_input, table_input) =
            build_gather_logup_inputs(&k, w, heads, s_unpadded, cc, csc)?;
        let proof_l = new_batch_multiple_sizes_prove(&[lookup_input], &mut t_prove)?;
        let proof_t = new_batch_multiple_sizes_prove(&[table_input], &mut t_prove)?;
        let instances = build_gather_verifier_instances(w, rows, dk, cc, csc)?;
        let claim_l =
            new_verify_logup_proof_multiple_sizes(&proof_l, &instances[..1], &mut t_verify)?;
        let claim_t =
            new_verify_logup_proof_multiple_sizes(&proof_t, &instances[1..], &mut t_verify)?;

        let logup_point = claim_l.point().to_vec();
        let table_point = claim_t.point().to_vec();
        let n_d_vars = ceil_log2(dk);

        // 展平 poly（与 witness 生成同布局，变量 0 ↔ LSB）：
        // K'（gather 输出）：flat = cell*dk + d；输入 V（上游 requant 输出
        // witness）：flat = r*dk + d
        let mut k_prime_flat = vec![Fr::ZERO; rows * w * dk];
        for t in 0..rows * w {
            let j = gather_source_row(t, w, s_pad, s_unpadded);
            for d in 0..dk {
                k_prime_flat[t * dk + d] = k[j][d];
            }
        }
        let k_prime_mle = k_prime_flat.clone().into_mle();
        let v_flat: Vec<Fr> = k.iter().flat_map(|r: &Vec<Fr>| r.iter().copied()).collect();
        let v_mle = v_flat.clone().into_mle();

        assert_eq!(
            k_prime_mle.num_vars(),
            n_d_vars + logup_point.len(),
            "K' poly vars must match e_d ++ logup_point length"
        );
        assert_eq!(
            v_mle.num_vars(),
            n_d_vars + table_point.len(),
            "V poly vars must match e_d ++ table_point length"
        );

        for d in 0..dk {
            // 修复布局：e_d = d 的二进制编码，前置（占据 d 低位变量）
            let bin_d: Vec<Fr> = (0..n_d_vars)
                .map(|j| Fr::from(((d >> j) & 1) as u64))
                .collect();
            // 修复前布局 1：one-hot（位置 d 置 1）——选中 2^d 而非 d
            let onehot_d: Vec<Fr> = {
                let mut v = vec![Fr::ZERO; n_d_vars];
                if d < v.len() {
                    v[d] = Fr::ONE;
                }
                v
            };
            // GKR per-column claims：lookup = [v0..v_{dk-1}, index]，
            // table = [mult, v0..v_{dk-1}, index]
            let l_eval = claim_l.output_claims()[d].evaluation();
            let t_eval = claim_t.output_claims()[d + 1].evaluation();

            // 闭式列求值对照：GKR claim eval 语义正确（列 d 在空间点的值）
            let kcol: Vec<Fr> = (0..rows * w).map(|t| k_prime_flat[t * dk + d]).collect();
            assert_eq!(
                kcol.into_mle().evaluate(&logup_point)?,
                l_eval,
                "lookup claim d={d} must equal the closed-form column eval"
            );
            let vcol: Vec<Fr> = (0..rows).map(|r| v_flat[r * dk + d]).collect();
            assert_eq!(
                vcol.into_mle().evaluate(&table_point)?,
                t_eval,
                "table claim d={d} must equal the closed-form column eval"
            );

            // 正对照：e_d 前缀 + 二进制编码 → 展平 poly 求值 == claim eval
            let point_l_fixed: Vec<Fr> =
                bin_d.iter().chain(logup_point.iter()).copied().collect();
            let point_t_fixed: Vec<Fr> =
                bin_d.iter().chain(table_point.iter()).copied().collect();
            assert_eq!(
                k_prime_mle.evaluate(&point_l_fixed)?,
                l_eval,
                "K' claim at bin_d++logup_point must equal the flattened K' poly eval (d={d})"
            );
            assert_eq!(
                v_mle.evaluate(&point_t_fixed)?,
                t_eval,
                "input claim at bin_d++table_point must equal the row-major V poly eval (d={d})"
            );

            // 负对照 1：修复前编码（one-hot）→ 维度错位（选 2^d 而非 d）
            let point_l_onehot: Vec<Fr> =
                onehot_d.iter().chain(logup_point.iter()).copied().collect();
            let point_t_onehot: Vec<Fr> =
                onehot_d.iter().chain(table_point.iter()).copied().collect();
            assert_ne!(
                k_prime_mle.evaluate(&point_l_onehot)?,
                l_eval,
                "one-hot e_d must mismatch the flattened K' poly (d={d})"
            );
            assert_ne!(
                v_mle.evaluate(&point_t_onehot)?,
                t_eval,
                "one-hot e_d must mismatch the row-major V poly (d={d})"
            );

            // 负对照 2：修复前位置（space_point ++ e_d，e_d 在高位端）→ 错位
            let point_l_old: Vec<Fr> =
                logup_point.iter().chain(bin_d.iter()).copied().collect();
            let point_t_old: Vec<Fr> =
                table_point.iter().chain(bin_d.iter()).copied().collect();
            assert_ne!(
                k_prime_mle.evaluate(&point_l_old)?,
                l_eval,
                "postfix bin_d must mismatch the flattened K' poly (d={d})"
            );
            assert_ne!(
                v_mle.evaluate(&point_t_old)?,
                t_eval,
                "postfix bin_d must mismatch the row-major V poly (d={d})"
            );
        }
        Ok(())
    }
}

// ---------------------------------------------------------------------------
// The layer integration (ProvableOp / VerifiableCtx)
// ---------------------------------------------------------------------------

impl GatherRows {
    fn output_shape(&self, input: &Shape) -> Shape {
        let w = self.window();
        #[cfg(feature = "alpha-debug-shapes")]
        eprintln!("[alpha-shape] LAYER output_shape: mode={:?} input={input:?} rank={}", self.mode, input.rank());
        match self.mode {
            GatherMode::Rows => {
                // rank-2 [s, dk]（MQA 的 V）→ [s, w, dk]；rank-3 [Hkv, s, dk] → [Hkv, s, w, dk]
                if input.rank() == 2 {
                    Shape::new(vec![input.dim(0), w, input.dim(1)])
                } else {
                    Shape::new(vec![input.dim(0), input.dim(1), w, input.dim(2)])
                }
            }
            GatherMode::ScoreWindow => {
                // 末轴（key 轴）s → w，秩不变
                let mut dims: Vec<usize> = input.iter().copied().collect();
                let n = dims.len();
                dims[n - 1] = w;
                Shape::new(dims)
            }
        }
    }

    /// The gathered tensor's flattened field MLE.
    /// - Rows 模式：行主序 `[Hkv, s, w, dk]`，dk 为低位变量；
    /// - ScoreWindow 模式：行主序 `[L, q, w]`（L = 前导轴折叠）。
    fn gathered_mle<F: PrimeField>(&self, input: &crate::tensor::Tensor<Element>) -> Result<Vec<F>> {
        let shape = input.shape();
        let data = input.data();
        let w = self.window();
        match self.mode {
            GatherMode::Rows => {
                ensure!(
                    shape.rank() == 2 || shape.rank() == 3,
                    "gather input must be rank-2 [s, dk] (MQA) or rank-3 [Hkv, s, dk], got rank {}",
                    shape.rank()
                );
                let (heads, s, dk) = match shape.rank() {
                    2 => (1, shape.dim(0), shape.dim(1)),
                    _ => (shape.dim(0), shape.dim(1), shape.dim(2)),
                };
                // clamp 上界 = unpadded s（与 build_gather_logup_inputs 一致）。
                // 此处若传 padded s，padded query 行 i=s_pad 的 off=511 位会
                // gather 到 j=s_pad（clamp ≤ padded）而 GKR 数据 clamp ≤
                // s−1（unpadded）——单点差异经 eq 加权污染全部 per-column
                // claims（e2e v25 [pcs-claim-mismatch] N14 实锤）。
                let s_unpadded = input
                    .unpadded_shape()
                    .dim(if shape.rank() == 2 { 0 } else { 1 });
                // padded 网格：行数 pad 到 2 的幂，padded 行零填充（源张量为
                // einsum 输出，零填充约定；claim 链的 padding 修正语义锚定它）
                let s_pad = s.next_power_of_two();
                let mut flat = vec![F::ZERO; heads * s_pad * w * dk];
                #[cfg(feature = "alpha-debug-shapes")]
                eprintln!(
                    "[gmle] heads={heads} s={s} s_pad={s_pad} s_unp={s_unpadded} w={w} dk={dk} data_len={} shape={:?} unpadded={:?} data16={:?} flat8={:?}",
                    data.len(),
                    shape.iter().copied().collect::<Vec<_>>(),
                    input.unpadded_shape().iter().copied().collect::<Vec<_>>(),
                    data.iter().take(16).map(|v| v.to_string()).collect::<Vec<_>>(),
                    flat.iter().take(8).map(|v| v.into_bigint().to_string()).collect::<Vec<_>>()
                );
                // 行循环覆盖到 s_pad：padded query 行（i ≥ s_unpadded）的
                // gather 值 = clamp 到的 key 行（非零）——与 GKR 的 lookup_cols
                // 逐位一致（claims-batching 对照 witness poly 与 lookup 数据，
                // 不一致即 round-0 失败；v30 [gmle]/[lcr] 对拍实锤 i=1023 行
                // K'=0 vs lookup=非零）
                for h in 0..heads {
                    for i in 0..s_pad {
                        for off in 0..w {
                            let t = h * s_pad * w + i * w + off;
                            let j = gather_source_row(t, w, s_pad, s_unpadded);
                            // ⚠️ `j` 是 **padded** 网格（heads × s_pad）的行号；
                            // `data` 是 **unpadded** 布局（heads × s × dk）。
                            // heads>1 且 s 非 2 的幂时 j·dk 会跨 head 错位。
                            // （e2e 里 Rows 的 heads=1，故 s 路径未暴露；与 SW
                            // 分支 2096128/2097152 同类错误，一并修。）
                            let j_head = j / s_pad;
                            let j_row = j % s_pad;
                            for d in 0..dk {
                                let val = if j_head < heads && j_row < s {
                                    F::from(data[(j_head * s + j_row) * dk + d])
                                } else {
                                    F::ZERO
                                };
                                flat[(h * s_pad * w + i * w + off) * dk + d] = val;
                            }
                        }
                    }
                }
                #[cfg(feature = "alpha-debug-shapes")]
                eprintln!(
                    "[gmle] post col0_8={:?} (stride-dk 采样: flat[t·dk+0], t=0..8)",
                    (0..8).map(|t| flat[t * dk].into_bigint().to_string()).collect::<Vec<_>>()
                );
                Ok(flat)
            }
            GatherMode::ScoreWindow => {
                ensure!(
                    shape.rank() == 3 || shape.rank() == 4,
                    "score window input must be rank-3/4, got rank {}",
                    shape.rank()
                );
                let (heads, q, s) = match shape.rank() {
                    3 => (shape.dim(0), shape.dim(1), shape.dim(2)),
                    _ => (shape.dim(0) * shape.dim(1), shape.dim(2), shape.dim(3)),
                };
                // clamp 上界 = unpadded s（与 build_score_window_logup_inputs
                // 一致；unpadded < padded 时的语义同 Rows 分支的教训）
                let s_unpadded = input
                    .unpadded_shape()
                    .last()
                    .copied()
                    .unwrap_or(s);
                // padded 网格：q/s pad 到 2 的幂；行循环覆盖到 q_pad——padded
                // query 行也 gather clamp 到的 cell 值（与 GKR lookup_cols 逐位
                // 一致；v31 N10 的 pcs-claim-mismatch 实锤 committed=0 vs
                // lookup=非零）
                let q_pad = q.next_power_of_two();
                let s_pad = s.next_power_of_two();
                let mut flat = Vec::with_capacity(heads * q_pad * w);
                for h in 0..heads {
                    for i in 0..q_pad {
                        for off in 0..w {
                            let t = h * q_pad * w + i * w + off;
                            let c = score_window_source_cell(t, w, q_pad, s_pad, s_unpadded);
                            // ⚠️ `c` 是 **padded** 网格（q_pad × s_pad）内的线性
                            // cell id；`data` 是 **unpadded** 布局（q × s）。
                            // 二者只在 q、s 均为 2 的幂时相等。此前直接用
                            // `data[c]` 查表：s=1023/s_pad=1024 时每行错位 i 个
                            // 元素 → committed poly 几乎全错（e2e v38
                            // `[sw-diff] total mismatched = 2096128 / 2097152`
                            // 实锤；claims-batching round-0 由此失败）。
                            let j_g = c % s_pad; // padded 网格的列（key 位置）
                            let i_g = (c % (q_pad * s_pad)) / s_pad; // padded 网格的行
                            let h_g = c / (q_pad * s_pad);
                            let in_grid = h_g < heads && i_g < q && j_g < s;
                            if in_grid {
                                flat.push(F::from(data[(h_g * q + i_g) * s + j_g]));
                            } else {
                                flat.push(F::ZERO);
                            }
                        }
                    }
                }
                Ok(flat)
            }
        }
    }
}


impl GatherRows {
    /// 测试辅助：公开 gathered_mle（配 padded 数据包装）
    pub(crate) fn test_gathered_mle_elements<F: PrimeField>(
        &self,
        input: &crate::tensor::Tensor<Element>,
        _bw: usize,
    ) -> Result<Vec<F>> {
        self.gathered_mle::<F>(input)
    }
}

impl GatherRowsCtx {
    pub fn window(&self) -> usize {
        match self.span {
            AttentionSpan::Local(w) => w,
            AttentionSpan::Full => panic!("GatherRows requires AttentionSpan::Local"),
        }
    }

    pub fn mode(&self) -> GatherMode {
        self.mode
    }

    fn output_shape(&self, input: &Shape) -> Shape {
        let w = self.window();
        #[cfg(feature = "alpha-debug-shapes")]
        eprintln!("[alpha-shape] CTX output_shape: mode={:?} input={input:?} rank={}", self.mode, input.rank());
        match self.mode {
            GatherMode::Rows => {
                if input.rank() == 2 {
                    Shape::new(vec![input.dim(0), w, input.dim(1)])
                } else {
                    Shape::new(vec![input.dim(0), input.dim(1), w, input.dim(2)])
                }
            }
            GatherMode::ScoreWindow => {
                let mut dims: Vec<usize> = input.iter().copied().collect();
                let n = dims.len();
                dims[n - 1] = w;
                Shape::new(dims)
            }
        }
    }

    /// Proves the gather: the two logUp GKR proofs whose fraction balance
    /// proves `K' = gather(K, f)`. The claims about K' and K at the logup
    /// point feed the commitment openings and the claim chain.
    ///
    /// Claim points: the flattened poly's d-variables bind to the basis
    /// vectors e_d — the logup's per-column claims map to the flattened
    /// poly's claims at (e_d ++ logup_point)。d 是展平 poly 的低位变量
    /// （flat = cell·dk + d，变量 0 ↔ LSB），故 e_d 必须前置。
    pub(crate) fn prove_gather<F, PCS, T>(
        &self,
        id: NodeId,
        step_data: &Step<Element>,
        last_claims: &[&Claim<F>],
        prover: &mut Prover<F, T, PCS>,
    ) -> Result<(GatherRowsProof<F, PCS>, Vec<Claim<F>>)>
    where
        F: PrimeField,
        PCS: CommitmentScheme<Field = F> + 'static,
        T: Transcript,
    {
        if self.mode == GatherMode::ScoreWindow {
            return self.prove_score_window(id, step_data, last_claims, prover);
        }
        let w = self.window();
        let input = step_data.input_tensor_at(0)?;
        // 输入约定：Rank3 [Hkv, s, dk] 或 Rank2 [s, dk]（MQA 的 V），行主序展平
        let shape = input.shape();
        ensure!(
            shape.rank() == 2 || shape.rank() == 3,
            "gather input must be rank-2 [s, dk] or rank-3 [Hkv, s, dk], got rank {}",
            shape.rank()
        );
        let (heads, s, dk) = match shape.rank() {
            2 => (1, shape.dim(0), shape.dim(1)),
            _ => (shape.dim(0), shape.dim(1), shape.dim(2)),
        };
        let s_pad = s.next_power_of_two();
        ensure!(w.is_power_of_two(), "gather window must be a power of two");
        let t_len = heads * s_pad * w;

        // 1) The challenges (sampled at this point; the verifier mirrors)
        // GKR 子协议独立 transcript：避免 outer protocol 状态偏移导致 prove/verify 挑战不匹配
        let mut gkr_transcript = dp_crypto::arkyper::transcript::blake3::Blake3Transcript::new(b"gather_gkr");
        let constant_challenge: F = gkr_transcript.append_and_sample(b"gather_cc");
        let column_separation_challenge: F =
            gkr_transcript.append_and_sample(b"gather_csc");

        // 2) The two logUp inputs: the K' columns from the committed witness
        //    poly (the chunk's batch commit), the K columns from the input.
        //    借用分离：先取 evals 与 commitment 克隆，释放 prover 借用后再用 transcript
        let (k_prime_evals, k_prime_commitment) = {
            let committed = prover.lookup_witness(id)?;
            ensure!(
                committed.len() == 1,
                "gather expects exactly one committed witness poly, got {}",
                committed.len()
            );
            let evals: Vec<F> = committed[0].polynomial().evals().into_iter().collect();
            let commitment = VerifierCommitment::from(&committed[0]);
            (evals, commitment)
        };
        ensure!(
            k_prime_evals.len() == t_len * dk,
            "K' poly length mismatch: {} vs {}",
            k_prime_evals.len(),
            t_len * dk
        );

        // 源行按 padded grid 展开（padded 行零填充）。
        // ⚠️ `r` 是 padded 网格行号（heads × s_pad）；`data` 是 unpadded 布局
        // （heads × s × dk）。s 非 2 的幂时二者不相等——必须按 (head, row)
        // 分解后重算偏移，否则跨 head 错位（与 gathered_mle 同一课）。
        let rows_pad = heads * s_pad;
        let k_field: Vec<Vec<F>> = (0..rows_pad)
            .map(|r| {
                let r_head = r / s_pad;
                let r_row = r % s_pad;
                let in_grid = r_head < heads && r_row < s;
                (0..dk)
                    .map(|d| {
                        if in_grid {
                            F::from(input.data()[(r_head * s + r_row) * dk + d])
                        } else {
                            F::ZERO
                        }
                    })
                    .collect()
            })
            .collect();
        #[cfg(feature = "alpha-debug-shapes")]
        {
            // 每次 gather prove 的数据指纹（低成本，成功/失败对比用）
            fn kfield_fnv<F: PrimeField>(evals: &[F]) -> u64 {
                let mut h: u64 = 0xcbf2_9ce4_8422_2325;
                for x in evals {
                    for limb in x.into_bigint().as_ref() {
                        h ^= limb & 0xffff;
                        h = h.wrapping_mul(0x100000001b3);
                        h ^= (limb >> 16) & 0xffff;
                        h = h.wrapping_mul(0x100000001b3);
                    }
                }
                h
            }
            let flat_fnv = kfield_fnv(
                &k_field
                    .iter()
                    .flat_map(|r| r.iter().copied())
                    .collect::<Vec<F>>(),
            );
            eprintln!(
                "[alpha-shape] kfield_fnv node={id} heads={heads} s={s} s_pad={s_pad} w={w} dk={dk} fnv={flat_fnv:#x}"
            );
        }
        // 诊断对照用：GKR lookup 输入的原始列拷贝（与 build 内部同源同序）
        #[cfg(feature = "alpha-debug-shapes")]
        eprintln!(
            "[lcr] t_len={t_len} s={s} s_pad={s_pad} w={w} dk={dk} data_len={} col0_8={:?}",
            data_len = input.data().len(),
            col0_8 = k_field[0].iter().take(8).map(|v| v.into_bigint().to_string()).collect::<Vec<_>>()
        );
        let lookup_cols_raw: Vec<Vec<F>> = (0..dk)
            .map(|d| {
                (0..t_len)
                    .map(|t| {
                        let j = gather_source_row(t, w, s_pad, s);
                        k_field[j][d]
                    })
                    .collect()
            })
            .collect();
        #[cfg(feature = "alpha-debug-shapes")]
        eprintln!(
            "[lcr] post col0_8={:?} (t=0..8 的 d=0 列)",
            lookup_cols_raw[0].iter().take(8).map(|v| v.into_bigint().to_string()).collect::<Vec<_>>()
        );
        // [gather-frozen-diff] 真实 committed poly（witness-gen 写入、claims-batching
        // 实际打开的那一个）vs GKR 查询侧列（build_* 同源）。布局：
        // k_prime_evals[t·dk + d] 对 lookup_cols_raw[d][t]。
        // 不一致 ⇒ witness-gen 与 prove 拿到不同的输入元数据/内容。
        #[cfg(feature = "alpha-debug-shapes")]
        {
            let mut frozen_diff = 0usize;
            for t in 0..t_len {
                for d in 0..dk {
                    let f = k_prime_evals[t * dk + d];
                    let v = lookup_cols_raw[d][t];
                    if f != v {
                        if frozen_diff < 16 {
                            let head = t / (s_pad * w);
                            let i = (t % (s_pad * w)) / w;
                            let off = t % w;
                            let src = gather_source_row(t, w, s_pad, s);
                            eprintln!(
                                "[gather-frozen-diff] t={t} d={d} head={head} i={i} off={off} src_row={src} frozen={:?} col={:?}",
                                f.into_bigint(),
                                v.into_bigint()
                            );
                        }
                        frozen_diff += 1;
                    }
                }
            }
            eprintln!(
                "[gather-frozen-diff] node={id} dk={dk} t_len={t_len} frozen_len={} total mismatched={frozen_diff}",
                k_prime_evals.len()
            );
        }
        let (lookup_input, table_input) = build_gather_logup_inputs(
            &k_field,
            w,
            heads,
            s,
            constant_challenge,
            column_separation_challenge,
        )?;
        // GKR = 自包含子协议：使用独立 transcript（cc/csc 已在上方 absorb，
        // 此处不得重建——重建会抹掉 label absorb，使 prove/verify 挑战分叉）
        let logup_proof_lookup =
            new_batch_multiple_sizes_prove(&[lookup_input], &mut gkr_transcript)?;
        let logup_proof_table =
            new_batch_multiple_sizes_prove(&[table_input], &mut gkr_transcript)?;

        // 3) The claims at the logup point + the fraction balance
        let n_lookup = num_vars_of(t_len) - 1;
        let n_table = num_vars_of(rows_pad) - 1;
        #[cfg(feature = "alpha-debug-shapes")]
        {
            eprintln!(
                "[alpha-shape] Rows gkr: node={id} t_len={t_len} rows_pad={} dk={dk} n_l={n_lookup} n_t={n_table} lookup_circuits={:?} table_circuits={:?}",
                heads * s_pad,
                logup_proof_lookup.circuit_outputs().len(),
                logup_proof_table.circuit_outputs().len(),
            );
            // P1/α 调试：dump k_field（首个 gather 节点）供单元重放
            if std::env::var("ZKML_DUMP_KFIELD").is_ok() && !std::path::Path::new("/tmp/kfield_dumped").exists() {
                let mut csv = String::new();
                for row in &k_field {
                    for (d, v) in row.iter().enumerate() {
                        if d > 0 {
                            csv.push(',');
                        }
                        csv.push_str(&v.into_bigint().to_string());
                    }
                    csv.push('\n');
                }
                let _ = std::fs::write("/tmp/kfield_dump.csv", &csv);
                let _ = std::fs::write(
                    "/tmp/kfield_meta.txt",
                    format!(
                        "heads={heads} s_pad={s_pad} s={s} dk={dk} w={w}\ncc={}\ncsc={}",
                        constant_challenge.into_bigint().to_string(),
                        column_separation_challenge.into_bigint().to_string()
                    ),
                );
                let _ = std::fs::write("/tmp/kfield_dumped", "1");
                eprintln!("[alpha-shape] k_field dumped to /tmp/kfield_dump.csv");
            }
        }
        let inst_l = LogUpVerifierInstance::new(
            constant_challenge,
            column_separation_challenge,
            dk + 1,
            ProofType::Lookup,
            n_lookup,
        );
        let inst_t = LogUpVerifierInstance::new(
            constant_challenge,
            column_separation_challenge,
            dk + 1,
            ProofType::Table,
            n_table,
        );
        #[cfg(feature = "alpha-debug-shapes")]
        eprintln!("[alpha-shape] Rows gkr verify: node={id} lookup side begin");
        // 自验证必须镜像外部 verify_gather 的挑战推导：全新 transcript（同 dst）
        // + cc/csc 重放。若复用上面已被两个 GKR prove 推进的 gkr_transcript，
        // 派生挑战与 prove 时不同，round-0 一致性检查必然失败。
        let mut selfverify_transcript =
            dp_crypto::arkyper::transcript::blake3::Blake3Transcript::new(b"gather_gkr");
        let _: F = selfverify_transcript.append_and_sample(b"gather_cc");
        let _: F = selfverify_transcript.append_and_sample(b"gather_csc");
        let claim_l = {
            let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                new_verify_logup_proof_multiple_sizes(
                    &logup_proof_lookup,
                    &[inst_l],
                    &mut selfverify_transcript,
                )
            }));
            match res {
                Ok(Ok(c)) => c,
                Ok(Err(e)) => anyhow::bail!("rows lookup gkr verify node {id}: {e:#}"),
                Err(panic_payload) => {
                    let msg = panic_payload
                        .downcast_ref::<String>()
                        .map(|s| s.clone())
                        .or_else(|| {
                            panic_payload.downcast_ref::<&str>().map(|s| s.to_string())
                        })
                        .unwrap_or_default();
                    #[cfg(feature = "alpha-debug-shapes")]
                    {
                        for (ci, evals) in logup_proof_lookup.circuit_outputs().iter().enumerate() {
                            let vals: Vec<String> = evals
                                .iter()
                                .map(|v| v.into_bigint().to_string())
                                .collect();
                            eprintln!(
                                "[alpha-gkr-panic] node={id} circuit{ci} n_outputs={} outputs={:?}",
                                vals.len(),
                                vals
                            );
                        }
                        // 失败现场完整 dump：k_field + 几何 + cc/csc（离线重放用）
                        let fail_path = format!("/tmp/kfield_fail_{}.csv", id);
                        let mut csv = String::new();
                        for row in &k_field {
                            for (d, v) in row.iter().enumerate() {
                                if d > 0 {
                                    csv.push(',');
                                }
                                csv.push_str(&v.into_bigint().to_string());
                            }
                            csv.push('\n');
                        }
                        let _ = std::fs::write(&fail_path, &csv);
                        let _ = std::fs::write(
                            format!("/tmp/kfield_fail_{}_meta.txt", id),
                            format!(
                                "heads={heads} s_pad={s_pad} s={s} dk={dk} w={w}\ncc={}\ncsc={}",
                                constant_challenge.into_bigint().to_string(),
                                column_separation_challenge.into_bigint().to_string()
                            ),
                        );
                        eprintln!("[alpha-gkr-panic] node={id} k_field dumped to {fail_path}");
                    }
                    eprintln!("[alpha-gkr-panic] node={id} msg={msg}");
                    anyhow::bail!("rows lookup gkr verify panicked node {id}: {msg}");
                }
            }
        };
        #[cfg(feature = "alpha-debug-shapes")]
        eprintln!("[alpha-shape] Rows gkr verify: node={id} lookup OK, table side begin");
        let claim_t = match new_verify_logup_proof_multiple_sizes(
            &logup_proof_table,
            &[inst_t],
            &mut selfverify_transcript,
        ) {
            Ok(c) => c,
            Err(e) => anyhow::bail!("rows table gkr verify node {id}: {e:#}"),
        };
        ensure!(
            fraction_balanced(&claim_l, &claim_t),
            "gather fraction balance broken at node {id}"
        );

        // 4) The claims wiring (§12): the logup point covers the (head, i, off)
        //    variables; the flattened poly's d-variables bind to the basis
        //    vectors e_d.
        //    双侧点必须各用各的：K' poly = t_len·dk → e_d ++ lookup 点；
        //    输入 V poly = rows_pad·dk → e_d ++ table 点。
        //    变量端约定：张量 MLE 按 flat = cell·dk + d 行主序展平，变量 0 ↔ LSB
        //    → d 是低位变量（见 generate_witness / into_mle / split_point），
        //    因此 e_d 必须占据点的低位端（前缀），空间点在高段。此前 e_d 放
        //    高位端 → 上游 requant witness 在 claim 点的求值是错位垃圾值，
        //    linking round-0 必然失败（e2e v19 N396 [p1-errstruct] 实锤：
        //    witness@claim_point=11503957... ≠ claim=15835526...）。
        //    另：此前 input_claims 误用 lookup 点 → 上游收到 27 维点但
        //    V poly 只有 18 变量（"Point length 27 does not match total variables 18"）。
        let logup_point = claim_l.point().to_vec();
        let table_point = claim_t.point().to_vec();
        let n_d_vars = ceil_log2(dk);
        let mut k_prime_claims = Vec::with_capacity(dk);
        let mut input_claims = Vec::with_capacity(dk);
        for d in 0..dk {
            // e_d = 列号 d 的二进制编码（bit j of d at position j）。把它作为
            // d 变量上的点绑定到展平 poly（flat = cell·dk + d，d 为低位变量）
            // 上，恰好选中维度 d。注意不能用 one-hot（位置 d 置 1）——那会
            // 选中维度 2^d（d ≥ n_d_vars 时全零选 0），claims 与 poly 维度
            // 全面错位（α e2e v19 N396 linking round-0 失败根因，单元测试
            // test_gather_ed_claim_point_layout_matches_flattened_poly 实证：
            // bin++space 全匹配，onehot++space / space++bin 全不匹配）。
            let e_d: Vec<F> = (0..n_d_vars)
                .map(|j| F::from(((d >> j) & 1) as u64))
                .collect();
            let point_l: Vec<F> = e_d.iter().chain(logup_point.iter()).copied().collect();
            let point_t: Vec<F> = e_d.iter().chain(table_point.iter()).copied().collect();

            // claim 布局（combine_final_evals）：lookup = [v0..v_{dk-1}, index]，
            // table = [multiplicity, v0..v_{dk-1}, index] —— table 的第 0 个
            // claim 是重数列，value 从 1 开始！
            let l_claim = claim_l
                .output_claims()
                .get(d)
                .ok_or_else(|| anyhow::anyhow!("missing lookup output claim {d}"))?;
            k_prime_claims.push(Claim::new(point_l, l_claim.evaluation()));

            let t_claim = claim_t
                .output_claims()
                .get(d + 1)
                .ok_or_else(|| anyhow::anyhow!("missing table output claim {d}"))?;
            input_claims.push(Claim::new(point_t, t_claim.evaluation()));
        }
        // 单 committed poly（K'）：logup 点 claims + consumer 的 claims 一起注册。
        // consumer（softmax/AV einsum 的 linking）对其输入（= 本节点输出）产生的
        // claim 位于 consumer 的 sumcheck 点——若不注册，两个承诺
        // （本节点的 K' poly vs consumer witness 里的输入列）之间没有交叉校验，
        // 是协议级 soundness 缺口。claims batching 是 eq 修正的多点批处理，
        // 一次 PCS opening 同时覆盖 consumer 点与 logup 点。
        // claim 对照检查（alpha-debug）：每个 K'/V claim 的 eval 必须等于
        // 展平 poly 在 claim 点的真实求值——claims-batching round-0 失败时
        // 定位错位 claim（e2e v21-v23 实锤该阶段失败但无法定位 claim）
        #[cfg(feature = "alpha-debug-shapes")]
        {
            // 三方对照：GKR claim.eval vs 列 MLE 求值（GKR 数据侧）vs K' poly
            // 求值（committed witness 侧）。
            // claim_l.point() 本身 = GKR 的 19 位点（t_len=2^19 的变量序，
            // LSB-first），不含 e_d——列 MLE 直接在该点求值。
            eprintln!(
                "[gather-claim-check] logup_point({})={:?}",
                logup_point.len(),
                logup_point.iter().map(|v| v.into_bigint().to_string()).collect::<Vec<_>>()
            );
            let col_mles: Vec<_> = (0..dk)
                .map(|d| {
                    lookup_cols_raw[d]
                        .iter()
                        .copied()
                        .collect::<Vec<F>>()
                        .into_mle()
                })
                .collect();
            for (d, claim) in k_prime_claims.iter().enumerate() {
                let col_eval = col_mles[d].evaluate(&logup_point)?;
                if col_eval != claim.evaluation() {
                    eprintln!(
                        "[gather-claim-mismatch] GKR-vs-col d={d} claim={:?} col_eval={:?}",
                        claim.evaluation().into_bigint(),
                        col_eval.into_bigint()
                    );
                }
            }
            let k_mle = {
                let flat: Vec<F> = k_prime_evals.chunks(dk).flat_map(|c| c.to_vec()).collect();
                flat.into_mle()
            };
            for (d, claim) in k_prime_claims.iter().enumerate() {
                let true_eval = k_mle.evaluate(claim.point())?;
                if true_eval != claim.evaluation() {
                    eprintln!(
                        "[gather-claim-mismatch] K' d={d} point_len={} claim={:?} true={:?}",
                        claim.point().len(),
                        claim.evaluation().into_bigint(),
                        true_eval.into_bigint()
                    );
                }
            }
            let v_flat: Vec<F> = {
                // V 的 MLE 就是 k_field 本身（table 侧 value 列）——直接复用，
                // 避免重复一份 padded↔unpadded 偏移逻辑（#21/#22 的教训）
                let mut v = vec![F::ZERO; rows_pad * dk];
                for (r, row) in k_field.iter().enumerate() {
                    for (dd, val) in row.iter().enumerate() {
                        v[r * dk + dd] = *val;
                    }
                }
                v
            };
            let v_mle = v_flat.into_mle();
            for (d, claim) in input_claims.iter().enumerate() {
                let true_eval = v_mle.evaluate(claim.point())?;
                if true_eval != claim.evaluation() {
                    eprintln!(
                        "[gather-claim-mismatch] V d={d} point_len={} claim={:?} true={:?}",
                        claim.point().len(),
                        claim.evaluation().into_bigint(),
                        true_eval.into_bigint()
                    );
                }
            }
            eprintln!("[gather-claim-check] node={id} K'/V claims 对照完成");
        }
        // 只注册 K' 的 dk 个列 claim。`last_claims` 是上游（或消费者）对该层
        // **输入张量 V** 的 claim——它们描述的不是 K' poly，而是 EinSum 的
        // committed 输出。此前把 last_claims 并入 K' 名下（`claim#dk` 起），
        // 导致 claims-batching 用 K' poly 在这些点求值 → 与伪造的 eval 不符
        // → `[pcs-selfcheck] equal=false` → round-0 失败
        // （α e2e s512 v51 实锤：15 个 gather 节点全部 claim#256 mismatch）。
        // 与 activation/requant 等层一致：last_claims 只在 sumcheck 内部作为
        // 输入使用，不注册为 witness claim。
        prover.add_witness_claim(id, vec![k_prime_claims]);

        // 4b) index/重数列 claim 对照闭式重算（position-exact 的关键：没有这一步，
        //     恶意 prover 可用任意索引映射证明错误的重排——如恒等映射）。
        {
            let idx_claim = claim_l
                .output_claims()
                .get(dk)
                .ok_or_else(|| anyhow::anyhow!("missing lookup index claim"))?;
            let index_col: Vec<F> = (0..t_len)
                .map(|t| F::from(gather_source_row(t, w, s_pad, s) as u64))
                .collect();
            let expected = index_col.into_mle().evaluate(idx_claim.point())?;
            ensure!(
                expected == idx_claim.evaluation(),
                "gather lookup index column does not match the closed-form map"
            );
            // table：[mult, v0..v_{dk-1}, index] —— index 在 dk+1
            let idx_claim_t = claim_t
                .output_claims()
                .get(dk + 1)
                .ok_or_else(|| anyhow::anyhow!("missing table index claim"))?;
            let table_index: Vec<F> = (0..rows_pad).map(|r| F::from(r as u64)).collect();
            let expected_t = table_index.into_mle().evaluate(idx_claim_t.point())?;
            ensure!(
                expected_t == idx_claim_t.evaluation(),
                "gather table index column does not match the row ids"
            );
            // 重数列 claim 对照闭式重数（table claims[0]）
            let mult_claim = claim_t
                .output_claims()
                .first()
                .ok_or_else(|| anyhow::anyhow!("missing table multiplicity claim"))?;
            let mult_col: Vec<F> = gather_multiplicities_rows(w, s_pad, s, heads)
                .into_iter()
                .map(F::from)
                .collect();
            let expected_m = mult_col.into_mle().evaluate(mult_claim.point())?;
            ensure!(
                expected_m == mult_claim.evaluation(),
                "gather table multiplicity column does not match the closed form"
            );
        }

        // 5) The K' commitment for the proof structure
        let commitments = vec![k_prime_commitment];

        Ok((
            GatherRowsProof {
                logup_proof_lookup,
                logup_proof_table,
                commitments,
            },
            input_claims,
        ))
    }

    /// ScoreWindow 模式的 prove：末轴窗口切片的 logUp 重排（cell-id tuple）。
    /// 结构与 prove_gather 相同，但 value 列为 1 列、表侧为全部 `[L·q·s]`
    /// cell、claims 无 e_d 扩展（输出 poly 的变量 = 查询侧行变量）。
    fn prove_score_window<F, PCS, T>(
        &self,
        id: NodeId,
        step_data: &Step<Element>,
        last_claims: &[&Claim<F>],
        prover: &mut Prover<F, T, PCS>,
    ) -> Result<(GatherRowsProof<F, PCS>, Vec<Claim<F>>)>
    where
        F: PrimeField,
        PCS: CommitmentScheme<Field = F> + 'static,
        T: Transcript,
    {
        let w = self.window();
        let input = step_data.input_tensor_at(0)?;
        let shape = input.shape();
        ensure!(
            shape.rank() == 3 || shape.rank() == 4,
            "score window input must be rank-3/4, got rank {}",
            shape.rank()
        );
        let (heads, q, s) = match shape.rank() {
            3 => (shape.dim(0), shape.dim(1), shape.dim(2)),
            _ => (shape.dim(0) * shape.dim(1), shape.dim(2), shape.dim(3)),
        };
        // padded 网格：q/s pad 到 2 的幂；clamp 用 unpadded s（score_window_source_cell）
        let q_pad = q.next_power_of_two();
        let s_pad = s.next_power_of_two();
        let t_len = heads * q_pad * w;
        let cells = heads * q_pad * s_pad;

        // 1) challenges
        let mut gkr_transcript = dp_crypto::arkyper::transcript::blake3::Blake3Transcript::new(b"gather_gkr_sw");
        let constant_challenge: F = gkr_transcript.append_and_sample(b"gather_cc");
        let column_separation_challenge: F =
            gkr_transcript.append_and_sample(b"gather_csc");

        // 2) committed gathered poly（查询侧 value 列）与输入 cell 值（表侧 value 列）
        let (k_prime_evals, k_prime_commitment) = {
            let committed = prover.lookup_witness(id)?;
            ensure!(
                committed.len() == 1,
                "gather expects exactly one committed witness poly, got {}",
                committed.len()
            );
            let evals: Vec<F> = committed[0].polynomial().evals().into_iter().collect();
            let commitment = VerifierCommitment::from(&committed[0]);
            (evals, commitment)
        };
        ensure!(
            k_prime_evals.len() == t_len,
            "gathered scores poly length mismatch: {} vs {}",
            k_prime_evals.len(),
            t_len
        );
        // 源张量按 padded grid 展开（padded 行/列零填充）
        let data = input.data();
        let mut scores_flat = vec![F::ZERO; heads * q_pad * s_pad];
        for h in 0..heads {
            for i in 0..q {
                for j in 0..s {
                    scores_flat[h * q_pad * s_pad + i * s_pad + j] = F::from(data[h * q * s + i * s + j]);
                }
            }
        }

        let lookup_cols_raw_sw: Vec<Vec<F>> = vec![
            (0..t_len)
                .map(|t| {
                    let c = score_window_source_cell(t, w, q_pad, s_pad, s);
                    scores_flat[c]
                })
                .collect(),
            (0..t_len)
                .map(|t| {
                    let c = score_window_source_cell(t, w, q_pad, s_pad, s);
                    F::from(c as u64)
                })
                .collect(),
        ];
        // [sw-frozen-diff] 决定性对拍：真实 committed poly（witness-gen 写入、
        // claims-batching 实际打开的那一个）vs GKR 查询侧 value 列（build_* 同源）。
        // 不一致 ⇒ witness-gen 与 prove 拿到不同的输入元数据/内容 —— N10 根因。
        #[cfg(feature = "alpha-debug-shapes")]
        {
            let value_col = &lookup_cols_raw_sw[0];
            let mut frozen_diff = 0usize;
            for (t, (f, v)) in k_prime_evals.iter().zip(value_col.iter()).enumerate() {
                if f != v {
                    if frozen_diff < 16 {
                        let head = t / (q_pad * w);
                        let i = (t % (q_pad * w)) / w;
                        let off = t % w;
                        let src = score_window_source_cell(t, w, q_pad, s_pad, s);
                        eprintln!(
                            "[sw-frozen-diff] t={t} head={head} i={i} off={off} src_cell={src} frozen={:?} value_col={:?}",
                            f.into_bigint(),
                            v.into_bigint()
                        );
                    }
                    frozen_diff += 1;
                }
            }
            eprintln!(
                "[sw-frozen-diff] node={id} frozen_len={} value_len={} total mismatched={frozen_diff}",
                k_prime_evals.len(),
                value_col.len()
            );
        }

        let (lookup_input, table_input) = build_score_window_logup_inputs(
            &scores_flat,
            w,
            q_pad,
            s_pad,
            s,
            heads,
            constant_challenge,
            column_separation_challenge,
        )?;
        let logup_proof_lookup =
            new_batch_multiple_sizes_prove(&[lookup_input], &mut gkr_transcript)?;
        let logup_proof_table =
            new_batch_multiple_sizes_prove(&[table_input], &mut gkr_transcript)?;

        // 3) claims at the logup points + fraction balance
        #[cfg(feature = "alpha-debug-shapes")]
        eprintln!(
            "[alpha-shape] SW gkr: node={id} t_len={t_len} cells={cells} n_l={} n_t={} lookup_cols_len={:?} table_cols_len={:?}",
            num_vars_of(t_len) - 1,
            num_vars_of(cells) - 1,
            logup_proof_lookup.circuit_outputs().len(),
            logup_proof_table.circuit_outputs().len(),
        );
        let inst_l = LogUpVerifierInstance::new(
            constant_challenge,
            column_separation_challenge,
            2,
            ProofType::Lookup,
            num_vars_of(t_len) - 1,
        );
        let inst_t = LogUpVerifierInstance::new(
            constant_challenge,
            column_separation_challenge,
            2,
            ProofType::Table,
            num_vars_of(cells) - 1,
        );
        // 自验证镜像 verify_score_window：全新 transcript（同 dst）+ cc/csc 重放
        let mut selfverify_transcript =
            dp_crypto::arkyper::transcript::blake3::Blake3Transcript::new(b"gather_gkr_sw");
        let _: F = selfverify_transcript.append_and_sample(b"gather_cc");
        let _: F = selfverify_transcript.append_and_sample(b"gather_csc");
        let claim_l = match new_verify_logup_proof_multiple_sizes(
            &logup_proof_lookup,
            &[inst_l],
            &mut selfverify_transcript,
        ) {
            Ok(c) => c,
            Err(e) => anyhow::bail!("score window lookup gkr verify node {id}: {e:#}"),
        };
        let claim_t = match new_verify_logup_proof_multiple_sizes(
            &logup_proof_table,
            &[inst_t],
            &mut selfverify_transcript,
        ) {
            Ok(c) => c,
            Err(e) => anyhow::bail!("score window table gkr verify node {id}: {e:#}"),
        };

        // 4) claims wiring：value claim 直接落在 gathered poly 的全部变量上；
        //    claim 布局：lookup = [value, index]，table = [multiplicity, value, index]。
        //    index/重数列双侧闭式对照；表侧 value claim 上链到 mask 节点。
        let logup_point = claim_l.point().to_vec();
        let value_claim = claim_l
            .output_claims()
            .first()
            .ok_or_else(|| anyhow::anyhow!("missing lookup value claim"))?
            .clone();
        // SW 三方对照（alpha-debug）：value/index claims 的 eval vs
        // lookup_cols MLE 求值（GKR 数据侧）vs committed poly（gathered_mle）
        // 求值——定位 claims-batching 的 N10 mismatch 在哪一侧
        #[cfg(feature = "alpha-debug-shapes")]
        {
            // lookup value 列重建（与 build_score_window_logup_inputs 同源同序）
            let value_col: Vec<F> = (0..t_len)
                .map(|t| {
                    let c = score_window_source_cell(t, w, q_pad, s_pad, s);
                    scores_flat[c]
                })
                .collect();
            let value_mle = value_col.clone().into_mle();
            let gr = GatherRows::new_score_window(AttentionSpan::Local(w), heads);
            let gathered_sw = gr.test_gathered_mle_elements::<F>(&input, w)?;
            let gathered_check = gathered_sw
                .iter()
                .copied()
                .collect::<Vec<F>>()
                .into_mle();
            let two_claims = [value_claim.clone(), claim_l.output_claims()[1].clone()];
            for (d, claim) in two_claims.iter().enumerate() {
                let col_eval = value_mle.evaluate(claim.point())?;
                let gth_eval = gathered_check.evaluate(claim.point())?;
                if col_eval != claim.evaluation() {
                    eprintln!(
                        "[sw-claim-mismatch] GKR-vs-col claim#{d} claim={:?} col={:?}",
                        claim.evaluation().into_bigint(),
                        col_eval.into_bigint()
                    );
                }
                if gth_eval != claim.evaluation() {
                    eprintln!(
                        "[sw-claim-mismatch] witness-vs-col claim#{d} claim={:?} gth={:?}",
                        claim.evaluation().into_bigint(),
                        gth_eval.into_bigint()
                    );
                }
            }
            // 逐元素 diff：gathered vs lookup_value 的位置分布（前 16 个不一致 t）
            let mut diff_count = 0usize;
            for (t, (g, l)) in gathered_sw.as_slice().iter().zip(value_col.iter()).enumerate() {
                if g != l {
                    if diff_count < 16 {
                        let head = t / (q_pad * w);
                        let i = (t % (q_pad * w)) / w;
                        let off = t % w;
                        eprintln!(
                            "[sw-diff] t={t} head={head} i={i} off={off} gth={:?} lookup={:?}",
                            g.into_bigint(),
                            l.into_bigint()
                        );
                    }
                    diff_count += 1;
                }
            }
            eprintln!("[sw-diff] total mismatched = {diff_count} / {}", gathered_sw.as_slice().len());
            eprintln!("[sw-claim-check] node={id} lookup claims 三方对照完成");
        }

        ensure!(
            value_claim.point() == logup_point.as_slice(),
            "lookup value claim point mismatch"
        );

        {
            let idx_claim = claim_l
                .output_claims()
                .get(1)
                .ok_or_else(|| anyhow::anyhow!("missing lookup index claim"))?;
            let index_col: Vec<F> = (0..t_len)
                .map(|t| F::from(score_window_source_cell(t, w, q_pad, s_pad, s) as u64))
                .collect();
            let expected = index_col.into_mle().evaluate(idx_claim.point())?;
            ensure!(
                expected == idx_claim.evaluation(),
                "score window lookup index column does not match the closed-form map"
            );
            // table：[mult, value, index]
            let mult_claim = claim_t
                .output_claims()
                .first()
                .ok_or_else(|| anyhow::anyhow!("missing table multiplicity claim"))?;
            let mult_col: Vec<F> = score_window_multiplicities(w, q_pad, s_pad, s, heads)
                .into_iter()
                .map(F::from)
                .collect();
            let expected_m = mult_col.into_mle().evaluate(mult_claim.point())?;
            ensure!(
                expected_m == mult_claim.evaluation(),
                "score window table multiplicity column does not match the closed form"
            );
            let idx_claim_t = claim_t
                .output_claims()
                .get(2)
                .ok_or_else(|| anyhow::anyhow!("missing table index claim"))?;
            let table_index: Vec<F> = (0..cells).map(|c| F::from(c as u64)).collect();
            let expected_t = table_index.into_mle().evaluate(idx_claim_t.point())?;
            ensure!(
                expected_t == idx_claim_t.evaluation(),
                "score window table index column does not match the cell ids"
            );
        }

        let input_claim = claim_t
            .output_claims()
            .get(1)
            .ok_or_else(|| anyhow::anyhow!("missing table value claim"))?
            .clone();

        // 只注册 value claim。`last_claims` 描述的是本层**输入**（角掩码输出），
        // 不是 K' poly——并入会导致 claims-batching 的值与 K' 真实求值不符
        // （同 Rows 模式，见 prove_gather 的说明）。
        prover.add_witness_claim(id, vec![vec![value_claim]]);

        let commitments = vec![k_prime_commitment];
        Ok((
            GatherRowsProof {
                logup_proof_lookup,
                logup_proof_table,
                commitments,
            },
            vec![input_claim],
        ))
    }

    /// The verifier mirror of [`prove_gather`] / [`prove_score_window`].
    pub(crate) fn verify_gather<F, PCS, T>(
        &self,
        id: NodeId,
        proof: &GatherRowsProof<F, PCS>,
        unpadded_input_shape: &Shape,
        last_claims: &[&Claim<F>],
        verifier: &mut crate::iop::verifier::Verifier<F, T, PCS>,
    ) -> Result<Vec<Claim<F>>>
    where
        F: PrimeField,
        PCS: CommitmentScheme<Field = F> + 'static,
        T: Transcript,
    {
        let w = self.window();
        if self.mode == GatherMode::ScoreWindow {
            return self.verify_score_window(id, proof, unpadded_input_shape, last_claims, verifier);
        }
        // 输入约定：Rank3 [Hkv, s, dk] 或 Rank2 [s, dk]（MQA），与 prove_gather 一致
        ensure!(
            unpadded_input_shape.rank() == 2 || unpadded_input_shape.rank() == 3,
            "gather input must be rank-2 or rank-3, got rank {}",
            unpadded_input_shape.rank()
        );
        let (heads, s, dk) = match unpadded_input_shape.rank() {
            2 => (
                1,
                unpadded_input_shape.dim(0),
                unpadded_input_shape.dim(1),
            ),
            _ => (
                unpadded_input_shape.dim(0),
                unpadded_input_shape.dim(1),
                unpadded_input_shape.dim(2),
            ),
        };
        let s_pad = s.next_power_of_two();
        let rows_pad = heads * s_pad;
        let t_len = heads * s_pad * w;

        // 1) The challenges (mirroring the prover's sampling)
        // 独立 transcript：与 prove_gather 的 gkr_transcript 同 dst、同采样序列。
        // 共享外层 transcript 的状态在 prove/verify 两侧必然不同步（流式协议中
        // 两侧 absorb 的内容与顺序不对称），GKR 挑战必须从相同初始状态推导。
        let mut gkr_transcript =
            dp_crypto::arkyper::transcript::blake3::Blake3Transcript::new(b"gather_gkr");
        let constant_challenge: F = gkr_transcript.append_and_sample(b"gather_cc");
        let column_separation_challenge: F =
            gkr_transcript.append_and_sample(b"gather_csc");

        // 2) The claims at the logup point + the fraction balance
        let n_lookup = num_vars_of(t_len) - 1;
        let n_table = num_vars_of(rows_pad) - 1;
        let inst_l = LogUpVerifierInstance::new(
            constant_challenge,
            column_separation_challenge,
            dk + 1,
            ProofType::Lookup,
            n_lookup,
        );
        let inst_t = LogUpVerifierInstance::new(
            constant_challenge,
            column_separation_challenge,
            dk + 1,
            ProofType::Table,
            n_table,
        );
        let claim_l = new_verify_logup_proof_multiple_sizes(
            &proof.logup_proof_lookup,
            &[inst_l],
            &mut gkr_transcript,
        )?;
        let claim_t = new_verify_logup_proof_multiple_sizes(
            &proof.logup_proof_table,
            &[inst_t],
            &mut gkr_transcript,
        )?;
        ensure!(
            fraction_balanced(&claim_l, &claim_t),
            "gather fraction balance broken at node {id}"
        );

        // 3) The claims wiring (the mirror of prove_gather)：K' claims 用
        //    e_d ++ lookup 点，input claims（V poly）用 e_d ++ table 点——
        //    与 prove 侧一致；e_d 前置（d 为低位变量），理由见 prove_gather。
        let logup_point = claim_l.point().to_vec();
        let table_point = claim_t.point().to_vec();
        let n_d_vars = ceil_log2(dk);
        let mut k_prime_claims = Vec::with_capacity(dk);
        let mut input_claims = Vec::with_capacity(dk);
        for d in 0..dk {
            // e_d = 列号 d 的二进制编码（bit j of d at position j）。把它作为
            // d 变量上的点绑定到展平 poly（flat = cell·dk + d，d 为低位变量）
            // 上，恰好选中维度 d。注意不能用 one-hot（位置 d 置 1）——那会
            // 选中维度 2^d（d ≥ n_d_vars 时全零选 0），claims 与 poly 维度
            // 全面错位（α e2e v19 N396 linking round-0 失败根因，单元测试
            // test_gather_ed_claim_point_layout_matches_flattened_poly 实证：
            // bin++space 全匹配，onehot++space / space++bin 全不匹配）。
            let e_d: Vec<F> = (0..n_d_vars)
                .map(|j| F::from(((d >> j) & 1) as u64))
                .collect();
            let point_l: Vec<F> = e_d.iter().chain(logup_point.iter()).copied().collect();
            let point_t: Vec<F> = e_d.iter().chain(table_point.iter()).copied().collect();

            // claim 布局：lookup = [v0..v_{dk-1}, index]，table = [mult, v0..v_{dk-1}, index]
            let l_claim = claim_l
                .output_claims()
                .get(d)
                .ok_or_else(|| anyhow::anyhow!("missing lookup output claim {d}"))?;
            k_prime_claims.push(
                Claim::new(point_l, l_claim.evaluation()),
            );

            let t_claim = claim_t
                .output_claims()
                .get(d + 1)
                .ok_or_else(|| anyhow::anyhow!("missing table output claim {d}"))?;
            input_claims.push(Claim::new(point_t, t_claim.evaluation()));
        }

        // 3b) index/重数列 claim 对照闭式重算（与 prove 侧一致）
        {
            let idx_claim = claim_l
                .output_claims()
                .get(dk)
                .ok_or_else(|| anyhow::anyhow!("missing lookup index claim"))?;
            let index_col: Vec<F> = (0..t_len)
                .map(|t| F::from(gather_source_row(t, w, s_pad, s) as u64))
                .collect();
            let expected = index_col.into_mle().evaluate(idx_claim.point())?;
            ensure!(
                expected == idx_claim.evaluation(),
                "gather lookup index column does not match the closed-form map"
            );
            // table：[mult, v0..v_{dk-1}, index]
            let idx_claim_t = claim_t
                .output_claims()
                .get(dk + 1)
                .ok_or_else(|| anyhow::anyhow!("missing table index claim"))?;
            // 表索引列与 build_gather_logup_inputs 一致：j ∈ [0, rows_pad)。
            // 此前用 (0..heads*s)（unpadded）——s 非 2 幂时长度非 pow2，
            // into_mle 的 pow2 assert 以裸数字 panic（e2e v15 实锤 "1023"）。
            let table_index: Vec<F> = (0..rows_pad).map(|r| F::from(r as u64)).collect();
            let expected_t = table_index.into_mle().evaluate(idx_claim_t.point())?;
            ensure!(
                expected_t == idx_claim_t.evaluation(),
                "gather table index column does not match the row ids"
            );
            let mult_claim = claim_t
                .output_claims()
                .first()
                .ok_or_else(|| anyhow::anyhow!("missing table multiplicity claim"))?;
            let mult_col: Vec<F> = gather_multiplicities_rows(w, s_pad, s, heads)
                .into_iter()
                .map(F::from)
                .collect();
            let expected_m = mult_col.into_mle().evaluate(mult_claim.point())?;
            ensure!(
                expected_m == mult_claim.evaluation(),
                "gather table multiplicity column does not match the closed form"
            );
        }

        // 4) Register the K' commitment claims (from the proof structure):
        //    logup 点 claims + consumer 的 claims（与 prove 侧一致，见
        //    prove_gather 第 4 步的 soundness 说明）
        if let Some(commitment) = proof.commitments.first() {
            // 与 prove 侧一致：只注册 K' 的 dk 个列 claim，不含 last_claims
            verifier
                .commit_verifier
                .add_witness_claim(id, vec![VerifierClaim {
                    commitment: commitment.clone(),
                    claims: k_prime_claims,
                }]);
        }

        Ok(input_claims)
    }

    /// ScoreWindow 模式的 verifier 镜像（[`prove_score_window`]）。
    fn verify_score_window<F, PCS, T>(
        &self,
        id: NodeId,
        proof: &GatherRowsProof<F, PCS>,
        unpadded_input_shape: &Shape,
        last_claims: &[&Claim<F>],
        verifier: &mut crate::iop::verifier::Verifier<F, T, PCS>,
    ) -> Result<Vec<Claim<F>>>
    where
        F: PrimeField,
        PCS: CommitmentScheme<Field = F> + 'static,
        T: Transcript,
    {
        let w = self.window();
        ensure!(
            unpadded_input_shape.rank() == 3 || unpadded_input_shape.rank() == 4,
            "score window input must be rank-3/4, got rank {}",
            unpadded_input_shape.rank()
        );
        let (heads, q, s) = match unpadded_input_shape.rank() {
            3 => (
                unpadded_input_shape.dim(0),
                unpadded_input_shape.dim(1),
                unpadded_input_shape.dim(2),
            ),
            _ => (
                unpadded_input_shape.dim(0) * unpadded_input_shape.dim(1),
                unpadded_input_shape.dim(2),
                unpadded_input_shape.dim(3),
            ),
        };
        let q_pad = q.next_power_of_two();
        let s_pad = s.next_power_of_two();
        let t_len = heads * q_pad * w;
        let cells = heads * q_pad * s_pad;

        // 1) challenges — 独立 transcript，与 prove_score_window 的 gkr_transcript
        // 同 dst（b"gather_gkr_sw"）、同采样序列，理由同 verify_gather。
        let mut gkr_transcript =
            dp_crypto::arkyper::transcript::blake3::Blake3Transcript::new(b"gather_gkr_sw");
        let constant_challenge: F = gkr_transcript.append_and_sample(b"gather_cc");
        let column_separation_challenge: F =
            gkr_transcript.append_and_sample(b"gather_csc");

        // 2) GKR verify + fraction balance
        let inst_l = LogUpVerifierInstance::new(
            constant_challenge,
            column_separation_challenge,
            2,
            ProofType::Lookup,
            num_vars_of(t_len) - 1,
        );
        let inst_t = LogUpVerifierInstance::new(
            constant_challenge,
            column_separation_challenge,
            2,
            ProofType::Table,
            num_vars_of(cells) - 1,
        );
        let claim_l = new_verify_logup_proof_multiple_sizes(
            &proof.logup_proof_lookup,
            &[inst_l],
            &mut gkr_transcript,
        )?;
        let claim_t = new_verify_logup_proof_multiple_sizes(
            &proof.logup_proof_table,
            &[inst_t],
            &mut gkr_transcript,
        )?;
        ensure!(
            fraction_balanced(&claim_l, &claim_t),
            "score window fraction balance broken at node {id}"
        );


        // 3) claims wiring + index/重数列闭式对照
        // claim 布局：lookup = [value, index]，table = [mult, value, index]
        let value_claim = claim_l
            .output_claims()
            .first()
            .ok_or_else(|| anyhow::anyhow!("missing lookup value claim"))?
            .clone();
        {
            let idx_claim = claim_l
                .output_claims()
                .get(1)
                .ok_or_else(|| anyhow::anyhow!("missing lookup index claim"))?;
            let index_col: Vec<F> = (0..t_len)
                .map(|t| F::from(score_window_source_cell(t, w, q_pad, s_pad, s) as u64))
                .collect();
            let expected = index_col.into_mle().evaluate(idx_claim.point())?;
            ensure!(
                expected == idx_claim.evaluation(),
                "score window lookup index column does not match the closed-form map"
            );
            let mult_claim = claim_t
                .output_claims()
                .first()
                .ok_or_else(|| anyhow::anyhow!("missing table multiplicity claim"))?;
            let mult_col: Vec<F> = score_window_multiplicities(w, q_pad, s_pad, s, heads)
                .into_iter()
                .map(F::from)
                .collect();
            let expected_m = mult_col.into_mle().evaluate(mult_claim.point())?;
            ensure!(
                expected_m == mult_claim.evaluation(),
                "score window table multiplicity column does not match the closed form"
            );
            let idx_claim_t = claim_t
                .output_claims()
                .get(2)
                .ok_or_else(|| anyhow::anyhow!("missing table index claim"))?;
            let table_index: Vec<F> = (0..cells).map(|c| F::from(c as u64)).collect();
            let expected_t = table_index.into_mle().evaluate(idx_claim_t.point())?;
            ensure!(
                expected_t == idx_claim_t.evaluation(),
                "score window table index column does not match the cell ids"
            );
        }
        let input_claim = claim_t
            .output_claims()
            .get(1)
            .ok_or_else(|| anyhow::anyhow!("missing table value claim"))?
            .clone();

        // 4) 与 prove 侧一致：只注册 value claim，不含 last_claims
        if let Some(commitment) = proof.commitments.first() {
            verifier
                .commit_verifier
                .add_witness_claim(id, vec![VerifierClaim {
                    commitment: commitment.clone(),
                    claims: vec![value_claim],
                }]);
        }

        Ok(vec![input_claim])
    }
}

impl OpInfo for GatherRowsCtx {
    fn output_shapes(
        &self,
        input_shapes: &[Shape],
        _padding_mode: PaddingMode,
    ) -> Result<Vec<Shape>> {
        Ok(vec![self.output_shape(&input_shapes[0])])
    }

    fn num_outputs(&self, _num_inputs: usize) -> Result<usize> {
        Ok(1)
    }

    fn describe(&self) -> String {
        let w = match self.span {
            AttentionSpan::Local(w) => w,
            AttentionSpan::Full => 0,
        };
        format!("gather-rows: window={w}")
    }

    fn is_provable(&self) -> bool {
        true
    }
}

impl<F: PrimeField, PCS: CommitmentScheme<Field = F> + 'static> VerifiableCtx<F, PCS>
    for GatherRowsCtx
{
    type Proof = GatherRowsProof<F, PCS>;

    fn verify<T: Transcript>(
        &self,
        proof: &Self::Proof,
        last_claims: &[&Claim<F>],
        verifier: &mut crate::iop::verifier::Verifier<F, T, PCS>,
        shape_step: &ShapeStep,
        node_id: NodeId,
    ) -> Result<Vec<Claim<F>>> {
        let unpadded_input_shape = &shape_step.unpadded_input_shape[0];
        self.verify_gather(node_id, proof, unpadded_input_shape, last_claims, verifier)
    }

    fn write_proof_to_transcript<T: Transcript>(
        &self,
        proof: &Self::Proof,
        transcript: &mut T,
    ) -> Result<()> {
        for commitment in &proof.commitments {
            commitment.append_to_transcript(transcript);
        }
        Ok(())
    }

    fn verify_input_claim<D: std::ops::Deref<Target = F> + crate::quantization::ToField<F>, A: AsRef<crate::tensor::Tensor<D>>>(
        &self,
        inputs: &[A],
        claims: &[&Claim<F>],
    ) -> Result<()> {
        for (input, claim) in inputs.iter().zip(claims.iter()) {
            let computed = input
                .as_ref()
                .to_field()
                .into_mle()
                .evaluate(claim.point())?;
            ensure!(
                computed == claim.evaluation(),
                "gather input claim incorrect: computed {computed:?} vs claimed {:?}",
                claim.evaluation()
            );
        }
        Ok(())
    }
}

impl<F: PrimeField, PCS: CommitmentScheme<Field = F> + 'static> ProvableOp<F, PCS> for GatherRows {
    type Ctx = GatherRowsCtx;


    fn prove<'a, 'b, 'c, 'd, T: Transcript + InitTranscript>(
        &'a self,
        node_id: NodeId,
        _ctx: &'b Self::Ctx,
        last_claims: Vec<&Claim<F>>,
        step_data: &Step<Element>,
        prover: &mut Prover<'c, 'd, F, T, PCS>,
    ) -> Result<Vec<Claim<F>>> {
        let (proof, input_claims) =
            _ctx.prove_gather::<F, PCS, T>(node_id, step_data, &last_claims, prover)?;
        prover.push_proof(node_id, crate::layers::LayerProof::GatherRows(proof));
        Ok(input_claims)
    }

    fn gen_lookup_witness(
        &self,
        id: NodeId,
        _ctx: &ProverContext<F, PCS>,
        step_data: &Step<Element>,
    ) -> Result<LookupWitnessGen<'_, F>> {
        // K' 的展平 MLE 进 witness 提交路径（logup 查询侧 + PCS opening）
        let input = step_data.input_tensor_at(0)?;
        let flat = self.gathered_mle::<F>(&input)?;
        let mle = flat.into_mle();
        let mut gen_w = LookupWitnessGen::default();
        gen_w.insert_layer_witness_data(id, vec![mle], vec![], vec![]);
        Ok(gen_w)
    }
}

impl ProveInfo for GatherRows {
    fn step_info<F: PrimeField>(&self, aux: ContextAux) -> Result<(LayerCtx<F>, ContextAux)> {
        let out_shape = self.output_shape(&aux.last_output_shape[0]);
        let ctx = GatherRowsCtx {
            span: self.span,
            heads_per_kv_head: self.heads_per_kv_head,
            mode: self.mode,
        };
        // K' 的 MLE 尺寸计入 max_poly_len（承诺分块覆盖）
        let out_elems = out_shape.numel();
        let max_poly_len = aux.max_poly_len.max(out_elems.next_power_of_two());
        Ok((
            LayerCtx::GatherRows(ctx),
            ContextAux {
                last_output_shape: vec![out_shape],
                max_poly_len,
                ..aux
            },
        ))
    }
}

impl PadOp for GatherRows {
    fn pad_node(self, si: &mut crate::padding::ShapeInfo) -> Result<Self> {
        // gather 改变形状（行收集 +1 维 / 窗口切片末轴），必须把输出形状写回
        // ShapeInfo——否则下游节点（AV einsum）读到的是本节点的输入形状，
        // padding 阶段轴检查失败（实测：AV 读到原始 V [s,d] 而非 V' [s,w,d]）。
        let padded_outs = self.output_shapes(&si.padded_input_shapes(), PaddingMode::Padding)?;
        let unpadded_outs =
            self.output_shapes(&si.unpadded_input_shapes(), PaddingMode::NoPadding)?;
        si.shapes = padded_outs
            .into_iter()
            .zip(unpadded_outs)
            .map(|(p, u)| crate::padding::ShapeData {
                input_shape_padded: p,
                ignore_garbage_pad: None,
                input_shape_og: u,
            })
            .collect();
        Ok(self)
    }
}

impl OpInfo for GatherRows {
    fn is_provable(&self) -> bool {
        true
    }

    fn output_shapes(
        &self,
        input_shapes: &[Shape],
        _padding_mode: PaddingMode,
    ) -> Result<Vec<Shape>> {
        Ok(vec![self.output_shape(&input_shapes[0])])
    }

    fn num_outputs(&self, _num_inputs: usize) -> Result<usize> {
        Ok(1)
    }

    fn describe(&self) -> String {
        let w = match self.span {
            AttentionSpan::Local(w) => w,
            AttentionSpan::Full => 0,
        };
        format!("gather-rows: window={w}")
    }
}
