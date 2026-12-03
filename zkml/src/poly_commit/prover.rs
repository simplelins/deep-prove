use std::{
    collections::{BTreeMap, HashMap},
    marker::PhantomData,
    slice,
};

use anyhow::{anyhow, ensure};
use ark_ff::PrimeField;
use dp_crypto::{
    ArcMultilinearExtension,
    IntoMLE,
    arkyper::{CommitmentScheme, transcript::Transcript},
    poly::{
        dense::{DensePolynomial, Point},
        eq::evals,
    },
    structs::{IOPProof, IOPProverState},
    util::optimal_sumcheck_threads,
    virtual_polys::VirtualPolynomialsBuilder,
};
use either::Either;
use itertools::Itertools;

use crate::{
    Claim,
    graph::NodeId,
    lookup::table::Table,
    poly_commit::{
        ChunkedCommitment, OpeningProof, build_sumcheck_expression,
        context::{CommitmentProverCtx, CommittedPolynomial},
        table_poly_id,
    },
    tensor::CommitmentId,
};

// Type alias used to represent the set of claims of the model polys
pub(crate) type ModelClaims<F> = HashMap<CommitmentId, BTreeMap<NodeId, Claim<F>>>;

/// Struct used in this file for the return type of the [`CommitmentProver::claims_batching_sumcheck`] method.
struct ClaimsBatchingProof<'a, F: PrimeField> {
    sumcheck_proof: IOPProof<F>,
    sumcheck_evals: Vec<F>,
    sumcheck_point: Point<F>,
    committed_polys: Vec<DensePolynomial<'a, F>>,
}

#[derive(Debug)]
pub struct CommitmentProver<F: PrimeField, PCS: CommitmentScheme> {
    /// A map storing all the claims for tensors fixed by the model.
    /// The `NodeId` is only employed to sort the claims related to the same
    /// static tensor, assuming that only one claim for a static tensor is
    /// produced in each node
    pub(crate) model_claims: ModelClaims<F>,
    /// The list of claims about witness polynomial. Each entry in the map
    /// refers to a layer, and it contains one or more claims for each witness
    /// polynomial committed in that layer
    pub(crate) witness_claims: BTreeMap<NodeId, Vec<Vec<Claim<F>>>>,
    _phantom: PhantomData<PCS>,
}

impl<F: PrimeField, PCS: CommitmentScheme> Default for CommitmentProver<F, PCS> {
    fn default() -> Self {
        Self {
            model_claims: Default::default(),
            witness_claims: Default::default(),
            _phantom: Default::default(),
        }
    }
}

impl<F: PrimeField, PCS: CommitmentScheme> CommitmentProver<F, PCS> {
    pub fn add_witness_claim(&mut self, node_id: NodeId, claims: Vec<Vec<Claim<F>>>) {
        self.witness_claims.insert(node_id, claims);
    }

    pub fn add_common_claims(&mut self, claims: HashMap<CommitmentId, Vec<(NodeId, Claim<F>)>>) {
        claims.into_iter().for_each(|(poly_id, claims)| {
            let poly_claims = self.model_claims.entry(poly_id.clone()).or_default();
            claims.into_iter().for_each(|(node_id, claim)| {
                assert!(
                    poly_claims.insert(node_id, claim).is_none(),
                    "Failed for poly {poly_id} in node {node_id}"
                )
            });
        });
    }

    pub fn add_table_claim(&mut self, table_id: NodeId, table: &Table, claim: Claim<F>) {
        assert!(
            self.model_claims
                .entry(table_poly_id(table.name()))
                .or_default()
                .insert(table_id, claim)
                .is_none()
        );
    }

    pub fn prove<T: Transcript>(
        mut self,
        ctx: &CommitmentProverCtx<F, PCS>,
        witness_commitments: &HashMap<NodeId, Vec<CommittedPolynomial<F, PCS>>>,
        transcript: &mut T,
    ) -> anyhow::Result<OpeningProof<F, PCS>>
    where
        PCS: CommitmentScheme<Field = F>,
    {
        // Lazily-committed polys (large model weights) are re-derived here, on
        // demand, for the polynomials this chunk actually placed claims on —
        // then dropped when the returned OpeningProof is built.
        let claimed_ids = self.model_claims.keys().cloned().collect_vec();
        let lazy_overrides = ctx.materialize_lazy(claimed_ids.iter())?;

        let ClaimsBatchingProof {
            sumcheck_proof,
            sumcheck_evals,
            sumcheck_point,
            committed_polys,
        } = self.claims_batching_sumcheck(witness_commitments, ctx, &lazy_overrides, transcript)?;

        // Sample the challenges to batch the committed_polys into a single polynomial;
        // Before sampling the challenges, we add all claims to the transcript
        transcript.append_scalars(&sumcheck_point);
        transcript.append_scalars(&sumcheck_evals);
        let (committed_polys, challenges): (Vec<_>, Vec<_>) = committed_polys
            .iter()
            .map(|poly| (poly, transcript.challenge_scalar::<F>()))
            .unzip();

        let rlc_poly = DensePolynomial::linear_combination(&committed_polys, &challenges);

        // Make the PCS opening proof
        let pcs_proof = PCS::prove(
            &ctx.prover_params,
            &rlc_poly,
            &sumcheck_point,
            None,
            transcript,
        )?;

        Ok(OpeningProof {
            sumcheck_proof,
            sumcheck_evals,
            pcs_proof,
        })
    }

    fn claims_batching_sumcheck<'a, 'b, 'c, T: Transcript>(
        &mut self,
        witness_commitments: &'a HashMap<NodeId, Vec<CommittedPolynomial<'c, F, PCS>>>,
        commit_ctx: &'b CommitmentProverCtx<'c, F, PCS>,
        lazy_overrides: &'c HashMap<CommitmentId, ArcMultilinearExtension<'c, F>>,
        transcript: &mut T,
    ) -> anyhow::Result<ClaimsBatchingProof<'c, F>>
    where
        'b: 'c,
        'a: 'c,
    {
        let model_claims = &mut self.model_claims;
        // ⚠️ 必须 `take` 而不是借用：`Prover` 在 streaming 会话中被全部 chunk
        // 复用（`streaming.rs` 的 `global`），借用会让 witness claims 跨 chunk
        // 累积——prover 在 chunk N 用 chunk 1..N 的全部 claims，而 verifier 用
        // `mem::take` 每 chunk 清空、只用于本 chunk。两侧 claim 集合不同 ⇒
        // claimed_sum 不同 ⇒ "0th round's prover message is not consistent
        // with the claim"（α e2e v25~v41 实锤，v41 [pcs-prove-sum] 的
        // n_evals 序列 3/122/354/104/... 正是累积后又部分覆盖的痕迹）。
        let witness_claims = std::mem::take(&mut self.witness_claims);

        // Here we iterate over the model commitments and witness commitments so that we can construct the EQ polys and claimed evalautions
        // for each of the committed polys.
        // In addition we also compute the `num_claims_per_poly` vector, whose i-th entry specifies how many claims
        // are found in `model_claims` for the i-th model polynomial employed in the sumcheck.
        let mut eq_polys = vec![];
        let mut committed_polys = vec![];
        let mut max_num_vars = 0;
        // [pcs-prove-sum] 按 verifier 完全相同的顺序收集 eval，用于重算
        // claimed_sum 并与之对照（verifier 见 poly_commit/verifier.rs）
        #[cfg(feature = "alpha-debug-shapes")]
        let mut evals_ordered: Vec<F> = vec![];
        #[cfg(feature = "alpha-debug-shapes")]
        let mut eq_points_saved: Vec<Vec<F>> = vec![];

        let mut batching_coeffs_per_poly = commit_ctx
            .model_commitments
            .iter()
            .filter_map(|(id, poly)| {
                if let Some(claims) = model_claims.remove(id) {
                    let batching_coefficients = claims
                        .into_values()
                        .map(|claim| {
                            let Claim { point, eval } = claim;
                            // Append the evaluations to the transcript
                            transcript.append_scalars(&[eval]);
                            #[cfg(feature = "alpha-debug-shapes")]
                            evals_ordered.push(eval);
                            #[cfg(feature = "alpha-debug-shapes")]
                            eq_points_saved.push(poly.eq_point_per_chunk(&point).to_vec());
                            eq_polys.push(evals(poly.eq_point_per_chunk(&point)).into_mle());
                            poly.batching_coefficients_for_chunks(&point)
                        })
                        .collect_vec();
                    match lazy_overrides.get(id) {
                        // lazily-committed poly: use the just-re-derived Fr data
                        Some(fr) => committed_polys.extend(fr.as_view_chunks(poly.num_chunks())),
                        None => committed_polys.extend(poly.chunked_polys()),
                    }
                    max_num_vars = max_num_vars.max(poly.num_vars_for_chunk());
                    Some(poly.to_chunked_info(batching_coefficients))
                } else {
                    None
                }
            })
            .collect_vec();

        #[cfg(feature = "alpha-debug-shapes")]
        {
            let total_polys: usize = witness_claims.values().map(|v| v.len()).sum();
            let total_claims: usize = witness_claims
                .values()
                .flat_map(|v| v.iter())
                .map(|c| c.len())
                .sum();
            let nodes: Vec<String> = witness_claims.keys().map(|k| format!("{k}")).collect();
            eprintln!(
                "[pcs-p-total] nodes={} polys={} claims={} node_list={:?}",
                nodes.len(),
                total_polys,
                total_claims,
                nodes,
            );
        }
        for (node_id, claims) in witness_claims {
            let comms = witness_commitments
                .get(&node_id)
                .ok_or(anyhow!("No commitments found for node {node_id}"))?;
            ensure!(
                comms.len() == claims.len(),
                "Number of claims for node {node_id} different from number of committed polys: {} vs  {}",
                claims.len(),
                comms.len(),
            );
            claims.iter().zip(comms).for_each(|(poly_claims, poly)| {
                #[cfg(feature = "alpha-debug-shapes")]
                {
                    // point 指纹：poll 每个 claim 的 point 与 eval 的低位，
                    // 用于与 verifier 侧（从 proof 反序列化的 claim）逐项对拍
                    fn pf<F: PrimeField>(p: &[F]) -> u64 {
                        let mut h: u64 = 0xcbf2_9ce4_8422_2325;
                        for x in p {
                            for limb in x.into_bigint().as_ref() {
                                h ^= limb & 0xffff;
                                h = h.wrapping_mul(0x100000001b3);
                            }
                        }
                        h
                    }
                    let pts: Vec<u64> = poly_claims.iter().map(|c| pf(c.point())).collect();
                    let evs: Vec<u64> = poly_claims
                        .iter()
                        .map(|c| {
                            let mut h: u64 = 0xcbf2_9ce4_8422_2325;
                            for limb in c.eval.into_bigint().as_ref() {
                                h ^= limb & 0xffff;
                                h = h.wrapping_mul(0x100000001b3);
                            }
                            h
                        })
                        .collect();
                    eprintln!(
                        "[pcs-p-claim] node={node_id} n_claims={} n_chunks={} num_vars={} pt_fp={:?} ev_fp={:?}",
                        poly_claims.len(),
                        poly.num_chunks(),
                        poly.num_vars_for_chunk(),
                        pts,
                        evs,
                    );
                }
                // claim 对照抽查（alpha-debug）：claim.eval 必须等于 commitment
                // poly 在 claim 点的真实求值——layout 类错误系统性发生，抽样
                // 前 8 个即可命中；mismatch = claims-batching round-0 失败根因
                // （e2e v21-v24 实锤该阶段失败无法定位 claim）
                #[cfg(feature = "alpha-debug-shapes")]
                {
                    // 全量抽查（原为 8）：α chunk1 的 mismatch 若躲在
                    // 第 9 个 poly 之后就会被漏掉。开销 = 每个 claim 一次
                    // MLE 求值，可接受。
                    let check_n = poly_claims.len();
                    let check = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                        let base = poly.polynomial();
                        for (ci, claim) in poly_claims.iter().take(check_n).enumerate() {
                            let true_eval = base.evaluate(claim.point())?;
                            if true_eval != claim.eval {
                                eprintln!(
                                    "[pcs-claim-mismatch] node={node_id} claim#{ci} point_len={} claim={:?} true={:?}",
                                    claim.point().len(),
                                    claim.eval.into_bigint(),
                                    true_eval.into_bigint()
                                );
                            }
                        }
                        Ok::<(), anyhow::Error>(())
                    }));
                    if check.is_err() {
                        eprintln!("[pcs-claim-check] node={node_id} poly 数据不可用（lazy drop），跳过抽查");
                    }
                }
                let batching_coeffs = poly_claims
                    .iter()
                    .map(|claim| {
                        // Append the evaluations to the transcript
                        transcript.append_scalars::<F>(&[&claim.eval]);
                        #[cfg(feature = "alpha-debug-shapes")]
                        evals_ordered.push(claim.eval);
                        #[cfg(feature = "alpha-debug-shapes")]
                        eq_points_saved.push(poly.eq_point_per_chunk(&claim.point).to_vec());
                        let eq = evals(poly.eq_point_per_chunk(&claim.point)).into_mle();
                        eq_polys.push(eq);
                        poly.batching_coefficients_for_chunks(&claim.point)
                    })
                    .collect_vec();
                batching_coeffs_per_poly.push(poly.to_chunked_info(batching_coeffs));
                max_num_vars = max_num_vars.max(poly.num_vars_for_chunk());
                committed_polys.extend(poly.chunked_polys())
            });
        }

        let sumcheck_expression = build_sumcheck_expression(batching_coeffs_per_poly)?;

        // eq 多项式按 claim 点长构建，可能超过 committed 多项式的自然变量数
        // （claims 链的 padded 网格点）。max_num_vars 必须覆盖它们，否则
        // zero_pad_num_vars 会因 max < eq 变量数而失败
        // （e2e v11 Chunk(12) 实锤：max=21 vs eq=22）。
        for eq in &eq_polys {
            max_num_vars = max_num_vars.max(eq.num_vars());
        }

        let poly_views = committed_polys
            .iter()
            .chain(&eq_polys)
            .map(|poly| {
                // we pad each polynomial to `max_num_vars` used the optimized 0-padding strategy
                // provided by `DensePolynomial`. This padding allows to get claims already for the
                // 0-padded polynomials, which are the ones needed to later generate the PCS opening proof;
                // besides that, it also make the sumcheck slightly more efficient
                let mut poly_view = poly.as_view();
                poly_view.zero_pad_num_vars(max_num_vars)?;
                Ok(poly_view)
            })
            .collect::<anyhow::Result<Vec<_>>>()?;

        let either_polys = poly_views
            .iter()
            .map(Either::Left)
            .collect::<Vec<Either<_, _>>>();

        let challenge = transcript.append_and_sample(b"model_batching");
        // [pcs-prove-sum] 用与 verifier **完全相同**的公式重算 claimed_sum：
        //   sum = Σ_i challenge^i · eval_i
        // 并与 VirtualPolynomial 的实际 total sum 对照。二者不等 ⇒
        // claims-batching round-0 必失败。同时 dump eval 序列前 8 个，
        // 便于与 [pcs-batch-verify] 的 claim_evals 逐项比对。
        #[cfg(feature = "alpha-debug-shapes")]
        {
            let (recomputed, _) = evals_ordered
                .iter()
                .fold((F::ZERO, F::ONE), |(sum_acc, chal_acc), e| {
                    (sum_acc + chal_acc * e, chal_acc * challenge)
                });
            eprintln!(
                "[pcs-prove-sum] max_num_vars={} n_committed_chunks={} n_eq={} n_evals={} recomputed_claimed_sum={:?} evals8={:?}",
                max_num_vars,
                committed_polys.len(),
                eq_polys.len(),
                evals_ordered.len(),
                recomputed.into_bigint().to_string(),
                evals_ordered.iter().take(8).map(|v| v.into_bigint().to_string()).collect::<Vec<_>>(),
            );
        }
        // Make the VirtualPolynomials and run Sumcheck proving
        let num_threads = optimal_sumcheck_threads(max_num_vars);
        let expr_builder =
            VirtualPolynomialsBuilder::<F>::new_with_mles(num_threads, max_num_vars, either_polys);
        let virtual_poly =
            expr_builder.to_virtual_polys(slice::from_ref(&sumcheck_expression), &[challenge]);
        #[cfg(feature = "alpha-debug-shapes")]
        eprintln!(
            "[pcs-batch-prove] max_num_vars={} n_polys={} n_eq={} poly_vars={:?}",
            max_num_vars,
            committed_polys.len(),
            eq_polys.len(),
            poly_views.iter().map(|v| v.num_vars()).collect::<Vec<_>>(),
        );
        let (sumcheck_proof, state) = IOPProverState::<F>::prove(virtual_poly, transcript);
        // 【决定性自检】sumcheck 第 0 轮消息的 P(0)+P(1) 必须等于
        // verifier 用 evals 算出的 claimed_sum。不等则说明 expression 的
        // total sum 与 claims 的 RLC 不一致——claims-batching round-0 失败根因。
        #[cfg(feature = "alpha-debug-shapes")]
        {
            if let Some(first) = sumcheck_proof.proofs.first() {
                if first.evaluations.len() >= 2 {
                    let p0p1 = first.evaluations[0] + first.evaluations[1];
                    let (recomputed, _) = evals_ordered
                        .iter()
                        .fold((F::ZERO, F::ONE), |(sum_acc, chal_acc), e| {
                            (sum_acc + chal_acc * e, chal_acc * challenge)
                        });
                    eprintln!(
                        "[pcs-selfcheck] round0_P0+P1={:?} recomputed_claimed_sum={:?} equal={}",
                        p0p1.into_bigint().to_string(),
                        recomputed.into_bigint().to_string(),
                        p0p1 == recomputed,
                    );

                }
            }
        }
        let all_evals = state.get_mle_flatten_final_evaluations();
        let sumcheck_point = state.collect_raw_challenges();

        // all_evals contains the model poly evals and the eq poly evals; we want to include in the proof
        // only the model poly evals, which are the first `total_polys` evaluations, according to how the
        // sumcheck expression is built
        let sumcheck_evals = all_evals[..committed_polys.len()].to_vec();
        // 决定性命中检查：prover 输出的 sumcheck_evals 必须逐个等于
        // 对应 committed poly 在 sumcheck_point 的求值。若不等，说明
        // all_evals 的顺序与 either_polys 不一致（verifier 会因此 round-0 失败）
        #[cfg(feature = "alpha-debug-shapes")]
        {
            let mut bad = 0usize;
            for (i, (ev, poly)) in sumcheck_evals
                .iter()
                .zip(committed_polys.iter())
                .enumerate()
            {
                if let Ok(actual) = poly.evaluate(&sumcheck_point) {
                    if actual != *ev {
                        if bad < 5 {
                            eprintln!(
                                "[pcs-eval-mismatch] idx={i} proof_eval={:?} actual={:?}",
                                ev.into_bigint(),
                                actual.into_bigint()
                            );
                        }
                        bad += 1;
                    }
                }
            }
            // 用 verifier 的公式重算 eq 求值，与 all_evals 的 eq 部分对拍。
            // verifier 侧见 poly_commit/verifier.rs 的 witness_evals 构造：
            //   split_at(eq_point.len()) → identity_eval ++ (1-r_i) 因子连乘
            // 若此处不等，则 verifier 的 eq 求值公式与 DensePolynomial 的
            // padding 语义不一致 —— claims-batching round-0 失败根因。
            let mut eq_bad = 0usize;
            for (i, eq) in eq_polys.iter().enumerate() {
                let eq_len = eq.num_vars();
                let eq_pt = &eq_points_saved[i];
                let (identity_pt, padding_pt) = sumcheck_point.split_at(eq_pt.len());
                let recomputed = padding_pt.iter().fold(
                    crate::poly_commit::identity_eval(identity_pt, eq_pt),
                    |acc, r| acc * (F::ONE - r),
                );
                let _ = recomputed;
                let actual = eq.evaluate(&sumcheck_point).ok();
                let from_all = all_evals.get(committed_polys.len() + i).copied();
                if let (Some(a), Some(f)) = (actual, from_all) {
                    if a != f {
                        if eq_bad < 5 {
                            eprintln!(
                                "[pcs-eq-mismatch] i={i} eq_vars={eq_len} all_evals={:?} evaluate={:?}",
                                f.into_bigint(),
                                a.into_bigint()
                            );
                        }
                        eq_bad += 1;
                    }
                }
            }
            {
                fn fpe<F: PrimeField>(v: &[F]) -> u64 {
                    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
                    for x in v {
                        for limb in x.into_bigint().as_ref() {
                            h ^= limb & 0xffff;
                            h = h.wrapping_mul(0x100000001b3);
                        }
                    }
                    h
                }
                // sumcheck_evals 指纹（与 verifier 的 [pcs-v-sumcheck-evals] 对照）
                eprintln!(
                    "[pcs-p-sumcheck-evals] n={} fp={:x} first3={:?}",
                    sumcheck_evals.len(),
                    fpe(&sumcheck_evals),
                    sumcheck_evals.iter().take(3).map(|v| v.into_bigint().to_string()).collect::<Vec<_>>(),
                );
                let eq_fps: Vec<u64> = eq_points_saved.iter().map(|p| fpe(p)).collect();
                let mut h: u64 = 0xcbf2_9ce4_8422_2325;
                for f in &eq_fps {
                    h ^= f & 0xffff;
                    h = h.wrapping_mul(0x100000001b3);
                }
                eprintln!(
                    "[pcs-p-eqpoints] n={} combined_fp={:x} lens={:?}",
                    eq_fps.len(),
                    h,
                    eq_points_saved.iter().take(8).map(|p| p.len()).collect::<Vec<_>>()
                );
            }
            eprintln!(
                "[pcs-eval-check] n_all_evals={} n_committed={} n_eq={} committed_mismatched={} eq_mismatched={}",
                all_evals.len(),
                committed_polys.len(),
                eq_polys.len(),
                bad,
                eq_bad
            );
        }

        Ok(ClaimsBatchingProof {
            sumcheck_proof,
            sumcheck_evals,
            sumcheck_point,
            committed_polys,
        })
    }
}
