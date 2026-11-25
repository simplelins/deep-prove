# FPGA 段证明 Demo · OP-01 (M2) 架构契约

> 本文件是 OP-01 Fr 域算术单元 RTL 实现的唯一接口契约。所有模块实现、测试、
> 集成都必须与本文一致；接口变更必须先改本文。
> 规格来源: docs/zkml_bootcamp/prove_pipeline_FPGA算子开发指导.md (OP-01)
> 交接: docs/zkml_bootcamp/HANDOFF_FPGA段证明Demo交接_20261117.md

## 0. 决策记录

| 项 | 决策 | 理由 |
| --- | --- | --- |
| 实现路线 | **Verilog RTL**（弃用 HLS） | 用户决策 2026-11-17 |
| 乘法算法 | **并行 REDC**（R=2^256）: T=a·b → m=(T mod R)·N' mod R → X=(T+m·p)>>256 → 条件减 p | 纯前馈流水线、无迭代依赖、II=1 结构清晰；每级可独立对拍 |
| 数据格式 | 4×64-bit limb，LSB-first（limb0 = 值的 [63:0]）；与 CPU canonical 小端字节序一致 | 与 ark-bn254/dp-crypto 一致 |
| 常量来源 | `rtl/common/fr_pkg.vh`（脚本生成 + 语义对拍） | 勿手写常量 |
| golden 向量 | `vectors/op01_fr_arith/*.hex`：纯 hex（MSB-first，64 字符/行），`$readmemh` 直读 | 1000 组（边界组合+随机），mul/add/sub/tomont/frommont 五种运算的期望值全量双实现（CIOS 数字级 + 纯代数 REDC）交叉验证 |
| 输入契约 | **所有运算输入严格 < p**（Montgomery 域元素） | 保证 REDC 结果 < 2p，单次条件减法足够 |
| 仿真 | Vivado xsim 2024.1（`xvlog`/`xelab`/`xsim`），Verilator/iverilog 未装 | 环境现实 |
| 语义要点 | mul 输出 = mont(a·b)（Montgomery 域封闭）；from_mont = REDC(a·1) = a；to_mont = REDC(a·R2) = mont(a)；add/sub 在 Montgomery 域封闭 | 见 vectors/gen_vectors.py 语义自检 |

## 1. 目录布局

```
fpga/
├── rtl/
│   ├── common/
│   │   ├── fr_pkg.vh          # [已有] 常量宏
│   │   ├── mul256_pipe.v      # 256×256→512 流水乘法器
│   │   ├── fr_mul_mont.v      # REDC Montgomery 乘法
│   │   └── fr_addsub.v        # 模加/模减
│   └── op01_fr_arith/
│       ├── op01_fr_arith_top.v   # XRT RTL kernel 顶层
│       └── tb/
│           ├── tb_fr_mul_mont.v  # 核心单元 tb（对拍 golden 向量）
│           └── tb_op01_top.v     # 顶层 tb（行为级 AXI 内存模型）
├── vectors/op01_fr_arith/     # [已有] golden 向量
│   ├── gen_vectors.py         # 向量生成器（含语义自检）
│   ├── a.hex / b.hex          # 输入（Montgomery 域; to_mont 的输入=canonical）
│   └── {add,sub,mul,tomont,frommont}_expect.hex
├── sim/                       # xsim 工作目录 + run 脚本
├── host/                      # XRT host C++（M1/M2）
├── env/                       # 环境安装/检查脚本
└── docs/                      # 本文档
```

## 2. 模块契约

### 2.1 mul256_pipe.v — 256×256→512 流水乘法器

```verilog
module mul256_pipe #(
    parameter LATENCY = 16           // 实测流水级数, tb 用 plusargs/参数对齐
)(
    input  wire        clk,
    input  wire        rst_n,        // 同步低有效
    // 入口握手 (valid/ready, II=1)
    input  wire        s_valid,
    output wire        s_ready,
    input  wire [255:0] a,           // 无符号整数 (本模块不做域检查)
    input  wire [255:0] b,
    // 出口握手 (II=1)
    output wire        m_valid,
    input  wire        m_ready,
    output wire [511:0] p            // 完整 512-bit 乘积
);
```

要求：
- **II=1**（每周期接受一个新乘法），valid/ready 握手，m_valid 在 LATENCY 拍后跟随数据序
- v1 内部允许行为级 `a*b` + 输入/输出寄存（xsim 精确）；**接口必须按上述定义**，
  后续把内部换成 64×64 limb 列压缩树（DSP 映射优化）时不动接口
- 若做列压缩树：per-column 3:2 CSA 压缩 + 小位宽跨列进位（≤8 addends → 剩余进位 ≤6bit），
  跨列进位链允许但需评估时序；列压缩版作为 v2 参数化并存

### 2.2 fr_mul_mont.v — REDC Montgomery 乘法

```verilog
module fr_mul_mont #(
    parameter LATENCY = 24
)(
    input  wire        clk,
    input  wire        rst_n,
    input  wire        s_valid,
    output wire        s_ready,
    input  wire [255:0] a,           // Montgomery 域, < p
    input  wire [255:0] b,           // Montgomery 域, < p
    output wire        m_valid,
    input  wire        m_ready,
    output wire [255:0] c            // = a*b*R^{-1} mod p, < p (已条件减)
);
```

数据流（复用 mul256_pipe ×3）：
1. `T = a·b`（512-bit；T < p² < p·R）
2. `m = T[255:0] · N' mod 2^256`（N' = `FR_NP_256`；只取乘积低 256 位）
3. `X = T + m·p`（X < 1.45p·R < 2^512；**X[255:0] ≡ 0**，tb 断言）
4. `u = X[511:256]`（u < 1.45p < 2p）；`c = (u >= p) ? u - p : u`

### 2.3 fr_addsub.v — 模加/模减

```verilog
module fr_addsub #(
    parameter LATENCY = 3
)(
    input  wire        clk,
    input  wire        rst_n,
    input  wire        s_valid,
    output wire        s_ready,
    input  wire        is_sub,       // 0=add, 1=sub（随流水寄存）
    input  wire [255:0] a,           // < p
    input  wire [255:0] b,           // < p
    output wire        m_valid,
    input  wire        m_ready,
    output wire [255:0] c            // (a±b) mod p, < p
);
```

- add: 两数和 < 2p → 一次条件减；sub: a-b 借位则 +p
- 全流水，II=1

### 2.4 op01_fr_arith_top.v — XRT RTL kernel 顶层

XRT RTL kernel 标准接口（UG1387 RTL Kernel 流程，ap_ctrl_hs）：

```verilog
module op01_fr_arith_top (
    input  wire        ap_clk,
    input  wire        ap_rst_n,
    // AXI4-Lite 控制
    input  wire [31:0]  s_axi_control_awaddr,
    input  wire         s_axi_control_awvalid,
    output wire         s_axi_control_awready,
    input  wire [31:0]  s_axi_control_wdata,
    input  wire [3:0]   s_axi_control_wstrb,
    input  wire         s_axi_control_wvalid,
    output wire         s_axi_control_wready,
    output wire [1:0]   s_axi_control_bresp,
    output wire         s_axi_control_bvalid,
    input  wire         s_axi_control_bready,
    input  wire [31:0]  s_axi_control_araddr,
    input  wire         s_axi_control_arvalid,
    output wire         s_axi_control_arready,
    output wire [31:0]  s_axi_control_rdata,
    output wire [1:0]   s_axi_control_rresp,
    output wire         s_axi_control_rvalid,
    input  wire         s_axi_control_rready,
    // AXI4-Full 主端口 (v1 单端口)
    output wire [63:0]  m_axi_gmem_AWADDR,
    output wire         m_axi_gmem_AWVALID,
    input  wire         m_axi_gmem_AWREADY,
    output wire [255:0] m_axi_gmem_AWDATA,     // 256-bit (32B = 1 个 Fr/beat)
    output wire [31:0]  m_axi_gmem_AWLEN,      // AXI4: LEN[7:0] 有效
    output wire [2:0]   m_axi_gmem_AWSIZE,
    ...
    output wire [255:0] m_axi_gmem_WDATA,
    ...                                  // 完整 AXI4 master 信道路由
    input  wire [255:0] m_axi_gmem_RDATA,
    ...
);
```

控制寄存器映射（AXI-Lite，偏移字节）：
| 偏移 | 内容 |
| --- | --- |
| 0x00 | 控制: bit0=start, bit1=done, bit2=idle（XRT ap_ctrl_hs 标准） |
| 0x04 | 中断使能/状态（预留，可不实现） |
| 0x10 | a_addr（64-bit，字节地址，须 32B 对齐） |
| 0x18 | b_addr（64-bit） |
| 0x20 | c_addr（64-bit） |
| 0x28 | n（32-bit，元素个数） |
| 0x2c | op_sel（32-bit: 0=add 1=sub 2=mul 3=from_mont 4=to_mont） |

行为：
- start 后：m_axi 读 a[0..n-1]、b[0..n-1]（或 op 3/4 时 b 用常量 1 / R2）→ 按 op_sel 路由
  到 fr_addsub / fr_mul_mont → 结果流写回 c
- op_sel 固定 3/4 时**跳过 b 的内存读取**（省一半带宽）
- II=1 数据通路，AXI 侧允许任意反压（ready 应答正确）
- 完成后 done=1，idle=1

### 2.5 kernel XML（XRT 打包）

`rtl/op01_fr_arith/op01_fr_arith.xml`：kernel name `op01_fr_arith`，args 依序
`a:pointer(size: 4*n, address span)` — 具体格式按 XRT RTL kernel XML schema，
用 `package_xo` 打包成 `.xo`，`v++ -l` 链接 platform 成 `.xclbin`（platform 安装后执行）。

## 3. 验证计划（单元级）

tb_fr_mul_mont.v（对拍 vectors）：
- `$readmemh` 载入 a/b/expect；`+op=add|sub|mul|tomont|frommont` 选择运算与期望文件
- 连续背靠背驱动 n=1000 组（检查 II=1：s_ready 不得长期拉低；记录吞吐）
- 输出按 LATENCY 偏移对齐比对；不一致时打印前 8 个失败样本（index/期望/实际）
- mul 额外断言：X[255:0]==0（内部信号层次引用或专用 debug 输出）
-tomont 的输入文件是 `tomont_in.hex`（canonical），from_mont 用 a.hex
- 退出码：全过 0，否则非 0

验收门：**1000/1000 全过 + II=1 实测**。

## 4. 里程碑映射

- M2-a（本契约）: 单元级 xsim 全过 → 上板（xclbin 构建 + host 对拍，等 XRT/platform 就绪）
- M3: OP-05/07 eq-加权 MLE 求值 kernel（复用本乘法器；向量来自 CPU dump 通道）
- M4: 接入 prove_task 单轮 sumcheck 对拍

## 5. 板级验收结果与平台特性（2026-11-19 实证，后续 kernel 必须遵守）

### 5.1 M2 板级验收
**op01_test（U250, v4 xclbin = v3 乘法器 + FSM 修复）: 5 op × 1000 元素 × 全 32 字节 = 5000/5000 ALL PASS**（含连续 managed run）。

### 5.2 ap_ctrl_hs FSM 契约（板级实证）
- **S_DONE 态必须接受 start**（隐式清 done 直接重启）：XRT 每次 run 只写一次 start，若仅 IDLE 接受，第二次及之后的 run 的 start 只触发 done 清除而被丢弃 → kernel 永不运行。这是本项目板上最隐蔽的 bug（症状：全新加载后第一次正确、之后全错/卡死）。
- CTRL 读值约定：bit0=start 回显无关紧要，bit1=done，bit2=idle。
- 同 xclbin 重复加载**不会**触发 ULP 重配置（无复位脉冲）——CU 保留上次运行状态。测试/部署流程如需干净状态：先加载另一个 xclbin（如平台 verify.xclbin）再加载目标。

### 5.3 写可见性竞速（平台级特性，kernel 侧不可修）
kernel 的 done 在**互连写接收**时刻置位；host 的 sync(FROM_DEVICE) DMA 读与 NOC 写缓冲冲刷竞速——紧跟 kernel() 的第一次读回可能看到**上一轮**的数据。host 程序必须在 kernel() 返回与 sync(FROM_DEVICE) 之间加 ≥100µs 间隔（或 dummy 小 bo 回读）。

### 5.4 host 程序 checklist（全部踩过坑）
1. hex 文件（MSB-first）→ LE 字节解析：**按位写 out[base+byte]**，勿用 push_back 顺序（会变成 BE——症状"全宽向量全错、零向量恰好通过"）
2. 结果比对用**全 32 字节**（低位+高位零的假设会在结果 ≥256 时误报——曾据此虚构"每 7 个一对"的伪模式，浪费一轮排查）
3. kernel() 与 sync(FROM_DEVICE) 之间 ≥100µs
4. 多 kernel 打包：v++ -l 的 -k 只能一次，多 kernel 省略 -k
5. .xo 重打 zip 必须保序（v++ 流式读）

### 5.5 仿真与硅片的差距来源（本项目实证清单）
| 差距 | 表现 | 对策 |
| --- | --- | --- |
| 行为级 AXI BFM 发相对地址 | 译码 bug 仿真不可见 | BFM 发绝对地址（CU_BASE + offset） |
| 固定延迟内存模型 | 流式节拍 bug 不可见 | 随机延迟模型（+RAND，确定性种子） |
| xsim 无 MDRV/DSP 映射语义 | 综合级 bug 不可见 | post-synth 功能网表仿真 + synth_check |
| xsim 无 GSR 窗口 | 网表仿真前 100ns 数据丢失伪影 | 复位保持 >100ns 后再打拍 |
