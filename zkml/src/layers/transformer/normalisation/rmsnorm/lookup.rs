//! Internal code for generating the [`RMSNorm`] looup witness.

use dp_crypto::IntoMLE;

use crate::{lookup::context::LookupWitnessGen, model::Step, to_field};

use super::*;

impl RMSNorm<Element> {
    pub(crate) fn lookup_witness<F: PrimeField>(
        &self,
        id: NodeId,
        step: &Step<Element>,
    ) -> Result<LookupWitnessGen<'_, F>> {
        let rmsnorm_data = step
            .node_outputs
            .try_rmsnorm_data()
            .ok_or(anyhow!(
                "Could not get RMSNorm proving data for lookup witness generation"
            ))?
            .to_proving_data()?;

        let input = step.input_tensor_at(0)?;
        let input_shape = input.shape().clone();


        let (_, normalisation_scaling_factor) = self.get_quantisation_scaling_factors().ok_or(
            anyhow!("Quantisation scaling factors not found for RMSNorm lookup witness generation"),
        )?;
        let table = Table::new_normalisation(normalisation_scaling_factor.bit_size() + 1);

        let wrapped_input = WrappedTensor::try_from(input.as_ref())?;
        let lookup_output = rmsnorm_data.apply(wrapped_input.clone(), &table)?;
        let scaled = wrapped_input.mul(rmsnorm_data.normalisation.clone())?;
        let scaled_input = Tensor::try_from(&scaled)?;
        let output = Tensor::try_from(&lookup_output)?;

        // P1 哈希链 witness-gen 侧：对照 forward 哈希（抓 forward→witness-gen
        // 窗口 B），并记录当前哈希供 prove 侧对照（窗口 A）。
        // 输入（port 0）与输出（port 8）都对照——输出改写会让 consumer 的
        // witness 冻结新值而本节点从稳定输入重算旧值（P1 全部签名）。
        #[cfg(feature = "p1-debug")]
        {
            use crate::lookup::p1_probe::{output_slot, NORMALISATION_SLOT};
            crate::lookup::p1_probe::check_witness_input(id, 0, input.data(), &input_shape);
            if let Ok(out_now) = step.output_tensor_at(0) {
                crate::lookup::p1_probe::check_witness_input(
                    id,
                    output_slot(0),
                    out_now.data(),
                    &out_now.shape().clone(),
                );
            }
            // normalisation 是 witness 生成的第三个输入，经 RMSNormHandle 的
            // TensorHandle 读取。若它在 forward 与 witness-gen 之间被 dry 后从
            // store 重新 hydrate 出不同内容，witness 就会偏离 claim 与活张量，
            // 而 input/output 的哈希链完全看不到。
            if let Ok(norm_tensor) = Tensor::try_from(rmsnorm_data.normalisation.clone()) {
                crate::lookup::p1_probe::check_witness_input(
                    id,
                    NORMALISATION_SLOT,
                    norm_tensor.data(),
                    &norm_tensor.shape().clone(),
                );
            }
            // P1 §20：alpha 哈希链（第三个「被 forward 与 prove 各读一次」的
            // 参数张量）。witness 的 mles[0] 不含 alpha，sumcheck 靠 weight_mle
            // 乘上去；若 prove 时刻现读的 alpha 与 forward 算 live 输出时用的
            // 不是同一份，`mles[0]*weight != live` 而自检必失败。
            // 此前 alpha 未被任何探针覆盖。
            //
            // 注意：alpha 在 prove 侧（rmsnorm/prove.rs）记录到 ALPHA_SLOT，
            // 由 check_prove_input 自动对照；这里在 witness-gen 侧记录同一张量，
            // 覆盖「witness-gen → prove」窗口。
            if let Some(alpha_handle) = self.alpha.as_ref() {
                if let Ok(alpha_tensor) = Tensor::try_from(alpha_handle.wrapped_tensor()?.clone())
                {
                    crate::lookup::p1_probe::check_witness_input(
                        id,
                        crate::lookup::p1_probe::ALPHA_SLOT,
                        alpha_tensor.data(),
                        &alpha_tensor.shape().clone(),
                    );
                }
            }
        }

        let rank = input_shape.rank();
        let number_of_chunks = input_shape[..rank.saturating_sub(2)]
            .iter()
            .product::<usize>();

        let lookup_witness = rmsnorm_data.generate_witness(scaled_input, &table)?;

        let mut element_counts = lookup_witness.get_counts(&table);
        let variant = rmsnorm_data.variant();

        let mut norm_counts =
            variant.compute_normalisation_witness_counts(number_of_chunks, output.as_ref())?;

        // Merge in the normalisation counts
        let norm_map = norm_counts.remove(0);
        for (key, val) in norm_map {
            let entry = element_counts[0].entry(key).or_insert(0);
            *entry += val;
        }

        let input_evals = lookup_witness.input_mle_evals::<F>(table.num_columns());
        let output_evals = lookup_witness.output_mle_evals::<F>();



        // Make the commitments to the multipliers
        let dim_size = if rank >= 2 { input_shape[rank - 2] } else { 1 };

        let normalisation_evals = rmsnorm_data
            .normalisation
            .get_data()
            .chunks(dim_size)
            .map(|chunk| {
                let evals = chunk.iter().copied().chain(std::iter::repeat_n(
                    0,
                    dim_size.next_power_of_two() - chunk.len(),
                ));
                to_field::<_, F, _>(evals)
            })
            .collect::<Vec<Vec<F>>>();

        let mles = input_evals
            .into_iter()
            .chain(output_evals)
            .chain(normalisation_evals)
            .map(|evals| evals.into_mle())
            .collect();

        let mut gen_w = LookupWitnessGen::<F>::default();
        let tables = vec![
            Table::new_shift_check(),
            table,
            Table::new_zero_check(),
            Table::new_signed_zero_check(),
        ];
        gen_w.insert_layer_witness_data(id, mles, tables, element_counts);

        Ok(gen_w)
    }
}
