# HANDOFF · deep-prove FPGA 段证明 Demo（2026-11-25 08:55 快照）

> 读者：接手本项目的工程师/会话。本文给出**当前精确状态**与**逐条可直接粘贴执行的命令**。
> 文中所有路径、PID、时间、产物均已在本机核验；标注「已核验」的是本轮实际执行过的。
> 前置阅读（按需）：`README.md`、`docs/ARCH_OP01_M2.md`（§5 板级平台特性，**所有板级操作的前置知识**）、`docs/ARCH_OP05_M3.md`、`docs/ARCH_OP13_M5.md`（附录 A 的 HDPR 根因链）。

---

## 0. 项目一页总结

**业务目标**：deep-prove 的 `prove_chunk` 中查表族算力（约 82%）下沉到 Alveo U250。做法是把段证明里的纯函数计算段（域算术、MLE-MAC、表折叠、轮消息）做成 RTL kernel，由 host 混合桥接入现有 Rust prover 流水线；transcript 吸收 / 挑战采样 / 折叠调度仍留在 CPU（红线）。

```
Rust prover (bench-llm)
  └─ zkml/src/lookup/operation/inputs/proving.rs
       ├─ ZKML_FPGA_BRIDGE=<dir>  → fpga_bridge.rs 逐轮文件握手
       └─ 否则                     → 纯 CPU 路径（零影响）
                   │ /tmp/<bridge>/round_<seq>/{task.txt, tables/*.bin, sched_b*.bin}
                   ▼
           fpga/host/op_round_host  ──XRT──▶ op07_round kernel (U250)
```

**里程碑状态（2026-11-25 13:40）**：

| 里程碑 | 单元仿真 | 板级 (U250) | 产物 |
| --- | --- | --- | --- |
| M2 · OP-01 Fr 算术（5 op） | ✅ | ✅ 5000/5000 | `build/op01_package/op01_fr_arith.xclbin`（11-19 20:16, 45.7MB） |
| M3 · MAC + fixlow（12 组） | ✅ | ✅ 12 组全过 | `build/op05_op06_package/op05_op06_m3.xclbin`（11-20 02:39, 86MB） |
| M4 · 轮消息混合桥 | ✅ hw_emu 14/14 轮逐位一致 + 证明过 verify | ✅ **2026-11-25 板上 14/14 轮逐位一致 + 证明 verify 通过**（证据 `vectors/m4_bridge_board_20261125/`） | `build/op07_link4/op07_round.xclbin`（11-21 08:18, 77.6MB, base 0x1010000, 100MHz） |
| M5 · LogUp 折叠核 | ✅ 18/18（含无复位连跑） | ✅ **11-25 板上 8 配置全过**（`vectors/op13_board_20261125/`）；✅ **同板真实层向量 6 配置 126/126**（`vectors/op13_fold_real/`） | `build/op13_link3/op13_fold.xclbin`（11-25 10:58, 92MB, base 0x1010000, 100MHz） |
| M5-e2e · LogUp 全轮混合对拍 | — | ✅ **11-25 13:33 7 层批次 28/28 轮逐位一致 + 整条证明 verify 通过**（`vectors/p1_e2e_layers1_7/`） | 同 op07_link4 |

**当前无长任务在跑**：M4 / M5 / P1 端到端板级验收均已完成（2026-11-25）。P1 细节与两个坑见 §6；下一步路线见 §10。


**关键事实（本轮核验）**：
1. 环境自检 `bash env/check_env.sh` = **13 OK / 0 MISSING**（含 board ready）。
2. 板卡在位：`[0000:01:00.1] xilinx_u250_gen3x16_xdma_shell_4_1`，Device Ready = Yes。
3. `build/op13_link/op13_fold.xclbin`（05:18）**早于**修复版 `.xo`（08:08），因此它不含 hdr_v 修复——板级 managed 路径失败是在这份旧 xclbin 上观察到的。
4. 桥的 Rust 侧**硬编码** `ZKML_FPGA_EMU_MODE=hw_emu`（`fpga_bridge.rs:323`），所以「去掉环境变量即为板级」不成立；板级跑法见 §4.2。
5. 仓库状态：`fpga/` 整体未跟踪；`zkml/src/.../proving/`（含 `fpga_bridge.rs`）未跟踪，`proving.rs` 有改动。**建议尽快提交**（§9）。

---

## 1. 环境入口（每个新 shell 都执行）

```bash
cd /home/lww/project/06_zkp/deep-prove/fpga
source /opt/xilinx/xrt/setup.sh                    # XRT: xbutil / xrt::bo
source /tools/Xilinx/Vivado/2024.1/settings64.sh   # xsim / vivado（仿真）
source /tools/Xilinx/Vitis/2024.1/settings64.sh    # v++ / xclbinutil（构建）
bash env/check_env.sh                              # 期望: 汇总 13 OK, 0 MISSING
```

坑位（已实证）：
- 若 `xbutil` / `xclbinutil` 报 `GLIBCXX_3.4.29 not found`（某些 shell 把 IDE 自带 libstdc++ 插到 `LD_LIBRARY_PATH`），用 `env -u LD_LIBRARY_PATH <命令>`，或 `export LD_LIBRARY_PATH=/opt/xilinx/xrt/lib`。
- **hw_emu 运行时不要 source settings64.sh**（库树与 XRT 2.17.319 emu shim 冲突，`load_xclbin` EINVAL）。
- `xbutil` 要 BDF：`xbutil examine -d 0000:01:00.1`（传 `0` 会报 Invalid BDF）。
- 板卡干净复位（切换 xclbin 制造复位脉冲）：
  ```bash
  env -u LD_LIBRARY_PATH xbutil program -d 0000:01:00.1 -u \
    /opt/xilinx/firmware/u250/gen3x16/xdma-shell/test/verify.xclbin   # 已核验文件存在
  ```

### 1.1 Rust 侧（桥所在）

- 工具链 `nightly-2026-01-27`（`rust-toolchain.toml`）；`target/release/bench-llm` 已构建（11-20 20:39）。
- 桥文件：`zkml/src/lookup/operation/inputs/proving/fpga_bridge.rs`（新）、`.../fpga_dump.rs`（新）、`.../proving.rs`（有改动，+52/-3）。
- 构建：`cd /home/lww/project/06_zkp/deep-prove && cargo build --release -p zkml`
- 桥相关环境变量：

| 变量 | 含义 | 缺省 |
| --- | --- | --- |
| `ZKML_FPGA_BRIDGE` | 桥工作目录；**设置即启用** | 未设=纯 CPU |
| `ZKML_FPGA_BRIDGE_LIMIT` | 最多接管前 N 个实例（0=不限） | 0 |
| `ZKML_FPGA_BRIDGE_TIMEOUT_SECS` | 单轮等待上限 | 7200 |
| `ZKML_FPGA_BRIDGE_XCLBIN` | kernel xclbin | `fpga/build/op07_emu/op07_round_hw_emu.xclbin` |
| `ZKML_FPGA_BRIDGE_HOST_BIN` | host 可执行 | `fpga/host/op_round_host` |
| `ZKML_FPGA_BRIDGE_LAUNCH` | 启动脚本 | `fpga/host/run_op_round_host.sh` |
| `ZKML_FPGA_EMU_MODE` | 由桥**强制**注入 `hw_emu`（板级见 §4.2） | — |
| `ZKML_FPGA_DUMP` / `_LIMIT` / `_MAX_TABLE_ELEMS` | M3/M4 向量 dump 通道 | 未设=关 |

---

## 2. 【已完成】op13_fold 重链 link3（2026-11-25 10:58，3h12m）

**结果**：无 ERROR；`build/op13_link3/op13_fold.xclbin`（92MB, base 0x1010000, 100MHz）；板上 `op13_test` 8 配置 **ALL PASS total_fail=0**（证据 `vectors/op13_board_20261125/op13_test_board.log`）。本节命令保留用于后续重建/复验。

背景：11-21 的 `build/op13_link2` 跑了 5h16m 后失败于 `VPL 18-1000 partially-conflicted nets`——**该次漏了 `--kernel_frequency 100`**（默认时钟 → 布线拥塞 level 5–6）。成功过的 `build/op13_link` 是 100MHz、WNS=+0.056。link3 已带 `--kernel_frequency 100`（已核验命令行）。

监控（不要前台等）：

```bash
cd /home/lww/project/06_zkp/deep-prove/fpga
ps -p 3517932 -o pid,etime,cmd
tail -3 build/op13_link3/v++_op13_fold.log
grep -c "^ERROR" build/op13_link3/v++_op13_fold.log      # 期望 0
```

完成后依次核验（三条全过才算 link 成功）：

```bash
cd /home/lww/project/06_zkp/deep-prove/fpga
# 1) 链接结果
grep -E "VPP_EXIT|Total elapsed|^ERROR" build/op13_link3/v++_op13_fold.log | tail -5
ls -la build/op13_link3/op13_fold.xclbin
# 2) 元数据: 期望 Instance: op13_fold_1 / Base Address: 0x1010000
env -u LD_LIBRARY_PATH /tools/Xilinx/Vitis/2024.1/bin/xclbinutil --info \
  -i build/op13_link3/op13_fold.xclbin | grep -A2 "Instance"
# 3) 板级 8 配置对拍（必须在 fpga/ 目录跑: op13_test 用相对路径 vectors/op13_fold/）
./host/op13_test build/op13_link3/op13_fold.xclbin
#    期望末行: ALL PASS total_fail=0
```

若再次失败：先看 `build/op13_link3/_x/link/vivado/vivado.log` 的 impl_1 错误；若是同类布线拥塞，可重试一次（place/route 有随机性）——但脚本 `OUT` 固定为 `build/op13_link3`，重试前先 `mv build/op13_link3 build/op13_link3_retry0` 保留证据，或改脚本里的 `OUT`。也可降频：`FREQ=80 bash build/op13_link3_run.sh`。

---

## 3. 已验收项复验（随时可跑，1–5 分钟/条）

```bash
cd /home/lww/project/06_zkp/deep-prove/fpga

# M2: OP-01 五种域运算 1000 组 × 全 32B（期望 ALL PASS 5000/5000）
./host/op01_test build/op01_package/op01_fr_arith.xclbin

# M3: MAC 6 配置 + fixlow 3 轮链 × n4/n16（期望 ALL PASS 12 组）
./host/m3_test build/op05_op06_package/op05_op06_m3.xclbin

# RTL 回归（改任何 rtl/ 后必跑；日志在 sim/）
./sim/run_unit_sim.sh        # OP-01 五 op
./sim/run_m3_sim.sh          # M3 14 运行（~9 分钟）
./sim/run_fold_sim.sh        # M5: 8 配置 × {axi,dp} + RAND（期望 ALL PASS 18/18）
./sim/run_round_sim.sh       # op07 14 配置 × {axi,dp}（期望 ALL PASS）
```

**M4 hw_emu 端到端复验**（不需要板子；~15–20 分钟，含 emu 编译）：

```bash
cd /home/lww/project/06_zkp/deep-prove/fpga
./build/run_m4_bridge_e2e.sh /tmp/m4bridge_emu_check
# 期望: bench_run.log 出现 "Verifying proof"；bridge dir 下 verdict.txt 含
#       "rounds 14 matched 14 verdict PASS"
```

---

## 4. 【P0-A】op07 板上验证 = M4 板级验收 ✅ 已完成（2026-11-25）

**结论**：真实 U250 上 14/14 轮逐位一致（`verdict PASS`），bench 退出码 0，`Verifying proof...` 后 3 个 chunk 全部 verify 通过。
**证据（已归档）**：`vectors/m4_bridge_board_20261125/{verdict.txt, bench_run.log}`。

复现命令即 4.1–4.3（本轮已实际执行）；要留下 verify 证据时加 `RUST_LOG=info`（否则 bench 不打印 INFO 日志，只剩 host 日志）。

**工具**：`host/op_round_host`（已编译）+ 桥 `fpga_bridge.rs` + 真实实例。hw_emu 已达成 14/14 轮逐位一致且混合证明可 verify（`vectors/m4_bridge_e2e/verdict.txt`，已核验）。

前置检查：`test -x /home/lww/project/06_zkp/deep-prove/target/release/bench-llm`（已核验存在，404MB）；若缺失，先 `cd /home/lww/project/06_zkp/deep-prove && cargo build --release -p zkml`。

### 4.1 先确认板子空闲

```bash
pgrep -af "op_round_host|bench-llm|op01_test|m3_test|op13_test" || echo "board free"
```

### 4.2 关键更正：桥硬编码 hw_emu，板级需要一个启动包装

`fpga_bridge.rs:316-327` 无条件 `.env("ZKML_FPGA_EMU_MODE", "hw_emu")`，`host/run_op_round_host.sh` 见到它就会 `export XCL_EMULATION_MODE=hw_emu`。**不改 Rust 的板级跑法**：用 `ZKML_FPGA_BRIDGE_LAUNCH` 指向一个只 unset 该变量的包装脚本（推荐，零代码改动）：

```bash
cat > /tmp/run_op_round_board.sh <<'EOF'
#!/usr/bin/env bash
# 板级启动 op_round_host: 屏蔽桥硬编码的 ZKML_FPGA_EMU_MODE
set -u
unset XCL_EMULATION_MODE
export XILINX_VITIS="${XILINX_VITIS:-/tools/Xilinx/Vitis/2024.1}"
export XILINX_VIVADO="${XILINX_VIVADO:-/tools/Xilinx/Vivado/2024.1}"
export XILINX_XRT="${XILINX_XRT:-/opt/xilinx/xrt}"
export LD_LIBRARY_PATH="/opt/xilinx/xrt/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
exec /home/lww/project/06_zkp/deep-prove/fpga/host/op_round_host "$@"
EOF
chmod +x /tmp/run_op_round_board.sh
```

（替代方案：把 `fpga_bridge.rs:323` 改为仅在 `ZKML_FPGA_BRIDGE_EMU=1` 时设置该 env，然后重新 `cargo build --release -p zkml`。二选一即可。）

### 4.3 跑真实实例（gemma-3-270m 小输入，~5–6 分钟）

```bash
cd /home/lww/project/06_zkp/deep-prove/zkml
rm -rf /tmp/m4bridge_board && mkdir -p /tmp/m4bridge_board

ZKML_FPGA_BRIDGE=/tmp/m4bridge_board \
ZKML_FPGA_BRIDGE_LIMIT=1 \
ZKML_FPGA_BRIDGE_TIMEOUT_SECS=7200 \
ZKML_FPGA_BRIDGE_XCLBIN=/home/lww/project/06_zkp/deep-prove/fpga/build/op07_link4/op07_round.xclbin \
ZKML_FPGA_BRIDGE_LAUNCH=/tmp/run_op_round_board.sh \
../target/release/bench-llm \
    --model gemma3 --hf google/gemma-3-270m-it --streaming \
    --prompt "Explain in one short sentence why the sky is blue." \
    --max-context 16 --stream-budget-mb 2 --stream-max-segments 3 --stream-window 1 \
    2>&1 | tee /tmp/m4bridge_board/bench_run.log
```

**验收判据（两条都满足 = M4 板级验收达成）**：

```bash
grep -E "^== instance|verdict" /tmp/m4bridge_board/verdict.txt   # rounds 14 matched 14 verdict PASS
grep -E "Verifying proof|verify" /tmp/m4bridge_board/bench_run.log | tail -3
```

排障：
- 结果全零/不动：先 `xbutil program ... verify.xclbin` 复位再重跑（同 xclbin 重载不复位）。
- `M=1 批化规避`：桥已按每 batch 1 单项式规避已知读引擎 pass 边界 bug；若改回 M≥2 需先在板上验证（`docs/ARCH_M4_BRIDGE.md` §6.1）。
- host 进程随 bench 退出属正常（父进程死亡检测）。

---

## 5. 【P0-B】op13 板级验收（M5）✅ 已完成（2026-11-25）

**结论**：修复版 RTL 重链（100MHz）后，板上 managed 路径正常，`./host/op13_test build/op13_link3/op13_fold.xclbin` → **8 配置 ALL PASS total_fail=0**。5.1 的根因假设成立：旧 xclbin 缺 hdr_v 修复导致 restart run 挂死。5.3 的两条备选路线（手动驱动/驱动根治）**无需实施**，保留作参考。

### 5.1 已确认的根因链（勿重复走弯路）

1. 旧 xclbin（`build/op13_link`，11-21 05:18）**不含修复**；修复版 `.xo` 是 08:08 重打的，两者时间差可证。
2. 修复内容在 `rtl/op13_fold/op13_fold_top.v`：**restart 首拍 stale hdr_v 误馈 prepass**（见该文件 527/534/709 行注释）——重启 run 时若 hdr_v 残留 1，prepass 会误判完成状态、`prepass_done` 永不置位，mode≠0 的第二次 run 永久挂死（与板上观察到的 `CTRL 稳定 0x0` 一致）。
3. 修复后行为回归 18/18 PASS（当时日志 `/tmp/fold_regression.log`，易失；可随时用 `./sim/run_fold_sim.sh` 重跑，含"不清 done 连跑"用例 `sim/fold_restart_*.log`）。
4. **假设（未在板上证实）**：本次 managed 失败由该 bug 导致。重链 link3 后先复测；若仍失败再走 5.3。

### 5.2 重链完成后按 §2 的 3 条核验执行；全过即 M5 板级验收达成。

### 5.3 若 managed 路径仍失败：先绕行（路线 A），再根治（路线 B）

已确立事实（探针在 `/tmp/mp21b.cpp`、`mp21b` 二进制，仍在；`/tmp` 可能被清，建议先复制到 `fpga/host/ref_mp21b.cpp` 存档）：
- 手动 `xrt::ip` 路径**完全正确**：写 17 个寄存器 + start + poll done → 结果正确。
- managed 路径参数投递正确（`/tmp/mp24` 回读 17 寄存器一致），但 run 后 CTRL 停在 0x0。

路线 A（快，推荐先做）：给 `host/op13_test.cpp` 加手动驱动模式，参照 `/tmp/mp21b.cpp`：

```cpp
#include <experimental/xrt_ip.h>
auto ip = xrt::ip(dev, uuid, "op13_fold:{op13_fold_1}");
// 0x10 num_lo, 0x18 num_hi, 0x20..0x58 col0..3 lo/hi, 0x60 beta,
// 0x68 alpha_pow, 0x70 out_num, 0x78 out_den（每个 = 低 32b @+0, 高 32b @+4）
// 0x80 half, 0x84 mode, 0x88 C
ip.write_register(0x00, 0x1);                       // start
while (!(ip.read_register(0x00) & 0x2)) usleep(1000); // poll done（实测 <5s）
bo_onum.sync(XCL_BO_SYNC_BO_FROM_DEVICE, HB, 0);     // 双次读回
bo_oden.sync(XCL_BO_SYNC_BO_FROM_DEVICE, HB, 0);
bo_onum.sync(XCL_BO_SYNC_BO_FROM_DEVICE, HB, 0);
bo_oden.sync(XCL_BO_SYNC_BO_FROM_DEVICE, HB, 0);
```

注意：同一 CU 不能同时持有 `xrt::ip` 与 `xrt::kernel`——手动模式全程用 `xrt::ip`；BO 仍用 `xrt::bo(dev, size, group_id)` 分配（group 号按 kernel 参数序，需与 xclbin 一致）。

路线 B（根治）：driver post-done 写与 S_DONE-start FSM 的相互作用，XRT driver 源码 `src/runtime_src/core/pcie/driver/linux/xocl/subdev/cu.c` + `xrt_cu.h`；必要时在 RTL 的 S_DONE-start 触发条件里加 AUTO_RESTART 位或数据匹配。

验收判据：`./host/op13_test <新 xclbin>` → `ALL PASS total_fail=0`（8 配置）。

---

## 6. 【P1】M5 端到端：LogUp 全轮序列混合对拍

前置：§4、§5 均通过。

**状态：✅ 已完成（2026-11-25 13:33）**。7 层 LogUp 批次共 28 轮全部板上 bit-exact，
整条流式证明 verify 通过（EXIT=0）。证据：`vectors/p1_e2e_layers1_7/{verdict.txt,bench.log}`
（7 条 `verdict PASS` + 28 条 `round r match PASS`）。

复现命令（板卡需空闲；非沙箱执行）：

```bash
cd /home/lww/project/06_zkp/deep-prove/zkml
rm -rf /tmp/p1_lg_board2 && mkdir -p /tmp/p1_lg_board2
env -u LD_LIBRARY_PATH \
  ZKML_FPGA_BRIDGE=/tmp/p1_lg_board2 ZKML_FPGA_BRIDGE_LINKING=0 \
  ZKML_FPGA_BRIDGE_GKR_LAYERS=7 ZKML_FPGA_BRIDGE_GKR_ONCE=1 \
  ZKML_FPGA_BRIDGE_TIMEOUT_SECS=7200 \
  ZKML_FPGA_BRIDGE_XCLBIN=$PWD/../fpga/build/op07_link4/op07_round.xclbin \
  ZKML_FPGA_BRIDGE_LAUNCH=$PWD/../fpga/host/run_op_round_board.sh \
  ../target/release/bench-llm --model gemma3 --hf google/gemma-3-270m-it --streaming \
    --prompt "Explain in one short sentence why the sky is blue." \
    --max-context 16 --stream-budget-mb 2 --stream-max-segments 3 --stream-window 1
# 期望: 每层 "[fpga-bridge] logup-lookup instance k: PASS (k/k rounds bit-exact)"
#       verdict.txt 7 行 verdict PASS，进程 EXIT=0
```

桥的能力边界（`fpga_bridge.rs::maybe_prove_logup_layer`）：
- 逐层把 sumcheck 轮消息下发 op07_round，CPU 保留 transcript 吸收/挑战采样/`fix_low`。
- **混合尺寸层**（本批 7 层电路 + 4 个 3 层电路同轮求和）：小电路 k 变量 MLE 的
  变量对齐到「最后 k 个挑战」（CPU `fix_var` 只在剩余轮数==k 时固定，eq 取
  `sumcheck_point` 尾部）。等价 n 变量表 = 按低 n−k 位块复制 `v[i >> (n−k)]`，
  **不是**整块循环平铺——后者能通过桥内影子对拍但会被 verifier 拒绝（见 §6.1）。
- `ZKML_FPGA_BRIDGE_FAKE=1`：不碰板卡，用 CPU 影子代替 kernel，纯 CPU 下验证
  表构造/transcript 语义（本次先用它 5 分钟发现并修正了 tile 方向，再上板）。

### 6.1 两个已踩过的坑（勿重复）
1. **混合尺寸 tile 方向**：整块循环平铺（`i % 2^k`）会让轮消息与 verifier 不一致，
   报 `LogUp Verifier error ... at round: 4`（= layer_vars 5，首个混合层）。
   正确是块复制 `v[i >> (n-k)]`。
2. **op13 真实向量必须是 Montgomery 存储值**：dump 的输入表要写 `x·R`（与
   `gen_vectors_fold.py` 一致），exp 保持裸模交叉积；若输入写 canonical 值，
   板上会得到 126/126 FAIL（差别恰好一个 R²）。

### 6.2 op13 真实层折叠板上复核（已通过）
LogUp 的「折叠」是**电路层构造**（`LogUpLayer::next_layer`，证明前一次性完成），
不在 per-round 路径上；因此用真实层向量单独复核 op13：

```bash
cd /home/lww/project/06_zkp/deep-prove/zkml
rm -rf /tmp/p1_fold2
ZKML_FPGA_FOLD_DUMP=/tmp/p1_fold2 ZKML_FPGA_FOLD_DUMP_LAYERS=7 \
  ../target/release/bench-llm --model gemma3 --hf google/gemma-3-270m-it --streaming \
    --prompt "Explain in one short sentence why the sky is blue." \
    --max-context 16 --stream-budget-mb 2 --stream-max-segments 3 --stream-window 1
cd ../fpga && env -u LD_LIBRARY_PATH ./host/op13_test \
  build/op13_link3/op13_fold.xclbin /tmp/p1_fold2
# 期望: 6 配置 (half 64/32/16/8/4/2) ALL PASS total_fail=0
```
归档：`vectors/op13_fold_real/`（36 向量 + `configs.txt` + `result.log`，126/126 PASS）。


---

## 7. 重新构建命令（改 RTL 后）

```bash
cd /home/lww/project/06_zkp/deep-prove/fpga
source /tools/Xilinx/Vivado/2024.1/settings64.sh
source /tools/Xilinx/Vitis/2024.1/settings64.sh

# 0) 快速门: 综合检查（抓 MDRV/多驱动，2–5 分钟）
./build/synth_check.sh rtl/op13_fold/op13_fold_top.v rtl/common/*.v

# 1) OP-01（~70 分钟）
cd build && KERNEL_FREQ_MHZ=100 nohup ./package_op01.sh > /tmp/b_op01.log 2>&1 &
#    产物 build/op01_package/op01_fr_arith.xclbin

# 2) M3 双 kernel（~2–2.5h；多 kernel 时 v++ 省略 -k）
cd build && U250_PLATFORM=xilinx_u250_gen3x16_xdma_4_1_202210_1 KERNEL_FREQ_MHZ=100 \
  nohup ./package_m3.sh > /tmp/b_m3.log 2>&1 &

# 3) op13 .xo（只打包 RTL kernel，~10 分钟）
cd build && SKIP_XCLBIN=1 ./package_fold.sh
#    产物 build/op13_package/op13_fold.xo

# 4) op13 链接（100MHz + 补丁平台；~3.5h，勿漏频率）
cd build && nohup bash op13_link3_run.sh > /tmp/op13_link3.log 2>&1 &
#    脚本内 OUT=build/op13_link3；换目录跑前先改 OUT，或复用后覆盖

# 5) op07 链接（100MHz + 补丁平台；~3–4h）
mkdir -p build/op07_link5 && cd build/op07_link5 && \
  nohup /tools/Xilinx/Vitis/2024.1/bin/v++ -l -k op07_round \
    --platform /home/lww/project/06_zkp/deep-prove/fpga/build/platform_patched/xilinx_u250_gen3x16_xdma_4_1_202210_1.xpfm \
    --kernel_frequency 100 --save-temps \
    -o op07_round.xclbin ../op07_package/op07_round.xo > vpp.log 2>&1 &

# 6) host 程序
cd host && make all                       # hello_u250 / op01_test / m3_test / op_round_host
#    注意: op13_test 不在 Makefile TARGETS 里，需手动编译:
g++ -std=c++17 -O2 -Wall -I/opt/xilinx/xrt/include -o op13_test op13_test.cpp \
    -L/opt/xilinx/xrt/lib -lxrt_coreutil -luuid -Wl,-rpath,/opt/xilinx/xrt/lib
```

**构建纪律**：
- detached `nohup`，不要前台等；链接后必须 `xclbinutil --info` 确认 `Base Address` 非 `not_used`。
- **`v++ -l` 必须带 `--kernel_frequency 100`**（op13 link2 的 5h 失败就是漏了它）。
- 改 RTL 后先 `synth_check.sh` + 对应 `sim/run_*_sim.sh` 回归，再打包。
- `build/platform_patched/` 是 U250 平台副本（FIX 1: `logicopt.enableBUFGinsertHFN 0`，修 HDPR-18/50），**op07/op13 链接必须用它**；原始平台不可改。

---

## 8. 板级操作纪律（全部实证，详见 ARCH_OP01_M2.md §5）

1. **FSM**：S_DONE 必须接受 start（XRT 每次 run 只写一次 0x1）；S_DONE 重启分支必须完整复刻 S_IDLE 的全部重初始化（漏一个计数器 = 重启 run 挂死，CTRL 稳定 0x0）。
2. **AXI-Lite 译码**：`case (aw_addr_q[11:0])` 匹配绝对地址；BFM 必须发 `CU_BASE+offset`。
3. **写可见性**：`kernel()` 与 `sync(FROM_DEVICE)` 之间 ≥100µs；`sync(TO_DEVICE)` 与 start 之间 ≥2ms；手动路径第二次 `sync` 才可见。
4. **复位**：同 xclbin 重载不产生复位脉冲；干净状态 = 先 `xbutil program` 加载 `verify.xclbin` 再切回。
5. 读引擎计数器（wt_cnt/a_rem/c_rem/results_seen）必须随 run 复位；TB 需含"不清 done 连续 run"用例（固定延迟模型查不出）。
6. `xrt::ip` 与 `xrt::kernel` 不能同时持有同一 CU。

---

## 9. 文档索引与待办杂项

| 文档 | 内容 |
| --- | --- |
| `docs/ARCH_OP01_M2.md` | OP-01 契约 + §5 平台特性/坑位清单（**板级前置**） |
| `docs/ARCH_OP05_M3.md` | M3 MAC/fixlow 契约 + §5 M4 轮引擎模型 |
| `docs/ARCH_OP13_M5.md` | M5 折叠核契约 + 附录 A（HDPR 根因链/快速迭代法） |
| `docs/ARCH_M4_BRIDGE.md` | 桥架构/握手协议/hw_emu 要素/wt_cnt bug |
| `docs/HANDOFF_BOARD_20261125.md` | 本文 |
| `docs/进度与调试实录_20261119.md` | 进度快照 + 四个上板 bug 的发现/修复 |
| `docs/段证明业务逻辑与数据流_20261119.md` | prove_chunk 八步数据流 + FPGA 分工 |
| `docs/zkml_bootcamp/prove_pipeline_FPGA算子开发指导.md` | 算子规格总书（OP-01~14） |

待办：
- **git 提交**：`fpga/` 全目录未跟踪（含全部验收快照），`zkml/src/.../proving/` 未跟踪（桥实现）。建议 `git add fpga zkml/src/lookup/operation/inputs/proving*` 后单独提交（提交前确认 `.gitignore` 不吞 `build/platform_patched` 之外的必要产物）。
- `build/op13_link2`（失败产物）可清理释放空间；`build/op13_link` 保留作旧 xclbin 对照。
- `README.md` 的时间线看板停在 M4/M5 待办，最新状态以本文 §0 表为准。

---

## 10. 下一步工作计划（2026-11-25 起）

> 现状定位：M2/M3/M4/M5 单元与 P1 单批次端到端均已板级验收；但当前桥只覆盖
> **一个** total_layers=7 的 LogUp 批次（`GKR_LAYERS=7 GKR_ONCE=1`），且 linking
> 桥被关闭（`LINKING=0`）——所以一次真实全量 run 里 FPGA 只算那 28 轮，其余仍走 CPU
> （验证照样通过）。N 文档实测的「查表族占 82% 算力」尚未真正搬上板。下面按
> 收益/依赖排序，每个条目带验收口径。

### A. 覆盖率闭环（把 82% 真正搬上 FPGA）— 最高优先

1. **LogUp 桥扩到全部批次**：去掉 `GKR_ONCE=1`，让每个 `total_layers` 的 LogUp
   批次都走桥（探针显示批次层数 ∈ {21,15,14,13,11,7}）。
   - 风险：大层（requant 表 2^24）可能撞 kernel 的表长 / 64 monomials / H 上限，
     需先把资格检查拒绝项逐条在板上放量验证；拒绝时回退 CPU 不破坏证明。
   - 验收：一段 gemma-270m 内所有 LogUp 批次 verdict 全 PASS；统计实际桥接轮数。
2. **修复并开启 linking 桥**（`ZKML_FPGA_BRIDGE_LINKING` 从 `0` 改回开启）：
   linking sumcheck 是查表族大头（每实例 linking，轮数 = log₂张量元素，比 LogUp 多）。
   此前因先失败被关；定位根因（疑似资格检查 / 混合尺寸 / M=1 边界），板级对拍
   通过后开启。验收：linking 实例 verdict 全 PASS，全量 run verify 通过。
3. **真实模型全量板级回归**：一段（≥1 chunk）所有查表层节点的 LogUp + linking
   全部走 FPGA；输出「FPGA 桥接轮数 / 总轮数 / 算力覆盖占比」对照 N 文档 §1.3。

### B. 吞吐与性能（验证「搬上去够不够快」）

4. **拆解 45s/轮的开销**：给 `op_round_host` 加单轮计时（kernel exec / BO sync /
   文件握手往返），区分 kernel 实际时间 vs 调试 harness 开销。
5. **持久化 host 流水线**：去掉每轮 `round_<seq>` 目录握手与 host 重启动，改为
   常驻进程 + 流式协议；表跨轮复用（只 fold 不重灌）；评估 M 批化（当前 `M=1`
   规避已知读引擎 pass 边界 bug，先在 hw_emu 验证 M≥2 安全，见 ARCH_M4_BRIDGE §6.1）。
6. **实测加速比**：CPU vs FPGA 单轮耗时对照，给出查表族实测加速比与端到端收益，
   校核 N 文档 §3.2 的「12s / 512MB 段」吞吐预算。

### C. 补基元（P0-B：轮关键路径）

7. **OP-03 Blake3 挑战采样下板**：当前每轮挑战在 CPU 采样，处串行依赖关键路径。
   先打点确认其占比，再决定是否常驻到 op07 同核（目标 <1μs）。
8. **OP-04 EQ 生成 / OP-06 fix_low 评估**：当前桥内 `fix_low` 仍在 CPU；大表（2^24）
   折叠是 CPU 内存带宽瓶颈，折叠带宽 150–300MB/s 可承载，确认是否需要板上实现。

### D. P0 二期 / P1（尾延迟与整段 e2e）

9. **OP-10 批量 MSM + OP-11 HyperKZG 打开**：尾延迟收益（finish 1462s → 缩短），
   非吞吐收益；先 CPU 基线打点确认段内占比再排期。
10. **OP-08 RLC + OP-09 einsum 预处理**：打通整 chunk 端到端 prove（不只是查表层）。

### E. 工程与交付卫生

11. **git 提交**（见 §9）：fpga/ 全目录 + zkml proving/ 桥实现，`.gitignore` 校验。
12. **清理**：`build/op13_link2` 失败产物释放空间；`/tmp` 探针归档
    （`/tmp/mp21b.cpp` → `fpga/host/ref_mp21b.cpp`，见 §5.3）。
13. **一键复跑脚本 + 回归门**：把「板级对拍 + verify」固化为 `fpga/host/run_e2e_board.sh`；
    用 `ZKML_FPGA_BRIDGE_FAKE=1` 的纯 CPU 语义回归做无板卡快速门（CI 可跑）。
14. **收敛调试开关**：`GKR_SKIP / GKR_ONCE / GKR_LAYERS / FAKE` 等 env 要么文档化为
    测试钩子，要么在量产路径移除。

### 可复用的语义事实（已实证，后续别重踩）

- 混合尺寸 LogUp 层：小电路 k 变量 MLE 对齐到**最后 k 个挑战**，等价 n 变量表 =
  块复制 `v[i >> (n−k)]`，**不是**整块循环平铺（§6.1）。
- op13 的「折叠」是电路层构造（`next_layer`），不在 per-round 路径；以真实层向量
  + 板上 op13_test 单独复核（§6.2）。
- op13 输入向量必须是 Montgomery **存储值** `x·R`，否则差一个 R²（§6.1）。

