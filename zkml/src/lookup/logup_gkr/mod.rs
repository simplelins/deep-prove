pub mod circuit;
pub mod prover;
pub mod structs;
pub mod verifier;

#[cfg(test)]
mod tests {
    use ark_ff::UniformRand;
    use dp_crypto::IntoMLE;

    use crate::{
        default_transcript,
        lookup::logup_gkr::{
            prover::new_batch_multiple_sizes_prove,
            structs::{LogUpInput, LogUpVerifierInstance, ProofType},
            verifier::new_verify_logup_proof_multiple_sizes,
        },
        rng_from_env_or_random,
        testing::random_field_vector,
    };

    type F = ark_bn254::Fr;

    #[test]
    fn test_logup_small_bridge() {
        // P1 桥烟测用最小实例(总层数 2 → 3 个 sumcheck 轮),env 未设置时即纯 CPU。
        let mut rng = rng_from_env_or_random();
        let column = random_field_vector::<F>(1 << 3);
        let constant_challenge = F::rand(&mut rng);
        let column_separation_challenge = F::rand(&mut rng);
        let input = LogUpInput::<F>::new_lookup(
            vec![column.clone()],
            constant_challenge,
            column_separation_challenge,
            1,
        )
        .unwrap();
        let mut prover_transcript = default_transcript();
        let proof =
            new_batch_multiple_sizes_prove(&[input], &mut prover_transcript).unwrap();

        // 端到端校验：桥吸收的 transcript 字节必须与纯 CPU 完全同构，
        // 否则 verifier 会拒绝（轮消息一致但挑战序列多/少一次也会失败）。
        let instance = LogUpVerifierInstance::<F>::new(
            constant_challenge,
            column_separation_challenge,
            1,
            ProofType::Lookup,
            2,
        );
        let mut verifier_transcript = default_transcript();
        let claim = new_verify_logup_proof_multiple_sizes(
            &proof,
            &[instance],
            &mut verifier_transcript,
        )
        .unwrap();
        let output_claims = claim.output_claims();
        assert_eq!(output_claims.len(), 1);
        let expected = column
            .into_mle()
            .evaluate(output_claims[0].point())
            .unwrap();
        assert_eq!(output_claims[0].evaluation(), expected);
    }

    #[test]
    fn test_logup_batch_prove() {
        let mut rng = rng_from_env_or_random();
        // First we make a few instances of different sizes
        let (inputs, instances): (Vec<LogUpInput<F>>, Vec<Vec<LogUpVerifierInstance<F>>>) = (7..12)
            .rev()
            .map(|n| {
                let column = random_field_vector::<F>(1 << n);
                let column_2 = random_field_vector::<F>(1 << n);

                let constant_challenge = F::rand(&mut rng);
                let column_separation_challenge = F::rand(&mut rng);

                let column_evals = vec![column.clone(), column_2.clone()];
                let input = LogUpInput::<F>::new_lookup(
                    column_evals.clone(),
                    constant_challenge,
                    column_separation_challenge,
                    1,
                )
                .unwrap();

                let instance = LogUpVerifierInstance::<F>::new(
                    constant_challenge,
                    column_separation_challenge,
                    1,
                    crate::lookup::logup_gkr::structs::ProofType::Lookup,
                    n - 1,
                );
                (input, vec![instance; 2])
            })
            .unzip();

        let mut prover_transcript = default_transcript();

        let proof = new_batch_multiple_sizes_prove(&inputs, &mut prover_transcript).unwrap();

        let mut verifier_transcript = default_transcript();
        let flat_instances = instances.iter().flatten().cloned().collect::<Vec<_>>();
        let logup_claim = new_verify_logup_proof_multiple_sizes(
            &proof,
            &flat_instances,
            &mut verifier_transcript,
        )
        .unwrap();

        let flat_columns = inputs
            .iter()
            .flat_map(|input| input.column_evals().to_vec())
            .collect::<Vec<_>>();
        for (verifier_claim, column) in logup_claim.output_claims().iter().zip(flat_columns) {
            let column_mle = column.into_mle();
            let expected_eval = column_mle.evaluate(verifier_claim.point()).unwrap();
            assert_eq!(verifier_claim.evaluation(), expected_eval);
        }
    }
}
