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

            let mut total_norm = F::ZERO;
            let mut total_input = F::ZERO;
            let mut total_output = F::ZERO;
            let mut total_sum = F::ZERO;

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
                    chunk_sum_part += sum_part_result;
                }
                total_norm +=
                    (chunk_norm_sum + chunk_magnitude) * batching_challenges[1 + current_chunk];
                total_input += chunk_input * batching_challenges[1 + current_chunk];
                total_output += chunk_output * batching_challenges[1 + current_chunk];
                total_sum += chunk_sum_part * batching_challenges[0];
            }
            if total_output != last_claim.evaluation() {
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
