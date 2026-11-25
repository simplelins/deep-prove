// OP-01 上板对拍 host 程序
// 用法: op01_test <xclbin> [n]
//   加载 xclbin → 对 5 个 op (add/sub/mul/frommont/tomont) 各跑一轮:
//   读 vectors/op01_fr_arith/*.hex → HBM → kernel → 读回 → 逐元素比对
// 退出码: 0=全过, 1=失败
//
// 语义约定 (与 fpga/docs/ARCH_OP01_M2.md 一致):
//   - 向量文件: 纯 hex, MSB-first, 64 字符/行, 值为 256-bit 整数
//   - 32B 存储: little-endian 字节序 (值.to_bytes(32,'little') 与 CPU 一致)
//   - op_sel: 0=add 1=sub 2=mul 3=from_mont 4=to_mont
//   - from_mont 输入 a.hex + 常量 b=1; to_mont 输入 tomont_in.hex + 常量 b=R2
#include <xrt/xrt_device.h>
#include <xrt/xrt_bo.h>
#include <xrt/xrt_kernel.h>
#include <cstdint>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <sstream>
#include <string>
#include <unistd.h>
#include <vector>

namespace {

constexpr size_t ELEM_BYTES = 32;

// 读 hex 向量文件 → 32B LE 字节流
// ⚠ 2026-11-19 板级实证修复: 原实现用 push_back 按循环次序存盘, 导致 out[0]=MSB
//   (实为 big-endian), 与 kernel/文档约定的 LE 布局 (out[0]=LSB=WDATA[7:0]) 相反
//   —— 全宽向量逐元素全错, 只有结果全零的元素 (字节反转不敏感) 侥幸 "pass"
//   (add=1, sub=4, mul=1, frommont/tomont=7 全为 a=0/b=0 平凡元素)。
//   修法: 按位写 out[base+byte] (byte=31←行首 MSB 对, byte=0←行尾 LSB 对)。
std::vector<uint8_t> read_hex_le(const std::string& path, size_t max_n = 0) {
    std::ifstream f(path);
    if (!f) throw std::runtime_error("cannot open " + path);
    std::vector<uint8_t> out;
    std::string line;
    while (std::getline(f, line)) {
        if (line.size() < 64) continue;
        // 64 hex chars (MSB-first) → 32 bytes LE
        const size_t base = out.size();
        out.resize(base + ELEM_BYTES);
        for (int byte = 31; byte >= 0; --byte) {
            const char* pair = line.c_str() + (31 - byte) * 2;
            out[base + byte] =
                static_cast<uint8_t>(std::stoul(std::string(pair, 2), nullptr, 16));
        }
        if (max_n && out.size() >= max_n * ELEM_BYTES) break;
    }
    return out;
}

struct TestCase {
    const char* name;
    int op_sel;
    std::string a_file, b_file, expect_file;
};

}  // namespace

int main(int argc, char** argv) {
    if (argc < 2) {
        std::cerr << "usage: op01_test <xclbin> [n]\n";
        return 2;
    }
    const char* xclbin_path = argv[1];
    size_t n = (argc > 2) ? std::stoul(argv[2]) : 1000;

    const std::string vec_dir = "vectors/op01_fr_arith/";
    std::vector<TestCase> cases = {
        {"add",      0, vec_dir + "a.hex",           vec_dir + "b.hex",    vec_dir + "add_expect.hex"},
        {"sub",      1, vec_dir + "a.hex",           vec_dir + "b.hex",    vec_dir + "sub_expect.hex"},
        {"mul",      2, vec_dir + "a.hex",           vec_dir + "b.hex",    vec_dir + "mul_expect.hex"},
        {"frommont", 3, vec_dir + "a.hex",           "",                   vec_dir + "frommont_expect.hex"},
        {"tomont",   4, vec_dir + "tomont_in.hex",   "",                   vec_dir + "tomont_expect.hex"},
    };

    try {
        auto device = xrt::device(0);
        std::cout << "device: " << device.get_info<xrt::info::device::name>() << std::endl;
        auto uuid = device.load_xclbin(xclbin_path);
        auto kernel = xrt::kernel(device, uuid, "op01_fr_arith");

        const size_t a_bytes = n * ELEM_BYTES;
        auto bo_a = xrt::bo(device, a_bytes, kernel.group_id(0));
        auto bo_b = xrt::bo(device, a_bytes, kernel.group_id(1));
        auto bo_c = xrt::bo(device, a_bytes, kernel.group_id(2));

        size_t total_fail = 0;
        for (const auto& tc : cases) {
            std::vector<uint8_t> a_data = read_hex_le(tc.a_file, n);
            std::vector<uint8_t> b_data;
            if (!tc.b_file.empty()) {
                b_data = read_hex_le(tc.b_file, n);
            } else if (tc.op_sel == 3) {
                b_data.assign(a_bytes, 0);
                b_data[0] = 1;  // 整数 1, LE
            } else {
                b_data = read_hex_le(vec_dir + "b_r2.hex", 1);  // R2 常量
                b_data.resize(a_bytes, 0);
            }
            std::vector<uint8_t> expect = read_hex_le(tc.expect_file, n);

            {  // 写入 device
                auto am = bo_a.map<uint8_t*>();
                auto bm = bo_b.map<uint8_t*>();
                std::copy(a_data.begin(), a_data.end(), am);
                std::copy(b_data.begin(), b_data.end(), bm);
            }
            bo_a.sync(XCL_BO_SYNC_BO_TO_DEVICE, a_bytes, 0);
            bo_b.sync(XCL_BO_SYNC_BO_TO_DEVICE, a_bytes, 0);

            kernel(bo_a, bo_b, bo_c, static_cast<uint32_t>(n), tc.op_sel);
            // ⚠ 2026-11-19 板级实证 (mp23): kernel 的 done 在互连写接收时刻置位,
            //   host 的 sync(FROM_DEVICE) DMA 读会与 NOC 写缓冲冲刷竞速 —— 无间隔时
            //   读回上一轮 kernel 的数据 (滞后恰好一 run)。100us 间隔即可保证本次
            //   写入可见; 取 1ms 裕量。
            usleep(1000);

            bo_c.sync(XCL_BO_SYNC_BO_FROM_DEVICE, a_bytes, 0);
            auto cm = bo_c.map<uint8_t*>();

            size_t fail = 0, first_bad = SIZE_MAX;
            for (size_t i = 0; i < n; ++i) {
                bool ok = std::equal(expect.begin() + i * 32, expect.begin() + (i + 1) * 32,
                                     cm + i * 32);
                if (!ok) {
                    ++fail;
                    if (first_bad == SIZE_MAX) first_bad = i;
                }
            }
            std::cout << "[" << tc.name << "] n=" << n << " pass=" << (n - fail)
                      << " fail=" << fail;
            if (fail) {
                std::cout << " first_bad=" << first_bad << "\n  expect=0x";
                for (int b = 31; b >= 0; --b)
                    std::cout << std::hex << std::setw(2) << std::setfill('0')
                              << static_cast<int>(expect[first_bad * 32 + b]);
                std::cout << "\n  got   =0x";
                for (int b = 31; b >= 0; --b)
                    std::cout << std::hex << std::setw(2) << std::setfill('0')
                              << static_cast<int>(cm[first_bad * 32 + b]);
                std::cout << std::dec << std::setfill(' ');
            }
            std::cout << std::endl;
            total_fail += fail;
        }
        std::cout << (total_fail ? "FAIL" : "ALL PASS") << " (total_fail=" << total_fail << ")"
                  << std::endl;
        return total_fail ? 1 : 0;
    } catch (const std::exception& e) {
        std::cerr << "op01_test: ERROR: " << e.what() << std::endl;
        return 1;
    }
}
