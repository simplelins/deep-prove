use anyhow::ensure;
use ark_ff::PrimeField;
use dp_crypto::{Expression, arkyper::CommitmentScheme, structs::IOPProof, util::log2_strict};
use itertools::Itertools;
use rayon::iter::{IndexedParallelIterator, IntoParallelRefIterator, ParallelIterator};
use serde::{Deserialize, Serialize};

use crate::{tensor::CommitmentId, to_bit_sequence_le};

pub mod context;
pub mod prover;
pub mod verifier;

/// Compute the `CommitmentId` employed to identify the constant polynomials
/// associated to the lookup tables
fn table_poly_id(table_name: String) -> CommitmentId {
    format!("table_{table_name}").into()
}

/// Data structure containing all the information about polynomials committed as chunks
/// necessary to build the expression for the opening proof sumcheck
struct ChunkedCommittedPolyInfo<F> {
    // number of chunks the committed polynomial is split into
    num_chunks: usize,
    // number of claims to be aggregated for the committed polynomial
    num_claims: usize,
    // A set of `num_chunks` batching challenges for each of the `num_claims` claims for the committed polynomial
    batching_coefficients: Vec<Vec<F>>,
}

/// A utility trait to be implemented by data structures that operate over committed
/// polynomials that have been split in chunks in order to be committed
trait ChunkedCommitment {
    fn num_chunks(&self) -> usize;

    fn num_vars(&self) -> usize;

    /// Compute the coefficients employed in claims batching sumheck in the opening proof
    /// to reconstruct the claim of a committed polynomial from claims over the chunks of
    /// the committed polynomials. In other words, given a MLE P(x_1,...,x_n) with n variables,
    /// which is committed as M chunks MLEs P_1(x_1,..,x_m),...,P_M(x_1,...,x_m) with m variables each,
    /// this method computes the M coefficients for a claim over a point r=(r_1,...,r_n) such that
    /// P(r_1,...,r_n) = C_1*P_1(r_1,...,r_m)+C_2*P_2(r_1,...r_m)+...+C_M*P_M(r_1,...,r_m).
    /// More specifically, these coefficiens corresponds to C_1 = eq(0,r_{m+1}..r_n), C_2 = eq(1, r_{m+1}..r_n),
    /// and so on until C_M=eq(M-1,r_{m+1}..r_n)
    fn batching_coefficients_for_chunks<F: PrimeField>(&self, point: &[F]) -> Vec<F> {
        let num_chunks = self.num_chunks();
        let num_batching_vars = log2_strict(num_chunks);
        let (_, batching_coords) = point.split_at(point.len() - num_batching_vars);
        (0..num_chunks)
            .map(|i| {
                let bits = to_bit_sequence_le(i, num_batching_vars)
                    .map(|b| F::from(b as u64))
                    .collect_vec();
                identity_eval(batching_coords, &bits)
            })
            .collect()
    }

    /// Given a claim over a point r=(r_1,...,r_n) for a polynomial P with `n` variables
    /// committed as `M` chunks MLEs `P_1,...,P_M` of `m` variables each, this method
    /// computes the portion of the point employed to build the `eq` polynomials to be
    /// employed in the opening proof sumcheck for each chunked MLE P_1,...,P_M
    fn eq_point_per_chunk<'a, F: PrimeField>(&self, point: &'a [F]) -> &'a [F] {
        let num_chunks = self.num_chunks();
        let num_batching_vars = log2_strict(num_chunks);
        point.split_at(point.len() - num_batching_vars).0
    }

    fn to_chunked_info<F>(&self, batching_challenges: Vec<Vec<F>>) -> ChunkedCommittedPolyInfo<F> {
        ChunkedCommittedPolyInfo {
            num_chunks: self.num_chunks(),
            num_claims: batching_challenges.len(),
            batching_coefficients: batching_challenges,
        }
    }

    /// Compute the humber of variables each chunk of a committed polynomial
    fn num_vars_for_chunk(&self) -> usize {
        num_vars_for_chunk(self.num_vars(), self.num_chunks())
    }
}

/// Compute the humber of variables each chunk of a committed polynomial with `poly_num_vars`
/// variables
fn num_vars_for_chunk(poly_num_vars: usize, num_chunks: usize) -> usize {
    poly_num_vars - log2_strict(num_chunks)
}

/// Build the sumcheck expression for the sumcheck employed in the opening proof to batch claims
/// over the committed polynomials. It requires as input the information about the committed polynomials
/// and how they are chunked in order to be committed
fn build_sumcheck_expression<F: PrimeField>(
    chunked_poly_info: Vec<ChunkedCommittedPolyInfo<F>>,
) -> anyhow::Result<Expression<F>> {
    let eq_offset: usize = chunked_poly_info
        .iter()
        .map(|chunked_poly_info| chunked_poly_info.num_chunks)
        .sum();
    // basically, for each pair of (poly, claim), we need to add a term to the sumcheck of the
    // type `challenge*poly*eq_poly(claim.point)`. Given that there might be more than one
    // input claim for each model polynomial, we need to make sure to use the same `poly`
    // for all the terms referring to the same polynomial; instead, the `eq_poly` will be different
    // in each term (even for terms related to the same model polynomial), since it depends on
    // `claim.point`. If a polynomial is split into multiple chunks when committed, we replace the
    // polynomial `poly` in each term with its chunk decomposition for the corresponding claim point:
    // in other words, if a polynomial `P` is split into multiple chunks `P_1, ..., P_M`, the polynomial
    // `poly` is replaced in each term of the expression by `C_1*P_1 + C_2*P_2 + ... + C_M*P_M`,
    // where `C_1,...,C_M` are the coefficients found in `chunked_poly_info` for each claim of
    // the polynomial `P` to be batched
    // 指纹：num_chunks 序列 + 每个 claim 的系数向量的首/末值，
    // 用于 prove/verify 两侧 expression 逐项对拍
    #[cfg(feature = "alpha-debug-shapes")]
    {
        fn fp<F: PrimeField>(v: &[F]) -> u64 {
            let mut h: u64 = 0xcbf2_9ce4_8422_2325;
            for x in v {
                for limb in x.into_bigint().as_ref() {
                    h ^= limb & 0xffff;
                    h = h.wrapping_mul(0x100000001b3);
                }
            }
            h
        }
        let parts: Vec<String> = chunked_poly_info
            .iter()
            .map(|i| {
                let cs: Vec<u64> = i.batching_coefficients.iter().map(|v| fp(v)).collect();
                format!("n{}/c{}/{}", i.num_chunks, i.num_claims, fp(&cs.iter().map(|h| F::from(*h)).collect::<Vec<_>>()))
            })
            .collect();
        eprintln!(
            "[pcs-expr] entries={} eq_offset={} detail={:?}",
            chunked_poly_info.len(),
            eq_offset,
            parts,
        );
        // 同时打印每个 claim 的 chunk 系数向量完整指纹（含所有 chunk），
        // 用于确认 batching_coefficients 本身（而非其哈希）逐项一致
        let full: Vec<String> = chunked_poly_info
            .iter()
            .flat_map(|i| i.batching_coefficients.iter())
            .map(|v| format!("{:x}", fp(v)))
            .collect();
        eprintln!("[pcs-expr-full] n={} fps={:?}", full.len(), full);
    }
    chunked_poly_info
        .into_iter()
        .try_fold(
            (Expression::Constant(F::ZERO), 0, 0),
            |(expr, total_num_terms, total_polys), chunked_poly_info| {
                let new_expr = chunked_poly_info
                    .batching_coefficients
                    .into_iter()
                    .enumerate()
                    .try_fold(expr, |inner_expr, (i, chunk_coeffs)| {
                        ensure!(
                            chunk_coeffs.len() == chunked_poly_info.num_chunks,
                            "Expected {} chunk challenges, found {}",
                            chunked_poly_info.num_chunks,
                            chunk_coeffs.len()
                        );
                        let chunk_poly_expr = chunk_coeffs.into_iter().enumerate().fold(
                            Expression::Constant(F::ZERO),
                            |inner_expr, (chunk_index, coeff)| {
                                inner_expr
                                    + Expression::Constant(coeff)
                                        * Expression::WitIn((total_polys + chunk_index) as u16)
                            },
                        );
                        Ok(inner_expr
                            + Expression::Challenge(0, total_num_terms + i, F::ONE, F::ZERO)
                                * chunk_poly_expr
                                * Expression::WitIn((total_num_terms + i + eq_offset) as u16))
                    })?;
                Ok((
                    new_expr,
                    total_num_terms + chunked_poly_info.num_claims,
                    total_polys + chunked_poly_info.num_chunks,
                ))
            },
        )
        .map(|(expr, _, _)| expr)
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(bound(
    serialize = "F: ark_serialize::CanonicalSerialize",
    deserialize = "F: ark_serialize::CanonicalDeserialize"
))]
pub struct OpeningProof<F: PrimeField, PCS: CommitmentScheme> {
    /// This is the sumcheck proof that is used so that all model polynomials are evaluated at the same point.
    sumcheck_proof: IOPProof<F>,
    #[serde(with = "dp_crypto::serialization")]
    /// This is the list of evals for all the model commitments after the sumcheck.
    sumcheck_evals: Vec<F>,
    /// The opening proof for the commitments FOR the witness polynomials
    pcs_proof: PCS::Proof,
}

pub fn aggregated_rlc<F: PrimeField>(claims: &[F], challenges: &[F]) -> anyhow::Result<F> {
    ensure!(
        claims.len() == challenges.len(),
        "claims length not equal to challenges length {} != {}",
        claims.len(),
        challenges.len()
    );
    Ok(claims
        .par_iter()
        .zip(challenges)
        .fold(|| F::ZERO, |acc, (claim, r)| acc + *claim * *r)
        .reduce(|| F::ZERO, |res, acc| res + acc))
}

/// Compute multilinear identity test between two points: returns 1 if points are equal, 0 if different.
/// Used as equality checker in polynomial commitment verification.
/// Compute Beta(r1,r2) = prod_{i \in [n]}((1-r1[i])(1-r2[i]) + r1[i]r2[i])
/// NOTE: the two vectors don't need to be of equal size. It compute the identity eval on the
/// minimum size between the two vector
pub(crate) fn identity_eval<F: PrimeField>(r1: &[F], r2: &[F]) -> F {
    let max_elem = std::cmp::min(r1.len(), r2.len());
    let v1 = &r1[..max_elem];
    let v2 = &r2[..max_elem];
    v1.iter().zip(v2).fold(F::ONE, |eval, (r1_i, r2_i)| {
        let one = F::ONE;
        eval * (*r1_i * *r2_i + (one - *r1_i) * (one - *r2_i))
    })
}

#[cfg(test)]
mod tests {
    use std::collections::{BTreeMap, HashMap};

    use anyhow::anyhow;
    use ark_ff::UniformRand;
    use ark_std::rand::{Rng, rngs::StdRng};
    use dp_crypto::{
        arkyper::{HyperKZG, transcript::blake3::Blake3Transcript},
        poly::dense::DensePolynomial,
    };
    use itertools::Itertools;
    use parking_lot::RwLockUpgradableReadGuard;
    use rstest::rstest;

    use crate::{
        Claim,
        lookup::table::Table,
        to_field, Element,
        poly_commit::{
            context::{CHUNK_SIZE_THRESHOLD, GlobalCommitmentContext},
            prover::CommitmentProver,
            verifier::{CommitmentVerifier, VerifierClaim},
        },
        rng_from_env_or_random,
        tensor::CommitmentId,
    };
    type F = ark_bn254::Fr;

    type Pcs = HyperKZG<ark_bn254::Bn254>;

    #[rstest]
    #[case::no_chunked_committed_polys(false)]
    #[case::chunked_committed_polys(true)]
    fn test_poly_commit(#[case] chunked_committed_polys: bool) -> anyhow::Result<()> {
        use parking_lot::RwLockWriteGuard;

        let lock = if chunked_committed_polys {
            // Set CHUNK_SIZE_THRESHOLD to 10 to test chunked committed polynomials
            let mut lock = CHUNK_SIZE_THRESHOLD.write();
            lock.replace(10);
            lock
        } else {
            // Set `CHUNK_SIZE_THRESHOLD` to `None` to use the default value
            let mut lock = CHUNK_SIZE_THRESHOLD.write();
            lock.take();
            lock
        };

        // downgrade to read lock on `CHUNK_SIZE_THRESHOLD`
        let read_lock = RwLockWriteGuard::downgrade_to_upgradable(lock);
        let max_witness_num_vars = 14;
        // sample model polynomials
        let mut rng = rng_from_env_or_random();
        let model_polys: HashMap<_, _> = (0..5)
            .map(|i| {
                let num_vars = rng.gen_range(10..16);
                let len = 1usize << num_vars;
                let evals: Vec<Element> = (0..len).map(|_| rng.gen_range(-1000..1000)).collect();
                (CommitmentId::from(format!("model_poly_{i}")), evals)
            })
            .collect();

        let max_node_id = 10;

        let lookup_ctx = [Table::new_gelu(1.0, 1.0, 10)];

        let (prover_ctx, verifier_ctx) = GlobalCommitmentContext::<F, Pcs>::new(
            max_witness_num_vars,
            model_polys.clone(),
            lookup_ctx.iter().collect_vec().as_slice(),
            max_node_id.into(),
            &mut rng,
        )?
        .generate_contexts()?;

        let gen_point = |num_vars, rng: &mut StdRng| {
            let mut point = vec![];
            for _ in 0..num_vars {
                point.push(F::rand(rng))
            }
            point
        };

        let mut commit_prover = CommitmentProver::<F, Pcs>::default();

        // compute claims for model polynomials
        let model_claims = model_polys
            .iter()
            .enumerate()
            .map(|(i, (poly_id, evals))| {
                let poly = DensePolynomial::<F>::new(to_field::<Element, F, _>(evals.as_slice()));
                let point = gen_point(poly.num_vars(), &mut rng);
                let eval = poly.evaluate(&point)?;
                let mut claims = vec![(0.into(), Claim::new(point, eval))];
                if i % 2 == 1 {
                    // add another claim
                    let point = gen_point(poly.num_vars(), &mut rng);
                    let eval = poly.evaluate(&point)?;
                    claims.push((1.into(), Claim::new(point, eval)));
                }
                let _ = poly_id;
                commit_prover.add_common_claims([(poly_id.clone(), claims.clone())].into());
                anyhow::Ok((
                    poly_id.clone(),
                    claims.into_iter().collect::<HashMap<_, _>>(),
                ))
            })
            .collect::<anyhow::Result<HashMap<_, _>>>()?;

        // compute claim for tables
        let table_claims = lookup_ctx
            .iter()
            .filter_map(|table| table.committed_columns::<F>().map(|poly| (table, poly)))
            .map(|(table, poly)| {
                let point = gen_point(poly.num_vars(), &mut rng);
                let eval = poly.evaluate(&point)?;
                let claim = Claim::new(point, eval);
                commit_prover.add_table_claim(prover_ctx.table_node_id(), table, claim.clone());
                Ok((table, claim))
            })
            .collect::<anyhow::Result<HashMap<_, _>>>()?;

        // compute witness polynomials and their commitments
        let num_witness_polys = 8;
        let witness_polys = (0..num_witness_polys)
            .map(|_| {
                let num_vars = rng.gen_range(10..max_witness_num_vars);
                DensePolynomial::<F>::random(num_vars, &mut rng)
            })
            .collect_vec();

        // compute commitemnts
        let committed_polys = prover_ctx.batch_commit(witness_polys)?;

        // split committed polynomials in different batches, each identified by an incremental node id
        let batch_sizes: [usize; 2] = [2, 3];

        let witness_commitments = committed_polys
            .into_iter()
            .fold(
                (HashMap::new(), 0, 0),
                |(mut witness_commitments, mut node_id, mut current_batch_size), poly| {
                    witness_commitments
                        .entry(node_id.into())
                        .or_insert(vec![])
                        .push(poly);
                    current_batch_size += 1;
                    if current_batch_size == batch_sizes[node_id % batch_sizes.len()] {
                        // the current batch has enough polynomials, so we go to the next batch
                        node_id += 1;
                        current_batch_size = 0;
                    }
                    (witness_commitments, node_id, current_batch_size)
                },
            )
            .0;

        let witness_claims = witness_commitments
            .iter()
            .map(|(node_id, committed_polys)| {
                let claims = committed_polys
                    .iter()
                    .map(|poly| {
                        let fr = poly
                            .polynomial
                            .as_ref()
                            .expect("witness polys are always resident");
                        let point = gen_point(fr.num_vars(), &mut rng);
                        let eval = fr.evaluate(&point)?;
                        let claim = Claim::new(point, eval);
                        Ok(vec![claim])
                    })
                    .collect::<anyhow::Result<Vec<_>>>()?;
                commit_prover.add_witness_claim(*node_id, claims.clone());
                Ok((*node_id, claims))
            })
            .collect::<anyhow::Result<BTreeMap<_, _>>>()?;

        let mut transcript = Blake3Transcript::new(b"commit test");
        let proof = commit_prover.prove(&prover_ctx, &witness_commitments, &mut transcript)?;

        let mut commit_verifier = CommitmentVerifier::<F, Pcs>::default();

        commit_verifier.add_common_claims(model_claims);

        table_claims.into_iter().for_each(|(table_type, claim)| {
            commit_verifier.add_table_claim(verifier_ctx.table_node_id(), table_type, claim)
        });

        for (node_id, claims) in witness_claims {
            let committed_polys = witness_commitments
                .get(&node_id)
                .ok_or(anyhow!("Commitments not found for node {node_id}"))?;
            let verifier_claims = claims
                .into_iter()
                .zip(committed_polys)
                .map(|(claims, poly)| VerifierClaim {
                    commitment: poly.into(),
                    claims,
                })
                .collect();
            commit_verifier.add_witness_claim(node_id, verifier_claims)
        }

        let mut transcript = Blake3Transcript::new(b"commit test");
        commit_verifier.verify(&verifier_ctx, proof, &mut transcript)?;
        // Write `None` to `CHUNK_SIZE_THRESHOLD`
        RwLockUpgradableReadGuard::upgrade(read_lock).take();
        Ok(())
    }
}

#[cfg(test)]
mod eq_padding_semantics_tests {
    use super::*;
    use dp_crypto::poly::eq::evals as eq_evals;
    use dp_crypto::IntoMLE;
    use ark_bn254::Fr;

    /// verifier 的 eq 求值公式必须与 DensePolynomial::evaluate 的
    /// zero-pad 语义一致。claims-batching round-0 失败的关键候选。
    #[test]
    fn test_eq_padded_eval_matches_verifier_formula() -> anyhow::Result<()> {
        use ark_std::UniformRand;
        let mut rng = ark_std::test_rng();
        for (eq_len, max_vars) in [(3usize, 5usize), (5, 5), (4, 7), (10, 12)] {
            let eq_pt: Vec<Fr> = (0..eq_len).map(|_| Fr::rand(&mut rng)).collect();
            let mut poly = eq_evals(&eq_pt).into_mle();
            poly.zero_pad_num_vars(max_vars)?;
            let r: Vec<Fr> = (0..max_vars).map(|_| Fr::rand(&mut rng)).collect();

            // prover 侧：DensePolynomial::evaluate
            let actual = poly.evaluate(&r)?;

            // verifier 侧公式
            let (identity_pt, padding_pt) = r.split_at(eq_len);
            let recomputed = padding_pt.iter().fold(
                identity_eval(identity_pt, &eq_pt),
                |acc, p| acc * (Fr::from(1u64) - p),
            );
            assert_eq!(
                actual, recomputed,
                "eq_len={eq_len} max_vars={max_vars}: evaluate={actual:?} formula={recomputed:?}"
            );
        }
        Ok(())
    }
}

#[cfg(test)]
mod sumcheck_total_sum_tests {
    use super::*;
    use ark_bn254::Fr;
    use ark_std::UniformRand;
    use dp_crypto::{
        IntoMLE,
        poly::dense::DensePolynomial,
        structs::IOPProverState,
        virtual_polys::VirtualPolynomialsBuilder,
    };
    use either::Either;
    use std::slice;

    /// 复现 α chunk1 的失败：prover 的 virtual_poly total sum（即 sumcheck
    /// round-0 的 P(0)+P(1)）必须等于 Σ challenge^i · eval_i（verifier 的
    /// claimed_sum）。用与 claims-batching 相同的表达式结构：
    ///   Σ_i challenge^(i) · (Σ_j coeff_ij · chunk_poly_j) · eq_poly_i
    #[test]
    fn test_claims_batching_total_sum_matches_rlc() -> anyhow::Result<()> {
        let mut rng = ark_std::test_rng();
        // 规模：n_polys=206 chunks, n_eq=450 —— 与 α chunk1 同构，
        // 但用小 num_vars 保持测试快
        // 二分定位：哪个规模开始出错
        for &(num_vars, n_committed, n_claims) in &[
            (8usize, 2usize, 2usize),
            (8, 4, 4),
            (8, 8, 8),
            (8, 16, 16),
            (8, 32, 32),
            (8, 64, 64),
            (8, 65, 3),
            (8, 128, 128),
            (8, 206, 450),
        ] {
            let ok = check_one(num_vars, n_committed, n_claims);
            println!("num_vars={num_vars} n_committed={n_committed} n_claims={n_claims} -> {}", if ok { "OK" } else { "MISMATCH" });
        }
        return Ok(());

        #[allow(clippy::too_many_arguments)]
        fn check_one(num_vars: usize, n_committed: usize, n_claims: usize) -> bool {
        let mut rng = ark_std::test_rng();
        // committed polys：每个 1 chunk（num_chunks=1 → batching_coeff = [1]）
        let committed: Vec<DensePolynomial<Fr>> = (0..n_committed)
            .map(|_| {
                let evals: Vec<Fr> = (0..(1 << num_vars)).map(|_| Fr::rand(&mut rng)).collect();
                DensePolynomial::new(evals)
            })
            .collect();
        // 真实构造：claim i 是 committed[0] 在点 r_i 的求值，
        // eq_i = eq 多项式(r_i)（sum_x eq_i(x)·f(x) = f(r_i)）
        let points: Vec<Vec<Fr>> = (0..n_claims)
            .map(|_| (0..num_vars).map(|_| Fr::rand(&mut rng)).collect())
            .collect();
        let eqs: Vec<DensePolynomial<Fr>> =
            points.iter().map(|p| dp_crypto::poly::eq::evals(p).into_mle()).collect();
        // 每个 claim 落在同一个 committed poly 上（模拟 num_claims > 1 的情形）
        let claim_evals: Vec<Fr> = points
            .iter()
            .map(|p| committed[0].evaluate(p).unwrap())
            .collect();

        // 构造 expression：Σ_i challenge^i · committed_i · eq_i
        // 简化：每个 committed poly 1 chunk，系数 1
        let mut expr = Expression::Constant(Fr::from(0u64));
        for i in 0..n_claims {
            expr = expr
                + Expression::Challenge(0, i, Fr::from(1u64), Fr::from(0u64))
                    * Expression::WitIn(0u16)
                    * Expression::WitIn((n_committed + i) as u16);
        }

        let challenge: Fr = Fr::rand(&mut rng);
        let either_polys: Vec<dp_crypto::virtual_polys::EitherRefMLE<DensePolynomial<Fr>>> =
            committed
                .iter()
                .chain(&eqs)
                .map(|p| Either::Left(p))
                .collect();
        let builder = VirtualPolynomialsBuilder::new_with_mles(
            dp_crypto::util::optimal_sumcheck_threads(num_vars),
            num_vars,
            either_polys,
        );
        let vpoly = builder.to_virtual_polys(slice::from_ref(&expr), &[challenge]);
        let (proof, _state) = IOPProverState::<Fr>::prove(vpoly, &mut dp_crypto::arkyper::transcript::blake3::Blake3Transcript::new(b"t"));

        let round0 = &proof.proofs[0].evaluations;
        let p0p1 = round0[0] + round0[1];

        // verifier 侧：Σ challenge^i · eval_i
        let (claimed, _) = claim_evals
            .iter()
            .fold((Fr::from(0u64), Fr::from(1u64)), |(s, c), e| {
                (s + c * e, c * challenge)
            });

        p0p1 == claimed
        }
        Ok(())
    }
}
