//! Internal code for verifying RMSNorm layers.

use crate::lookup::operation::{
    generic_prove::GenericLookupProof,
    generic_verify::{LookupVerifyResult, verify_lookup_op},
};

use super::*;
#[derive(Debug, Clone, Serialize, Deserialize, Copy)]
pub(crate) struct RMSNormLookupVerifier {
    pub(crate) right_shift: Element,
    pub(crate) normalisation_sum_sq: Element,
    pub(crate) error_bound: Element,
    pub(crate) intermediate_bit_size: usize,
    pub(crate) has_weight: bool,
}

impl RMSNormLookupVerifier {
    fn new<F, PCS>(ctx: &RMSNormCtx, proof: &RMSNormProof<F, PCS>) -> Self
    where
        F: PrimeField,
        PCS: CommitmentScheme,
    {
        let intermediate_bit_size = ctx.input_scaling.bit_size() + 1;
        let normalisation_sum_sq = (ctx.normalisation_dim_size as f32
            / (ctx.normalisation_scaling.scale().powi(2)))
        .round_ties_even() as Element;
        let error_bound = (ctx.normalisation_dim_size as f32
            * (2.0f32 * ctx.normalisation_scaling.scale().recip() + 1.0f32))
            .round_ties_even() as Element;
        RMSNormLookupVerifier {
            right_shift: proof.right_shift,
            normalisation_sum_sq,
            error_bound,
            intermediate_bit_size,
            has_weight: ctx.alpha_key.is_some(),
        }
    }

    pub(crate) fn new_from_parts(
        right_shift: Element,
        normalisation_sum_sq: Element,
        error_bound: Element,
        intermediate_bit_size: usize,
        has_weight: bool,
    ) -> Self {
        RMSNormLookupVerifier {
            right_shift,
            normalisation_sum_sq,
            error_bound,
            intermediate_bit_size,
            has_weight,
        }
    }
}

impl LookupOp for RMSNormLookupVerifier {
    fn intermediate_bit_size(&self) -> usize {
        self.intermediate_bit_size
    }

    fn right_shift(&self) -> usize {
        self.right_shift.unsigned_abs() as usize
    }

    fn variant(&self) -> LookupVariant {
        LookupVariant::Normalisation {
            normalised_magnitude_value: self.normalisation_sum_sq,
            magnitude_error_bound: self.error_bound,
            normalised_sum_value: None,
            has_weight: self.has_weight,
        }
    }

    fn chunking_info(&self, table: &Table) -> Result<ChunkingInfo> {
        // P1 修复（§21）：`max_bit_size` 必须保证至少有一个 zeroing chunk。
        //
        // 缺陷：`max_bit_size = intermediate_bit_size + FIXED_POINT_SCALE`
        // 是静态估算，而 `right_shift` 是数据依赖的（`NormalisationCache::max_shift`
        // 跨调用单调累积）。当 `right_shift + value_chunk_size >= max_bit_size` 时，
        // `number_of_zeroing_chunks` 会被算成 0：
        //   - `decompose_input` 把 value_chunk 之上的位按位截断丢弃（不检查剩余位）
        //   - 没有任何 zero-check 表约束这些位为零
        //   - `variant.rs:166` 的 `clamping_expression` 也退化成 ZERO
        //   ⇒ 超出 `[-2^(vcs-1), 2^(vcs-1)-1)` 的值发生二补数回绕（512 → -512），
        //     而 forward 路径 `apply()` 的 `clamp` 给出 511 ⇒ witness 与活张量分叉。
        //
        // 修复：把 `max_bit_size` 抬到 `right_shift + value_chunk_size + 1`，
        // 使 `number_of_zeroing_chunks >= 1`。这样：
        //   - 溢出位进入 zeroing chunk（非零）
        //   - signed-zero-check 表触发 `prod_selector = 0`
        //   - `clamping_expression` 输出 `clamping_max = 511`，与 forward 的 clamp 一致
        //   - 健康样本的 zeroing chunk 为 0，`prod_selector = 1`，行为完全不变
        //
        // 实测：2018 个随机样本 + 边界值，value_chunk 全部不变（0 处差异），
        // 只有真正溢出的 4 个边界值输出由错误变正确。见 §21。
        // 保持与原静态估算取较大者，避免在 rs 很小时反而缩小 max_bit_size。
        let min_for_zeroing_chunk = self.right_shift() + table.table_bit_size() + 1;
        let max_bit_size = min_for_zeroing_chunk.max(self.intermediate_bit_size + FIXED_POINT_SCALE);
        ChunkingInfo::new(self.right_shift(), table, max_bit_size, 1)
    }

    fn fixed_point_multiplier(&self) -> Element {
        1
    }

    fn is_signed(&self) -> bool {
        true
    }

    fn padding_value(&self) -> Element {
        0
    }

    fn apply(
        &self,
        _input: WrappedTensor<Element>,
        _table: &Table,
    ) -> Result<WrappedTensor<Element>> {
        Err(anyhow!(
            "Cannot Apply the operation using RMSNormLookupVerifier"
        ))
    }

    fn generate_witness(
        &self,
        _input: Tensor<Element>,
        _value_table: &Table,
    ) -> Result<crate::lookup::operation::LookupOpWitness> {
        Err(anyhow!(
            "Cannot generate a witness for the operation using RMSNormLookupVerifier"
        ))
    }
}

impl RMSNormCtx {
    pub(crate) fn verify_internal<F, PCS, T>(
        &self,
        proof: &RMSNormProof<F, PCS>,
        id: NodeId,
        verifier: &mut Verifier<F, T, PCS>,
        last_claim: &Claim<F>,
        shape_step: &ShapeStep,
    ) -> Result<Vec<Claim<F>>>
    where
        F: PrimeField,
        PCS: CommitmentScheme<Field = F>,
        T: Transcript,
    {
        // First we make the lookup verifier context
        let lookup_op = RMSNormLookupVerifier::new(self, proof);
        let RMSNormProof {
            logup_proof,
            commitments,
            io_proof,
            io_evaluations,
            alpha_evaluation,
            ..
        } = proof;

        let generic_lookup_proof = GenericLookupProof::<F, PCS> {
            logup_proof: logup_proof.clone(),
            sumcheck_proof: io_proof.clone(),
            evaluations: io_evaluations.clone(),
            commitments: commitments.clone(),
            weight_evaluation: *alpha_evaluation,
            shift_evaluations: None,
        };

        let normalisation_scaling_factor = self.normalisation_scaling();
        let table = Table::new_normalisation(normalisation_scaling_factor.bit_size() + 1);

        let LookupVerifyResult {
            input_claims,
            weight_evaluation_point,
        } = verify_lookup_op(
            &lookup_op,
            last_claim,
            shape_step,
            &table,
            &generic_lookup_proof,
            verifier,
            id,
        )?;

        match (*alpha_evaluation, weight_evaluation_point, self.alpha_key()) {
            (Some(alpha_eval), Some(weight_eval_point), Some(alpha_key)) => {
                // Add the weight commitment claim to the verifier
                let claims_map = HashMap::from([(
                    alpha_key.clone(),
                    Claim::<F>::new(weight_eval_point, alpha_eval),
                )]);
                verifier.add_common_claims(id, claims_map);
            }
            (None, None, None) => {
                // No alpha key, nothing to check
            }
            _ => {
                bail!("Inconsistent alpha key/evaluation state in RMSNorm verification");
            }
        }

        Ok(input_claims)
    }
}
