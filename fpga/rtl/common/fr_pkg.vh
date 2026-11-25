// 自动生成 (fpga/vectors 工作流脚本, 语义经 CIOS/REDC 双实现对拍) —— 勿手改
// BN254 Fr 常数, 4x64 limb LSB-first: limb0 = 值的 [63:0]
// 256-bit 常量按 Verilog 习惯 MSB-first 拼写: 256'h{d3,d2,d1,d0}
`ifndef FR_PKG_VH
`define FR_PKG_VH

// 模数 p = 21888242871839275222246405745257275088548364400416034343698204186575808495617 (254 bit)
`define FR_P_256  256'h30644e72e131a029b85045b68181585d2833e84879b9709143e1f593f0000001
`define FR_P_L0   64'h43e1f593f0000001
`define FR_P_L1   64'h2833e84879b97091
`define FR_P_L2   64'hb85045b68181585d
`define FR_P_L3   64'h30644e72e131a029

// N' = -p^(-1) mod 2^256  (REDC: m = (T mod 2^256) * N' mod 2^256)
`define FR_NP_256 256'h73f82f1d0d8341b2e39a9828990623916586864b4c6911b3c2e1f593efffffff
`define FR_NP_L0  64'hc2e1f593efffffff
`define FR_NP_L1  64'h6586864b4c6911b3
`define FR_NP_L2  64'he39a982899062391
`define FR_NP_L3  64'h73f82f1d0d8341b2

// INV64 = -p^(-1) mod 2^64 (CIOS 数字归约用, 备用)
`define FR_INV64  64'hc2e1f593efffffff

// R = 2^256 mod p  (Montgomery 域中的 1)
`define FR_ONE_M_256 256'h0e0a77c19a07df2f666ea36f7879462e36fc76959f60cd29ac96341c4ffffffb
// R2 = 2^512 mod p (canonical -> Montgomery: REDC(x * R2))
`define FR_R2_256    256'h0216d0b17f4e44a58c49833d53bb808553fe3ab1e35c59e31bb8e645ae216da7
`define FR_R2_L0     64'h1bb8e645ae216da7
`define FR_R2_L1     64'h53fe3ab1e35c59e3
`define FR_R2_L2     64'h8c49833d53bb8085
`define FR_R2_L3     64'h0216d0b17f4e44a5

`endif
