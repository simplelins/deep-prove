//! Module containing code for evaluating [`RMSNorm`] layers using both floating point and quantised inference.
use super::*;

use crate::layers::{provable::ProvingData, requant::FIXED_POINT_SCALE};
use burn::tensor::TensorData;
use tenstore::GenStore;

impl RMSNorm<f32> {
    /// Evaluates the [`RMSNorm`] layer over [`f32`] tensors.
    pub fn evaluate_float_internal(&self, inputs: &[&WrappedTensor<f32>]) -> Result<LayerOut<f32>> {
        let input = inputs[0];
        // Check that the final dimension of the input matches the expected dim_size
        let final_dim_size = input.dim(-1)?;
        ensure!(
            final_dim_size == self.normalisation_dim_size(),
            "RMSNorm input must have final dimension of {}: found {:?}",
            self.normalisation_dim_size(),
            input.shape(),
        );

        let alpha_opt = self
            .alpha
            .as_ref()
            .map(|keyed_alpha| keyed_alpha.wrapped_tensor())
            .transpose()?
            .map(|t| t.clone());

        let output = WrappedTensor::rms_norm_forward(
            input.clone(),
            self.normalisation_dim_size(),
            self.eps as f64,
            alpha_opt,
        )?;

        Ok(LayerOut::from_tensor(output))
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RMSNormHandle {
    pub(crate) normalisation: TensorHandle<Element>,
    pub(crate) lookup_verifier: RMSNormLookupVerifier,
}

impl RMSNormHandle {
    pub(crate) fn new(
        storage_key: StorageKey<Vec<Element>>,
        rmsnorm_data: RMSNormProvingData,
        store: tenstore::GenStore,
    ) -> Self {
        let key = StorageKey::new(format!("{}-normalisation", storage_key.id()));
        let normalisation =
            TensorHandle::from_wrapped_tensor(key, store, rmsnorm_data.normalisation);
        Self {
            normalisation,
            lookup_verifier: rmsnorm_data.lookup_verifier,
        }
    }

    pub(crate) fn to_proving_data(&self) -> Result<RMSNormProvingData> {
        let normalisation_native = self.normalisation.tensor()?;
        let normalisation = WrappedTensor::try_from(normalisation_native.as_ref())?;
        Ok(RMSNormProvingData {
            normalisation,
            lookup_verifier: self.lookup_verifier,
        })
    }

    pub(crate) fn isolate(&self) -> RMSNormHandle {
        Self {
            normalisation: self.normalisation.isolate(),
            lookup_verifier: self.lookup_verifier,
        }
    }

    pub(crate) fn attach_store(&mut self, store: GenStore) {
        self.normalisation.attach_store(store);
    }
}

impl RMSNorm<Element> {
    /// Evaluates the [`RMSNorm`] layer over quantized tensors.
    pub fn evaluate_quantised_internal(
        &self,
        inputs: &[&WrappedTensor<Element>],
    ) -> Result<LayerOut<Element>> {
        ensure!(
            inputs.len() == 1,
            "Exactly one input must be provided to RMSnorm. got {}",
            inputs.len(),
        );
        let input = inputs[0].clone();
        let shape = input.shape();

        // P1 forward 读取时刻探针（窗口 A）：记录 forward 真正读到的输入哈希
        // （slot 768）。evaluate 拿不到 NodeId → thread-local（model run 循环
        // 进入 run_layer 前设置）。ingest 侧会自动对照：fwd-read ≠ ingest
        // ⇒ forward 读污染、ingest 已恢复（窗口 A）。get_data() 的拷贝即
        // 「读取瞬间」的快照。
        #[cfg(feature = "p1-debug")]
        let _fwd_read_in = {
            use crate::lookup::p1_probe::{FORWARD_READ_SLOT, current_node_id, record_forward_read};
            match current_node_id() {
                Some(n) => {
                    let data = input.get_data();
                    let h = record_forward_read(FORWARD_READ_SLOT, &data, &shape);
                    if let Some(h) = h {
                        eprintln!("[p1-fwd-read] node=N{n} in_hash={h:#x} shape={:?}", shape);
                    }
                    h
                }
                None => None,
            }
        };
        // Ensure we have the quantisation scaling factors
        let (input_scaling_factor, normalisation_scaling_factor) = self
            .get_quantisation_scaling_factors()
            .context("Quantisation scaling factors not found for RMSNorm evaluation")?;

        let squared = input.clone().mul(input.clone())?;
        let summed = squared.sum_dim(-1);

        // ── Why we don't use epsilon in the quantised path ─────────────────────
        //
        // Standard (float) RMSNorm computes:
        //   output = input / sqrt(mean(input²) + eps)
        //
        // The ZK prover verifies each row satisfies:
        //   sum(output²) ≈ normalised_sum_sq  (within ± error_bound)
        // If the check value lands outside ShiftCheckTable's [0, 65535] range,
        // the prover fails with "Final numerator was non-zero".
        //
        // Problem: epsilon in sqrt(mean_sq + eps) inflates the denominator,
        // which shrinks the normalising factor, which shrinks the outputs,
        // which makes sum(output²) too small, which overflows the check table.
        // This is especially severe for rows with small input magnitudes where
        // eps is significant relative to mean(input²) (e.g. Llama2 RMSNorm).
        //
        // Fix: don't use epsilon here at all. Its only purpose in float
        // RMSNorm is to prevent division by zero, which we handle explicitly
        // via the `input_sumsq != 0` branch below. Instead, compute the
        // normalising factor directly from the target output sum-of-squares:
        //
        //   nws = sqrt(normalised_sum_sq / input_sumsq)
        //
        // This guarantees sum(output²) ≈ normalised_sum_sq (targeting the
        // center of the valid range to leave margin for fixed-point rounding).
        //
        // Note on zero-input rows:
        //   If input_sumsq == 0 we set nws = 0 to avoid log2(0) = -inf in
        //   the fract/shift decomposition below. Output will be all zeros.
        //   In practice zero rows don't occur (quantisation spreads values).
        // ───────────────────────────────────────────────────────────────────────

        let input_sumsq_data: Vec<Element> = summed.get_data();
        let multiplier_shape = summed.shape();

        // Normalisation check parameters (same formula used by the prover/verifier
        // in variant/proving.rs and variant/verifying.rs).
        let normalised_sum_sq = (self.normalisation_dim_size() as f32
            / (normalisation_scaling_factor.scale() * normalisation_scaling_factor.scale()))
        .round_ties_even() as Element;
        let error_bound = (self.normalisation_dim_size() as f32
            * (2.0f32 * normalisation_scaling_factor.scale().recip() + 1.0f32))
            .round_ties_even() as Element;

        let target_sumsq = normalised_sum_sq as f32;
        let mut cache = self.cache.lock().unwrap();
        // P1：update 前的旧缓存值，用于判断 max_shift 是否跨调用/跨轮增长。
        #[cfg(feature = "p1-debug")]
        let cache_prev = cache.get_shift();
        let (mut fract_data, shift_data) = input_sumsq_data.iter().map(|&input_sumsq| {
            if input_sumsq != 0 {
                let nws = (target_sumsq / input_sumsq as f32).sqrt();
                let log_x = nws.log2();
                let fract_mul = (2.0f32.powf(log_x.fract()) * (1u64 << FIXED_POINT_SCALE) as f32).round_ties_even() as Element;
                let shift_amount = log_x.trunc() as Element - FIXED_POINT_SCALE as Element;
                if shift_amount < 0 {
                    cache.update(shift_amount.abs());
                    (fract_mul, shift_amount.abs())
                } else {
                    panic!("RMSNorm normalising factor fract part calculation produced invalid shift amount {}", shift_amount);
                }
            } else {
                // Zero row: use a dummy shift value, the fract_mul will be zeroed
                cache.update(FIXED_POINT_SCALE as Element + 1);
                (0i64, FIXED_POINT_SCALE as Element + 1)
            }
        }).unzip::<Element, Element, Vec<Element>, Vec<Element>>();

        let max_shift = cache.get_shift();

        // P1 forward 侧 shift 探针：right_shift 的唯一来源就是这里的 cache
        // max_shift（数据依赖、跨调用单调累积）。打印实例标识（cache 的
        // Arc 地址，同一层实例恒定）、行数、本调用内行级 |shift| 最大值、
        // 零行数。与 [p1-chunk] PROVE 的 right_shift 对照：
        //   - fwd max_shift == prove right_shift → proving data 忠实于 forward
        //   - 不一致 → forward 与 witness-gen/prove 之间 proving data 被改写
        #[cfg(feature = "p1-debug")]
        {
            let row_shift_max = shift_data.iter().copied().max().unwrap_or(0);
            let zero_rows = input_sumsq_data.iter().filter(|&&v| v == 0).count();
            eprintln!(
                "[p1-fwd-shift] inst={:#x} dim={} in_bits={} rows={} max_shift={} cache_prev={} row_shift_max={} zero_rows={}",
                std::sync::Arc::as_ptr(&self.cache) as usize,
                self.normalisation_dim_size,
                input_scaling_factor.bit_size(),
                input_sumsq_data.len(),
                max_shift,
                cache_prev,
                row_shift_max,
                zero_rows,
            );
        }

        for (mul_val, shift_val) in fract_data.iter_mut().zip(shift_data.iter()) {
            let shift_diff = max_shift - *shift_val;
            *mul_val <<= shift_diff;
        }

        let mult_tensor_data = TensorData::new(fract_data, multiplier_shape);
        let mult = WrappedTensor::try_from(mult_tensor_data)?;

        let proving_data = RMSNormProvingData::new(
            mult,
            max_shift.unsigned_abs() as usize,
            normalised_sum_sq,
            error_bound,
            input_scaling_factor.bit_size() + 1,
            self.alpha.is_some(),
        );

        let table = Table::new_normalisation(normalisation_scaling_factor.bit_size() + 1);
        // P1 forward 读取时刻探针（读#2）：apply 前的输入快照（slot 800）。
        // 与入口快照（slot 768）不同 ⇒ 输入在 evaluate 内部（sumsq 读#1 到
        // apply 读#2 之间）被瞬态污染 → [p1-fwd-internal]。
        #[cfg(feature = "p1-debug")]
        {
            use crate::lookup::p1_probe::{FORWARD_READ2_SLOT, current_node_id, record_forward_read};
            if let Some(n) = current_node_id() {
                let data = input.get_data();
                let h = record_forward_read(FORWARD_READ2_SLOT, &data, &shape);
                if let Some(h) = h {
                    eprintln!("[p1-fwd-read] node=N{n} in2_hash={h:#x}");
                    if let Some(entry_h) = _fwd_read_in
                        && entry_h != h
                    {
                        eprintln!(
                            "[p1-fwd-internal] node N{n}: input changed INSIDE evaluate \
                             entry={entry_h:#x} before-apply={h:#x} -> transient pollution window (a)"
                        );
                    }
                }
            }
        }
        let tmp_output = proving_data.apply(input, &table)?;

        // Get the alpha
        let output = match self.alpha.as_ref() {
            Some(keyed_alpha) => {
                let alpha_tensor = keyed_alpha.wrapped_tensor()?.clone();
                // P1 §20：记录 forward 时刻的 alpha 哈希（与 prove 时刻现读的
                // self.alpha 对照）。alpha 是唯一「forward 与 prove 各读一次」
                // 的参数张量：forward 用它算 live 输出，prove 用它构造 weight_mle。
                // 若两次读到不同内容，`mles[0]*weight != live` 而自检必失败，
                // 且输入/输出的哈希链完全看不到。
                #[cfg(feature = "p1-debug")]
                {
                    use crate::lookup::p1_probe::{current_node_id, record_forward_read, FORWARD_ALPHA_SLOT};
                    if let Some(n) = current_node_id() {
                        if let Ok(at) = Tensor::try_from(&alpha_tensor) {
                            let adata = at.data();
                            let ashape = at.shape().clone();
                            if let Some(h) = record_forward_read(FORWARD_ALPHA_SLOT, &adata, &ashape)
                            {
                                eprintln!(
                                    "[p1-fwd-alpha] node=N{n} alpha_hash={h:#x} shape={ashape:?}"
                                );
                            }
                        }
                    }
                }
                let expanded_alpha = match shape.rank() {
                    1 => alpha_tensor,
                    2 => alpha_tensor.unsqueeze_dim_2(),
                    3 => alpha_tensor.unsqueeze_dim_3(),
                    4 => alpha_tensor.unsqueeze_dim_4(),
                    _ => {
                        anyhow::bail!(
                            "Unsupported input rank for RMSNorm quantised evaluation: {}",
                            shape.rank()
                        );
                    }
                };
                tmp_output.mul(expanded_alpha)?
            }
            None => tmp_output,
        };

        // P1 forward 读取时刻探针：最终输出张量哈希（slot 776，return 前）。
        // 与 ingest 侧 output_slot(0) 哈希对照 → 输出在 forward 后被改写
        // 则为窗口 C。
        #[cfg(feature = "p1-debug")]
        {
            use crate::lookup::p1_probe::{
                FORWARD_OUT_READ_SLOT, current_node_id, record_forward_read,
            };
            if let Some(n) = current_node_id() {
                let out_shape = output.shape();
                let data = output.get_data();
                if let Some(h) = record_forward_read(FORWARD_OUT_READ_SLOT, &data, &out_shape) {
                    eprintln!("[p1-fwd-read] node=N{n} out_hash={h:#x}");
                }
            }
        }

        // P1 forward 读取时刻探针：mult（proving_data.normalisation）哈希
        // （slot 784）。ingest 侧记录同一张量到 NORMALISATION_SLOT，
        // witness-gen 的 check_witness_input 会自动对照 → 覆盖
        // forward→handle/store→witness-gen hydrate 的 mult 窗口（窗口 b）。
        #[cfg(feature = "p1-debug")]
        {
            use crate::lookup::p1_probe::{FORWARD_MULT_SLOT, current_node_id, record_forward_read};
            if let Some(n) = current_node_id() {
                let mdata = proving_data.normalisation.get_data();
                let mshape = proving_data.normalisation.shape();
                if let Some(h) = record_forward_read(FORWARD_MULT_SLOT, &mdata, &mshape) {
                    eprintln!("[p1-fwd-read] node=N{n} mult_hash={h:#x}");
                }
            }
        }

        Ok(LayerOut::from_tensor(output).with_proving_data(ProvingData::RMSNorm(proving_data)))
    }
}

#[cfg(test)]
mod tests {

    use super::*;

    use proptest::prelude::*;
    use std::{
        fmt::{Debug, Display},
        ops::Range,
    };

    #[test]
    fn test_quantised() {
        let input = Tensor::<f32>::random(&Shape::new(vec![60, 640]));
        let input_shape = input.shape();
        let layer = RMSNorm::new(None, 1e-5, Some(input_shape.dim(-1))).unwrap();

        let wrapped_input = WrappedTensor::try_from(&input).unwrap();
        let LayerOut { outputs, .. } = layer.evaluate_float_internal(&[&wrapped_input]).unwrap();

        let input_scaling = ScalingFactor::from_tensor(&input, None);
        let output_native = outputs[0].to_native();
        let output_scaling = ScalingFactor::from_tensor(&output_native, None);

        // We want to calculate the largest quantisation domain that will allow us to fit the magnitude normalisation check into
        // a single shift check table. This means we need twice the error bound to have a bit length <= SHIFT_CHECK_TABLE_BIT_SIZE.
        // The error bound is normalisation_dim_size * (1.0 / normalisation_scaling_factor + 0.25) so we can rearrange to find the normalisation_scaling_factor that will allow us to fit into the table.
        // The rearrangement gives us (2^SHIFT_CHECK_TABLE_BIT_SIZE / normalisation_dim_size) - 0.25 >= 1.0 / normalisation_scaling_factor, so normalisation_scaling_factor >= 1.0 / ((2^SHIFT_CHECK_TABLE_BIT_SIZE / normalisation_dim_size) - 0.25).
        let minimum_normalising_scale = 2.0
            / ((1u64 << (SHIFT_CHECK_TABLE_BIT_SIZE - 1)) as f32
                / layer.normalisation_dim_size as f32
                - 1.0);

        // The scale is calculated as (float_max - float_min) / (quant_max - quant_min)
        let mut normalisation_bits = *quantization::BIT_LEN;
        let norm_max = (layer.normalisation_dim_size() as f32).sqrt();
        let norm_min = -norm_max;

        let mut test_scale = (norm_max - norm_min) / ((1 << normalisation_bits) as f32);
        while test_scale < minimum_normalising_scale && normalisation_bits > 1 {
            normalisation_bits -= 1;
            test_scale = (norm_max - norm_min) / ((1 << normalisation_bits) as f32);
        }

        let norm_quant_min: Element = -1 << (normalisation_bits - 1);
        let norm_quant_max: Element = (1 << (normalisation_bits - 1)) - 1;
        let normalisation_scaling_factor = ScalingFactor::from_parts(
            norm_max,
            norm_min,
            test_scale,
            (norm_quant_min, norm_quant_max),
        );

        let QuantizeOutput { quantized_op, .. } = layer
            .quantise(input_scaling, normalisation_scaling_factor, output_scaling)
            .unwrap();

        let quantised_input = input.quantize(&input_scaling);
        let wrapped_quantised_input = WrappedTensor::try_from(&quantised_input).unwrap();
        let quantised_layer_out = quantized_op
            .evaluate_quantised_internal(&[&wrapped_quantised_input])
            .unwrap();

        let quantised_output = quantised_layer_out.outputs();
        let RMSNormProvingData {
            normalisation: _,
            lookup_verifier,
        } = quantised_layer_out.try_rmsnorm_data().unwrap();

        let dim_size = quantized_op.normalisation_dim_size();
        let quantized_dim_size = lookup_verifier.normalisation_sum_sq;
        let bound_dim_size = lookup_verifier.error_bound;

        for output_chunk in quantised_output[0].get_data().chunks(dim_size) {
            let square_sum = output_chunk.iter().map(|x| x * x).sum::<Element>();
            let diff = (quantized_dim_size - square_sum).abs();
            assert!(
                diff <= bound_dim_size || square_sum == 0,
                "Norm not within range bound, got square sum {square_sum} expected to be within {bound_dim_size} of {quantized_dim_size} or equal 0, was actually {diff}, out by {}, chunk: {:?}",
                diff - bound_dim_size,
                output_chunk
            );
        }
    }

    #[derive(Clone)]
    struct Input {
        input: Tensor<f32>,
    }

    impl Debug for Input {
        fn fmt(
            &self,
            fmt: &mut std::fmt::Formatter<'_>,
        ) -> std::result::Result<(), std::fmt::Error> {
            let non_zero = self.input.data().iter().filter(|&&x| x != 0.0).count();
            fmt.debug_struct("Input")
                .field(
                    "input",
                    &format_args!(
                        "Input{{shape: {:?}, non_zero: {}}}",
                        self.input.shape(),
                        non_zero
                    ),
                )
                .finish()
        }
    }

    impl Display for Input {
        fn fmt(&self, fmt: &mut std::fmt::Formatter<'_>) -> Result<(), std::fmt::Error> {
            write!(fmt, "Input{{input: {:?}}}", self.input.shape(),)
        }
    }

    fn rmsnorm_input(
        normalisation_dim: Range<usize>,
        other_dims: Range<usize>,
    ) -> impl Strategy<Value = Input> {
        (
            normalisation_dim,
            prop::collection::vec(other_dims, 1usize..=3),
        )
            .prop_flat_map(move |(normalisation_dim, mut shape)| {
                shape.push(normalisation_dim);
                let input = Tensor::any(Shape::new(shape));
                input.prop_map(|input| Input { input })
            })
    }

    /// Regression test for the epsilon-bias bug (see comment in evaluate_quantised_internal).
    /// Creates input where Row 0 has ~100x smaller values than other rows, which makes
    /// epsilon significant for Row 0's mean(input²). Without the norm_with_scale clamp,
    /// Row 0's output sumsq falls below the normalisation check range and overflows
    /// ShiftCheckTable, causing "Final numerator was non-zero" during proving.
    #[test]
    fn test_quantised_heterogeneous_magnitudes() {
        let dim = 640;
        let num_rows = 5;

        // Create input where Row 0 has ~10x smaller values than other rows
        let mut data = Vec::with_capacity(num_rows * dim);
        for row in 0..num_rows {
            let scale = if row == 0 { 0.01 } else { 1.0 };
            for j in 0..dim {
                // Deterministic pseudo-random-ish values
                let val = ((row * dim + j) as f32 * 0.618034 % 2.0 - 1.0) * scale;
                data.push(val);
            }
        }

        let input = Tensor::new(Shape::new(vec![num_rows, dim]), data).unwrap();
        let input_shape = input.shape();
        let layer = RMSNorm::new(None, 1e-5, Some(input_shape.dim(-1))).unwrap();

        let wrapped_input = WrappedTensor::try_from(&input).unwrap();
        let LayerOut { outputs, .. } = layer.evaluate_float_internal(&[&wrapped_input]).unwrap();

        let input_scaling = ScalingFactor::from_tensor(&input, None);
        let output_native = outputs[0].to_native();
        let output_scaling = ScalingFactor::from_tensor(&output_native, None);

        let minimum_normalising_scale = 2.0
            / ((1u64 << (SHIFT_CHECK_TABLE_BIT_SIZE - 1)) as f32
                / layer.normalisation_dim_size as f32
                - 1.0);

        let mut normalisation_bits = *quantization::BIT_LEN;
        let norm_max = (layer.normalisation_dim_size() as f32).sqrt();
        let norm_min = -norm_max;

        let mut test_scale = (norm_max - norm_min) / ((1 << normalisation_bits) as f32);
        while test_scale < minimum_normalising_scale && normalisation_bits > 1 {
            normalisation_bits -= 1;
            test_scale = (norm_max - norm_min) / ((1 << normalisation_bits) as f32);
        }

        let norm_quant_min: Element = -1 << (normalisation_bits - 1);
        let norm_quant_max: Element = (1 << (normalisation_bits - 1)) - 1;
        let normalisation_scaling_factor = ScalingFactor::from_parts(
            norm_max,
            norm_min,
            test_scale,
            (norm_quant_min, norm_quant_max),
        );

        let QuantizeOutput { quantized_op, .. } = layer
            .quantise(input_scaling, normalisation_scaling_factor, output_scaling)
            .unwrap();

        let quantised_input = input.quantize(&input_scaling);
        let wrapped_quantised_input = WrappedTensor::try_from(&quantised_input).unwrap();

        let quantised_layer_out = quantized_op
            .evaluate_quantised_internal(&[&wrapped_quantised_input])
            .unwrap();

        let quantised_output = quantised_layer_out.outputs();
        let RMSNormProvingData {
            normalisation: _,
            lookup_verifier,
        } = quantised_layer_out.try_rmsnorm_data().unwrap();

        let normalised_sumsq = lookup_verifier.normalisation_sum_sq;
        let error_bound = lookup_verifier.error_bound;

        let dim_size = quantized_op.normalisation_dim_size();
        for (row, output_chunk) in quantised_output[0].get_data().chunks(dim_size).enumerate() {
            let square_sum = output_chunk.iter().map(|x| x * x).sum::<Element>();
            let diff = (normalised_sumsq - square_sum).abs();
            assert!(
                diff <= error_bound || square_sum == 0,
                "Row {}: Norm not within range bound, got square sum {square_sum} expected to be within {error_bound} of {normalised_sumsq} or equal 0, was actually {diff}, out by {}",
                row,
                diff - error_bound,
            );
        }
    }

    proptest! {
        #[test]
        fn proptest_rmsnorm_evaluate_quantised(input in rmsnorm_input(10usize..768, 2usize..64)) {
            let Input {
                input,
            } = input;

            let input_shape = input.shape();
            let layer = RMSNorm::new(None, 1e-5, Some(input_shape.dim(-1))).unwrap();

            let wrapped_input = WrappedTensor::try_from(&input).unwrap();
            let LayerOut { outputs, .. } = layer.evaluate_float_internal(&[&wrapped_input]).unwrap();


            let input_scaling = ScalingFactor::from_tensor(&input, None);
            let output_native = outputs[0].to_native();
            let output_scaling = ScalingFactor::from_tensor(&output_native, None);

            // We want to calculate the largest quantisation domain that will allow us to fit the magnitude normalisation check into
            // a single shift check table. This means we need twice the error bound to have a bit length <= SHIFT_CHECK_TABLE_BIT_SIZE.
            // The error bound is normalisation_dim_size * (1.0 / normalisation_scaling_factor + 0.25) so we can rearrange to find the normalisation_scaling_factor that will allow us to fit into the table.
            // The rearrangement gives us (2^SHIFT_CHECK_TABLE_BIT_SIZE / normalisation_dim_size) - 0.25 >= 1.0 / normalisation_scaling_factor, so normalisation_scaling_factor >= 1.0 / ((2^SHIFT_CHECK_TABLE_BIT_SIZE / normalisation_dim_size) - 0.25).
            let minimum_normalising_scale = 2.0
            / ((1u64 << (SHIFT_CHECK_TABLE_BIT_SIZE - 1)) as f32
                / input_shape.dim(-1) as f32
                - 1.0);

            // The scale is calculated as (float_max - float_min) / (quant_max - quant_min)
            let mut normalisation_bits = *quantization::BIT_LEN;
            let norm_max = (layer.normalisation_dim_size() as f32).sqrt();
            let norm_min = -norm_max;

            let mut test_scale = (norm_max - norm_min) / ((1 << normalisation_bits) as f32);
            while test_scale < minimum_normalising_scale && normalisation_bits > 1 {
                normalisation_bits -= 1;
                test_scale = (norm_max - norm_min) / ((1 << normalisation_bits) as f32);
            }

            let norm_quant_min: Element = -1 << (normalisation_bits - 1);
            let norm_quant_max: Element = (1 << (normalisation_bits - 1)) - 1;
            let normalisation_scaling_factor = ScalingFactor::from_parts(
                norm_max,
                norm_min,
                test_scale,
                (norm_quant_min, norm_quant_max),
            );

            let QuantizeOutput { quantized_op, .. } = layer.quantise(input_scaling, normalisation_scaling_factor, output_scaling).unwrap();

            let quantised_input = input.quantize(&input_scaling);
            let wrapped_quantised_input = WrappedTensor::try_from(&quantised_input).unwrap();

            let quantised_layer_out = quantized_op.evaluate_quantised_internal(&[&wrapped_quantised_input]).unwrap();


            let quantised_output = quantised_layer_out.outputs();
            let RMSNormProvingData {
                normalisation: _,
                lookup_verifier,
            } = quantised_layer_out.try_rmsnorm_data().unwrap();

            let normalised_sumsq = lookup_verifier.normalisation_sum_sq;
            let error_bound = lookup_verifier.error_bound;

            let dim_size = quantized_op.normalisation_dim_size();
            let scale_squared = normalisation_scaling_factor.scale().powi(2);
            for output_chunk in quantised_output[0].get_data().chunks(dim_size) {
                let square_sum = output_chunk.iter().map(|x| x * x).sum::<Element>();
                let diff = (normalised_sumsq - square_sum).abs();
                prop_assert!(diff <= error_bound || square_sum == 0,
                    "Norm not within range bound, got square sum {square_sum} expected to be within {error_bound} (float: {}) of {normalised_sumsq} or equal 0, was actually {diff}, out by {}, (float: {}, scale factor: {}), chunk: {:?} (float: {:?}, norm max: {}, norm min: {})",
                 error_bound as f32 * scale_squared, diff - error_bound, (diff - error_bound) as f32 * scale_squared, scale_squared, output_chunk, output_chunk.iter().map(|x| *x as f32 * normalisation_scaling_factor.scale()).collect::<Vec<f32>>(), normalisation_scaling_factor.max(), normalisation_scaling_factor.min());
            }
        }
    }
}
