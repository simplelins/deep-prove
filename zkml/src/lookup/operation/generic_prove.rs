//! Generic proving of lookup layer for implementors of [`LookupOp`]

use crate::{
    Prover,
    graph::NodeId,
    layers::activation::Activation,
    lookup::operation::{
        inputs::{LookupEvaluations, proving::LookupSumcheckProof},
        variant::verifying::evaluate_dim_lt_poly,
    },
    model::Step,
    poly_commit::verifier::VerifierCommitment,
};

use dp_crypto::{
    IntoMLE,
    arkyper::{CommitmentScheme, transcript::Transcript},
    poly::dense::DensePolynomial,
    structs::IOPProof,
    util::ceil_log2,
};
use itertools::Itertools;

use super::*;

#[derive(Debug, Clone)]
pub struct GenericLookupProof<F, PCS>
where
    F: PrimeField,
    PCS: CommitmentScheme,
{
    pub logup_proof: LogUpBatchProof<F>,
    pub sumcheck_proof: IOPProof<F>,
    pub evaluations: Vec<F>,
    pub weight_evaluation: Option<F>,
    pub shift_evaluations: Option<Vec<F>>,
    pub commitments: Vec<VerifierCommitment<PCS>>,
}

pub struct LookupProverResult<F, PCS>
where
    F: PrimeField,
    PCS: CommitmentScheme,
{
    pub generic_proof: GenericLookupProof<F, PCS>,
    pub input_claims: Vec<Claim<F>>,
    pub weight_evaluation_point: Option<Vec<F>>,
}

impl<F: PrimeField, PCS: CommitmentScheme> LookupProverResult<F, PCS> {
    pub fn new(
        generic_proof: GenericLookupProof<F, PCS>,
        input_claims: Vec<Claim<F>>,
        weight_evaluation_point: Option<Vec<F>>,
    ) -> Self {
        Self {
            generic_proof,
            input_claims,
            weight_evaluation_point,
        }
    }
}
/// Generic function to prove a lookup operation for any implementor of [`LookupOp`]. This function handles the generation of the LogUp proof and the linking sumcheck proof, as well as the necessary evaluations and claims.
/// It takes in the lookup operation, the last claim, the current step, the table, an optional weight tensor (if this is a normalisation variant), the prover, and the node id for which we are proving.
/// It returns a [`LookupProverResult`] containing the generated proof and any relevant evaluation points.
pub fn prove_lookup_op<L, F, T, PCS>(
    lookup_op: &L,
    last_claim: &Claim<F>,
    step: &Step<Element>,
    table: &Table,
    weight_tensor: Option<&Tensor<Element>>,
    prover: &mut Prover<F, T, PCS>,
    node_id: NodeId,
) -> Result<LookupProverResult<F, PCS>>
where
    L: LookupOp,
    F: PrimeField,
    T: Transcript,
    PCS: CommitmentScheme<Field = F>,
{
    // First we get the layer commitment and extract it into parts
    #[cfg(feature = "p1-debug")]
    {
        eprintln!(
            "[p1-debug] PROVE lookup_op node {node_id} claim_eval={} table={}",
            last_claim.eval.into_bigint(), table.name()
        );
        // P1 探针 C（对照侧）：prove 时刻输入张量哈希 vs witness-gen 记录。
        // 注：不做「claim vs to_field_mle 直评」类探针——lookup 路径的 claim
        // 带非零 padding 修正 + 列组织约定，直评在通过运行中也会 DIFF（已实测）。
        if let Ok(input_now) = step.input_tensor_at(0) {
            crate::lookup::p1_probe::check_prove_input(
                node_id,
                0,
                input_now.data(),
                &input_now.shape().clone(),
            );
        }
        // 输出端口对照：输出张量在 witness-gen→prove 之间被改写，会让下游 claim
        // 与本节点 witness 错配。（使用 output_slot 避免与输入端口键空间相撞）
        if let Ok(out_now) = step.output_tensor_at(0) {
            crate::lookup::p1_probe::check_prove_input(
                node_id,
                crate::lookup::p1_probe::output_slot(0),
                out_now.data(),
                &out_now.shape().clone(),
            );
        }
    }
    let layer_commitment = prover.lookup_witness(node_id)?;

    let (layer_polys, commitments): (Vec<_>, Vec<_>) = layer_commitment
        .iter()
        .map(|committed_poly| {
            (
                committed_poly
                    .polynomial
                    .as_ref()
                    .expect("lookup witness polys are always resident")
                    .clone(),
                VerifierCommitment::from(committed_poly),
            )
        })
        .unzip();

    let variant = lookup_op.variant();
    let unpadded_input_shape = step.inputs()[0].unpadded_shape();

    // P1 决定性探针：prove 侧的 unpadded_input_shape 是 verify 侧无法直接
    // 重建的量（verify 用 shape_steps 静态推导）。它决定 InputConfig →
    // number_of_chunks / final_dim_vars → logup sumcheck 形状。两侧若不同，
    // 精确表现为「第 0 轮 prover message 与 claim 不符」。
    #[cfg(feature = "p1-debug")]
    eprintln!(
        "[p1-shape] PROVE node={node_id} unpadded_input_shape={:?} padded={:?}",
        unpadded_input_shape,
        step.inputs()[0].shape()
    );

    // P1 二分判定探针：把「claim」与「证明时刻 step 里的真实输出张量」直接对照。
    //
    // 已实测的硬基线：正常轮次下两者逐位相等（416/416 节点）。因此失败轮次中
    // 该节点的 equal 值就是归因判据：
    //   - equal=true  → 张量与 claim 一致 ⇒ 问题在 witness 分解
    //   - equal=false → claim 与 prove 时刻张量不一致 ⇒ 上游/张量问题
    //
    // 只在 equal=false 时打印（正常轮次日志零噪声），并通过 ZKML_P1_VERBOSE=1
    // 可强制打印全部节点。
    #[cfg(feature = "p1-debug")]
    {
        if let Ok(out_now) = step.output_tensor_at(0) {
            let padded: Tensor<F> = out_now.to_field().pad_next_power_of_two();
            match padded.into_mle().evaluate(last_claim.point()) {
                Ok(tensor_eval) => {
                    let same = tensor_eval == last_claim.evaluation();
                    let verbose = std::env::var("ZKML_P1_VERBOSE").is_ok();
                    if verbose || !same {
                        eprintln!(
                            "[p1-claim-vs-tensor] node={node_id} tensor_eval={:?} claim={:?} equal={}",
                            tensor_eval.into_bigint(),
                            last_claim.evaluation().into_bigint(),
                            same
                        );
                    }
                    // 失败时把所有 witness 列在 claim 点的求值都打出来，供定位
                    // 到底是哪一列与张量一致（不依赖 mles 索引假设）。
                    if !same {
                        for (i, p) in layer_polys.iter().enumerate() {
                            if let Ok(ev) = p.as_ref().evaluate(last_claim.point()) {
                                eprintln!(
                                    "[p1-claim-vs-tensor] node={node_id} witness_col[{i}]={:?} len={}",
                                    ev.into_bigint(),
                                    p.as_ref().len()
                                );
                            }
                        }
                    }
                }
                Err(e) => eprintln!("[p1-claim-vs-tensor] node={node_id} eval failed: {e}"),
            }
        }
    }

    let chunking_info = lookup_op.chunking_info(table)?;
    let input_config = lookup_op.input_config(chunking_info, unpadded_input_shape);

    // Split the mles into the lookup input/output, normalisation and shift mles
    let rank = unpadded_input_shape.rank();
    let number_of_chunks = input_config.number_of_chunks();

    // P1 chunking 参数探针：prove 侧 witness 分解使用的全部 chunking 参数。
    // 与 verify 侧 [p1-chunk] VERIFY 逐字段对照，任何一处不一致即根因参数
    // （决定 witness 结构 / logup 实例数 / linking sumcheck 表达式）。
    #[cfg(feature = "p1-debug")]
    eprintln!(
        "[p1-chunk] PROVE node={node_id} table_bits={} right_shift={} inter_bits={} max_bits={} value_chunks={} zeroing_chunks={} shifted_chunks={} out_per_chunk={} in_per_chunk={} n_chunks={}",
        chunking_info.table().table_bit_size(),
        chunking_info.right_shift(),
        lookup_op.intermediate_bit_size(),
        chunking_info.max_bit_size(),
        chunking_info.number_of_value_chunks(),
        chunking_info.number_of_zeroing_chunks(),
        chunking_info.number_of_shifted_chunks(),
        chunking_info.total_outputs_per_chunk(),
        chunking_info.total_inputs_per_chunk(),
        number_of_chunks,
    );

    let lookup_inputs_per_chunk = chunking_info.total_inputs_per_chunk();
    let lookup_outputs_per_chunk = chunking_info.total_outputs_per_chunk();
    let lookup_polys_per_chunk = lookup_inputs_per_chunk + lookup_outputs_per_chunk;

    let (lookup_polys, others) = layer_polys.split_at(number_of_chunks * lookup_polys_per_chunk);

    // P1 元素级判定：把「冻结 witness 的输出列」与「活张量的 MLE」逐元素比对。
    //
    // 这是比求值比对更直接的判据：
    //   - 一致     → witness 忠实反映了当前张量 ⇒ 不一致只能来自 claim 侧
    //   - 不一致   → witness 与活张量本身就不同 ⇒ witness 生成阶段被污染
    //
    // 输出列位于 lookup_polys[number_of_chunks * lookup_inputs_per_chunk..]，
    // 按 chunk 逐个构建（避免依赖具体分解列数的假设）。仅在 len 匹配时比对。
    #[cfg(feature = "p1-debug")]
    {
        if variant.requires_output()
            && let Ok(out_now) = step.output_tensor_at(0)
        {
            let live: Tensor<F> = out_now.to_field().pad_next_power_of_two();
            let live_mle = live.into_mle();
            let live_evals = live_mle.evals();
            let out_cols = &lookup_polys[number_of_chunks * lookup_inputs_per_chunk..];
            // 把所有输出列依次拼接后与活张量比对（列顺序即分解顺序）
            let mut concat: Vec<F> = Vec::new();
            for col in out_cols.iter() {
                concat.extend(col.as_ref().evals().iter().copied());
            }
            if !concat.is_empty() && concat.len() != live_evals.len() {
                eprintln!(
                    "[p1-witness-vs-live] node={node_id} LEN_MISMATCH witness_total={} live={}",
                    concat.len(),
                    live_evals.len()
                );
            } else if !concat.is_empty() {
                let mism = concat
                    .iter()
                    .zip(live_evals.iter())
                    .filter(|(a, b)| a != b)
                    .count();
                if mism > 0 {
                    let first = concat
                        .iter()
                        .zip(live_evals.iter())
                        .position(|(a, b)| a != b)
                        .unwrap_or(0);
                    eprintln!(
                        "[p1-witness-vs-live] node={node_id} MISMATCH {mism}/{} first_idx={first}",
                        concat.len()
                    );
                }
            }
        }
    }

    // Generate the LogUp proof
    // First we have to sort and pair off the MLEs for the LogUp proof.
    let logup_inputs = if !variant.requires_output() {
        input_config.create_logup_inputs::<F>(lookup_polys, None, &prover.challenge_storage)?
    } else if weight_tensor.is_none() {
        let output = step.output_tensor_at(0)?;
        input_config.create_logup_inputs::<F>(
            lookup_polys,
            Some(output.as_ref()),
            &prover.challenge_storage,
        )?
    } else {
        let input = step.input_tensor_at(0)?;
        let wrapped_input = WrappedTensor::try_from(input.as_ref())?.reduce_to_unpadded_shape()?;
        let lookup_output = lookup_op.apply(wrapped_input, table)?;
        let output = Tensor::try_from(&lookup_output)?;
        input_config.create_logup_inputs::<F>(
            lookup_polys,
            Some(&output),
            &prover.challenge_storage,
        )?
    };

    let logup_proof = new_batch_multiple_sizes_prove(&logup_inputs, prover.transcript)?;

    // P1 探针：prove 侧 LogUp GKR 产出的 fractional outputs 与点。
    // 与 verify 侧 [p1-logup] VERIFY / [linking-verify] 的 logup_num/logup_den 逐位对照。
    // 两侧完全相同 ⇒ LogUp GKR 同轮确定；不同 ⇒ 多尺寸批处理在 prove/verify 路径上产出不同。
    #[cfg(feature = "p1-debug")]
    {
        let (nums, dens) = logup_proof.fractional_outputs();
        eprintln!(
            "[p1-logup] PROVE node={node_id} logup_point={:?} num={:?} den={:?}",
            logup_proof
                .point()
                .iter()
                .map(|v| v.into_bigint().to_string())
                .collect::<Vec<_>>(),
            nums.iter()
                .map(|v| v.into_bigint().to_string())
                .collect::<Vec<_>>(),
            dens.iter()
                .map(|v| v.into_bigint().to_string())
                .collect::<Vec<_>>(),
        );
    }

    // Here we extract all the MLEs required in the linking sumcheck proof, the exact MLEs required depend on the variant of the lookup operation and we handle this in the match statement below.
    // We also handle the generation of any extra MLEs required for the sumcheck proof in this match statement, for example in the normalisation variant we have extra MLEs corresponding to the normalisation checks.
    let (mles, shift_mles) = match variant {
        LookupVariant::Standard => (
            // We just need the lookup output MLEs in this case
            lookup_polys
                .iter()
                .skip(number_of_chunks * lookup_inputs_per_chunk)
                .map(|p| p.as_view())
                .collect::<Vec<DensePolynomial<F>>>(),
            None,
        ),
        LookupVariant::GLU => {
            // In this case we need the lookup output MLEs and the MLEs for the other half of the GLU input (the part that is not used in the lookup and is just passed through).
            let input_tensor = step.input_tensor_at(Activation::<Element>::UP_INPUT_INDEX)?;
            let extra_sumcheck_mles =
                input_config.create_extra_sumcheck_mles(input_tensor.as_ref())?;
            (
                lookup_polys
                    .iter()
                    .skip(number_of_chunks * lookup_inputs_per_chunk)
                    .map(|p| p.as_view())
                    .chain(extra_sumcheck_mles)
                    .collect::<Vec<DensePolynomial<F>>>(),
                None,
            )
        }
        LookupVariant::Softmax { .. } => (
            // Here we just need the lookup output MLEs for the linking proof, however we also need to split off the shift MLEs for reconstructing the input evaluation.
            lookup_polys
                .iter()
                .skip(number_of_chunks * lookup_inputs_per_chunk)
                .map(|p| p.as_view())
                .collect::<Vec<DensePolynomial<F>>>(),
            Some(others),
        ),
        LookupVariant::Normalisation {
            normalised_sum_value,
            ..
        } => {
            // In this case we have everything pretty much. Extra nput MLEs to check we have multiplied by the correct normalising factor,
            // and shift MLEs if this is the LayerNorm variant.
            let input_tensor = step.input_tensor_at(0)?;
            let extra_sumcheck_mles =
                input_config.create_extra_sumcheck_mles(input_tensor.as_ref())?;

            let (normaliser_mles, shift_mles) = others.split_at(number_of_chunks);
            let padded_final_dim = unpadded_input_shape.dim(-1).next_power_of_two();
            let expanded_normaliser_mles = normaliser_mles
                .iter()
                .map(|m| {
                    m.evals_ref()
                        .iter()
                        .flat_map(|v| std::iter::repeat_n(*v, padded_final_dim))
                        .collect::<Vec<F>>()
                        .into_mle()
                })
                .collect::<Vec<DensePolynomial<F>>>();
            let mles = lookup_polys
                .iter()
                .skip(number_of_chunks * lookup_inputs_per_chunk)
                .map(|p| p.as_view())
                .chain(extra_sumcheck_mles)
                .chain(expanded_normaliser_mles)
                .collect::<Vec<DensePolynomial<F>>>();
            if normalised_sum_value.is_some() {
                (mles, Some(shift_mles))
            } else {
                (mles, None)
            }
        }
    };

    // Make the expanded weight tensor MLE if it is provided (this is multiplied element wise with the lookup output).
    let weight_mle = weight_tensor.map(|weight| {
        let padded_weight = weight.pad_next_power_of_two().into_data();
        let weight_field = padded_weight.to_field();
        let second_last_dim = if rank >= 2 {
            unpadded_input_shape.dim(-2).next_power_of_two()
        } else {
            1
        };

        vec![weight_field; second_last_dim].concat().into_mle()
    });

    // Generate the linking sumcheck proof
    //
    // P1 §20：自检/dump 会消费 weight_mle 的 evals，而 sumcheck 需要所有权。
    // 在 p1-debug 下先克隆一份，供 dump 段与 live 段对账使用。
    #[cfg(feature = "p1-debug")]
    let weight_mle_for_dump = weight_mle.clone();
    let (sumcheck_proof, challenges) = input_config.prove_linking_sumcheck(
        node_id,
        &mles,
        prover.transcript,
        last_claim,
        logup_proof.point(),
        weight_mle,
    )?;

    // P1 §20：把「claim 所指的现役张量」的完整 MLE evals 追加到 §19 的 dump 文件。
    // §19 的收敛点：witness 侧（mles[0]·alpha）与 claim 侧各自自洽但指向不同多项式。
    // 只有把 live 张量的逐点数据也落地，才能离线判定：
    //   - 若 live 与 mles[0]·alpha 逐点相等 → claim 侧求值/点序错（自检或 claim 构造 bug）
    //   - 若不等且差异随机 → 张量在 forward/witness-gen/prove 之间被改写（竞态）
    //   - 若不等且差异结构化（padding 区/列边界）→ 布局或 padding 修正 bug
    // 注意 `debug_linking_sumcheck` 拿不到 Step，所以 live 段只能在这里追加。
    #[cfg(feature = "p1-debug")]
    {
        if let Ok(out_now) = step.output_tensor_at(0) {
            // ⚠️ 探针适用范围（§19.11 实测确立）：
            // 只有当本项目/分块的「输出列」恰好是 1 列时，mles[0] 才是活张量的
            // 完整对应物，逐点比较才有判别力。
            //   - zeroing_chunks == 0 ⇒ out_per_chunk == 1 ⇒ mles[0] 是唯一输出列 → 有效
            //   - zeroing_chunks >= 1 ⇒ out_per_chunk >= 2 ⇒ mles[0] 只是 value 输出，
            //     活张量还包含 zeroing 输出的贡献 → 逐点比较会剩下系统性残差
            //     （健康轮实测：4 个 rs=16/zeroing=1 节点稳定 diff=1@163）
            // 因此仅在「输出列恰为 1」时打印 diff；否则打印 SKIP，避免伪信号。
            let out_cols = chunking_info.total_outputs_per_chunk();
            if out_cols != 1 {
                eprintln!(
                    "[p1-live-vs-out] node={node_id} SKIP out_cols={out_cols} (逐点比较仅在 out_cols==1 时有判别力)"
                );
            } else {
                let live: Tensor<F> = out_now.to_field().pad_next_power_of_two();
                let live_evals: Vec<F> = live.into_mle().evals();
                let m0_evals: Vec<F> = mles.first().map(|m| m.evals()).unwrap_or_default();
                let weight_evals: Option<Vec<F>> = weight_mle_for_dump.as_ref().map(|w| w.evals());
                let mut diff_count = 0usize;
                let mut first_diff = None;
                for (i, (a, b)) in m0_evals.iter().zip(live_evals.iter()).enumerate() {
                    let lhs = match weight_evals.as_ref() {
                        Some(we) => *a * we.get(i).copied().unwrap_or(F::ZERO),
                        None => *a,
                    };
                    if lhs != *b {
                        diff_count += 1;
                        if first_diff.is_none() {
                            first_diff = Some(i);
                        }
                    }
                }
                eprintln!(
                    "[p1-live-vs-out] node={node_id} out_cols=1 mles0_len={} live_len={} diff={}/{} first_diff={:?} has_weight={}",
                    m0_evals.len(),
                    live_evals.len(),
                    diff_count,
                    m0_evals.len().min(live_evals.len()),
                    first_diff,
                    weight_evals.is_some(),
                );
            }
        }
    }

    let LookupSumcheckProof {
        sumcheck_proof,
        evaluations,
        sumcheck_point,
        weight_eval,
    } = sumcheck_proof;

    let all_logup_evals = logup_proof
        .output_claims()
        .iter()
        .map(|c| c.evaluation())
        .collect::<Vec<F>>();
    let final_dim_vars = ceil_log2(unpadded_input_shape.dim(-1));

    let shift_point = logup_proof.point()[final_dim_vars..].to_vec();
    let shift_evals = shift_mles
        .map(|s_mles| {
            let lt_eval = evaluate_dim_lt_poly(
                &logup_proof.point()[..final_dim_vars],
                unpadded_input_shape.dim(-1),
            )
            .unwrap();
            s_mles
                .iter()
                .map(|m| m.evaluate(&shift_point).map(|eval| eval * lt_eval))
                .collect::<anyhow::Result<Vec<F>>>()
        })
        .transpose()?;

    // Construct the witness commitment claims
    let LookupEvaluations {
        input_commitment_evals,
        output_commitment_evals,
        normalisation_commitment_evals,
        input_claim_evals,
    } = input_config.construct_lookup_evaluations(
        &all_logup_evals,
        &evaluations,
        &challenges[1..],
        &shift_evals,
    )?;

    let mut commitment_claims = input_commitment_evals
        .into_iter()
        .map(|eval| Claim::new(logup_proof.point().to_vec(), eval))
        .chain(
            output_commitment_evals
                .into_iter()
                .map(|eval| Claim::new(sumcheck_point.clone(), eval)),
        )
        .collect_vec();

    // Construct the input claims to be passed to the next layer.
    let input_claims = variant.produce_input_claims(
        unpadded_input_shape,
        lookup_op,
        last_claim.point(),
        logup_proof.point(),
        &sumcheck_point,
        input_claim_evals,
    )?;

    if matches!(variant, LookupVariant::Normalisation { .. }) {
        // In this case we don't need to deal with rounding constants and the fixed point multiplier
        // because the input evaluation comes directly from the Sumcheck (since we had to prove that the values in the lookup
        // are the elementwise product of the input tensor and a witness specific tensor of normalising values).
        for eval in normalisation_commitment_evals {
            commitment_claims.push(Claim::new(sumcheck_point[final_dim_vars..].to_vec(), eval))
        }
    }

    // Process the shift evaluations if they are present, we need to divide them by the evaluation of the dim_lt polynomial at the logup point to get the correct shift evaluations to be used in the next layer, and we also add them as claims for the witness commitment.
    let shift_evals = shift_evals
        .as_ref()
        .map(|shift_evals| {
            let inverse_lt_eval = evaluate_dim_lt_poly(
                &logup_proof.point()[..final_dim_vars],
                unpadded_input_shape.dim(-1),
            )?
            .inverse()
            .ok_or(anyhow!("Tried to invert dim lt poly eval"))?;
            anyhow::Ok(
                shift_evals
                    .iter()
                    .map(|e| {
                        let eval = *e * inverse_lt_eval;
                        commitment_claims.push(Claim::new(shift_point.clone(), eval));
                        eval
                    })
                    .collect(),
            )
        })
        .transpose()?;

    // Add the witness claims to the prover.
    prover.add_witness_claim_per_poly(node_id, commitment_claims);

    // Make the generic lookup proof to be returned to the caller.
    let generic_proof = GenericLookupProof {
        logup_proof,
        sumcheck_proof,
        evaluations,
        weight_evaluation: weight_eval,
        shift_evaluations: shift_evals,
        commitments,
    };
    // make the weight tensor evaluation point if a weight tensor was provided.
    let weight_point = weight_eval.map(|_| sumcheck_point[..final_dim_vars].to_vec());
    Ok(LookupProverResult::new(
        generic_proof,
        input_claims,
        weight_point,
    ))
}
