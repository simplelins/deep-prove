//! P1 猎捕探针（仅 `p1-debug` feature 生效，其余编译为空）。
//!
//! 背景：Chunk 内节点的 lookup witness 在 prove 线程统一生成（冻结 MLE），
//! 之后逐节点证明。若某节点的 step 张量在「forward → witness-gen」或
//! 「witness-gen → prove」窗口内被改写，冻结 witness 与 claim 就会不一致
//! （sumcheck 第 0 轮 claim 不符）。本模块用跨阶段 FNV 哈希对照抓出窗口：
//!
//! - forward（ingest）侧：`record_forward_input` 记录哈希（run 线程）；
//! - witness-gen 侧：`check_witness_input` 对照 forward（窗口 B：forward→
//!   witness-gen），并记录当前哈希；
//! - prove 侧：`check_prove_input` 对照 witness-gen（窗口 A：witness-gen→prove）。
//!
//! 三级哈希链布局无关（对比 witness 列布局的逐元素对照——witness 列是
//! 分块组织，与平铺张量不可直接比，实测全节点误报）。

#[cfg(feature = "p1-debug")]
mod imp {
    use crate::{Element, graph::NodeId};
    use std::cell::Cell;
    use std::collections::HashMap;
    use std::sync::Mutex;

    const FNV_OFFSET: u64 = 0xcbf2_9ce4_8422_2325;
    const FNV_PRIME: u64 = 0x0000_0100_0000_01b3;

    /// FNV-1a over the tensor's raw elements + shape (shape mixed in so a
    /// reshape alone is visible).
    pub(crate) fn fnv_tensor(data: &[Element], shape: &[usize]) -> u64 {
        let mut h = FNV_OFFSET;
        for &x in data {
            h ^= x as u64;
            h = h.wrapping_mul(FNV_PRIME);
        }
        for &d in shape {
            h ^= d as u64;
            h = h.wrapping_mul(FNV_PRIME);
        }
        h
    }

    /// forward（ingest）时刻的输入哈希：run 线程写、prove 线程读 → Mutex。
    /// 键 = node id，值 = (hash, shape)。
    static FORWARD_INPUT_HASHES: Mutex<Option<HashMap<usize, (u64, Vec<usize>)>>> =
        Mutex::new(None);

    /// witness-gen 时刻的哈希：prove 线程内 witness-gen→prove 顺序使用。
    /// 键 = node id，值 = (hash, shape)。
    static WITNESS_INPUT_HASHES: Mutex<Option<HashMap<usize, (u64, Vec<usize>)>>> =
        Mutex::new(None);

    fn with_map<T>(
        map: &Mutex<Option<HashMap<usize, (u64, Vec<usize>)>>>,
        f: impl FnOnce(&mut HashMap<usize, (u64, Vec<usize>)>) -> T,
    ) -> Option<T> {
        let mut guard = map.lock().unwrap_or_else(|e| e.into_inner());
        let m = guard.get_or_insert_with(HashMap::new);
        Some(f(m))
    }

    /// 探针映射键：把 (node, port_slot) 打成一个唯一的 usize。
    ///
    /// ⚠️ 历史 bug（本次修正）：原实现为 `node_id.0 * 16 + port`，隐含
    /// 「port < 16」。但调用方用 `port + 8` 表示输出端口、用 `16` 表示
    /// normalisation，于是：
    ///   - 输入 port 8 与输出 port 0 撞键；
    ///   - port 16 直接溢出到下一个 node 的键空间。
    /// 这会让哈希链报出形状完全不同的「改写」（如 `[4,1023,1] → [1023,256]`），
    /// 属于纯误报。
    ///
    /// 现在端口空间分三段，互不重叠：
    ///   - 输入端口：  0   .. 255
    ///   - 输出端口：  256 .. 511  （调用方传 port + OUTPUT_SLOT_OFFSET）
    ///   - 特殊量：    512 +     （normalisation = writ 512）
    const OUTPUT_SLOT_OFFSET: usize = 256;
    const SPECIAL_SLOT_OFFSET: usize = 512;

    fn key(node_id: NodeId, slot: usize) -> usize {
        node_id.0 * 1024 + slot
    }

    /// 输出端口的槽位偏移（供调用方使用）。
    pub const fn output_slot(port: usize) -> usize {
        OUTPUT_SLOT_OFFSET + port
    }

    /// normalisation 等特殊量的槽位。
    pub const NORMALISATION_SLOT: usize = SPECIAL_SLOT_OFFSET;

    /// alpha（RMSNorm 的仿射权重）槽位。
    ///
    /// forward 的最终输出 = `apply(input) * alpha_forward`，而 witness 的
    /// `mles[0]` 只含 `apply(input)`，linking sumcheck 用 `mles[0] * weight_mle`
    /// 复现输出，`weight_mle` 来自 prove 时刻现读的 `self.alpha`。
    /// **alpha 是「forward 用一次、prove 再用一次」的唯一参数张量**，
    /// 此前未被任何探针覆盖。若它在两次之间被 dry 后 hydrate 出不同内容，
    /// 自检必然失败而输入/输出哈希链完全无感。
    pub const ALPHA_SLOT: usize = SPECIAL_SLOT_OFFSET + 8;

    // ── forward 读取时刻探针（窗口 A）────────────────────────────────
    //
    // `RMSNorm::evaluate_quantised_internal` 拿不到 NodeId。model run 循环在
    // 进入 `runner.run_layer(node_id, ...)` 前把 node id 写入 thread-local
    // （run 线程顺序执行 → 安全），evaluate 内部即可记录「读取瞬间」的哈希。
    thread_local! {
        static CURRENT_NODE_ID: Cell<Option<usize>> = const { Cell::new(None) };
    }

    /// 进入节点前设置当前 node id（run 线程调用；`None` 清空）。
    pub fn set_current_node_id(id: Option<usize>) {
        CURRENT_NODE_ID.with(|c| c.set(id));
    }

    /// 读取当前 node id（evaluate_quantised_internal 内部用）。
    pub fn current_node_id() -> Option<usize> {
        CURRENT_NODE_ID.with(|c| c.get())
    }

    /// forward 读取时刻槽位：evaluate 入口的输入哈希。
    /// （输入 0..255 / 输出 256..511 / 特殊 512+ 三段之外，不撞键。）
    pub const FORWARD_READ_SLOT: usize = 768;
    /// forward 读取时刻槽位：最终输出张量哈希（return 前）。
    pub const FORWARD_OUT_READ_SLOT: usize = 776;
    /// forward 读取时刻槽位：mult（normalisation）张量哈希（proving_data 内）。
    pub const FORWARD_MULT_SLOT: usize = 784;
    /// forward 读取时刻槽位：alpha（仿射权重）哈希。
    /// 与 prove 时刻 `self.alpha` 的 ALPHA_SLOT 记录对照 ⇒ 覆盖「alpha 在
    /// forward 与 prove 之间被 dry/hydrate 成不同内容」这个窗口。
    pub const FORWARD_ALPHA_SLOT: usize = 792;
    /// forward 读取时刻槽位：apply（proving_data.apply 读#2）前的输入哈希。
    pub const FORWARD_READ2_SLOT: usize = 800;

    /// forward 读取时刻：记录哈希到 `slot`（与 ingest 同一张 map，槽位独立）。
    /// thread-local 无 node id 时返回 None（非 run 循环路径，跳过）。
    pub fn record_forward_read(slot: usize, data: &[Element], shape: &[usize]) -> Option<u64> {
        let node = current_node_id()?;
        let hash = fnv_tensor(data, shape);
        with_map(&FORWARD_INPUT_HASHES, |m| {
            m.insert(key(NodeId(node), slot), (hash, shape.to_vec()));
        });
        Some(hash)
    }

    /// ingest 侧：对照 forward 读取时刻哈希（窗口 A 自动检测）。在 ingest
    /// 记录完 slot 0 / output_slot(0) 后调用；任一不同即打印：
    ///   - IN 不同  → forward 读污染、ingest 已恢复（窗口 A 实锤）
    ///   - OUT 不同 → 输出在 forward 之后被改写（窗口 C）
    pub fn compare_forward_read_vs_ingest(
        node_id: NodeId,
        in_hash: Option<u64>,
        out_hash: Option<u64>,
    ) {
        let fwd_in = with_map(&FORWARD_INPUT_HASHES, |m| {
            m.get(&key(node_id, FORWARD_READ_SLOT)).cloned()
        });
        if let (Some(Some((fh, fshape))), Some(ih)) = (fwd_in, in_hash)
            && fh != ih
        {
            eprintln!(
                "[p1-fwd-vs-ingest] node N{}: IN hash differs forward-read vs ingest \
                 fwd={fh:#x} shape={fshape:?} ingest={ih:#x} -> WINDOW A (forward read polluted, ingest recovered)",
                node_id.0
            );
        }
        let fwd_out = with_map(&FORWARD_INPUT_HASHES, |m| {
            m.get(&key(node_id, FORWARD_OUT_READ_SLOT)).cloned()
        });
        if let (Some(Some((fh, fshape))), Some(oh)) = (fwd_out, out_hash)
            && fh != oh
        {
            eprintln!(
                "[p1-fwd-vs-ingest] node N{}: OUT hash differs forward vs ingest \
                 fwd={fh:#x} shape={fshape:?} ingest={oh:#x} -> WINDOW C (output rewritten after forward)",
                node_id.0
            );
        }
    }

    /// ingest 侧：记录 RMSNorm mult（normalisation）张量哈希到
    /// NORMALISATION_SLOT——witness-gen 的既有 check_witness_input 会自动对照
    /// 该槽位（witness-gen hydrate 出不同内容即打印 [p1-fwd]）；并与 forward
    /// 读取时刻记录（FORWARD_MULT_SLOT）对照（forward→ingest 窗口）。
    /// 返回当前哈希供 [p1-ingest] 打印。
    pub fn record_ingest_mult(node_id: NodeId, data: &[Element], shape: &[usize]) -> Option<u64> {
        let now_hash = fnv_tensor(data, shape);
        with_map(&FORWARD_INPUT_HASHES, |m| {
            m.insert(key(node_id, NORMALISATION_SLOT), (now_hash, shape.to_vec()));
        });
        let fwd = with_map(&FORWARD_INPUT_HASHES, |m| {
            m.get(&key(node_id, FORWARD_MULT_SLOT)).cloned()
        });
        if let Some(Some((fh, fshape))) = fwd {
            if fh != now_hash {
                eprintln!(
                    "[p1-fwd-vs-ingest] node N{}: MULT hash differs forward vs ingest \
                     fwd={fh:#x} shape={fshape:?} ingest={now_hash:#x} -> proving-data window",
                    node_id.0
                );
            }
        }
        Some(now_hash)
    }

    /// forward（ingest）侧：记录节点输入张量的哈希与形状（run 线程调用）。
    /// 返回该张量的 FNV 哈希（供 [p1-ingest] 打印，避免二次哈希）。
    pub fn record_forward_input(
        node_id: NodeId,
        port: usize,
        data: &[Element],
        shape: &[usize],
    ) -> u64 {
        let hash = fnv_tensor(data, shape);
        with_map(&FORWARD_INPUT_HASHES, |m| {
            m.insert(key(node_id, port), (hash, shape.to_vec()));
        });
        hash
    }

    /// witness-gen 侧：对照 forward 记录（窗口 B），并记录当前哈希（供
    /// prove 侧对照窗口 A）。输出张量用 port+8 的键位（step.outputs 的
    /// ingest 侧以 port+8 记录）。
    pub fn check_witness_input(node_id: NodeId, port: usize, data: &[Element], shape: &[usize]) {
        let now_hash = fnv_tensor(data, shape);
        // 1) vs forward（窗口 B）
        let fwd = with_map(&FORWARD_INPUT_HASHES, |m| m.get(&key(node_id, port)).cloned());
        if let Some(Some((want_hash, want_shape))) = fwd {
            if now_hash != want_hash {
                eprintln!(
                    "[p1-fwd] node N{}: 输入张量在 forward 与 witness-gen 之间被改写 \
                     (hash {want_hash:#x} -> {now_hash:#x}, shape {want_shape:?} -> {shape:?})",
                    node_id.0
                );
            }
        }
        let _ = now_hash;
        // 2) 记录供 prove 对照（窗口 A）
        with_map(&WITNESS_INPUT_HASHES, |m| {
            m.insert(key(node_id, port), (now_hash, shape.to_vec()));
        });
    }

    /// prove 侧：对同一节点的输入张量重算哈希并与 witness-gen 记录对照。
    /// 无记录（非探针覆盖的节点类型）时静默跳过。
    pub fn check_prove_input(node_id: NodeId, port: usize, data: &[Element], shape: &[usize]) {
        let recorded = with_map(&WITNESS_INPUT_HASHES, |m| m.remove(&key(node_id, port)));
        if let Some(Some((want_hash, want_shape))) = recorded {
            let now_hash = fnv_tensor(data, shape);
            if now_hash != want_hash {
                eprintln!(
                    "[p1-hash] node N{}: 输入张量在 witness-gen 与 prove 之间被改写 \
                     (hash {want_hash:#x} -> {now_hash:#x}, shape {want_shape:?} -> {shape:?})",
                    node_id.0
                );
            }
        }
    }

    /// 清空探针表（每个 chunk prove 结束后调用，防跨 chunk 泄漏）。
    #[allow(dead_code)]
    pub fn clear_thread_probe() {
        with_map(&WITNESS_INPUT_HASHES, |m| m.clear());
    }

    // ── claims 顺序指纹（P1 顺序排查）──────────────────────────────
    //
    // 假设：prove 与 verify 在进入 layer 时拿到的 claim 切片顺序不同。
    // claims-batching 的 claimed_sum = Σ challenge^i · eval_i 明确依赖下标 i，
    // 顺序一旦漂移就恰好表现为「第 0 轮 prover message 与 claim 不符」。
    //
    // 指纹包含「顺序」：按切片顺序把 (point_len, eval) 逐个混入 FNV。

    fn fnv_claims(claims: &[(usize, u64)]) -> u64 {
        let mut h = FNV_OFFSET;
        for &(n, e) in claims {
            h ^= n as u64;
            h = h.wrapping_mul(FNV_PRIME);
            h ^= e;
            h = h.wrapping_mul(FNV_PRIME);
        }
        h
    }

    /// 把 claim 列表压成 (point_len, eval_lo64) 序列后取指纹。
    pub fn claims_fingerprint<F: ark_ff::PrimeField>(claims: &[&crate::Claim<F>]) -> u64 {
        let seq: Vec<(usize, u64)> = claims
            .iter()
            .map(|c| {
                use ark_ff::PrimeField as _;
                let b = c.eval.into_bigint();
                (c.point.len(), b.as_ref().first().copied().unwrap_or(0))
            })
            .collect();
        fnv_claims(&seq)
    }

    /// prove 侧：记录进入 layer 的 claim 指纹（节点 × chunk）。
    pub fn record_prove_claims<F: ark_ff::PrimeField>(
        chunk_id: usize,
        node_id: NodeId,
        claims: &[&crate::Claim<F>],
    ) {
        let fp = claims_fingerprint(claims);
        with_seq_map(|m| m.insert(seq_key(chunk_id, node_id), ("prove", fp, claims.len())));
    }

    /// verify 侧：与 prove 侧记录对照，顺序不同即打印。
    pub fn check_verify_claims<F: ark_ff::PrimeField>(
        chunk_id: usize,
        node_id: NodeId,
        claims: &[&crate::Claim<F>],
    ) {
        let fp = claims_fingerprint(claims);
        let got = with_seq_map(|m| m.get(&seq_key(chunk_id, node_id)).cloned());
        match got {
            Some(Some((_, want, want_len))) => {
                if fp != want || claims.len() != want_len {
                    eprintln!(
                        "[p1-claims-order] chunk {chunk_id} node {node_id}: claim 顺序/内容不一致 \
                         prove(len={want_len}, fp={want:#x}) vs verify(len={}, fp={fp:#x})",
                        claims.len()
                    );
                }
            }
            _ => {} // prove 侧未记录（未覆盖的节点类型）→ 静默
        }
    }

    static CLAIMS_SEQ: Mutex<Option<HashMap<usize, (&'static str, u64, usize)>>> = Mutex::new(None);

    fn seq_key(chunk_id: usize, node_id: NodeId) -> usize {
        chunk_id * 100_000 + node_id.0
    }

    fn with_seq_map<T>(
        f: impl FnOnce(&mut HashMap<usize, (&'static str, u64, usize)>) -> T,
    ) -> Option<T> {
        let mut guard = CLAIMS_SEQ.lock().unwrap_or_else(|e| e.into_inner());
        let m = guard.get_or_insert_with(HashMap::new);
        Some(f(m))
    }
}

#[cfg(not(feature = "p1-debug"))]
mod imp {
    // 空实现：非 p1-debug 构建下零开销
    use crate::{Element, graph::NodeId};

    pub fn record_forward_input(_n: NodeId, _p: usize, _d: &[Element], _s: &[usize]) -> u64 {
        0
    }
    pub fn check_witness_input(_n: NodeId, _p: usize, _d: &[Element], _s: &[usize]) {}
    pub fn check_prove_input(_n: NodeId, _p: usize, _d: &[Element], _s: &[usize]) {}
    pub fn set_current_node_id(_id: Option<usize>) {}
    pub fn current_node_id() -> Option<usize> {
        None
    }
    pub fn record_forward_read(_slot: usize, _d: &[Element], _s: &[usize]) -> Option<u64> {
        None
    }
    pub fn record_ingest_mult(_n: NodeId, _d: &[Element], _s: &[usize]) -> Option<u64> {
        None
    }
    pub fn compare_forward_read_vs_ingest(_n: NodeId, _i: Option<u64>, _o: Option<u64>) {}
    #[allow(dead_code)]
    pub fn clear_thread_probe() {}

    pub fn claims_fingerprint<F: ark_ff::PrimeField>(_c: &[&crate::Claim<F>]) -> u64 {
        0
    }
    pub fn record_prove_claims<F: ark_ff::PrimeField>(
        _chunk: usize,
        _n: NodeId,
        _c: &[&crate::Claim<F>],
    ) {
    }
    pub fn check_verify_claims<F: ark_ff::PrimeField>(
        _chunk: usize,
        _n: NodeId,
        _c: &[&crate::Claim<F>],
    ) {
    }
}

pub use imp::*;
