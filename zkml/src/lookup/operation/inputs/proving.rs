//! Lookup proving methods.

use dp_crypto::{
    arkyper::transcript::Transcript,
    structs::{IOPProof, IOPProverState},
    util::optimal_sumcheck_threads,
    virtual_polys::VirtualPolynomialsBuilder,
};

use super::*;

// FPGA 对拍 dump（M3/M4 测试向量通道）：纯旁路，由 ZKML_FPGA_DUMP=<dir> 环境变量
// 触发（不进 feature，零编译侵入）；dump 失败只打警告，不影响证明路径。
// pub(crate)：P1 折叠向量导出（logup_gkr/prover.rs）复用此通道。
pub(crate) mod fpga_dump;

// M4 FPGA 桥（v1）：ZKML_FPGA_BRIDGE=<dir> 时 linking sumcheck 的轮消息计算
// 下发 op07_round kernel（独立 C++ host 进程 + 文件握手）；CPU 保留
// transcript 吸收/挑战采样/折叠。纯 CPU 路径（env 未设置）零影响。
// pub(crate)：P1 LogUp GKR 单层桥复用同一轮循环（logup_gkr/prover.rs）。
pub(crate) mod fpga_bridge;

#[derive(Debug, Clone)]
pub struct LookupSumcheckProof<F: PrimeField> {
    /// The sumcheck proof linking the lookup and the main computation.
    pub sumcheck_proof: IOPProof<F>,
    /// The evaluations of the witness MLEs at the sumcheck point.
    pub evaluations: Vec<F>,
    /// The final point from the sumcheck protocol.
    pub sumcheck_point: Vec<F>,
    /// The evaluation of the weight MLE at the sumcheck point, if applicable.
    pub weight_eval: Option<F>,
}

impl LookupInputConfig {
    /// This method proves the Sumcheck that links the lookup argument to the inputs/outputs of the layer. It takes in the MLEs of the witnesses used in the Sumcheck expression, the current claim, the point used in the lookup proof and optionally the MLE of the weights (if this is a normalisation variant). It returns the sumcheck proof and the evaluations of the witness MLEs at the sumcheck point.
    pub fn prove_linking_sumcheck<F, T>(
        &self,
        node_id: crate::graph::NodeId,
        mles: &[DensePolynomial<F>],
        transcript: &mut T,
        last_claim: &Claim<F>,
        logup_point: &[F],
        weight_mle: Option<DensePolynomial<F>>,
    ) -> Result<(LookupSumcheckProof<F>, Vec<F>)>
    where
        F: PrimeField,
        T: Transcript,
    {
        let variant = self.variant;
        let unpadded_input_shape = self.unpadded_input_shape();
        let (output_eq_point, mut batching_challenges) = unpadded_input_shape
            .compute_eq_point_and_batching_challenges::<F>(last_claim.point())?;

        // Now we squeeze the required challenges from the transcript, we always need the sum challenge so we squeeze that explicitly first.
        let sum_challenge = transcript.append_and_sample(b"sum");
        // We then get the other challenges required for batching from the variant, this is because different variants require different numbers of challenges depending on the number of checks they perform in the sumcheck and we want to avoid squeezing unnecessary challenges.
        let other_challenges: Vec<F> = variant.squeeze_sumcheck_challenges(transcript);
        // Arrange the challenges in the expected order
        batching_challenges.insert(0, sum_challenge);
        batching_challenges.extend(other_challenges);
        #[cfg(feature = "p1-debug")]
        {
            // P1 claim 来源探针：last_claim 的点长 + 评估值哈希（跨轮对比——
            // 张量已证明稳定，若 witness 稳定而 claim 逐轮不一致 → claim 链问题）
            let claim_point_len = last_claim.point().len();
            let claim_eval = last_claim.evaluation();
            let mut ch: u64 = 0xcbf2_9ce4_8422_2325;
            for x in last_claim.point() {
                ch ^= (*x).into_bigint().as_ref().iter().fold(0u64, |a, b| a ^ (b & 0xffff));
                ch = ch.wrapping_mul(0x100000001b3);
            }
            ch ^= claim_eval.into_bigint().as_ref().iter().fold(0u64, |a, b| a ^ (b & 0xffff));
            ch = ch.wrapping_mul(0x100000001b3);
            eprintln!(
                "[p1-claim-src] node={node_id} point_len={claim_point_len} eval_hash={ch:#x} eval={:?}",
                claim_eval.into_bigint()
            );
        }
        #[cfg(feature = "p1-debug")]
        eprintln!(
            "[p1-linking] PROVE node={node_id} claim={:?} sum_ch={:?} other_ch={:?} mles={} lens={:?} logup_point0={:?}",
            last_claim.evaluation().into_bigint(),
            sum_challenge.into_bigint(),
            batching_challenges.iter().skip(1).map(|c| c.into_bigint()).collect::<Vec<_>>(),
            mles.len(),
            mles.iter().map(|m| m.len()).collect::<Vec<_>>(),
            logup_point.first().map(|f| f.into_bigint()),
        );

        // The MLEs are presumed to be provided in the order of the Sumcheck expression so all we need to do is construct the eq polys required.
        let eq_polys = variant.build_eq_polys(
            &output_eq_point,
            logup_point,
            ceil_log2(unpadded_input_shape.dim(-1)),
        );

        let mut either_mles = mles
            .iter()
            .chain(eq_polys.iter())
            .map(Either::Left)
            .collect::<Vec<_>>();

        if let Some(weight) = weight_mle.as_ref() {
            either_mles.push(Either::Left(weight));
        }

        // Build the virtual polynomials
        let num_vars = output_eq_point.len();
        let num_threads = optimal_sumcheck_threads(num_vars);
        let expression = self.build_full_sumcheck_expression::<F>();

        // P1 hunting: run the brute-force self-check (sum over the hypercube vs
        // the claim) on the polynomials AS SEEN BY THIS CALL — a mismatch here
        // means the witness data is inconsistent with the claim (transcript is
        // already ruled out by the [p1-linking] dumps matching on both sides).
        #[cfg(any(test, feature = "p1-debug"))]
        {
            self.debug_linking_sumcheck(
                node_id,
                mles,
                last_claim,
                &weight_mle,
                &batching_challenges,
                &eq_polys,
            )?;
        }

        let virtual_poly_builder =
            VirtualPolynomialsBuilder::<F>::new_with_mles(num_threads, num_vars, either_mles);
        let virtual_poly = virtual_poly_builder
            .to_virtual_polys(std::slice::from_ref(&expression), &batching_challenges);

        // M4 FPGA 桥（v1）hook：轮消息计算下发 op07_round kernel；CPU 保留
        // transcript 吸收/挑战采样/折叠。env 未设置或实例不适配 → None → 纯 CPU
        // prove（零影响）；桥中途失败 → 报错（transcript 已写字节，静默回退会
        // 产出无效证明）。桥成功路径同时做纯 CPU 影子对拍 → verdict.txt。
        let bridged = fpga_bridge::maybe_prove_linking::<F, T>(
            node_id,
            mles,
            &eq_polys,
            weight_mle.as_ref(),
            &expression,
            &batching_challenges,
            num_vars,
            num_threads,
            transcript,
        );
        let (sumcheck_proof, mut evaluations, sumcheck_point) = match bridged {
            Some(Ok(res)) => (res.proof, res.final_evals, res.challenges),
            Some(Err(e)) => panic!("[fpga-bridge] instance failed: {e}"),
            None => {
                let (proof, state) = IOPProverState::<F>::prove(virtual_poly, transcript);
                let evaluations = state.get_mle_flatten_final_evaluations();
                let sumcheck_point = state.collect_raw_challenges();
                // FPGA 对拍 dump（旁路，env 未设置时零开销；失败仅警告）：
                // dump 全局表 (mles++eq_polys++weight) / 单项式调度表 / claimed_sum(直算 MAC) /
                // 每轮轮消息+挑战 / 终点求值，供 op05_mle_mac / op06_fixlow 逐位对拍。
                fpga_dump::maybe_dump(
                    node_id,
                    mles,
                    &eq_polys,
                    weight_mle.as_ref(),
                    &expression,
                    &batching_challenges,
                    num_vars,
                    num_threads,
                    &proof,
                    &state.challenges,
                    &evaluations,
                    &sumcheck_point,
                );
                (proof, evaluations, sumcheck_point)
            }
        };

        let weight_eval = if weight_mle.is_some() {
            // In this case the final evaluation is the evaluation for the weight tensor so we pop it off the end
            let final_eval = evaluations
                .pop()
                .ok_or(anyhow!("No evaluations present in lookup sumcheck proof"))?;
            Some(final_eval)
        } else {
            None
        };

        // Remove the eq poly evaluations from the list of evaluations
        evaluations.truncate(evaluations.len() - eq_polys.len());

        Ok((
            LookupSumcheckProof {
                sumcheck_proof,
                evaluations,
                sumcheck_point,
                weight_eval,
            },
            batching_challenges,
        ))
    }
}

#[cfg(any(test, feature = "p1-debug"))]
mod test_utils {

    use dp_crypto::utils::eval_by_expr_with_instance;

    use super::*;
    use crate::lookup::operation::variant::LookupExpressions;

    impl LookupInputConfig {
        pub(crate) fn debug_linking_sumcheck<F>(
            &self,
            node_id: crate::graph::NodeId,
            mles: &[DensePolynomial<F>],
            last_claim: &Claim<F>,
            weight_mle: &Option<DensePolynomial<F>>,
            batching_challenges: &[F],
            eq_polys: &[DensePolynomial<F>],
        ) -> Result<()>
        where
            F: PrimeField,
        {
            let unpadded_input_shape = self.unpadded_input_shape();
            let variant = self.variant;
            let chunking_info = self.chunking_info();
            let total_chunks = self.number_of_chunks();

            let output_witnesses_per_chunk = chunking_info.total_outputs_per_chunk();
            let total_output_witnesses = total_chunks * output_witnesses_per_chunk;

            let total_witnesses =
                total_chunks * variant.additional_witnesses_per_chunk() + total_output_witnesses;

            // P1：核对 sumcheck 表达式里的 WitIn 索引与实际 mles 列数是否对齐。
            // total_witnesses 是 output_linking_eq 的 WitIn 索引；若它 != mles.len()，
            // 表达式索引的就不是 eq poly 而是某个 witness 列（或越界读取）。
            #[cfg(feature = "p1-debug")]
            if std::env::var("ZKML_P1_VERBOSE").is_ok() {
                eprintln!(
                    "[p1-idx] node={node_id} total_chunks={total_chunks} \
                     additional={} out_per_chunk={} total_out_wit={total_output_witnesses} \
                     total_witnesses={total_witnesses} mles_len={} eq_polys_len={} \
                     all_mle_evals_len={}",
                    variant.additional_witnesses_per_chunk(),
                    output_witnesses_per_chunk,
                    mles.len(),
                    eq_polys.len(),
                    mles.len() + eq_polys.len() + usize::from(weight_mle.is_some()),
                );
            }

            let mut total_norm = F::ZERO;
            let mut total_input = F::ZERO;
            let mut total_output = F::ZERO;
            let mut total_sum = F::ZERO;
            // P1 诊断：把 output_part 的逐点值按 eval_idx 二分累加（每 chunk 单独
            // 划分后再按同一 chunk challenge 加权），用于判断误差是全表均匀还是
            // 局部（padding 区）集中。仅 p1-debug 构建计算。
            #[cfg(feature = "p1-debug")]
            let mut output_halves = [F::ZERO; 2];

            for current_chunk in 0..total_chunks {
                let LookupExpressions {
                    value,
                    prod_selector,
                    clamping_expression,
                    squared_clamping_expression,
                    sum,
                } = variant.build_lookup_output_expressions::<F>(current_chunk, chunking_info);

                let output_linking_eq = Expression::<F>::WitIn(total_witnesses as u16);
                let lookup_linking_eq = Expression::<F>::WitIn((total_witnesses + 1) as u16);

                let final_dim_size = unpadded_input_shape.dim(-1);
                let final_dim_log = ceil_log2(final_dim_size);
                let pow_two: F = (1i64 << final_dim_log).to_field();

                let prod_expression =
                    clamping_expression.clone() + prod_selector.clone() * value.clone();
                let mut output_part = output_linking_eq * prod_expression.clone();

                let mut all_mle_evals = mles
                    .iter()
                    .map(|either_mle| either_mle.evals())
                    .chain(eq_polys.iter().map(|eq_poly| eq_poly.evals()))
                    .collect::<Vec<Vec<F>>>();
                if let Some(weight) = weight_mle.as_ref() {
                    all_mle_evals.push(weight.evals());

                    output_part *= Expression::<F>::WitIn(all_mle_evals.len() as u16 - 1)
                }

                if matches!(variant, LookupVariant::GLU) {
                    output_part *= Expression::<F>::WitIn(
                        total_output_witnesses as u16 + current_chunk as u16,
                    );
                }
                let total_len = all_mle_evals[0].len();

                let sum_part = sum * lookup_linking_eq.clone();

                let mut chunk_magnitude = F::ZERO;
                let mut chunk_norm_sum = F::ZERO;
                let mut chunk_input = F::ZERO;
                let mut chunk_output = F::ZERO;
                let mut chunk_sum_part = F::ZERO;
                // P1 诊断：前半 / 后半累加（分界 = total_len/2）
                #[cfg(feature = "p1-debug")]
                let mut chunk_output_halves = [F::ZERO; 2];
                #[cfg(feature = "p1-debug")]
                let half_split = total_len / 2;

                for eval_idx in 0..total_len {
                    let evals_at_idx = all_mle_evals
                        .iter()
                        .map(|mle_evals| mle_evals[eval_idx])
                        .collect::<Vec<F>>();

                    let output_eval_result = eval_by_expr_with_instance(
                        &[],
                        &evals_at_idx,
                        &[],
                        &[],
                        batching_challenges,
                        &output_part,
                    );

                    // P1：idx==0 处把 output_part 的实际构成打印出来，用于与
                    // 离线 Python 复算对齐（确认 WitIn 索引 → 哪个数组）。
                    #[cfg(feature = "p1-debug")]
                    if eval_idx == 0 && std::env::var("ZKML_P1_VERBOSE").is_ok() {
                        let tw = total_witnesses;
                        let g = |i: usize| {
                            evals_at_idx.get(i).map(|v| format!("{:?}", v.into_bigint()))
                                .unwrap_or_else(|| "OOB".into())
                        };
                        eprintln!(
                            "[p1-part0] node={node_id} total_witnesses={tw} n_evals={} \
                             out_part={:?} eval_by_expr={:?} \
                             w[0]={} w[tw]={} w[tw+1]={}",
                            evals_at_idx.len(),
                            {
                                // 手算 output_part = w[tw] * (clamp + 1 * w[0])
                                // clamp=0 时即 w[tw]*w[0]
                                let a = evals_at_idx.get(tw).copied().unwrap_or(F::ZERO);
                                let b = evals_at_idx.first().copied().unwrap_or(F::ZERO);
                                format!("{:?}", (a * b).into_bigint())
                            },
                            output_eval_result.into_bigint(),
                            g(0),
                            g(tw),
                            g(tw + 1),
                        );
                    }

                    let sum_part_result = eval_by_expr_with_instance(
                        &[],
                        &evals_at_idx,
                        &[],
                        &[],
                        batching_challenges,
                        &sum_part,
                    );

                    if matches!(
                        variant,
                        LookupVariant::Normalisation { .. } | LookupVariant::Softmax { .. }
                    ) {
                        let normalisation_eq = Expression::<F>::WitIn((total_witnesses + 2) as u16);

                        let sum_part = normalisation_eq.clone() * prod_expression.clone();

                        let sum_eval_result = pow_two
                            * eval_by_expr_with_instance(
                                &[],
                                &evals_at_idx,
                                &[],
                                &[],
                                batching_challenges,
                                &sum_part,
                            );

                        chunk_norm_sum += sum_eval_result;

                        if matches!(variant, LookupVariant::Normalisation { .. }) {
                            // In order to keep te total degree of the sumcheck polynomial low we compute the squared product expression here
                            // as the prod_selector is boolean this is fine

                            let prod_squared_expression = squared_clamping_expression.clone()
                                + prod_selector.clone() * value.clone() * value.clone();

                            let magnitude_part =
                                normalisation_eq.clone() * prod_squared_expression.clone();

                            let magnitude_eval_result = pow_two
                                * eval_by_expr_with_instance(
                                    &[],
                                    &evals_at_idx,
                                    &[],
                                    &[],
                                    batching_challenges,
                                    &magnitude_part,
                                );

                            let input_chunk_expression = Expression::<F>::WitIn(
                                (total_output_witnesses + current_chunk) as u16,
                            );
                            let scaling_witness_expression = Expression::<F>::WitIn(
                                (total_output_witnesses + total_chunks + current_chunk) as u16,
                            );

                            let input_part = input_chunk_expression
                                * scaling_witness_expression
                                * lookup_linking_eq.clone();

                            let input_eval_result = eval_by_expr_with_instance(
                                &[],
                                &evals_at_idx,
                                &[],
                                &[],
                                batching_challenges,
                                &input_part,
                            );
                            chunk_magnitude += magnitude_eval_result;
                            chunk_input += input_eval_result;
                        }
                    }

                    chunk_output += output_eval_result;
                    #[cfg(feature = "p1-debug")]
                    {
                        chunk_output_halves[usize::from(eval_idx >= half_split)] += output_eval_result;
                    }
                    chunk_sum_part += sum_part_result;
                }
                #[cfg(feature = "p1-debug")]
                {
                    let scaled = batching_challenges[1 + current_chunk];
                    output_halves[0] += chunk_output_halves[0] * scaled;
                    output_halves[1] += chunk_output_halves[1] * scaled;
                }
                total_norm +=
                    (chunk_norm_sum + chunk_magnitude) * batching_challenges[1 + current_chunk];
                total_input += chunk_input * batching_challenges[1 + current_chunk];
                total_output += chunk_output * batching_challenges[1 + current_chunk];
                total_sum += chunk_sum_part * batching_challenges[0];
            }

            // P1 对照探针：正常轮次下也把同一批量打印出来（仅 ZKML_P1_VERBOSE
            // 且 p1-debug 时），用于反推「正确」的列语义与前后半比值基线。
            #[cfg(feature = "p1-debug")]
            if std::env::var("ZKML_P1_VERBOSE").is_ok() {
                let claim_eval = last_claim.evaluation();
                let claim_point = last_claim.point();
                let total_len = mles.first().map(|m| m.evals().len()).unwrap_or(0);
                let eq0_evals = eq_polys.first().map(|p| p.evals()).unwrap_or_default();
                let eq0_sum: F = eq0_evals.iter().copied().sum();
                let col_sums: Vec<String> = mles
                    .iter()
                    .map(|m| {
                        let evals = m.evals();
                        let s = evals
                            .iter()
                            .zip(eq0_evals.iter())
                            .fold(F::ZERO, |acc, (v, eq)| acc + *v * *eq);
                        format!("{:?}", s.into_bigint())
                    })
                    .collect();
                let col_evals: Vec<String> = mles
                    .iter()
                    .enumerate()
                    .map(|(i, m)| match m.evaluate(claim_point) {
                        Ok(v) => format!("{:?}", v.into_bigint()),
                        Err(_) => format!("ERR({i})"),
                    })
                    .collect();
                let col_lens: Vec<usize> = mles.iter().map(|m| m.len()).collect();
                let heads: Vec<String> = (0..2)
                    .map(|idx| {
                        mles.get(idx)
                            .map(|m| {
                                m.evals()
                                    .iter()
                                    .take(3)
                                    .map(|v| format!("{:?}", v.into_bigint()))
                                    .collect::<Vec<_>>()
                                    .join(",")
                            })
                            .unwrap_or_default()
                    })
                    .collect();
                let ok = total_output == claim_eval;
                eprintln!(
                    "[p1-selfcheck-ok] node={node_id} equal={ok} mles={} eq_polys={} challs={} total_len={total_len} claim_pt_len={} col_lens={col_lens:?} col0_head={:?} col1_head={:?}",
                    mles.len(),
                    eq_polys.len(),
                    batching_challenges.len(),
                    claim_point.len(),
                    heads.first().cloned().unwrap_or_default(),
                    heads.get(1).cloned().unwrap_or_default(),
                );
                eprintln!(
                    "[p1-selfcheck-ok] node={node_id} total_out={:?} claim={:?} out_first_half={:?} out_second_half={:?} eq0_sum={:?}",
                    total_output.into_bigint(),
                    claim_eval.into_bigint(),
                    output_halves[0].into_bigint(),
                    output_halves[1].into_bigint(),
                    eq0_sum.into_bigint(),
                );
                eprintln!(
                    "[p1-selfcheck-ok] node={node_id} col_sums=[{}] col_evals=[{}]",
                    col_sums.join(","),
                    col_evals.join(","),
                );
            }

            if total_output != last_claim.evaluation() {
                // P1 逐列分解探针（p1-debug）：只在失败时计算，正常轮次零开销。
                //
                // 目标：判定 total_output 与 claim 的差值是
                //   (1) 全表均匀（输入/挑战整体错位），还是
                //   (2) padding 区集中（padding 修正缺失），
                //   (3) 某一 witness 列被污染/错位。
                //
                // 约定：eq_polys[0] 是 build_eq_polys 返回的第一个 eq poly，
                // 对应 output_linking_eq（其 evals 作用于 last_claim.point()）。
                #[cfg(feature = "p1-debug")]
                {
                    let claim_eval = last_claim.evaluation();
                    let claim_point = last_claim.point();
                    // 与循环内 all_mle_evals[0].len() 等价（mles[0] 的 padded 长度）
                    let last_total_len = mles.first().map(|m| m.evals().len()).unwrap_or(0);

                    // (a) 前半 / 后半子和
                    eprintln!(
                        "[p1-selfcheck-halves] node={node_id} total_len={last_total_len} half_split={} out_first_half={:?} out_second_half={:?} sum={:?} claim={:?}",
                        last_total_len / 2,
                        output_halves[0].into_bigint(),
                        output_halves[1].into_bigint(),
                        total_output.into_bigint(),
                        claim_eval.into_bigint(),
                    );

                    // (b) 每列 output_linking_eq 加权和 + 各点求值
                    let eq0_evals = eq_polys.first().map(|p| p.evals()).unwrap_or_default();
                    let eq0_sum: F = eq0_evals.iter().copied().sum();
                    let col_sums: Vec<F> = mles
                        .iter()
                        .map(|m| {
                            let evals = m.evals();
                            evals
                                .iter()
                                .zip(eq0_evals.iter())
                                .fold(F::ZERO, |acc, (v, eq)| acc + *v * *eq)
                        })
                        .collect();
                    let col_evals_at_claim_point: Vec<F> = mles
                        .iter()
                        .map(|m| m.evaluate(claim_point).unwrap_or(F::ZERO))
                        .collect();
                    eprintln!(
                        "[p1-selfcheck-cols] node={node_id} n_cols={} col_sums={:?} col_evals_at_claim_point={:?} eq0_sum={:?}",
                        mles.len(),
                        col_sums.iter().map(|v| format!("{:?}", v.into_bigint())).collect::<Vec<_>>(),
                        col_evals_at_claim_point
                            .iter()
                            .map(|v| format!("{:?}", v.into_bigint()))
                            .collect::<Vec<_>>(),
                        eq0_sum.into_bigint(),
                    );

                    // (c) 结构和列首元素（判断污染/错位）
                    let col_lens: Vec<usize> = mles.iter().map(|m| m.len()).collect();
                    let head = |idx: usize| -> Vec<String> {
                        mles.get(idx)
                            .map(|m| {
                                let evals = m.evals();
                                evals
                                    .iter()
                                    .take(3)
                                    .map(|v| format!("{:?}", v.into_bigint()))
                                    .collect()
                            })
                            .unwrap_or_default()
                    };
                    eprintln!(
                        "[p1-selfcheck-meta] node={node_id} mles={} eq_polys={} challs={} total_len={last_total_len} claim_pt_len={} col_lens={:?} col0_head={:?} col1_head={:?}",
                        mles.len(),
                        eq_polys.len(),
                        batching_challenges.len(),
                        claim_point.len(),
                        col_lens,
                        head(0),
                        head(1),
                    );

                    // (d) 每列在 claim 点的求值（与 claim 并排，找哪一列语义正确）
                    let eval_at = mles
                        .iter()
                        .enumerate()
                        .map(|(i, m)| match m.evaluate(claim_point) {
                            Ok(v) => format!("{:?}", v.into_bigint()),
                            Err(_) => format!("ERR({i})"),
                        })
                        .collect::<Vec<String>>();
                    eprintln!(
                        "[p1-selfcheck-evalat] node={node_id} col_evals=[{}] claim_eval={:?}",
                        eval_at.join(","),
                        claim_eval.into_bigint(),
                    );

                    // (e) 原始数据 dump：把失败点完整数据写到 /tmp/p1_dump/，
                    // 供独立 Python 实现离线复算 sumcheck——这是唯一能终结
                    // 「所有同进程探针都一致但结果错」的方法（不再依赖同一份
                    // 代码自证）。ZKML_P1_DUMP=<dir> 可覆盖输出目录。
                    {
                        use std::io::Write as _;
                        let dir = std::env::var("ZKML_P1_DUMP")
                            .unwrap_or_else(|_| "/tmp/p1_dump".to_string());
                        let _ = std::fs::create_dir_all(&dir);
                        let path = format!("{dir}/node{node_id}.txt");
                        if let Ok(mut f) = std::fs::File::create(&path) {
                            writeln!(f, "# node={node_id} table={}", chunking_info.table().name()).ok();
                            writeln!(
                                f,
                                "# n_chunks={total_chunks} value_chunks={} zeroing_chunks={} shifted_chunks={}",
                                chunking_info.number_of_value_chunks(),
                                chunking_info.number_of_zeroing_chunks(),
                                chunking_info.number_of_shifted_chunks()
                            )
                            .ok();
                            writeln!(
                                f,
                                "# mles={} eq_polys={} challs={} total_len={last_total_len}",
                                mles.len(),
                                eq_polys.len(),
                                batching_challenges.len()
                            )
                            .ok();
                            writeln!(f, "claim_eval {}", claim_eval.into_bigint()).ok();
                            writeln!(f, "claim_point_len {}", claim_point.len()).ok();
                            for (i, c) in claim_point.iter().enumerate() {
                                writeln!(f, "claim_point {i} {}", c.into_bigint()).ok();
                            }
                            for (i, c) in batching_challenges.iter().enumerate() {
                                writeln!(f, "chall {i} {}", c.into_bigint()).ok();
                            }
                            writeln!(f, "total_norm {}", total_norm.into_bigint()).ok();
                            writeln!(f, "total_input {}", total_input.into_bigint()).ok();
                            writeln!(f, "total_output {}", total_output.into_bigint()).ok();
                            writeln!(f, "total_sum {}", total_sum.into_bigint()).ok();
                            writeln!(f, "eq0_sum {}", eq0_sum.into_bigint()).ok();

                            // P1 自洽校验：用与循环内完全相同的方式重算
                            // 「eq0 × mles[0]」的和（zeroing=0 时 output_part 应等于它），
                            // 与 total_output 并排打印。若二者不等，说明自检本身路径不一致；
                            // 若相等，说明离线 Python 复刻有误。
                            {
                                let mut s = F::ZERO;
                                let m0 = mles.first().map(|m| m.evals()).unwrap_or_default();
                                for (a, b) in m0.iter().zip(eq_polys.first().map(|p| p.evals()).unwrap_or_default().iter()) {
                                    s += *a * *b;
                                }
                                writeln!(f, "recheck_eq0_mle0 {}", s.into_bigint()).ok();
                                eprintln!(
                                    "[p1-recheck] node={node_id} eq0_mle0_sum={:?} total_output={:?} equal={}",
                                    s.into_bigint(),
                                    total_output.into_bigint(),
                                    s == total_output
                                );
                            }
                            // 每列完整 evals —— 离线复算的核心数据
                            for (i, m) in mles.iter().enumerate() {
                                let ev = m.evals();
                                writeln!(f, "mle {i} len {}", ev.len()).ok();
                                for v in ev.iter() {
                                    writeln!(f, "mle {i} v {}", v.into_bigint()).ok();
                                }
                            }
                            for (i, p) in eq_polys.iter().enumerate() {
                                let ev = p.evals();
                                writeln!(f, "eq {i} len {}", ev.len()).ok();
                                for v in ev.iter() {
                                    writeln!(f, "eq {i} v {}", v.into_bigint()).ok();
                                }
                            }
                            // P1 §20：weight_mle（alpha）完整 evals。
                            // §19 已证明 total_output == MLE(mles[0]*weight)@claim_point，
                            // 但必须能离线独立复算 weight，否则无法排除「weight 被污染」
                            // 与「claim 侧不同源」这两种互斥解释。
                            if let Some(w) = weight_mle.as_ref() {
                                let ev = w.evals();
                                writeln!(f, "weight len {}", ev.len()).ok();
                                for v in ev.iter() {
                                    writeln!(f, "weight v {}", v.into_bigint()).ok();
                                }
                            } else {
                                writeln!(f, "weight none").ok();
                            }
                            // P1 §20：claim 所指的那一『现役』张量（step.output_tensor_at(0)）
                            // 的完整 MLE evals。§19 的收敛点是「witness 侧与 claim 侧各自
                            // 自洽但指向不同多项式」——只有把两者的逐点数据并排落地，才能
                            // 离线判定差异是全表随机（改写/竞态）还是结构化（padding/列序）。
                            //
                            // 注意：本 dump 位于 `debug_linking_sumcheck` 内，拿不到 Step；
                            // 因此这里由调用方（generic_prove）在 dump 之后追加
                            // `live` 段（见那里的 `[p1-dump-live]`）。
                            // 此处仅记录 claim 自身，用于与 live 段对账。
                            writeln!(f, "claim_is_tensor_mle_eval 1").ok();
                            eprintln!("[p1-dump] node={node_id} written to {path}");
                        } else {
                            eprintln!("[p1-dump] node={node_id} FAILED to write {path}");
                        }
                    }
                }
                // P1 误差结构探针：冻结 witness 的输出列（mles[1] = output col）
                // 在 claim 点直接求值 vs 收到的 claim——误差若 = padding_value
                // × eq_sum 结构即 padding 修正 bug；若随机即数据污染。
                if mles.len() >= 2 {
                    match mles[1].evaluate(last_claim.point()) {
                        Ok(expected) => {
                            let diff = expected - last_claim.evaluation();
                            eprintln!(
                                "[p1-errstruct] table={} expected_witness_out={:?} claim={:?} diff={:?} diff_bits={}",
                                chunking_info.table().name(),
                                expected.into_bigint(),
                                last_claim.evaluation().into_bigint(),
                                diff.into_bigint(),
                                (diff.into_bigint().as_ref().len() * 64)
                                    - diff.into_bigint().as_ref().last().unwrap().leading_zeros() as usize
                            );
                        }
                        Err(e) => eprintln!("[p1-errstruct] eval failed: {e}"),
                    }
                }
                // P1：witness 输出列指纹（跨轮对比——稳定 = claim 链问题）
                let wit_hash = mles
                    .first()
                    .map(|m| {
                        let mut h: u64 = 0xcbf2_9ce4_8422_2325;
                        for x in m.evals() {
                            h ^= x.into_bigint().as_ref().iter().fold(0u64, |a, b| a ^ (b & 0xffff));
                            h = h.wrapping_mul(0x100000001b3);
                        }
                        h
                    })
                    .unwrap_or(0);
                println!(
                    "Output evaluation does not match last claim evaluation!, table: {} witness_mle0_hash={wit_hash:#x} witness_len={} claim_point_len={}",
                    chunking_info.table().name(),
                    mles.first().map(|m| m.len()).unwrap_or(0),
                    last_claim.point().len(),
                );
                println!(
                    "Unpadded input shape: {:?}, number of zero chunks: {}",
                    unpadded_input_shape,
                    chunking_info.number_of_zeroing_chunks()
                );
                println!("Total norm prover: {total_norm}");
                println!("Total input prover: {total_input}");
                println!("Total sum part prover: {total_sum}");
                println!("Total output prover: {total_output}");
                println!("last claim prover: {}", last_claim.evaluation());
            }
            Ok(())
        }
    }
}
