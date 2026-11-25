# M1 环境收尾步骤（2026-11-17 实测状态）

## 当前状态（已核实）

| 项 | 状态 |
| --- | --- |
| XRT 2.17.319 (branch 2024.1) | ✅ 已装，xbutil/xbmgmt 可用 |
| 内核驱动 xocl/xclmgmt | ✅ 已加载（版本匹配 2.17.319） |
| PCIe 链路 | ✅ xbutil validate 前 3 项 PASSED |
| U250 user PF | ✅ 识别正常, Device Ready=Yes |
| Vitis platform（202210_1）| ⚠️ 文件在 /opt/xilinx/platforms/...（xpfm 完整），但**缺 /opt/xilinx/firmware/** |
| 卡上 shell | ⚠️ `xilinx_u250_gen3x16_base_4`（base shell，**未刷 xdma shell**） |
| xbmgmt（管理 PF） | ⚠️ 设备表为空、Firmware Version N/A |

`xbutil validate` 结果: aux-connection / pcie-link / sc-version PASSED，
**verify FAILED**（找不到 /opt/xilinx/firmware/ —— platform 包不完整）。

## 需要补的步骤（需 sudo，按序）

1. **补全 platform 安装**（当前 platform 是文件落盘但 firmware 缺失、dpkg 未注册）：
   ```bash
   # 方法 A（推荐）: 用官方 deb 重装一次，deb 会同时装 platforms + firmware
   sudo apt install ./xilinx-u250-gen3x16-xdma-platform-4.14.202210-1-all.deb.zip 里的 deb
   # 方法 B: 若手头只有解压版，从 platform 目录里找 firmware 包单独补
   #   （部署平台 zip 里通常含 firmware 的 .deb 或 xsabin）
   ```
   装完检查: `ls /opt/xilinx/firmware/` 应存在。

2. **刷 shell 到与 platform 匹配**（base_4 → xdma_4_1）：
   ```bash
   sudo /opt/xilinx/xrt/bin/xbmgmt flash --install --platform xilinx_u250_gen3x16_xdma_4_1_202210_1 --device 0000:01:00.0
   sudo reboot
   ```

3. **复验**:
   ```bash
   /opt/xilinx/xrt/bin/xbutil validate --device 0000:01:00.1
   # 期望: 全部 PASSED（verify 会跑 DMA/M2M 测试）
   ```

## 版本搭配说明

- Vitis 2024.1 官方搭配 U250 平台是 `xilinx_u250_gen3x16_xdma_4_202320_1`；
  现装的 `202210_1`（shell 4.1）与 2024.1 通常兼容（Alveo 平台向后兼容），
  v++ -l 链接可用现装平台先试；若 v++ 报平台不兼容，再补装 202320_1 platform deb
  并刷对应 shell。
- shell（卡上固件）与 platform（主机侧描述）版本必须一致，否则运行时 XRT 拒载。

## 对主线的阻塞关系

- **不阻塞**: RTL 单元仿真（xsim，纯软件）——当前进行中
- **不阻塞**: v++ 链接 xclbin 构建（platform xpfm 已在）
- **阻塞**: 上板对拍（M2 上板验收）——需要 shell 刷写 + validate 全过
