# FPGA 段证明 Demo · M4 桥 (v1) 架构与交付记录

> 状态: **交付并 hw_emu 验收通过** (2026-11-20)。
> 范围: prove_linking_sumcheck 的轮消息计算下发 op07_round kernel;CPU 保留
> transcript 吸收 / 挑战采样 / 折叠 (K 文档红线)。
> 前置: ARCH_OP05_M3.md §5 (round-mode 计算模型)、ARCH_OP01_M2.md §5 (板级平台特性)。

## 0. 验收结论

| 项 | 结果 |
| --- | --- |
| hw_emu · 真实 linking sumcheck 实例完整轮序列逐位一致 | ✅ instance 0 (node N618, nvars=14, D=4, 4 表 9 单项式): **14/14 轮 PASS** (`vectors/m4_bridge_e2e/verdict.txt`) |
| 混合模式证明可验证 | ✅ 桥吸收 FPGA 轮消息产出的 streaming proof 通过 `verify_streaming` (`bench_run_hw_emu.log` "Verifying proof" → 3 chunk verify → MemProbe 6.verify) |
| 纯 CPU 路径回归 | ✅ cargo build --release + 无桥 bench 全流程 exit 0 (含验证) |
| op07 RTL 14 配置回归 | ✅ (wt_cnt 修复后 run_round_sim.sh ALL PASS) |

## 1. 架构 (进程/文件流)

```text
┌───────────────────────── Rust prover (bench-llm) ─────────────────────────┐
│ proving.rs::prove_linking_sumcheck                                        │
│   ├─ ZKML_FPGA_BRIDGE=<dir> 且实例满足 kernel 约束                         │
│   │    → fpga_bridge::maybe_prove_linking (虚拟单线程轮循环):              │
│   │   每轮 r:                                                             │
│   │     1. 写 <dir>/round_<gseq>/{tables/t*.bin, sched_b*.bin, task.txt}  │
│   │        (task.txt 最后 rename = 原子开始信号)                           │
│   │     2. 轮询 round_<gseq>/done.txt                                     │
│   │     3. 读 result_b*.bin → 求和 = FPGA 轮消息 (canonical)               │
│   │     4. CPU 影子基准 (与 sumcheck 宏逐项同构) 逐位比对 → verdict.txt    │
│   │     5. transcript.append(FPGA 消息) → append_and_sample → fix_low     │
│   └─ env 未设/实例不适配 → IOPProverState::prove (纯 CPU, 零影响)          │
└──────────────┬────────────────────────────────────────────────────────────┘
               │ 文件握手 (demo 简单性优先; 进程分离)
┌──────────────▼────────────── C++ host (fpga/host/op_round_host) ──────────┐
│ 轮询 task.txt → 逐 batch: bo 分配/TO_DEVICE → op07_round kernel →         │
│ poll-stable FROM_DEVICE → result_b*.bin → done.txt                        │
│ xclbin 只加载一次; ap_ctrl_hs 连续 run (S_DONE 接受 start)                 │
└──────────────┬────────────────────────────────────────────────────────────┘
               │ XRT (hw_emu: XRT 拉起 xsim 跑 RTL; 板级: 真实 CU)
┌──────────────▼────────────────────────────────────────────────────────────┐
│ op07_round kernel (rtl/op07_round + rtl/common/op07_round.v)              │
│ 调度表 (2*M word) + ≤8 表槽 + D → 轮消息 g(0..D) (裸模域 = canonical)      │
└───────────────────────────────────────────────────────────────────────────┘
```

## 2. 握手协议 (文件)

```text
<dir>/round_<gseq>/            gseq 全局单调 (host 按序轮询)
  task.txt                     最后 rename 出现; 格式:
    nvars <n>                  本轮表长 2^n (逐轮递减)
    max_degree <D>             轮消息 = D+1 个求值 (D ≤ 6)
    batch <b> num_mono <M> sched sched_b<b>.bin out result_b<b>.bin
    tbl <slot> <file>          kernel 槽 → 表文件 (M=1/批, 见 §4 bug#2)
  tables/t<j>.bin              本轮已折叠表, 32B LE Montgomery 词 (fpga_dump 同格式)
  sched_b<b>.bin               2*M 个 32B word: 2m = C_m·R^{-t_m} (关键缩放!),
                               2m+1 = {t, pid0..pid5} (pid = 批内槽序)
  result_b<b>.bin              host 写: D+1 个 32B LE (canonical 轮消息求值)
  done.txt                     host 最后 rename: "OK" / "ERROR ..."
<dir>/host_ready.txt quit.txt verdict.txt
```

标量缩放:kernel 语义 = "对存储 mont 词做裸模运算",裸模积携带 R^{t_m};
调度标量预乘 R^{-t_m} (CPU 侧一次求逆) 后输出恰为 canonical 轮消息。
R = F::from(2).pow([256]) (2^256 mod p),与 fpga_dump 的 mont_bytes_le 一致。

## 3. CPU 侧轮循环 (虚拟单线程 = 分布式 sumcheck 的逐位等价)

prove() 的两阶段 (T 线程 phase1 + 合并 phase2) 轮消息/挑战/折叠序列,与
"全表虚拟单线程轮循环" 逐位等价 (worker 切片连续等宽 → 逐 worker 消息之和 =
全表消息;逐 worker fix_low = 全表 fix_low;合并表 = worker 终值拼接):
transcript 字节序列: append_bytes(n_le) + append_bytes(D_le) + 每轮
[append_scalars(D+1 消息) + append_and_sample(b"Internal round")] × n 轮,
每轮后对满表 fix_low —— 与 prove() 的 12+1 次 fix 完全对齐。
离线验证: fpga_dump 真实存档 6 实例 × 全部轮 (vcheck.py) 逐位一致。

## 4. 本期发现的 op07 RTL bug #2 (已修)

**写引擎 beat 计数 wt_cnt 只在 ap_rst_n 复位,不随 run 复位**
(`op07_round_top.v` WT_IDLE→WT_AW 处补 `wt_cnt <= 3'd0`):
第二趟 run 从上趟遗留偏移起写、WLAST 错位 (maxdeg 变化时越界读 out_buf
→ X 传播),连续 run 全错。此前所有 tb/上板测试每趟 run 前均有复位,
从未覆盖;本桥 13 轮连跑暴露。
复现+修复验证: `sim` 内 seq tb (两趟无复位连跑, 5 种 n4/n8/k/D 组合)
修复前全 FAIL → 修复后全 PASS;14 配置回归 ALL PASS;
em 两连跑 golden 逐位 PASS。**上板注意: 修复前烧录的 xclbin 必须重链。**

配套 host 侧修 bug #3: hw_emu 写提交滞后于 done 且随 run 事务数增长
(n12 需 2 次 FROM_DEVICE 往返, n14 更多;锁步仿真 usleep 不推进仿真时间),
host 读回改为 "固定 32 次 FROM_DEVICE 往返取最后一次" (板级首读即正确,
开销可忽略)。

## 5. hw_emu 流程要点 (2024.1, 本机实证)

1. `build/package_round_emu.sh`: emconfigutil (平台→emconfig.json) +
   `v++ -l --target hw_emu` (只打包仿真模型, 分钟级; 板级 xclbin 另链)。
2. 运行环境 (fpga/host/run_op_round_host.sh 统一注入):
   XCL_EMULATION_MODE=hw_emu (缺失 → load_xclbin EINVAL err=-22);
   XILINX_VITIS/XILINX_VIVADO/XILINX_XRT 必须设置 (HW-EMU 27 /
   microblaze 加载 libsched_em_v30.so 失败);
   **LD_LIBRARY_PATH 必须已定义且非空** (simulate.sh 在 set -u 下解引用);
   **不可 source settings64.sh** (库树与 XRT 2.17.319 emu shim 不匹配);
   PATH 需含 Vitis/Vivado bin (simulate.sh 裸调 xsim);
   emconfig.json 必须在 host 进程 CWD。
3. 两个 host 进程并发跑 hw_emu 会互相踩踏 (XRT 复用/碰撞设备进程 → 读到
   零/陈旧数据) —— 一次只跑一个。
4. emu 每次 host 启动重新编译仿真 (~5 min);kernel 每 run 写提交滞后见 §4。

## 6. 遗留 / 后续

1. **M=1 批化规避 bug** (遗留): emu 实证 M≥2 (多 pass) × 槽≥3 时 pass 边界
   会打断读引擎在途 burst (prefetch 与 pass_start 竞争),emu 互连丢数据 →
   输出全 0;xsim 行为级 HBM 宽容故 tb 未暴露,板级大概率同样踩雷。
   规避 = 桥每 batch 只发 1 个单项式 (每单项式一趟表扫描, demo 可接受)。
   根治 = 读引擎 pass_start 改 "排空在途 burst 再复位" (RTL 改动, 待办);
   板级联调时优先验证此点 (M=8 单 call 与 M=1×8 对比)。
2. 桥实例资格检查 (Phase2Only / 短表 / 非满表 → 回退纯 CPU) 未在真实
   workload 中触发过;板级/更大模型下首次触发时留意回退日志。
3. bench 进程退出会带走 host (父进程死亡检测),正常;verdict.txt 按实例
   追加,进程级汇总行待加。
4. 板级验收 (wt_cnt 修复后重链 hw xclbin → 桥 e2e) 待平台线 xclbin 就绪。
